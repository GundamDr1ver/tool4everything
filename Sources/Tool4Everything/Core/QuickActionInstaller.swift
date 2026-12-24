import Foundation

enum QuickActionInstaller {
    static var servicesDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Services", isDirectory: true)
    }

    static func installedStatus() -> [ToolActionID: Bool] {
        let fm = FileManager.default
        var map: [ToolActionID: Bool] = [:]
        for action in ActionRegistry.all {
            let url = servicesDirectory.appendingPathComponent(action.workflowBundleName)
            map[action.id] = fm.fileExists(atPath: url.path)
        }
        return map
    }

    @discardableResult
    static func installAll(explicitAppExecutablePath: String? = nil) throws -> [URL] {
        let fm = FileManager.default
        try fm.createDirectory(at: servicesDirectory, withIntermediateDirectories: true)

        var created: [URL] = []
        for action in ActionRegistry.all {
            let wfURL = servicesDirectory.appendingPathComponent(action.workflowBundleName, isDirectory: true)
            let contentsURL = wfURL.appendingPathComponent("Contents", isDirectory: true)
            if fm.fileExists(atPath: wfURL.path) {
                try fm.removeItem(at: wfURL)
            }
            try fm.createDirectory(at: contentsURL, withIntermediateDirectories: true)

            let infoPlist = buildInfoPlist(for: action)
            let infoData = try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
            try infoData.write(to: contentsURL.appendingPathComponent("Info.plist"))

            let docWflow = buildDocumentWflow(for: action, explicitBinary: explicitAppExecutablePath)
            let docData = try PropertyListSerialization.data(fromPropertyList: docWflow, format: .xml, options: 0)
            try docData.write(to: contentsURL.appendingPathComponent("document.wflow"))

            created.append(wfURL)
        }

        refreshMacOSServicesCache()
        return created
    }

    static func uninstallAll() throws {
        let fm = FileManager.default
        for action in ActionRegistry.all {
            let wfURL = servicesDirectory.appendingPathComponent(action.workflowBundleName)
            if fm.fileExists(atPath: wfURL.path) {
                try fm.removeItem(at: wfURL)
            }
        }
        refreshMacOSServicesCache()
    }

    static func refreshMacOSServicesCache() {
        let pbs = "/System/Library/CoreServices/pbs"
        guard FileManager.default.isExecutableFile(atPath: pbs) else { return }
        for flag in ["-flush", "-update"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: pbs)
            p.arguments = [flag]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
    }

    private static func buildInfoPlist(for action: ToolActionDescriptor) -> [String: Any] {
        [
            "CFBundleIdentifier": action.bundleIdentifier,
            "CFBundleName": action.menuTitle,
            "NSServices": [
                [
                    "NSBackgroundColorName": "background",
                    "NSIconName": "NSActionTemplate",
                    "NSMenuItem": [
                        "default": action.menuTitle
                    ],
                    "NSMessage": "runWorkflowAsService",
                    "NSRequiredContext": [
                        "NSApplicationIdentifier": "com.apple.finder"
                    ],
                    "NSSendFileTypes": action.resolvedSendFileTypes()
                ]
            ]
        ]
    }

    private static func buildDocumentWflow(for action: ToolActionDescriptor, explicitBinary: String?) -> [String: Any] {
        var candidates: [String] = []
        if let explicitBinary, !explicitBinary.isEmpty {
            candidates.append(explicitBinary)
        }
        let currentExec = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments[0]
        if currentExec.contains(".app/Contents/MacOS/") {
            candidates.append(currentExec)
        }
        candidates.append("$HOME/Applications/Tool4Everything.app/Contents/MacOS/Tool4Everything")
        candidates.append("/Applications/Tool4Everything.app/Contents/MacOS/Tool4Everything")

        // Build shell lookup chain so moving the app between ~/Applications and /Applications still works seamlessly
        var scriptLines = ["APP_BIN=\"\""]
        for path in candidates {
            let quoted = path.hasPrefix("$HOME/") ? "\"\(path)\"" : "\"\(path.replacingOccurrences(of: "\"", with: "\\\""))\""
            scriptLines.append("if [ -z \"$APP_BIN\" ] && [ -x \(quoted) ]; then APP_BIN=\(quoted); fi")
        }
        scriptLines.append("if [ -z \"$APP_BIN\" ]; then exit 1; fi")
        scriptLines.append("nohup \"$APP_BIN\" --action \"\(action.id.rawValue)\" -- \"$@\" >/dev/null 2>&1 &")
        let commandString = scriptLines.joined(separator: "\n")

        let inputUUID = UUID().uuidString
        let outputUUID = UUID().uuidString
        let actionUUID = UUID().uuidString

        return [
            "AMApplicationBuild": "534",
            "AMApplicationVersion": "2.10",
            "AMDocumentVersion": "2",
            "actions": [
                [
                    "action": [
                        "AMAccepts": [
                            "Container": "List",
                            "Optional": true,
                            "Types": ["com.apple.cocoa.string"]
                        ],
                        "AMActionVersion": "2.0.3",
                        "AMApplication": ["Automator"],
                        "AMParameterProperties": [
                            "COMMAND_STRING": [String: Any](),
                            "CheckedForUserDefaultShell": [String: Any](),
                            "inputMethod": [String: Any](),
                            "shell": [String: Any](),
                            "source": [String: Any]()
                        ],
                        "AMProvides": [
                            "Container": "List",
                            "Types": ["com.apple.cocoa.string"]
                        ],
                        "ActionBundlePath": "/System/Library/Automator/Run Shell Script.action",
                        "ActionName": "Run Shell Script",
                        "ActionParameters": [
                            "COMMAND_STRING": commandString,
                            "CheckedForUserDefaultShell": true,
                            "inputMethod": 1,
                            "shell": "/bin/zsh",
                            "source": ""
                        ],
                        "BundleIdentifier": "com.apple.RunShellScript",
                        "CFBundleVersion": "2.0.3",
                        "CanShowSelectedItemsWhenRun": false,
                        "CanShowWhenRun": false,
                        "Class Name": "RunShellScriptAction",
                        "InputUUID": inputUUID,
                        "OutputUUID": outputUUID,
                        "UUID": actionUUID,
                        "isViewVisible": 1
                    ],
                    "isViewVisible": 1
                ]
            ],
            "connectors": [String: Any](),
            "workflowMetaData": [
                "applicationBundleIDsByPath": [
                    "/System/Library/CoreServices/Finder.app": "com.apple.finder"
                ],
                "applicationPaths": [
                    "/System/Library/CoreServices/Finder.app"
                ],
                "inputTypeIdentifier": action.automatorInputType,
                "outputTypeIdentifier": "com.apple.Automator.nothing",
                "presentationMode": 15,
                "processesInput": false,
                "serviceApplicationBundleID": "com.apple.finder",
                "serviceApplicationPath": "/System/Library/CoreServices/Finder.app",
                "serviceInputTypeIdentifier": action.automatorInputType,
                "serviceOutputTypeIdentifier": "com.apple.Automator.nothing",
                "serviceProcessesInput": false,
                "systemImageName": action.systemImageName,
                "useAutomaticInputType": false,
                "workflowTypeIdentifier": "com.apple.Automator.servicesMenu"
            ]
        ]
    }
}
