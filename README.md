# FileWeave

文件有序，设备无间。

以 [Material Files](https://github.com/zhanghai/MaterialFiles) 为基础的 Android 文件管理器，保留原有浏览、文件操作和网络存储体验，新增内置视频播放、文件内容加密保险库及 Android ↔ Mac 文件与文本互通。

当前版本：`0.4.0-dev`（versionCode 45），2026-12-02 预发布。安装标识：`org.fileweave.android`。

[下载预发布版 APK](https://github.com/techfanseric/fileweave/releases/tag/v0.4.0-dev) · [更新记录](CHANGELOG.md) · [安装与发布说明](docs/RELEASING.md)

当前 APK 使用开发签名，与已验证的本机安装版一致；尚非正式签名发行版。Mac 配套程序从源码安装（`./mac/install.sh`），为 ad-hoc 签名，不随 Release 分发二进制。

## 已接入功能

- **内置播放器**：本地和网络文件按需读取，全屏播放；任意位置横拖进度、左侧竖滑亮度、右侧竖滑音量、左右双击 ±10 秒，横竖屏适配。手势只显示调节反馈，点按才显示控件；支持倍速、字幕、音轨和普通视频进度记忆。
- **文件内容加密**：标准 gocryptfs 格式，AES-256-GCM 内容加密并保护文件名；独立密码、自动锁定、锁定后读取会话失效。
- **库内查看**：视频按块解密播放；小型图片和 UTF-8 文本在内存预览。预览不先完整导出为明文，敏感窗口禁止系统截图。
- **备份与恢复**：导出／恢复密文 ZIP；用户主动选择后可导出明文副本。导入不自动删除来源明文。
- **Mac 配套程序**：自动发现（局域网 Bonjour 与 Tailscale）、首次信任核对、自动重连与共享列表更新；连接服务异常后自动恢复，提供 HTTPS 文件传输、共享文件直接播放、主动发送／读取剪贴板文本。手机连上后自动以设备名挂载到访达侧边栏，可直接浏览手机内部存储；待机时隐藏菜单栏图标并停止后台同步。
- **Mac 文件工作区**：最近文件缩略图、拖动／⌘／⇧ 多选与批量下载、手机内复制／剪切、分享、删除；按住 ⌘ 点击复制可顺手删除手机原件；删除采用两次点击确认。
- **保留基础**：Material Files 原有 SMB / SFTP / WebDAV 等存储支持，完整上游历史及原作者署名；已移除 Firebase 接入。

Android 文件列表右上角菜单进入「加密保险库」或「连接 Mac」，文件行菜单可直接加密或发送文件。

## 使用与开发

[完整使用说明与当前边界](docs/FEATURES.md)。Mac 开发版运行 `./mac/run.sh`，正式安装使用 `./mac/install.sh`；需要本机 Python 3、OpenSSL 和 Swift 工具链，当前依赖仓库路径。

```sh
./gradlew :app:assembleDebug :app:testDebugUnitTest :app:lintDebug
python3 -m unittest discover -s mac -v
```

Android 构建还需要 Go，Gradle 会调用 `scripts/build-vault.sh` 编译 vendored libgocryptfs。工具链及测试记录见 [开发文档](docs/DEVELOPMENT.md)。

## 文档

- [产品范围](docs/PROJECT.md)
- [技术路线](docs/ARCHITECTURE.md)
- [阶段任务](docs/ROADMAP.md)
- [验证记录](docs/VALIDATION.md)
- [上游维护](docs/UPSTREAM.md)
- [第三方代码与许可](third_party/README.md)

当前为开发版，详细功能及验收限制以使用说明和验证记录为准。Android 不进行后台全自动剪贴板采集；当前没有指纹解锁、后台传输队列、断点续传或 Mac 端保险库解锁。

## 来源与许可

基于 Hai Zhang 及 Material Files 贡献者的工作，沿用 GNU GPL v3 或更新版本，见 [LICENSE](LICENSE)。gocryptfs 实现的 MIT 许可与原文件头保留在第三方源码中。FileWeave 是独立分支，不代表上游官方版本；原说明见 [英文](README.upstream.md)／[中文](README.upstream.zh-CN.md)。


### Mac CLI for AI / Mac 命令行

The Mac app includes `fileweave`: noninteractive JSON commands for paired devices, phone files, screenshots, recordings, clipboard, transfer history, and existing transcripts. Run `fileweave capabilities --pretty` after `mac/install.sh`; see [CLI reference / 命令行使用说明](docs/CLI.md). CLI 复用现有配对及证书校验，下载不覆盖目标，手机回收站操作可恢复，不新增服务端口。
