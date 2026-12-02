# 荣耀录音已有转录：REA 自动读取调查

日期：2026-11-03。用户要求自动读取已有转录；不接受逐条导出、UI 自动导出或重新 ASR。该要求不等于允许刷机、清除数据或更换系统应用签名。

## 分析环境与目标身份

- Skill：官方 `morluto/rea` 的 `.agents/skills/reverse-engineer-anything`，安装于 `~/.codex/skills/reverse-engineer-anything`。Skill 可在后续 turn 被发现；本轮直接读取其 Android 工作流执行。
- REA CLI 6.8.0；隔离使用 Node 24.22.1；JDK 26；JADX headless 0.7.1。
- 引擎 JAR SHA-256：`6e5eacf500b64292bfb73c49797c1958f6ee44646e43e868039ae7feb573ff75`，与 REA 官方文档固定摘要一致。
- 目标：本机设备上已安装的 `com.hihonor.soundrecorder` 16.10.8.315。
- APK SHA-256：`6ad1d7ed35ca076c5fd414588bb3149c39e1f072aa9a43fe804b2c3272f91d40`。
- 包身份／manifest Evidence：`ev_289a1a8c7e5166d655d6bad8cc35387a38f1204c22d8f5039a3584f4cc809739`。

## 已取得的静态证据

| 问题 | 观察 | REA Evidence |
| --- | --- | --- |
| 数据库名称 | `AppDataBase.buildDataBase` 以 Room 建立 `SoundRecorder.db`。 | `ev_550349cf5cd00a11a76aa0bc28a66ebc2c7c2eb363677001188c25e4ebbf07b7` |
| 按音频关联原生结果 | `SpeechRepository.getSpeechesByFilePath` 调用 `speechDao`，按原音频路径查询，并兼容外部存储路径变化。 | `ev_f7556c9a6d9804aeed5a07681e0bb96f826f5e6915fabcbcc77ae5335c7817a2` |
| 还原完整句子 | `EntitySpeechToAsrBean` 将 `hmac`、`iv`、`speechText` 送入解密函数，另外携带 `startTime/endTime` 与句子序号。 | `ev_ab4c393552c6d1f450be3dad76a2071840317fca2e822295b4261bde4076a731` |
| 加密分支 | `decryptAsrText` 按 IV 标记选择 Keystore 或旧 AES 路径，并核对 HMAC。不能据此声称每一条实际记录均使用同一分支。 | `ev_8066f3b59e6f923aec45074ec7e6c5c89d8f72489c8b3d4a688f26ec8fc7a3a9` |
| Keystore 别名 | Keystore 分支调用 `AesGcmKS.decrypt`，别名为 `HnSoundRecorder`。 | `ev_96b343f7349ac1c47864c5df0d7fe16aca54a1cd114a340caa5ff0afe301d456` |
| 普通查询入口 | `SoundRecorderProvider.query` 的反编译实现直接返回 null；它不是可直接返回正文的查询入口。即使获得权限，也不能仅凭 URI 推断能读全文。 | `ev_c68517e78389218a5e3e6ff0c0af8fc29d3fe69407c66e6e58bb479d36deefbe` |
| 原生 MCP 服务 | 该类声明的方法为开始、播放、删除、打开录音列表、打开通话列表；本类清单没有“读取转录全文”方法。不排除框架继承或其他尚未发现的入口。 | `ev_a29ec5a86457255f4b041af7e621e7ba8a4eaabb372be12d1285dc0bf77abff2` |
| 音频尾 hm4a | `buildSamplesBoxHeader` 构造 hm4a 块；`appendSamplesToAudioFile(File,int[])` 把波形采样写作短整数。修正早期“可能是转录密文”的猜测。 | `ev_6686616e15255454cd1475f8b56bfbe0396aed6a2f3b4d211b1f5da7f1d08ce9` / `ev_0621dd541e0673d980416bb8790678f082bc79baafd695aef92764fcfd90bf76` |

上述内容是对当前 APK 的静态观察，不能当作实际执行过私有数据库读取的证明。

## 已执行的设备只读检查

- 普通 ADB shell UID 2000，未发现可用 `su`；`run-as com.hihonor.soundrecorder` 被拒绝，因为目标不是 debuggable。
- 私有 databases 目录读取被拒绝。
- 普通 provider 与 backup provider 的打开均被 `READ_RECORD/WRITE_RECORD` 权限拒绝；设备权限定义为 `signature|privileged`。
- manifest：`allowBackup=false`。MCP service 需要系统签名级绑定权限。
- 所有检查均未点击手机界面、导出原生文本、调用识别、改权限或向他人发送信息。

## 尚未完成

