/// 构建信息由 CI 通过 dart-define 注入；本地构建使用 pubspec 的基线值。
const legacyVersionName = String.fromEnvironment('LEGACYTV_BUILD_NAME', defaultValue: '7.0.3');
const legacyVersionCode = String.fromEnvironment('LEGACYTV_BUILD_NUMBER', defaultValue: '2500000');
