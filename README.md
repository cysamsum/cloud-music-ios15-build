# 云音乐 AI

为 iPhone 16 Plus / iOS 27.3 重新实现的独立 Subsonic 音乐播放器。
应用标识 `app.cloudmusic.siri`，与旧 AVSub/云音乐的数据容器独立。

开发中：服务器曲库、播放队列、后台播放、锁屏控制、限额下载缓存、
播放列表、电台、播客、歌词与可导入 JS 接口，以及 Siri 音频搜索和播放。
包含 AppIntentsTesting 和 SiriEvaluations 工程目标。

尚未完成编译及真机验证；源码存在不表示已有可安装或已验证的 IPA。
GitHub Actions 只编译。开发者证书、密码、服务器账号不上传 GitHub；
生成的 IPA 交给本地 SignTools，以 Development profile 签名后安装。

苹果依据：
- https://developer.apple.com/documentation/mediaintents
- https://developer.apple.com/documentation/appintents/siri-ai-developer-preview
- https://developer.apple.com/documentation/appintentstesting
- https://developer.apple.com/documentation/sirievaluations

Siri AI 开发者预览依赖设备和区域的可用性。普通签名成功不代表 Siri
已经发现或执行新应用，需要在目标 iPhone 上单独测试。
