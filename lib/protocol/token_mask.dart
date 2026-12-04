/// 令牌在日志中的安全表示（**纯 Dart，无插件依赖**）。
///
/// ## 为什么放在 protocol 层而不是 `data/local/secure_store.dart`
/// 本函数是**协议观测契约**（红线 R3：令牌绝不明文进日志），任何需要打码
/// 端点 / 请求头 / 异常文案的层都要用它。此前它定义在 `secure_store.dart`
/// 里，而该文件为了 `FlutterSecureStore` 必须 `import flutter_secure_storage`
/// （其 Dart 侧依赖 `dart:ui` / `flutter/services`）。于是任何「只想取一个
/// 打码函数」的纯 Dart 调用方（如 `tool/agent_cli.dart` 用 `dart run` 直接跑）
/// 都会被拖进整条插件 import 链 → 编译期直接失败，且报错文案指向
/// `dart:ui`，完全看不出根因是打码函数。
///
/// 迁到这里后：`lib/protocol/` 与 `lib/data/ws/` 成为真正无插件依赖的
/// 纯净区，web / 移动 / 桌面三端的协议复用均受益。
///
/// ⚠️ **单一定义**：不要在 `secure_store.dart` 等处再写一份同名实现
/// （重复定义必然漂移，打码规则一旦不一致就会漏掉明文）。
library;

/// 令牌在日志中的安全表示（红线 R3：绝不打印明文）。
///
/// 长度 ≤ 8 时整体打码；否则保留首 4 + 尾 2。
String maskToken(String? token) {
  if (token == null || token.isEmpty) return '<empty>';
  if (token.length <= 8) return '***';
  return '${token.substring(0, 4)}***${token.substring(token.length - 2)}';
}
