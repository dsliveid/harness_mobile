/// P2-4 headless CLI 测试（**全部离线**：FakeDeviceConnection，无真实网络）。
///
/// 覆盖交接书要求的四条断言：
/// 1. 参数解析：缺 `--server` → 退出码 2
/// 2. `watch` 收到一帧后打印的是一行合法 JSON
/// 3. `status` 输出含 `heartbeat_s`
/// 4. 不出现 token 明文（喂一个已知 token，断言输出不含它）
///
/// 为什么用 `flutter test` 而不是 `dart test`：本测试 import 了
/// `tool/file_stores.dart`（校验实现类与接口一致），那条链带
/// `flutter_secure_storage`，只能在 Flutter 环境编译。CLI 入口本身
/// 仍是纯 Dart，`dart run` 的门禁在 P2-3 的手跑命令里验证。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:harness_mobile/data/local/app_settings_store.dart';
import 'package:harness_mobile/data/local/secure_store.dart';
import 'package:harness_mobile/data/ws/device_connection.dart';

import '../../tool/agent_cli.dart';
import '../../tool/file_stores.dart';

/// 可控的假连接（与 `test/data/device_ws_test.dart:24` 同构；
/// 那里的是文件私有，故此处自建一份）。
class FakeDeviceConnection implements DeviceConnection {
  FakeDeviceConnection(this.endpoint, {this.connectError});

  @override
  final Uri endpoint;

  /// 非 null 时 [connect] 直接抛错（模拟网络不可达 / 服务端 401）。
  final Object? connectError;

  final StreamController<String> _in = StreamController<String>();
  final List<String> sent = [];

  int connectCount = 0;
  int closeCount = 0;

  @override
  Stream<String> get stream => _in.stream;

  @override
  Future<void> connect() async {
    connectCount++;
    final err = connectError;
    if (err != null) throw err;
  }

  @override
  void send(String data) => sent.add(data);

  @override
  Future<void> close([int? code, String? reason]) async {
    closeCount++;
    if (!_in.isClosed) await _in.close();
  }

  void pushFrame(Map<String, dynamic> env) {
    if (!_in.isClosed) _in.add(jsonEncode(env));
  }
}

const String kKnownToken = 'hgd_verysecret_abcdef123456';

Map<String, dynamic> welcomeFrame({int heartbeatS = 30}) => <String, dynamic>{
      'v': 1,
      'type': 'welcome',
      'payload': <String, dynamic>{
        'device_id': 'dev-cli-1',
        'server_time': 1700000000000,
        'protocol_version': 1,
        'heartbeat_s': heartbeatS,
        'offline_after_s': (heartbeatS * 1.5).round(),
        'pending': 0,
      },
    };

/// CLI 运行夹具：收集 stdout 对象与 stderr 日志，并暴露假连接。
///
/// `maxRetries: 0` + 1ms 退避：让「连接失败」在测试里**立刻**转 dead
/// （生产默认是 5 次退避 1s→30s，测试里会白等几十秒）。
class CliHarness {
  CliHarness(this.connection);

  final FakeDeviceConnection connection;

  final List<Map<String, dynamic>> out = [];
  final List<String> logs = [];

  /// 工厂收到的端点（用于断言令牌真的进了 `?token=`，而非被静默丢弃）。
  Uri? capturedEndpoint;

  DeviceConnectionFactory get factory => (Uri endpoint) {
        capturedEndpoint = endpoint;
        return connection;
      };

  Future<int> run(List<String> argv) => runCli(
        argv,
        emit: out.add,
        log: logs.add,
        helpOut: logs.add,
        connectionFactory: factory,
        injectedBaseUrl: '',
        maxRetries: 0,
        backoffSchedule: const <Duration>[Duration(milliseconds: 1)],
      );
}

