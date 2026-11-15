# 云音乐 AI

为 iPhone 16 Plus / iOS 27.3 重新实现的独立 Subsonic 音乐播放器。
默认应用标识 `app.cloudmusic.siri`，与旧 AVSub/云音乐的数据容器独立。
固定证书兼容构建可在工作流传入 `bundle_id`，应用、动作元数据和测试目标一起重新编译。

1.1.0 修复版保留曲库、播放列表、后台与锁屏控制、电台、播客、限额缓存和原生 Siri 动作，补上完整播放页、自动专辑封面、同步歌词、十段均衡器和独立播放增益。

歌曲统一向 Subsonic 请求 MP3 转码，设置中可选 64/96/128/192/256/320 kbps。
FLAC、APE 等源文件由服务器解码；在线播放、音轨读取和下载缓存共用转码 URL。
服务器须配置可用的 MP3 转码器；直播电台仍使用服务器提供的直播地址。

修复 v1.0 在真机复现的 `OSStatus -50`：播放音频会话不再显式设置不适用的
`allowAirPlay` 选项。均衡器直接处理 AVPlayer 解码后的 PCM，普通歌曲使用实际
音轨的音频处理 tap；直播使用系统混音 tap，直播均衡器效果尚待真机验证。
平直预设可旁路，十个频段与独立增益均为 ±12 dB；设置会保留。

播放页可直接切换专辑封面和同步歌词。优先服务器封面，缺失时按专辑、歌手和
歌曲匹配专辑图片；歌词保留四个 JS 接口、导入自定义 JS 和 LRC 的功能。
繁体歌名只在查询时规范化，原始显示名称不改动。歌词进入后台停止定时刷新。
封面和音频缓存分别限额，封面在线查询只在当前播放页触发。

CI 会运行原生核心测试、生产播放器实际音频 tap 测试，以及封面、歌词、均衡器
三个页面的 UI 检查并保存截图。模拟器测试不代替目标 iPhone 的歌曲、电台、
歌词和 Siri 验证。1.1 修复包按用户要求先生成，再进行真机回归。

本地 SignTools 的 Development profile 仅允许 `com.ios.husk`，固定标识构建会
同时重新编译应用和动作元数据。当前手机该标识已是云音乐 AI；通过覆盖更新
保留原有容器，不卸载应用。证书、私钥、描述文件和服务器账号不上传 GitHub。
签名检查应包含 macOS 严格 codesign 验证、描述文件匹配和签名前后的动作元数据比较。

## 1.1.1 歌词与歌手连续播放修复

歌词 WebView 使用固定高度的内部滚动区域，按当前 LRC 行自动定位。
歌曲标识与缓存不再随 MP3 流的时长估计变化而重置；保留旧歌词缓存读取。
手动滑动可暂时浏览其他行，点“回到当前歌词”恢复跟随；后台没有新增轮询。

Siri 音频动作新增歌手与专辑类型。歌手会展开多张专辑形成完整歌曲队列，
按服务器顺序去重；文件型曲库可按歌手分页获取超过 100 首的歌曲。
“歌手的列表”也可作为动态播放列表解析；用户已有的同名播放列表优先。
单曲请求继续只播放指定歌曲。新增“播放歌手音乐”原生捷径动作，可预选歌手。
示例：“用云音乐 AI 播放张学友的歌”“用云音乐 AI 播放张学友的列表”。
Siri 的实际语音识别仍需目标设备验证。

回归包含真实 WKWebView 的滚动、时长变化、前后跳转与手动跟随恢复，
以及原生播放进度条跳转驱动歌词滚动的 UI 流程；测试数据与真实曲库隔离。

## 原生快捷指令动作

安装后先在应用中连接服务器，再打开快捷指令的“添加操作 → 云音乐 AI”：

| 动作 | 参数 | 用途 |
| --- | --- | --- |
| 继续播放音乐 | 无 | 恢复本服务器的上次队列；首次从收藏或随机歌曲开始 |
| 播放音乐 | 歌曲、列表或电台 | 系统音频动作，支持插入下一首或队列末尾 |
| 播放电台 | 服务器电台 | 在捷径中预选电台，无需每次输入名称 |
| 播放歌手音乐 | 歌手 | 生成该歌手的歌曲队列，连续播放 |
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
