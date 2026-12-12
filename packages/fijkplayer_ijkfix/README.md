# LegacyTV Live 播放器桥接

这个本地插件只保留 LegacyTV Live 所需的 Android IJK/FFmpeg 播放能力。

- Dart API 兼容 `fijkplayer`，由 `lib/core/player/` 统一调用。
- Android AAR 来自 `MTGA-Legacy/blbl` 的 API19 构建。
- 发布包固定使用软件解码；32 位和 64 位 APK 由 GitHub Actions 分别打包。

插件源码和原生库只用于播放器内核，业务界面和频道协议由宿主应用实现。