void main() {
  group('参数解析', () {
    test('缺 --server → 退出码 2（且不发起任何连接）', () async {
      final conn = FakeDeviceConnection(Uri.parse('ws://127.0.0.1:1/ws'));
      final harness = CliHarness(conn);

      final code = await harness.run(<String>['watch', '--timeout-s', '1']);

      expect(code, 2);
      expect(conn.connectCount, 0);
      expect(harness.out, isEmpty);
      expect(harness.logs.join('\n'), contains('缺少 --server'));
    });

    test('--dart-define=BASE_URL 可作回落', () {
      final options = parseArgs(
        <String>['watch'],
        injectedBaseUrl: '127.0.0.1:8080',
      );
      expect(options.command, 'watch');
      expect(options.server, 'http://127.0.0.1:8080/');
    });

    test('未知命令 / 非法 timeout → 退出码 2', () async {
      final conn = FakeDeviceConnection(Uri.parse('ws://127.0.0.1:1/ws'));
      final harness = CliHarness(conn);

      expect(await harness.run(<String>['nope']), 2);
      expect(
        await harness.run(<String>['watch', '--server', 'http://h:1',
            '--timeout-s', 'abc']),
        2,
      );
      expect(conn.connectCount, 0);
    });

    test('--help 打用法到文本出口并退出 0', () async {
      final conn = FakeDeviceConnection(Uri.parse('ws://127.0.0.1:1/ws'));
      final harness = CliHarness(conn);

      expect(await harness.run(<String>['--help']), 0);
      expect(harness.logs.join('\n'), contains('用法'));
      expect(harness.out, isEmpty);
    });

    test('pair / call 骨架：退出码 2 且输出 unimplemented', () async {
      final conn = FakeDeviceConnection(Uri.parse('ws://127.0.0.1:1/ws'));
      final harness = CliHarness(conn);

      expect(
        await harness.run(<String>['pair', '--server', 'http://h:1']),
        2,
      );
      expect(harness.out.single['event'], 'unimplemented');
      expect(await harness.run(<String>['call', '--server', 'http://h:1']), 2);
    });
  });

  group('watch', () {
    test('收到一帧 → stdout 每行都是合法 JSON，且帧内容完整', () async {
      final conn = FakeDeviceConnection(Uri.parse('ws://127.0.0.1:1/ws'));
      final harness = CliHarness(conn);

      final future = harness.run(<String>[
        'watch',
        '--server',
        'http://127.0.0.1:1',
        '--timeout-s',
        '1',
      ]);

      // 让 start() 走到 listen 之后再推帧（真实 ws 也是这个时序）。
      await Future<void>.delayed(Duration.zero);
      conn.pushFrame(welcomeFrame());
      conn.pushFrame(<String, dynamic>{
        'v': 1,
        'type': 'task.progress',
        'id': 'p-1',
        'payload': <String, dynamic>{'task_id': 't-1', 'percent': 50},
      });
      await Future<void>.delayed(const Duration(milliseconds: 10));

      final code = await future;
      expect(code, 0);

      expect(harness.out, isNotEmpty);
      // 每一行都能被 jsonDecode 成功解析（stdout 契约：纯 JSONL）。
      for (final object in harness.out) {
        final line = jsonEncode(object);
        expect(jsonDecode(line), isA<Map<String, dynamic>>());
      }

      final frames = harness.out
          .where((object) => object['event'] == 'frame')
          .toList(growable: false);
      expect(frames, isNotEmpty, reason: '握手类帧不外发，业务帧必须打印');
      expect(
        frames.any((frame) => frame['type'] == 'task.progress'),
        isTrue,
        reason: '业务帧应带原始 type 字段',
      );

      final states = harness.out
          .where((object) => object['event'] == 'state')
          .map((object) => object['state'])
          .toList(growable: false);
      expect(states, contains('live'));
    });

    test('连接失败（模拟 401）→ 优雅退出 1，不崩栈', () async {
      final conn = FakeDeviceConnection(
        Uri.parse('ws://127.0.0.1:1/ws'),
        connectError: const SocketException('401 Unauthorized'),
      );
      final harness = CliHarness(conn);

      final code = await harness.run(<String>[
        'watch',
        '--server',
        'http://127.0.0.1:1',
        '--timeout-s',
        '3',
      ]);

      expect(code, 1);
      expect(conn.connectCount, greaterThanOrEqualTo(1));
      expect(harness.logs.join('\n'), contains('连接失败'));
    });
  });

  group('status', () {
    test('进入 live 后输出含 heartbeat_s / device_id', () async {
      final conn = FakeDeviceConnection(Uri.parse('ws://127.0.0.1:1/ws'));
      final harness = CliHarness(conn);

      final future = harness.run(<String>[
        'status',
        '--server',
        'http://127.0.0.1:1',
      ]);
      await Future<void>.delayed(Duration.zero);
      conn.pushFrame(welcomeFrame(heartbeatS: 24));
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(await future, 0);

      final status = harness.out.firstWhere(
        (object) => object['event'] == 'status',
      );
      expect(status['state'], 'live');
      expect(status['connected'], isTrue);

      final welcome = status['welcome']! as Map<String, dynamic>;
      expect(welcome['heartbeat_s'], 24);
      expect(welcome['offline_after_s'], 36);
      expect(welcome['device_id'], 'dev-cli-1');

      // 心跳间隔铁律：welcome.heartbeat_s * 0.8 = 24 * 800ms
      expect(status['heartbeat_interval_ms'], 19200);
      expect(status['retry_count'], 0);
    });
  });

  group('令牌红线（R3）', () {
    test('watch 全量输出不含 token 明文，只含打码形态', () async {
      final tokenFile = File(
        '${Directory.systemTemp.path}'
        '${Platform.pathSeparator}harness_cli_token_'
        '${DateTime.now().microsecondsSinceEpoch}.txt',
      );
      tokenFile.writeAsStringSync(kKnownToken);
      addTearDown(() {
        if (tokenFile.existsSync()) tokenFile.deleteSync();
      });

      final conn = FakeDeviceConnection(Uri.parse('ws://127.0.0.1:1/ws'));
      final harness = CliHarness(conn);

      final future = harness.run(<String>[
        'watch',
        '--server',
        'http://127.0.0.1:1',
        '--token-file',
        tokenFile.path,
        '--timeout-s',
        '1',
      ]);
      await Future<void>.delayed(Duration.zero);
      conn.pushFrame(welcomeFrame());
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await future;

      // 令牌确实被注入到端点（否则下面的断言就成了空转）。
      expect(harness.capturedEndpoint?.queryParameters['token'], kKnownToken);

      final everything = <String>[
        ...harness.logs,
        ...harness.out.map(jsonEncode),
      ].join('\n');

      expect(
        everything.contains(kKnownToken),
        isFalse,
        reason: '令牌明文绝不允许出现在 stdout / stderr（红线 R3）',
      );
      // 打码后的形态应当出现（证明日志确实打了 token，而非干脆没提）。
      expect(everything, contains('hgd_***56'));
    });
  });

  group('tool/file_stores.dart（按既有接口实现）', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('harness_file_stores_');
    });

    tearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    test('FileSecureStore 满足 SecureStore 语义', () async {
      final path = '${tmp.path}${Platform.pathSeparator}secure.json';
      final SecureStore store = FileSecureStore(path);

      expect(await store.getDeviceToken(), isNull);
      expect(await store.hasUserToken(), isFalse);

      await store.setDeviceToken(kKnownToken);
      await store.setUserToken('user-token-1');
      expect(await store.getDeviceToken(), kKnownToken);
      expect(await store.getUserToken(), 'user-token-1');
      expect(await store.hasUserToken(), isTrue);

      // 落到同一个 JSON 文件、键名与 SecureKeys 一致。
      final decoded = jsonDecode(File(path).readAsStringSync())
          as Map<String, dynamic>;
      expect(decoded[SecureKeys.deviceToken], kKnownToken);

      await store.deleteDeviceToken();
      expect(await store.getDeviceToken(), isNull);

      await store.clearAll();
      expect(File(path).existsSync(), isFalse);
    });

    test('FileSettingsStore 满足 SettingsStore 语义', () async {
      final path = '${tmp.path}${Platform.pathSeparator}settings.json';
      final SettingsStore store = FileSettingsStore(path);

      final empty = await store.load();
      expect(empty.baseUrl, '');
      expect(empty.hasDevice, isFalse);

      await store.save(
        const AppSettings(
          baseUrl: 'http://127.0.0.1:8080',
          deviceId: 'dev-1',
          deviceName: 'cli',
        ),
      );
      final loaded = await store.load();
      expect(loaded.baseUrl, 'http://127.0.0.1:8080');
      expect(loaded.deviceId, 'dev-1');
      expect(loaded.deviceName, 'cli');
      expect(loaded.hasDevice, isTrue);

      await store.clear();
      expect(File(path).existsSync(), isFalse);
    });
  });
}
