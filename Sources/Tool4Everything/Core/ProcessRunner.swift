import Foundation

final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var _isCancelled = false
    private var activeProcesses: [Process] = []

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isCancelled
    }

    func register(_ process: Process) {
        lock.lock()
        let shouldTerminate = _isCancelled
        if !shouldTerminate {
            activeProcesses.append(process)
        }
        lock.unlock()
        if shouldTerminate && process.isRunning {
            process.terminate()
        }
    }

    func unregister(_ process: Process) {
        lock.lock()
        activeProcesses.removeAll { $0 === process }
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        _isCancelled = true
        let procs = activeProcesses
        activeProcesses.removeAll()
        lock.unlock()
        for p in procs where p.isRunning {
            p.terminate()
        }
    }
}

struct ProcessResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

final class LockedOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var stdoutData = Data()
    private var stderrData = Data()
    private var lineBuffer = Data()
    private let onOutputLine: (@Sendable (String) -> Void)?

    init(onOutputLine: (@Sendable (String) -> Void)?) {
        self.onOutputLine = onOutputLine
    }

    func appendStdout(_ data: Data) {
        lock.lock()
        stdoutData.append(data)
        drainLines(from: data)
        lock.unlock()
    }

    func appendStderr(_ data: Data) {
        lock.lock()
        stderrData.append(data)
        drainLines(from: data)
        lock.unlock()
    }

    func finalize(remOut: Data, remErr: Data) -> (stdout: String, stderr: String) {
        lock.lock()
        defer { lock.unlock() }
        stdoutData.append(remOut)
        stderrData.append(remErr)
        if !lineBuffer.isEmpty, let str = String(data: lineBuffer, encoding: .utf8) {
            onOutputLine?(str)
            lineBuffer.removeAll()
        }
        let outStr = String(data: stdoutData, encoding: .utf8) ?? ""
        let errStr = String(data: stderrData, encoding: .utf8) ?? ""
        return (outStr, errStr)
    }

    private func drainLines(from chunk: Data) {
        guard let onOutputLine else { return }
        lineBuffer.append(chunk)
        while let idx = lineBuffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let lineData = lineBuffer.subdata(in: 0..<idx)
            lineBuffer.removeSubrange(0...idx)
            if !lineData.isEmpty, let str = String(data: lineData, encoding: .utf8) {
                onOutputLine(str)
            }
        }
    }
}

enum ProcessRunner {
    static func run(
        executable: String,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String]? = nil,
        cancellation: CancellationToken? = nil,
        onOutputLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> ProcessResult {
        if cancellation?.isCancelled == true {
            throw ToolError.cancelled
        }

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            if let currentDirectory {
                process.currentDirectoryURL = currentDirectory
            }
            process.environment = environment ?? ToolPaths.enrichedEnvironment

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            process.standardInput = FileHandle.nullDevice

            let buffer = LockedOutputBuffer(onOutputLine: onOutputLine)

            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                buffer.appendStdout(data)
            }

            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                buffer.appendStderr(data)
            }

            process.terminationHandler = { proc in
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil

                let remOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let remErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let (outStr, errStr) = buffer.finalize(remOut: remOut, remErr: remErr)

                cancellation?.unregister(proc)
                if cancellation?.isCancelled == true {
                    continuation.resume(throwing: ToolError.cancelled)
                } else {
                    continuation.resume(returning: ProcessResult(
                        exitCode: proc.terminationStatus,
                        stdout: outStr,
                        stderr: errStr
                    ))
                }
            }

            do {
                try process.run()
                cancellation?.register(process)
            } catch {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(throwing: ToolError.executionFailed("无法启动进程: \(error.localizedDescription)"))
            }
        }
    }
}