- 自动同步产品功能尚未实现，也未把任何新转录导入 Mac。
- 不能把已找到解密函数等同于当前 FileWeave 能以原生录音进程身份执行它。
- 共享媒体库 XMP／OEM 元数据是额外只读调查分支；结论见后续记录。当前已知普通授权方式尚不能访问私有逐句数据，不据此声称所有系统版本或授权环境均不可能。
- 若以后取得受支持的进程内读取／厂商授权通道，可按原音频路径读取已有句子及时间段，增量同步到 Mac，并在自动转录前排除这些已完成记录；这只是实现方向，尚未验证。

## 共享元数据分支最终结果

- 限定 Sounds 根下 5 条录音：系统媒体库中 XMP 为非 NULL 的空 BLOB；`length(xmp)>0` 无记录，`oem_metadata IS NOT NULL` 无记录。没有可从这些字段读取的转录文本。
- 对 CallRecord 中今天两条指定录音的精确路径查询未命中系统音频索引，不能将“未索引”误说成“这些录音没有转录”。
- 临时只读 app_process 探针被系统 Killed，未读到数据；随后用普通 MediaStore WHERE 条件完成长度／空值检查。探针、手机临时 probe 文件及复制的音频样本均已清理。上述为 ADB 辅助证据，不冒充 REA Evidence。
- 结论限定于当前 APK、设备和所检查的数据源：尚未找到可在当前普通应用／shell 身份下自动读取原生全文的通道。不是已实现同步，也不是对其他授权环境的普遍不可能性证明。

## 保留证据

本轮静态 REA Evidence、APK 身份及辅助调查摘要保存在用户私有目录 `~/.local/share/rea/investigations/fileweave-honor-20261103/`（目录权限 0700），不纳入项目版本控制。各 CLI 调用已退出，未保持目标 App 的动态注入会话。没有更改 FileWeave 发布安装或手机录音软件。

## 后续调查：一次授权与静默读取

用户进一步明确：只接受不占用手机界面的自动读取；排除无障碍自动翻页，不手动导出、不重新识别。以下调查没有启动换机／备份任务，没有修改权限、刷机或点击手机界面。

### 找到了完整的读取接口，不必先取得私有数据库文件

`content://com.hihonor.soundrecorder.backupProvider/speech` 是当前版本已有的逐句读取 URI：

1. `SoundRecordBackupContentProvider.<clinit>` 将 `speech` 映射为 3：`ev_226fe99ccde825e7292ce6fb66b7e75c314a195501e2156e88ab7c7731e49286`。
2. `query` 对匹配 3 调用 `createSpeechCursor`，不必先调用备份启动方法；当前实现没有采用传入 projection/selection 做增量过滤：`ev_01fea1f14fc21481339e65cd57ca36ab45b95799437b385735929d226f458fb1`。
3. `createSpeechCursor` 读取逐句表，对 Keystore 分支调用原应用的 `decryptTextFromCursor`，返回音频路径、句子起止时间、正文、序号、HMAC、IV：`ev_5d97b6c560e0bc841f1e0fe13e3e75493a31a5df1b8cd348f3aed4461e107648`。旧 AES 分支保留原字段，不能假设所有返回值均已是明文。

因此需要修正早期过强的实现假设：**并非必须动态注入录音进程**。能合法调用这个 Provider 的受信任读取助手，可以让原应用完成 Keystore 解密。仍须取得调用身份／权限，尚未在本机成功查询正文。若以后打通，应在接收侧按音频路径、句子序号及内容版本去重，不能假装 Provider 已支持增量查询。

普通 `soundRecorderProvider.call("getAsrSummary")` 也是实际存在的读取入口，但最多截取 5,000 字，并要求已生成摘要及有效时间字段，因此不能代替完整转录。Evidence：`ev_6abf58a698dfa50704648825a927501d8f8c5f1872f48097b884b3f86732fdd5`、`ev_5e33d087b1eab0cdc594d9c7a148f0be3e987ba1cb9d11b12694109e35f6cb74`。

### 持久授权机制与当前适用性

