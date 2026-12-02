# 开发与构建

## 工程入口

Android 单模块 Gradle 项目，模块 `app`。使用仓库自带 `./gradlew`，不使用系统 Gradle 替代。

当前继承的工具链配置：

| 项目 | 版本 / 配置 |
| --- | --- |
| JDK | 本地与 CI 使用 21 |
| Gradle Wrapper | 9.6.0 |
| Android Gradle Plugin | 9.4.1 |
| Kotlin 插件依赖 | 2.4.20 |
| compileSdk | 37，minor 2 |
| targetSdk / minSdk | 36 / 23 |
| Build Tools | 37.0.0 |
| NDK | 30.0.16248370 |

这些版本来自导入的上游配置；本地已补齐对应工具链并完成首次构建。不要只为适应本机环境而随意降低 SDK 或升级整套依赖。

## 本地配置

安装所需 Android SDK、Build Tools、NDK 及 CMake 后，通过 `local.properties` 设置 `sdk.dir`，或使用有效的 Android SDK 环境变量。`local.properties` 已被忽略，不提交个人 SDK 路径。

```sh
./gradlew --version
./gradlew :app:assembleDebug :app:lintDebug --console=plain
```

debug APK 预期输出位置：`app/build/outputs/apk/debug/app-debug.apk`。release 使用自己的签名，按 `signing.properties.example` 配置；签名材料不得提交。

## 原生界面与语言资源

Android 新工作区位于 `app/src/main/java/me/zhanghai/android/files/design/`，使用 Kotlin Compose 插件与 Material 3；现有文件浏览、设置和媒体后端继续通过 Views／ViewBinding 互操作。主导航壳固定 edge-to-edge 根坐标，导航从根窗口读取系统栏留白，避免隐藏旧文件页时整个内容区移动；不要叠加 Activity、Scaffold 与子页的重复留白。文件选择 Intent 不挂载主导航；切换页时保留文件 Fragment 的浏览状态，并管理隐藏页面的生命周期、焦点和安全窗口标志。

Android 产品语言由 `settings/AppLanguage.kt` 与 `AppLanguagePolicy.kt` 管理，默认英文，简体中文资源放在 `values-zh-rCN`。新增产品字符串必须成对提供，保留上游已有语言资源但不把未维护语言列入产品语言选择。不要把文件名、路径或用户文本作为翻译键。

Mac 主窗口与菜单栏工作面板位于 `mac/Sources/FileWeaveMacKit/MainWindowView.swift`，原生窗口生命周期由 `FileWeaveMenuBar/AppController.swift` 管理。菜单栏左键直接展示可操作内容，面板和窗口共用工作区状态；业务任务不能依赖某个页面是否显示，搜索快捷键只路由到当前窗口。状态区避免固定空槽，列表拥有受屏幕约束的可滚动空间。`Localization.swift`／`EnglishStrings.swift` 提供英文默认和中文切换，格式化参数须保留用户内容。

局域网网页由 `LanSharePage.kt` 生成，语言参数与 Cookie 只影响界面文字，不扩大分享授权。相关检查命令：

```sh
python3 scripts/check-i18n.py
./gradlew :app:assembleDebug :app:testDebugUnitTest :app:lintDebug --console=plain
swift test --package-path mac
./mac/build.sh
```

使用隔离 QA applicationId／bundle identifier 和生成数据执行界面验收，避免覆盖已安装产品或启动第二份真实桥接／剪贴板监听。截图需要明确语言、主题、窗口／字体尺寸及真实或模拟状态；构建通过不能替代界面和生命周期验收。当前证据与尚未覆盖的设备环境见 [验证记录](VALIDATION.md)。

## 2026-10-20 初始化验证

- `./gradlew --version`：通过，Gradle 9.6.0，Temurin JDK 21.0.11。
- AndroidManifest 与 34 个语言资源 strings.xml：XML 解析通过，各语言名称为 FileWeave。
- 主源码和 app Gradle 配置：Firebase 引用移除检查通过。
- LICENSE：与导入的上游提交逐字节一致。
- `git diff --check`：通过。
- 首次 `:app:assembleDebug :app:lintDebug`：通过，耗时 9 分 53 秒（含首次依赖及工具链安装）。
- lint：0 个错误、859 条警告；包括翻译、未使用资源、旧 API 和 TrustAllX509TrustManager 等检查项。通过 lint 不等于完成安全审计，网络信任处理需后续单独审查。
- 本地自动安装了所需 NDK、Build Tools、SDK Platform 37.2 及 CMake 3.22.1。
- 最终版本号与快捷方式调整后的增量构建：`:app:assembleDebug :app:lintDebug` 再次通过。已核对 APK applicationId、versionName 和 versionCode 为 `org.fileweave.android`、`0.1.0-dev`、`40`。
- 真机安装、视频、Mac SMB、独立 Provider 和与原版共存：尚未验证。

