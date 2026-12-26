# LegacyTV Live

面向 Android 4.4 老电视的轻量央视频直播客户端。

## 当前范围

- 通过央视频直播接口获取频道地址。
- 内置央视和卫视频道目录，不依赖外部播放列表。
- 使用 LibVLC 3.6.2 软件解码，提供 `armeabi-v7a` 与 `arm64-v8a` 构建；Android 4.4 设备使用 ARM32 包。
- 遥控器方向键换台，OK 键打开频道列表。
- 提供局域网调试接口：`http://电视IP:10381/`。
- 设置页支持遥控器方向键、OK 和返回键，可切换清晰度、自动重试、Provider，并清理节目单缓存。
- Provider 通过注册表扩展，当前内置央视频；不依赖 M3U 播放列表。
- 深度诊断默认关闭；压缩 Release 测试包可通过 `--dart-define=LEGACYTV_DEEP_DIAGNOSTICS=true` 开启。

## 构建

```bash
flutter pub get
flutter build apk --release --split-per-abi --target-platform android-arm,android-arm64 --dart-define=LEGACYTV_DEEP_DIAGNOSTICS=false
```

构建产物分别适配 32 位和 64 位 Android 电视。真实央视频接口和首帧播放仍需在目标电视网络环境中验收。

## 播放器调试虚拟机

播放器开发可使用 [android-api28-arm64-vm](https://github.com/ct-yx/android-api28-arm64-vm)，在 Android 9 / API 28 / ARM64 环境进行调试。虚拟机验证不能替代 Android 4.4 / ARM32 电视实测。

Actions 会使用固定 Release 签名，并用构建运行号生成递增 `versionCode`；普通包和深度诊断包使用同一包名与签名，深度包在同一 run 内使用独立的更高版本号，再通过 `versionName` 标记 `-deep`，下一次 Actions run 的普通包仍会整体高于上一 run 的深度包。构建验收同时检查 Android 4.4 所需的 v1/JAR 签名、包名和 ABI。推送构建和同仓库 PR 构建都上传稳定签名产物，便于电视连续覆盖安装；外部 fork 的 PR 不能读取发布密钥，只适合静态验证。覆盖安装仍要求旧包与新包使用同一 Release 签名，单纯提高 `versionCode` 不能修复签名或包名不一致。
