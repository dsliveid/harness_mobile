/// 纯 Dart（无插件）文件存储实现：**按既有接口实现，接口定义一个字都没改**。
///
/// ## 定位
/// 生产端 [SecureStore] / [SettingsStore] 的实现都绑 `flutter_secure_storage`
/// （Keychain / EncryptedSharedPreferences），在 CI、`flutter test` 与桌面 e2e 里
/// 不可用。本文件把「同一份接口」用「读写一个 JSON 文件」实现，使配对、设置、
/// 令牌注入这套业务代码能在无 UI、无平台插件的环境下跑通。
///
/// ## ⚠️ 哪种环境能用本文件（编译期硬约束，勿当 bug 修）
/// 为了拿到接口定义，本文件必须 `import 'package:harness_mobile/data/local/
/// secure_store.dart'`，而该文件顶部 `import 'package:flutter_secure_storage/
/// flutter_secure_storage.dart'`（其 Dart 侧依赖 `dart:ui` / `flutter/services`）。
/// 因此**本文件只能在 Flutter 环境（`flutter test` / 真机 / `flutter run`）被
/// import**；纯 `dart run` 的入口 `tool/agent_cli.dart` **不得** import 本文件，
/// 否则整条链会拖进 `dart:ui` 而编译失败（与 P2-1 修掉的 `maskToken` 同源）。
///
/// 需要被 `dart run` 复用的纯 Dart 工具（键常量 / 令牌文件读取 / JSONL 输出）
/// 放在 `tool/cli_support.dart`，那里只有 `dart:*` 与 `protocol/` 依赖。
///
/// ## 安全边界（红线 R3）
/// 文件里存的是**明文**令牌 —— 只允许用于开发调试用的临时路径
/// （调用方必须传入独立的 JSON 文件路径，绝不指向真实 App 的凭据目录）。
library;

import 'package:harness_mobile/data/local/app_settings_store.dart';
import 'package:harness_mobile/data/local/secure_store.dart';

import 'cli_support.dart';

/// 文件版 [SecureStore]（**仅开发调试**：明文落盘）。
///
/// 方法语义逐条对齐接口：
/// - 读缺失键 → `null`（不是空串，`hasUserToken` 依赖这个区别）
/// - 删除不存在的键 → 不抛、不改写文件
/// - [clearAll] = 删除整个文件（登出 / 解绑的语义）
class FileSecureStore implements SecureStore {
  FileSecureStore(this.path);

  /// JSON 文件的路径（由调用方给，绝不默认指向生产凭据目录）。
  final String path;

  JsonFile get _file => JsonFile(path);

  @override
  Future<void> setDeviceToken(String token) async =>
      _file.writeString(FileStoreKeys.deviceToken, token);

  @override
  Future<String?> getDeviceToken() async =>
      _file.readString(FileStoreKeys.deviceToken);

  @override
  Future<void> deleteDeviceToken() async =>
      _file.removeKey(FileStoreKeys.deviceToken);

  @override
  Future<void> setUserToken(String token) async =>
      _file.writeString(FileStoreKeys.userToken, token);

  @override
  Future<String?> getUserToken() async =>
      _file.readString(FileStoreKeys.userToken);

  @override
  Future<void> deleteUserToken() async =>
      _file.removeKey(FileStoreKeys.userToken);

  @override
  Future<bool> hasUserToken() async {
    final token = _file.readString(FileStoreKeys.userToken);
    return token != null && token.isNotEmpty;
  }

  @override
  Future<void> clearAll() async => _file.deleteFile();
}

/// 文件版 [SettingsStore]（baseUrl / device_id / device_name）。
///
/// 缺失键一律回落空串（与 `SecureSettingsStore.load()` 的 `?? ''` 一致）。
class FileSettingsStore implements SettingsStore {
  FileSettingsStore(this.path);

  final String path;

  JsonFile get _file => JsonFile(path);

  @override
  Future<AppSettings> load() async => AppSettings(
        baseUrl: _file.readString(FileStoreKeys.baseUrl) ?? '',
        deviceId: _file.readString(FileStoreKeys.deviceId) ?? '',
        deviceName: _file.readString(FileStoreKeys.deviceName) ?? '',
      );

  @override
  Future<void> save(AppSettings settings) async {
    final file = _file;
    final data = file.read();
    data[FileStoreKeys.baseUrl] = settings.baseUrl;
    data[FileStoreKeys.deviceId] = settings.deviceId;
    data[FileStoreKeys.deviceName] = settings.deviceName;
    file.write(data);
  }

  @override
  Future<void> clear() async => _file.deleteFile();
}