## 0.2 开发版更新

新增 Media3 1.11.1、Go 编译的 libgocryptfs JNI、Mac Swift/Python 配套程序。构建需要 Go（本机 1.26.0）；Gradle 的 `buildVaultNative` 会在 `preBuild` 前生成四种 ABI 的库，不提交二进制。

0.2 初始版本为 `0.2.0-dev`，内部 versionCode 41。运行入口与实际验证见 FEATURES.md、VALIDATION.md。Mac 配对令牌和密钥在 `mac/.state/`，禁止提交；开发版 Mac 程序由 `mac/run.sh` 构建到 `mac/build/`，依赖仓库位置。

0.2 最后一次完整检查通过：assembleDebug、testDebugUnitTest、lintDebug；2 个 JVM 测试通过，lint 0 error / 933 warning。另有 6 个 Python 服务测试与真机 Instrumentation 集成检查。

## 0.2.1 播放器与发布

已发布版本 `0.2.1-dev`，versionCode 42。手势层 `VideoGestureLayout` 在当前布局坐标中锁定方向，普通视频、库内视频和 Mac 视频复用同一个播放界面；未替换 Media3 和底层 DataSource。

最后一次 Android 检查：assembleDebug、testDebugUnitTest、lintDebug 均通过，4 个 JVM 测试，lint 0 error / 937 warning。真机 API 36 和模拟器 API 34 均通过横竖屏手势 Instrumentation，详见 [验证记录](VALIDATION.md)。

CI 会先安装 SDK Platform 37.2、Build Tools 37.0.0、NDK 30.0.16248370 与 CMake 3.22.1，再构建四种 ABI 的 native 库；不依赖开发机已有的 NDK。CI 产物使用 runner 的临时 debug 签名，与本机预发布 APK 不保证可覆盖更新。

代码托管及发布流程见 [发布说明](RELEASING.md)。公开预发布 APK 采用已在真机验证的本机 debug 签名；正式签名配置仍为后续工作。

## 0.3 自动发现开发分支

0.3.0 开发里程碑版本为 `0.3.0-dev`，versionCode 43。`BridgeDiscovery` 复用 Android NSD；Swift 通过 NetService 发布 Bonjour，不添加第三方发现服务或后台剪贴板采集。

Mac 的 `pairing.py` 管理短期请求、Mac 本地批准、每设备凭据、限流和过期；决定文件仅在权限 0700 的状态目录内传递。手机首次确认两端配对码并完成连接后才保存信任，后续以原证书自动重连。构建已通过，6 个 JVM 测试与 12 个 Python 协议测试通过，lint 0 error / 948 warning。真机发现测试入口为 debug-only `BridgeDiscoveryInstrumentation`，使用现有配对凭据测试发现、错误证书拒绝和失效地址恢复，不操作真实剪贴板或共享文件。

Mac 本机首次发布 Bonjour 可能需要允许系统局域网访问；可查看菜单栏提示和 `mac/.state/discovery.log`。日志不记录令牌、配对 nonce、剪贴板或文件内容。

## 0.4.0 文件夹共享与录音监视开发分支

当前开发版本 `0.4.0-dev`，versionCode 45。Android 新增 `folderbridge` 包（自建 TLS HTTP 内核 + SAF 后端 + AndroidKeyStore/CSR + NSD + specialUse 前台服务），上游文件仅增量（Manifest、NavigationItems、NotificationIds、自有 strings）。Mac 端 `mac/` 重组为 SwiftPM 包（`FileWeaveMacKit` / `FileWeaveMenuBar` / `FileWeaveMacDebug` / 测试），`run.sh` 一键运行不变，`build.sh`/`install.sh` 组装并安装 .app；`bridge.py`、`pairing.py` 与 Python 测试原地保留。

2026-12-02 以 `v0.4.0-dev` 预发布。`build.sh` 现在把 `bridge.py`、`pairing.py`、`tailnet_discovery.py` 与 `finder_dav.py` 一并放入应用包的 `BridgeRuntime/`，访达挂载由 `FinderMount` 启动包内 `finder_dav.py` 并调用系统 `mount_webdav`；`install.sh` 会一并停止旧的 `finder_dav.py` 进程。开发版 `run.sh` 从仓库目录读取同一组脚本。

Mac 端新增命令：

```sh
cd mac
swift build && swift test     # 包与测试
./build.sh                    # 组装 build/FileWeave Mac.app（不启动）
./install.sh                  # 安装到 /Applications 并启动（开发机）
python3 -m unittest test_folder_key test_pairing test_bridge
```

