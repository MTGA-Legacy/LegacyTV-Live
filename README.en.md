# LegacyTV Live

A lightweight Yangshipin live TV client for Android 4.4 televisions.

- Resolves channel streams through Yangshipin live APIs.
- Uses a built-in CCTV and satellite channel catalog without external playlists.
- Uses LibVLC 3.6.2 software decoding with `armeabi-v7a` and `arm64-v8a` builds. Android 4.4 devices should use the ARM32 package.
- Remote control: arrows switch channels, OK opens the channel drawer.
- LAN diagnostics are available at `http://TV-IP:10381/`.

## Player Debugging VM

Player development can use [android-api28-arm64-vm](https://github.com/ct-yx/android-api28-arm64-vm), an Android 9 / API 28 / ARM64 environment. VM checks do not replace testing on Android 4.4 / ARM32 televisions.