- Android 16 的 [KeyStoreManager.grantKeyAccess](https://developer.android.com/reference/android/security/keystore/KeyStoreManager) 确实支持跨重启密钥授权，但必须由密钥所有者发起；它不授予数据库文件权限。当前录音 APK 的全部 DEX 未发现 `KeyStoreManager`、`grantKeyAccess`、`getGrantedKeyFromId` 字符串引用，不能作为现成授权入口；该静态检查不排除反射或平台扩展。原生 `/speech` 接口可自行解密，优先级高于另做密钥共享。
- [Shizuku 的 ADB 模式](https://shizuku.rikka.app/introduction/) 沿用 shell 身份；当前 shell 对目标 Provider 被拒，安装 Shizuku 本身不能改变这一点。重启后服务启动条件也不同于永久读取授权，参见[官方启动指南](https://shizuku.rikka.app/guide/setup/)。
- [DevicePolicyManager.setPermissionGrantState](https://developer.android.com/reference/android/app/admin/DevicePolicyManager#setPermissionGrantState(android.content.ComponentName,%20java.lang.String,%20java.lang.String,%20int)) 管理运行时权限，不能把签名／特权权限改成用户可授予权限。为此设置设备所有者不能解决已确认的门槛。
- 如果设备已有用户可管理的 Root 助手，可设计为一次批准专用读取助手、随后按需只读查询 `/speech`。这是有明确接口的技术路线，**还不是当前设备验证通过的实现**，仍要验证 Binder／SELinux、旧加密分支、取消和锁屏行为。当前设备只读属性为 `ro.boot.flash.locked=1`、`verifiedbootstate=green`、`ro.debuggable=0`、`build.type=user`，并无已发现的可用 Root；没有尝试解锁、刷机或替换系统包。

Root 助手路线的系统侧依据是 [AOSP ActivityManager.checkComponentPermission](https://android.googlesource.com/platform/frameworks/base/+/HEAD/core/java/android/app/ActivityManager.java) 对 root/system 的组件权限处理；这只支持方案可行性的推断，不证明 HONOR 固件全部权限层与 SELinux 已放行。原生 `/speech` 方法没有 AssociationProvider 那样额外检查调用包的 SYSTEM 标志，因此应优先验证前者，不能把两种 Provider 的授权条件混同。

### 厂商协同与迁移接口

- `com.hihonor.pcassistant` 14.0.0.3 的权限来自共享 system UID，而不是已经证明它实现了录音转录桥。已检查的媒体备份通道为图片／视频，拖拽 Provider 返回内存中的文件元数据，未发现通用 `/speech` 代理。详见私有证据 `pc-authorized-bridge.md`。
- `com.hihonor.android.clone` 162.0.0.324 确有录音备份集成。其导出的 `LeagueBackupService` 会从真实 calling UID 获取包名与签名，再核对厂商白名单：`ev_fe13c78ba3a07f3e95e36d5622aeb395a9294df7daa30c2d808db10d68a54e81`、`ev_797d55b9a68f7908af003491221935b6be7696181313b7f90c062aad868e82ef`。APK 配置及读取到的系统配置没有 FileWeave；存在用户确认页面不等于可任意授权第三方。
- 该联盟整包备份入口会先 `forceStopPackage`，再等待并备份：`ev_db79a19e40759e0264d49429a4aeab0ffa24d402bc60d4345dc4226c5dfbc9ad`、`ev_cb940a04fca444024ce209bea2e1d900ccc1fc1ce3e5456f07f699df4264891f`。未在真机执行，不能把它包装成无干扰后台同步。普通手机间迁移属于另一条尚需单独核查的路径。

普通手机间迁移已进一步确认能搬运转录表，不能将其说成“只备份音频”：原生 `backupQuery` 返回 version=11，`uri_list` 明确包含 `/speech`（`ev_6d0cc1098442244fde7a0880de3f5853a971aa28cb69bd341f3ae0cd0e286ce3`）。Clone 的 `i6.a → e6.a.onBackup → k6.b.D → k6.b.c.h → b(uri)` 遍历清单、查询 Cursor 并将每行写入迁移存储（`ev_22f7f3e287b66dd89a9f24fffedb7804ddf90267ab25644a713e93bdf06e9423`、`ev_b348dd34955613f2c0829dc787c1c9c67f2fc1c631a3e71915f99ec4cc897d71`、`ev_b38a9fa24b3eb3a3a077b0108cfc2596ad1697f17a29baf235350b2312e79be5`）。Keystore 分支在原生 Provider 交出 Cursor 前完成解密。

这是可复用厂商读取者的正面静态证据，但不是已取得 FileWeave 授权：普通 BackupLogicService、发送端选择页和执行页不对第三方导出，公开入口为启动 UI。尚未取得实际迁移文件或证明 Mac 可作为接收端取得长期可复用的授权。没有把联盟 API 的 force-stop 行为套用到普通路径。详细链路见私有 `clone-standard-recorder-data-chain.md`。

生命周期进一步确认：握手校验包含 session/authSalt（`ev_3d9178ddf7b200d57ffb2d7cb1558e5ad9f8a7f780dbb0f33373fae4f14d84ce`），启动数据传输前存在按条件执行的锁屏验证，不能声称每次必弹密码。完成所有文件确认后，`f8.e$c.run` 调用 `CloneProtOldPhoneAgent.shutdown()` 关闭发送端连接（`ev_b6323fbbd61cd1ae81c6248d90ea0201835845b955a1ce74a7df684b8610c645`）。接收侧重连定时器到期 90 秒后 shutdown（`ev_2fbc38d0372ad45940a6b254557f97b9354d5229e17e626df8d9c1fbbac18750`），并非全部会话只能运行 90 秒。

确有 `key_self_session` / `key_new_phone_session` 保存和断点续传读取（`ev_9aa3870b00431199fbe6c85d07f880e1df5d9daf065eaff362e0b9285e221348`、`ev_608c01436108643c8bd57d2186b0bd71eba82d6d253be32480c72018e7f9e43c`）。不能把这些保存状态误说成永久数据授权，也不能声称完全没有持久状态。当前结论限定为：**已有一次活动迁移读取转录的静态证据，尚无跨会话、跨重启、由普通 FileWeave 无界面自动再次读取的正证据。** 未为此启动手机迁移。详细证据为私有 `clone-session-lifecycle.md`。

### 录音助手的普通权限并非完整授权

另查 `com.hihonor.recordassistant` 17.0.5.320，APK SHA-256 `7b24ae979e7ea0367afd4b37f4aa3eb514161910f0ad219b2f26239a39fe5402`，package Evidence `ev_b8eeb8fcd92b689546f94d4367011c05dd496787fe23c1a6c6fac2c8658aec6a`。

`ACCESS_RECORDS` 的权限级别确为 normal，但 `RecordsProvider.query` 另调用身份检查：从 Binder UID 获得实际包名，再要求 ApplicationInfo 包含 SYSTEM 或 UPDATED_SYSTEM_APP 标志。Evidence：`ev_71dc36282a979beb278e42adb5c777e07c7831eaf5d90b5835dc7eb86104358e`、`ev_a4b27bd913d2d42f48f786f25d53b0c53faae87a29a64f23d62351d01dfa6c57`、`ev_13d639aef805a320e3d74382a75e18998caabc1e441042df143ab5c06332a992`。真实 shell 查询 `/record_files` 在 Provider 获取层即被 ACCESS_RECORDS 拒绝。不能给 FileWeave 只加一个 uses-permission 就声称能读；是否含所需原生录音全文也还未证实。

`AssociationProvider.openFile` 是另一条实际全文路径：按音频文件名查询 subtitle_path/type，并在应用内部解密为 ASR JSON 后返回 ParcelFileDescriptor。Evidence：`ev_ae127cdd65c8f513e00ff2a8726caf2b1dbf19adee17d102fa2a362fda1165ea`、`ev_608b6f040ac21552e8e853e7a6e93631f38ee8aab601544375f7487787c347a9`。其 query/call/openFile 均要求真实调用包具备 FLAG_SYSTEM 且 enabled（`ki.f.f`）：`ev_2acb20e1b21cc03d148efb89e412956148d819bd83562696eabe288fb679b72e`。即使 URI 可授予权限，也不能跳过这层代码检查。该读取路径会生成内部解密缓存；尚未验证真实 JSON 格式，也不能假设它覆盖 SoundRecorder 全部录音。

`CommonProvider` 的 `getRecordSummaryStatus` 返回的只是三个状态布尔值；query 返回 null。没有把状态可读误认为全文可读。Evidence：`ev_5fe64a85526cfba78970e88f46eb06c8130951c746cfc702558b0a1cfd2bfa8a`、`ev_a3f26d0bf5661dca1cc6ef36d00357b3e79c3440ef6ba33dda309158e893efd3`。详细类和方法证据保留于私有 `ra-alternate-providers.md`。

## 本次调查交付与未完成项

- 已回答：已有转录的具体读取 URI、原进程解密位置、两个 OEM 数据读取入口的身份检查、普通迁移能否包含转录、联盟与普通迁移的区别、普通迁移的有限会话生命周期。
- 部分回答：“一次授权后长期后台同步”有明确的专用系统／Root 读取助手方案，但当前设备没有已验证可用的执行身份。普通权限／ADB／Shizuku 不是该签名权限的授权入口；厂商协作和普通迁移协议仍不能作为现成持久授权来承诺。
- 尚未完成：当前手机成功读取任意原生全文、全量与增量正确性验证、Mac 同步集成。没有把这些标为已实现，没有新增一个实际不能工作的授权按钮，也没有更改已安装应用。
- 后续若取得可用受信任助手，应先只验证 `/speech` 单次查询与返回加密分支，随后核对音频映射、逐句顺序与完整性，再实现按连接触发的读取、去重和自动转录排除。不得把查不到数据当成“无原生转录”立即触发重复 ASR。
- 只有调查文档变更；`git diff --check` 通过。未运行不相关产品构建，不声称本轮完成产品验收。