本地转录环境使用 `bash mac/Resources/setup-asr.sh`（从仓库根目录执行）。
脚本支持 Python 3.12／3.13，固定 sherpa-onnx 1.13.8 与 numpy 2.5.4；
虚拟环境因迁移或 Python 升级失效时只重建 `asr/venv`，保留模型与转录。
失败时恢复原虚拟环境；用 `python -m pip` 避免旧 pip 启动脚本中的绝对路径。
python.org 安装缺少 CA 文件时采用系统 `/etc/ssl/cert.pem`，仍校验 HTTPS。
已有说话人模型默认从 `asr/models/speaker` 复用。

摘要配置放在 `~/Library/Application Support/FileWeave/bailian.env`，权限设为 `0600`，
包含 `DASHSCOPE_API_KEY` 和可选的 `DASHSCOPE_OPENAI_COMPATIBLE_URL`。
也可使用 `FILEWEAVE_BAILIAN_ENV` 指定文件；不在代码中恢复私人项目路径回退。
音频识别在本机执行，启用 AI 摘要后转录文本会发往此配置对应的服务。

普通 `swift test --package-path mac` 不调用摘要 API。真实手机回归需显式设置
`FILEWEAVE_LIVE_RECORDING_DIR` 为仓库外的私有目录，然后运行
`swift test --package-path mac --filter TranscriptSyncTests`。
该测试会经配对 HTTPS 下载一条已有转录的完整真实录音、重新识别并请求 AI 摘要，
产出音频、转录、摘要与 `report.json`；不要提交这些个人数据。

代码来源说明：录音面板与转录栈移植自作者本人的 HonorRecorderBar 项目（GPL-3 兼容，保留经验注释），其 ADB 通道、UDP 发现与 recbridge APK 不再使用。

## 0.3.1 自动操作开发分支

当前开发版本 `0.3.1-dev`，versionCode 44。Android 已删除手动配对表单与外部配对链接入口，状态、发现恢复和共享列表更新由前台自动化循环维护；旧保存的凭据继续有效。Mac 已删除二维码、复制凭据、启停服务和重置菜单，启动后监督子进程并自动恢复。

构建、8 个 JVM 测试、12 个 Python 测试通过，lint 0 error / 942 warning；已覆盖安装真机并通过双端联测，具体覆盖与待观察项见 [验证记录](VALIDATION.md)。TLS 连接清理在专用线程执行，避免恢复连接或销毁页面时在主线程写入 TLS 关闭消息。

`BridgeRetry` 的 JVM 测试覆盖重试间隔增长、30 秒上限与恢复后重置。`scripts/automatic-bridge-smoke.py DEVICE_SERIAL --adb-port PORT` 会在 app 自有共享目录创建并清理随机测试文件，验证列表自动增加／移除，并仅终止当前 FileWeave Mac 的 Python 子进程一次，验证自动拉起和手机恢复；运行前需要打开 Mac 应用，并在手机安装本版本 debug APK、完成首次信任。

## 真机远程调试约定（2026-10-23 起）

自动化操作真机（adb 驱动 UI、截图 + OCR 定位）期间遵循以下标准，避免与机主正常使用冲突：

- 开始自动化前记录原值：`settings get system screen_brightness`、`screen_brightness_mode`、`screen_off_timeout`。
- 自动化期间：亮度设为 **30 以下（25）**——机主靠低亮度区分"这是自动化在操作"；锁屏超时设 `3600000`（1 小时）并 `svc power stayon true`——熄屏会令 Activity onStop 取消进行中的配对。
- 需要机主干预（安装确认、指纹、配对核对等）或归还手机前，**先恢复**原亮度与锁屏设置再交接。
- 荣耀真机经验：无线 adb 端口会轮换，按 mDNS 等待重连；系统安装确认框需要亮屏解锁时才会显示，锁屏下会自动拒绝；`FLAG_SECURE` 页面无法截图与 uiautomator，需改用 Mac 侧观测。
- **铁律（2026-10-23 用户定，含真实事故）：禁止在手机桌面/启动器上使用模拟点击**（input tap）。曾因盲点点击误触汽车控制小组件远程解锁了用户的汽车——桌面存在汽车、智能家居等有物理后果的小组件。启动应用只用 intent 方式（`monkey -p <包名> -c android.intent.category.LAUNCHER 1` 或解析 launcher activity 后 `am start`）；返回桌面用 HOME 键事件但不做任何点击。
- 任何 `input tap` 前必须先有当前界面的新鲜截图并核对坐标，且只允许点在目标应用自己的界面上；禁止坐标盲扫与未确认前台应用时的点击；`FLAG_SECURE` 页面改用 debug instrumentation 进程内控件操作。


## Mac CLI

`swift build --package-path mac --product FileWeaveCLI` 构建开发命令，运行 `mac/.build/debug/FileWeaveCLI capabilities --pretty`；`mac/install.sh` 同时打包并安装 `fileweave`，独立链接脚本为 `mac/install-cli.sh`。命令参考见 [CLI.md](CLI.md)，测试在 `CLITests.swift`，复用本机合成 TLS fixture，不读取用户配对／转录；只读真机验收单独进行。
