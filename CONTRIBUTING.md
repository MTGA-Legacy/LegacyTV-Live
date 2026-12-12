# 参与开发

LegacyTV Live 是一个面向 Android 4.4 老电视的央视频直播客户端。

## 代码结构

- `lib/core/tv/`：频道、节目单和可扩展 Provider 接口。
- `lib/core/player/`：IJK/FFmpeg 软件播放控制器。
- `lib/pages/`：电视遥控器主界面。
- `lib/core/debug/`：局域网调试接口。
- `packages/fijkplayer_ijkfix/`：API19 播放器桥接包。

新增直播网站时，实现 `TvProvider`，不要在页面中直接写网站协议。
