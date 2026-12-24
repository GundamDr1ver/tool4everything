# Tool4Everything

**Tool4Everything** 是一款面向 macOS 访达（Finder）右键 **快速操作（Quick Actions）** 的极简文件处理工具集，设计遵循 **最短操作路径、最小心智负担、自适应最小窗口尺寸** 原则，并采用模块化动作注册架构以便长期迭代扩展。

## 已实现功能

1. **任意文件压缩打包与常见格式解压（支持加密与分卷）**
   - **压缩打包（`T4E · 压缩打包`）**：支持 `7z`、`zip`、`tar.zst`、`tar.xz`、`tar.gz` 5 种常见格式，单步极简面板可选密码加密（7z/zip 原生 AES-256，tar 系 OpenSSL AES-256 PBKDF2 `.enc`）与多卷分卷（预设或自定义 MB）。
   - **智能解压（`T4E · 解压文件`）**：覆盖 `7z`、`zip`、`rar`、`tar`、`tar.gz/tgz`、`tar.xz/txz`、`tar.zst/tzst`、`tar.bz2`、`.enc` 及 `.001` / `.z01` / `.part1.rar` 等分卷格式；**未加密包零弹窗直出精简进度条**，加密包仅弹出单输入框密码窗，自动识别分卷首卷并防止散落文件（Anti-Tarbomb）。
2. **图片 / 音频 / 视频 零配置极限可读体积压缩**
   - **图片（`T4E · 图片体积压缩`）**：利用 macOS 原生 `Vision` 框架离线检测**图中图文字**最小字高与**人脸**尺寸，动态锁定文字可清晰阅读、人脸可辨识的最小分辨率与量化参数（`pngquant` / `cwebp` / 原生 `HEIC` / 渐进式 `JPEG`）。
   - **音频（`T4E · 音频体积压缩`）**：自动压缩至流媒体透明听感底线（立体声 `128 kbps` CoreAudio `aac_at` / `MP3`、`96 kbps` `Opus`，单声道自适应降码率），剔除冗余封面位图。
   - **视频（`T4E · 视频体积压缩`）**：自适应限制至最高 `720p` / `30fps` 并采用 `HEVC (hvc1, CRF 30)` + `96k AAC` 编码，大幅缩减 80%–90%+ 体积的同时确保人物面部、物品与行为清晰可辨，原生支持访达空格预览与 QuickTime。
3. **保留原码率与原格式的视频交互框选裁切**
   - **视频裁切（`T4E · 视频画面裁切`）**：自动感知旋转方向与原视频编码/码率/容器，弹出紧贴画面的交互预览窗（支持时间轴拖动定位、自由拖拽新建选区、8 控制点微调与移动），仅保留 **覆盖**、**导出**（至同目录）、**取消** 三个按钮。
4. **图片缩放浏览与马赛克涂抹打码**
   - **图片马赛克（`T4E · 图片马赛克`）**：窗口按当前屏幕物理像素与 `backingScaleFactor`（自动兼容 HiDPI 与标准屏）保持一致屏幕占比；图片遵循 CSS `scale-down` 规则展示，底部配备并排 `-` / `1` / `+`（缩小 / 还原 / 放大）、滚轮与 `Shift+滚轮` 上下左右移动、**马赛克** 涂抹开关（及 `⌘Z` 撤回），完成后可选择 **覆盖** 原图或在同路径 **保存**。

## 构建与安装

```zsh
chmod +x scripts/build_app.sh scripts/e2e_verify.sh
./scripts/build_app.sh
```

脚本将自动编译 Release 版本，打包签名 `~/Applications/Tool4Everything.app`，并将按文件 UTI 动态匹配的快速操作注册至 `~/Library/Services/`。直接打开 `Tool4Everything.app` 可查看状态面板或手动试用各项功能。

## 长期迭代扩展指南

新增功能只需两步：
1. 在 `Sources/Tool4Everything/Engines/` 下新增处理引擎；
2. 在 `Sources/Tool4Everything/Core/ToolAction.swift` 的 `ActionRegistry.all` 中追加一条 `ToolActionDescriptor`（声明菜单名、图标与目标 UTI/扩展名），运行“重新注册访达菜单”或 `./scripts/build_app.sh` 即可自动出现在访达对应文件类型的右键“快速操作”中。
