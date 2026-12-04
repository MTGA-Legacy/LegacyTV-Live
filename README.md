# LegacyTV Live

面向 Android 4.4 老电视的轻量央视频直播客户端。

## 当前范围

- 通过央视频直播接口获取频道地址。
- 内置央视和卫视频道目录，不依赖外部播放列表。
- 使用 `fijkplayer_ijkfix` 的 IJK/FFmpeg 软件解码，固定支持 `armeabi-v7a` 与 `arm64-v8a`。
- 遥控器方向键换台，OK 键打开频道列表。
- 提供局域网调试接口：`http://电视IP:10381/`。

## 构建

```bash
flutter pub get
flutter build apk --release --split-per-abi --target-platform android-arm,android-arm64
```

构建产物分别适配 32 位和 64 位 Android 电视。真实央视频接口和首帧播放仍需在目标电视网络环境中验收。
