/// CLI 支撑层（**纯 Dart：只允许 `dart:*` 与协议层 import**）。
///
/// ## 为什么存在这个文件（编译期硬约束，不是洁癖）
/// `dart run tool/agent_cli.dart` 会把**整条 import 链**编译一遍。仓里有两个
/// 看起来「无辜」但实际拖进 Flutter 插件链的入口：
///
/// | 想复用的东西 | 它所在的文件 | 顶部 import | 后果 |
/// | --- | --- | --- | --- |
/// | `maskToken` | `data/local/secure_store.dart` | `flutter_secure_storage` | 拖进 `dart:ui` |
/// | `SecureStore` 接口（`ApiFactory` 构造参数） | 同上 | 同上 | 同上 |
/// | `SettingsStore` 接口 | `data/local/app_settings_store.dart` | 同上 | 同上 |
///
/// 所以 CLI 入口**不得** import `data/local/*` 与 `core/app/api_services.dart`
/// （后者转手 import 前者）。本文件只承载真正纯 Dart 的三件事：
/// 存储键常量、令牌文件读取、JSONL 输出。`tool/file_stores.dart`（实现类，
/// 必须带接口链，只能在 `flutter test` 里用）与 `tool/agent_cli.dart` 都从这里取键。
///
/// ## 安全边界（红线 R3）
/// 令牌只以 `maskToken` 打码后的形态出现；本文件**不提供**任何打印明文的方法。
library;

import 'dart:convert';
import 'dart:io';

import 'package:harness_mobile/protocol/token_mask.dart' show maskToken;

/// 存储键常量（与 `lib/data/local/secure_store.dart:42` 的 `SecureKeys` 和
/// `lib/data/local/app_settings_store.dart:60` 的 `SettingsKeys` **逐字一致**）。
///
/// 为什么要重复声明一份：那两个文件为了生产实现必须 `import
/// flutter_secure_storage`，CLI 一碰就编不过。这里是第四份「纯 Dart 视图」。
///
/// ⚠️ 改键名必须四处同步（`secure_store.dart` / `app_settings_store.dart` /
/// 本文件 / 后端 `harness_go` 的凭据导出逻辑）。两套实现写到不同键上时，
/// 症状是「明明写了 token，CLI 读不到」，很难查。
abstract final class FileStoreKeys {
  // SecureKeys（令牌）
  static const String deviceToken = 'harness.device_token';
  static const String userToken = 'harness.user_token';

  // SettingsKeys（非机密配置）
  static const String baseUrl = 'harness.base_url';
  static const String deviceId = 'harness.device_id';
  static const String deviceName = 'harness.device_name';
}

/// 退出码语义（铁律，Agent 侧据此判断该不该重试）。
abstract final class CliExit {
  /// 成功。
  static const int ok = 0;

  /// 运行期错误（连不上、握手失败、业务错误帧）。
  static const int runtimeError = 1;

  /// 参数错误（缺 `--server`、未知命令、非法数值）。
  static const int usageError = 2;
}

/// stdout 的 JSONL 单行输出器。
///
/// 铁律：**stdout 只放机器可读 JSON**，人看的日志一律走 stderr。混在一起会
/// 让 Agent 侧 `jsonDecode(line)` 在「日志行」上炸掉，看起来像协议 bug。
class JsonlOut {
  JsonlOut({IOSink? sink}) : _sink = sink ?? stdout;

  final IOSink _sink;

  /// 打一行 JSON。
  ///
  /// 非 ASCII 内容会被 `jsonEncode` 转义成 `\uXXXX` —— 这仍是合法 JSON，
  /// 机器侧解出来正常，所以不做 `unescape` 二次处理（那会引入非法转义风险）。
  void emit(Map<String, dynamic> object) {
    _sink.writeln(encodeJsonl(object));
  }
}

/// 单行 JSON 编码（stdout 与测试共用，保证两处编码口径一致）。
String encodeJsonl(Map<String, dynamic> object) => jsonEncode(object);

/// 人可读日志（**必须走 stderr**）。
void logErr(String message) {
  stderr.writeln(message);
}

/// JSON 文件读写小工具（同步 IO：CLI 场景无并发，简单即可）。
///
/// 写入走「临时文件 + rename」，避免中途被杀留下半个文件（那会让下次读到
/// 空 JSON，报错却指向内容，排查成本很高）。
///
/// 之所以放在**纯 Dart 层**（而不是和实现类一起放 `file_stores.dart`）：
/// `file_stores.dart` 为了拿 `SecureStore` 接口必须带插件链，而 CLI 入口
/// 只想读写一个小 JSON 文件，不该因此被拖进 `dart:ui`。
class JsonFile {
  JsonFile(this.path);

  final String path;

  bool get exists => File(path).existsSync();

  Map<String, dynamic> read() {
    final file = File(path);
    if (!file.existsSync()) return <String, dynamic>{};
    final text = file.readAsStringSync().trim();
    if (text.isEmpty) return <String, dynamic>{};
    final Object? decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic>) {
      throw FormatException('存储文件不是 JSON 对象：$path');
    }
    return decoded;
  }

  void write(Map<String, dynamic> data) {
    final file = File(path);
    final dir = file.parent;
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final tmp = File('$path.tmp');
    tmp.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(data));
    tmp.renameSync(path);
  }

  /// 读一个字符键（缺失 / 类型不符一律返回 null，不抛）。
  String? readString(String key) {
    final Object? value = read()[key];
    return value is String ? value : null;
  }

  /// 写一个字符键（保留文件内其它键）。
  void writeString(String key, String value) {
    final data = read();
    data[key] = value;
    write(data);
  }

  /// 删一个键（不存在则不重写文件）。
  void removeKey(String key) {
    final data = read();
    if (data.remove(key) != null) write(data);
  }

  /// 删除整个文件（幂等）。登出 / 解绑的语义是「清空全部凭据」。
  void deleteFile() {
    final file = File(path);
    if (file.existsSync()) file.deleteSync();
  }
}

/// 读取「设备令牌文件」的内容（CLI 与外部脚本共用的唯一口径）。
///
/// 语义（刻意宽松，便于 Agent 直接用 shell 造文件）：
/// - 文件不存在 → 返回 null（**不抛**：无 token 时 watch 仍要能跑起来观察 401）
/// - 内容是 JSON 对象且含 `device_token` → 取该键（与 [FileStoreKeys] 对齐）
/// - 否则取整份去除首尾空白的内容（支持 `echo -n hgd_xxx > token.txt`）
/// - 结果为空串 → 返回 null
///
/// 注意：**不做任何打码/校验**，返回值是明文令牌，调用方只能把它塞进
/// `DeviceWsClient(deviceToken: ...)`，**绝不可打印**（打印处必须用 [maskToken]）。
String? readTokenFile(String path) {
  final file = File(path);
  if (!file.existsSync()) return null;
  final text = file.readAsStringSync().trim();
  if (text.isEmpty) return null;
  if (text.startsWith('{')) {
    try {
      final Object? decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) {
        final Object? token = decoded[FileStoreKeys.deviceToken];
        if (token is String && token.isNotEmpty) return token;
      }
    } on FormatException {
      // 不是合法 JSON → 按裸文本处理（下面统一返回 text）。
    }
  }
  return text;
}
