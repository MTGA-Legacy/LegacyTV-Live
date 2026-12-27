# LegacyTV Live 播放器桥接

这个本地插件将 LegacyTV Live 的 Flutter 播放界面接到 Android LibVLC。

- Dart API 兼容 `fijkplayer`，由 `lib/core/player/` 统一调用。
- Android 依赖为 VideoLAN 发布的 `org.videolan.android:libvlc-all:3.6.2`。
- 发布包固定使用软件解码；32 位和 64 位 APK 由 GitHub Actions 分别打包。

插件源码和原生库只用于播放器内核，业务界面和频道协议由宿主应用实现。
