# 云音乐 AI

为 iPhone 16 Plus / iOS 27.3 重新实现的独立 Subsonic 音乐播放器。
默认应用标识 `app.cloudmusic.siri`，与旧 AVSub/云音乐的数据容器独立。
固定证书兼容构建可在工作流传入 `bundle_id`，应用、动作元数据和测试目标一起重新编译。

已实现首版：服务器曲库、播放队列、后台播放、锁屏控制、限额下载缓存、
播放列表、电台、播客、歌词与可导入 JS 接口，以及 Siri 音频搜索和播放。
包含 AppIntentsTesting 和 SiriEvaluations 工程目标。

2026-11-15：GitHub Actions 的 Xcode 27.2 已完成 iPhone 版编译和 13 项
原生核心测试（0 失败），生成未签名 IPA，已核对编译器生成的系统动作元数据。
测试包含缓存淘汰和播放文件保护，以及原生 JavaScriptCore 内四个插件的注册、
Promise 结果、UTF-8 和 MD5 桥接。跨进程 App Intents 测试 runner 另已编译通过，
没有执行真机跨进程测试或 Siri Evaluations。
默认标识包仍未签名；固定标识兼容包已在本地 SignTools 完成 Development 签名，
macOS `codesign --verify --deep --strict` 通过，证书与描述文件匹配。
固定标识重新构建同样通过 13 项核心测试，App Intents 测试 runner 编译通过。
签名前后五个 App Intents 元数据文件逐字节一致，八个原生动作完整保留。
尚未真机验证；云端编译和本地签名不代表 Siri 已在 iPhone 上识别或执行动作。
GitHub Actions 只编译。开发者证书、密码、服务器账号不上传 GitHub；
生成的 IPA 交给本地 SignTools，以 Development profile 签名后安装。

2026-11-15 核对：当前 SignTools Development profile 仅允许 `com.ios.husk`。
证书商不能增加标识，因此另外生成该固定标识兼容包，保留默认标识的未签名包。
`com.ios.husk` 之前用于 MeloNX；若设备已安装同标识应用，兼容包会占用同一应用身份，
不能作为第二个应用并存。签名完成不自动安装或覆盖现有应用。
证书、描述文件和私钥仍只用于本地签名，不上传 GitHub。

编译和验证记录：
- 固定标识包：https://github.com/gdsamsum/cloud-music-siri-ios/actions/runs/43716106884
- 固定标识动作测试编译：https://github.com/gdsamsum/cloud-music-siri-ios/actions/runs/43716115008
- https://github.com/gdsamsum/cloud-music-siri-ios/actions/runs/43709479191
- https://github.com/gdsamsum/cloud-music-siri-ios/actions/runs/43709305091

## 原生快捷指令动作

安装后先在应用中连接服务器，再打开快捷指令的“添加操作 → 云音乐 AI”：

| 动作 | 参数 | 用途 |
| --- | --- | --- |
| 继续播放音乐 | 无 | 恢复本服务器的上次队列；首次从收藏或随机歌曲开始 |
| 播放音乐 | 歌曲、列表或电台 | 系统音频动作，支持插入下一首或队列末尾 |
| 播放电台 | 服务器电台 | 在捷径中预选电台，无需每次输入名称 |
| 暂停播放 | 无 | 暂停当前播放器 |
| 下一首 / 上一首 | 无 | 切换队列 |
| 搜索音乐 | 歌名或歌手 | 从自己的服务器查找音频 |
| 控制播放 | 操作枚举 | 继续、暂停、上一首、下一首 |

元数据验证确认这些动作 `isDiscoverable=true` 且 `openAppWhenRun=false`。
`ResumeMusicIntent` 无必填参数，`PlayRadioIntent.station` 使用电台实体查询，
`AudioIntentValueQuery` 接收系统的 `MediaIntents.AudioSearch`。

## 耳机连接后自动播放

在 iPhone“快捷指令 → 自动化”中添加“蓝牙”触发器，选择耳机和“已连接”，
选择“立即运行”，添加“云音乐 AI → 继续播放音乐”。也可以添加“播放电台”
并预选服务器电台。先手动运行一次，以确认服务器连接与系统权限。
应用不能代替用户创建个人自动化，也不通过后台轮询蓝牙状态触发播放。
此流程尚待目标 iPhone 的实际验证。

## Siri 和新整合测试的验证范围

主版本使用系统的 `audio.song`、`audio.playlist`、`audio.liveRadioStation`、
`audio.playAudio` schema 和 `MediaIntents.AudioSearch`。语音请求示例：
“用云音乐 AI 播放张学友的吻别”“用云音乐 AI 播放香港电台”。
服务器需要包含对应歌曲或配置的电台。

当前 GitHub `xcode-27` 实际镜像最高 Xcode 27.2。`SiriEvaluations` 是 iOS 27.3
新增测试框架，不会随普通播放器 IPA 提供一个可点击的系统测试入口。
`SiriEvaluationTests/` 中有测试源码；还没有用 Xcode 27.3 编译或运行这些测试。
`SIRI_AI_PREVIEW` 编译条件也未启用，因此 27.3 新增 `.tool` 自定义工具注解
不在当前包中。现有音频 schema 和原生捷径动作已编译；二者的状态不能混为一谈。

`IntentIntegration` scheme 提供跨进程动作测试，必须让应用和 UI 测试 runner
由同一个 Development team 签名后，在兼容设备运行。其 Debug 测试用的是独立
静音音频和曲库 fixture；Release 不包含 fixture，不改真实服务器账号或数据。

工程由 `xcodegen generate` 生成。工作流 `Build Cloud Music IPA` 生成 IPA 和审计；
Apple 开源示例的 schema 结构及许可证见 `Resources/Apple-LICENSE.txt`，
繁简转换字典和许可证见 `Resources/opencc-*`。本仓库不包含原 AVSub 可执行文件。

苹果依据：
- https://developer.apple.com/documentation/mediaintents
- https://developer.apple.com/documentation/appintents/siri-ai-developer-preview
- https://developer.apple.com/documentation/appintentstesting
- https://developer.apple.com/documentation/sirievaluations

Siri AI 开发者预览依赖设备和区域的可用性。普通签名成功不代表 Siri
已经发现或执行新应用，需要在目标 iPhone 上单独测试。
