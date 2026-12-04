/// 移动端 **headless CLI**：纯 Dart、不启动 UI，供 Agent 用 shell 直接调。
///
/// 用途：调试「协议 / 配对 / WS / 派发」链路。对应权威文档
/// `harness_go/docs/Agent自驱动联调CLI实施计划.md` §5.2。
///
/// ## 铁律（输出契约）
/// - **stdout 只打机器可读 JSONL**（每行一个 JSON 对象），Agent 侧可直接
///   `jsonDecode(line)`；
/// - **所有人读日志走 stderr**（`[agent_cli] ...`），否则 Agent 会在日志行上解析失败；
/// - 退出码：`0` 成功 / `1` 运行错误 / `2` 参数错误（见 [CliExit]）；
/// - **绝不打印令牌明文**：任何涉及令牌的输出必须过 `maskToken`（红线 R3）。
///   唯一例外是 `--help` 文本（显式帮助请求，非数据通道）。
///
/// ## 为什么这个文件能 `dart run`，而别的入口不行
/// `dart run` 会编译**整条 import 链**。因此本文件刻意**只** import：
/// - `dart:*`
/// - `package:harness_mobile/protocol/*`（纯 Dart 协议层）
/// - `package:harness_mobile/data/ws/device_ws.dart`（构造全注入、无 BuildContext）
/// - `package:harness_mobile/data/ws/websocket_device_connection.dart`（web_socket_channel，纯 Dart）
/// - `package:harness_mobile/core/config/base_url.dart`（纯函数）
/// - `tool/cli_support.dart`（本仓纯 Dart 小工具）
///
/// **禁止** import：`data/local/*`（`flutter_secure_storage` → `dart:ui`）、
/// `core/app/api_services.dart`（转手 import 前者）、
/// `core/app/device_ws_controller.dart`（`ChangeNotifier`）、
/// `data/ws/ws_lifecycle_bridge.dart`（`WidgetsBindingObserver`）、
/// `tool/file_stores.dart`（同样是接口链）。
/// 一旦需要那些能力，说明该走 `flutter test` / 真机，而不是 headless CLI。
///
/// ## 用法
/// ```text
/// dart run tool/agent_cli.dart watch  --server <base_url> [--token-file <path>] [--timeout-s <n>]
/// dart run tool/agent_cli.dart status --server <base_url> [--token-file <path>]
/// dart run tool/agent_cli.dart pair   --server <base_url> ...   # TODO 骨架
/// dart run tool/agent_cli.dart call   --server <base_url> ...   # TODO 骨架
/// ```
library;

import 'dart:async';
import 'dart:io';

import 'package:harness_mobile/core/config/base_url.dart'
    show kInjectedBaseUrl, normalizeBaseUrl;
import 'package:harness_mobile/data/ws/device_connection.dart';
import 'package:harness_mobile/data/ws/device_ws.dart';
import 'package:harness_mobile/data/ws/websocket_device_connection.dart';
import 'package:harness_mobile/protocol/envelope.dart';
import 'package:harness_mobile/protocol/token_mask.dart' show maskToken;

import 'cli_support.dart' show CliExit, encodeJsonl, readTokenFile;

// ===========================================================================
// 参数解析
// ===========================================================================

/// 参数错误（调用方据此返回 [CliExit.usageError]，**不打印栈**）。
class UsageException implements Exception {
  UsageException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 解析后的命令与选项。
class CliOptions {
  const CliOptions({
    required this.command,
    required this.server,
    this.tokenFile,
    this.timeoutSeconds,
  });

  /// `watch` / `status` / `pair` / `call` / `help`。
  final String command;

  /// 归一化后的 baseUrl（`http://host:port` 形态，无尾斜杠）。`help` 时为空串。
  final String server;

  /// 令牌文件路径（可空：无令牌时 watch 仍可跑，正好验证 401 路径）。
  final String? tokenFile;

  /// `watch` 的自动退出秒数（可空 = 不限）。
  final int? timeoutSeconds;
}

const String _kUsageText = '''
移动端 headless 联调 CLI（纯 Dart，不启动 UI）

用法：
  dart run tool/agent_cli.dart <命令> [选项]

命令：
  watch     连上设备 WS，逐帧打印 JSONL（收到 SIGINT 或 --timeout-s 到点退出）
  status    连上后打印连接状态 / welcome 参数 / 心跳间隔 / 重试计数
  pair      配对换取 device_token（未实现，依赖服务端配对端点改造）
  call      派发一次工具任务并等终态（未实现，依赖服务端派发端点 P0）

选项：
  --server <url>       服务端 baseUrl（必填；可用 --dart-define=BASE_URL=... 兜底）
  --token-file <path>  设备令牌文件（支持纯文本或含 device_token 键的 JSON）
  --timeout-s <n>      watch 自动退出秒数（0/缺省 = 不限）
  -h, --help           显示本帮助

输出契约：
  stdout 只打 JSONL（每行一个 JSON 对象）；日志走 stderr。
  退出码：0 成功 / 1 运行错误 / 2 参数错误。
''';

const Set<String> _kCommands = <String>{'watch', 'status', 'pair', 'call'};

/// 解析命令行参数。缺 `--server` / 未知命令 / 非法数值一律抛 [UsageException]。
CliOptions parseArgs(
  List<String> argv, {
  String injectedBaseUrl = kInjectedBaseUrl,
}) {
  if (argv.isEmpty) {
    throw UsageException('缺少命令（watch / status / pair / call）');
  }
  if (argv.first == '-h' || argv.first == '--help') {
    return const CliOptions(command: 'help', server: '');
  }
  final command = argv.first;
  if (!_kCommands.contains(command)) {
    throw UsageException('未知命令 "$command"（watch / status / pair / call）');
  }

  String? server;
  String? tokenFile;
  int? timeoutSeconds;

  for (var i = 1; i < argv.length; i++) {
    final arg = argv[i];
    String takeValue() {
      if (i + 1 >= argv.length) throw UsageException('$arg 缺少取值');
      i++;
      return argv[i];
    }

    switch (arg) {
      case '-h':
      case '--help':
        return const CliOptions(command: 'help', server: '');
      case '--server':
        server = takeValue();
      case '--token-file':
        tokenFile = takeValue();
      case '--timeout-s':
        final raw = takeValue();
        final parsed = int.tryParse(raw);
        if (parsed == null || parsed < 0) {
          throw UsageException('--timeout-s 必须是非负整数，收到 "$raw"');
        }
        timeoutSeconds = parsed == 0 ? null : parsed;
      default:
        throw UsageException('未知选项 "$arg"');
    }
  }

  // 回落顺序：显式 --server > --dart-define=BASE_URL > 参数错误。
  final rawServer = server ?? injectedBaseUrl;
  if (rawServer.isEmpty) {
    throw UsageException('缺少 --server（或 --dart-define=BASE_URL=...）');
  }
  final normalized = normalizeBaseUrl(rawServer);
  if (normalized.isEmpty) {
    throw UsageException('--server 非法（需 http/https 且含主机）："$rawServer"');
  }

  return CliOptions(
    command: command,
    server: normalized,
    tokenFile: tokenFile,
    timeoutSeconds: timeoutSeconds,
  );
}

/// 状态枚举 → 稳定字符串（JSON 里的 `state` 字段，勿随意改名：Agent 侧会判它）。
String stateName(DeviceWsState state) => switch (state) {
      DeviceWsState.disconnected => 'disconnected',
      DeviceWsState.connecting => 'connecting',
      DeviceWsState.handshaking => 'handshaking',
      DeviceWsState.live => 'live',
      DeviceWsState.reconnecting => 'reconnecting',
      DeviceWsState.dead => 'dead',
    };

String? deadReasonName(DeviceWsDeadReason? reason) => switch (reason) {
      null => null,
      DeviceWsDeadReason.maxRetriesExceeded => 'max_retries_exceeded',
      DeviceWsDeadReason.upgradeRequired => 'upgrade_required',
      DeviceWsDeadReason.repairPairing => 'repair_pairing',
      DeviceWsDeadReason.replacedElsewhere => 'replaced_elsewhere',
    };

// ===========================================================================
// 入口
// ===========================================================================

/// 可测的 CLI 主流程：**不直接碰 stdout/stderr**，全部走注入的写出口。
///
/// 返回值即进程退出码（[CliExit]）。所有异常都在内部收敛为退出码，
/// 保证「连不上 / 服务端 401」是优雅报错而不是崩栈。
Future<int> runCli(
  List<String> argv, {
  required void Function(Map<String, dynamic> object) emit,
  required void Function(String message) log,
  void Function(String text)? helpOut,
  DeviceConnectionFactory? connectionFactory,
  String injectedBaseUrl = kInjectedBaseUrl,
  int maxRetries = 5,
  List<Duration>? backoffSchedule,
}) async {
  final CliOptions options;
  try {
    options = parseArgs(argv, injectedBaseUrl: injectedBaseUrl);
  } on UsageException catch (e) {
    log('[agent_cli] 参数错误：$e');
    log('用 --help 查看用法');
    return CliExit.usageError;
  }

  if (options.command == 'help') {
    (helpOut ?? stdout.write)(_kUsageText);
    return CliExit.ok;
  }

  final factory = connectionFactory ?? WebSocketDeviceConnection.new;
  final baseUrl = Uri.parse(options.server);
  final token =
      options.tokenFile == null ? null : readTokenFile(options.tokenFile!);

  switch (options.command) {
    case 'watch':
      return _runWatch(
        baseUrl: baseUrl,
        token: token,
        timeoutSeconds: options.timeoutSeconds,
        factory: factory,
        emit: emit,
        log: log,
        maxRetries: maxRetries,
        backoffSchedule: backoffSchedule,
      );
    case 'status':
      return _runStatus(
        baseUrl: baseUrl,
        token: token,
        timeoutSeconds: options.timeoutSeconds ?? 15,
        factory: factory,
        emit: emit,
        log: log,
        maxRetries: maxRetries,
        backoffSchedule: backoffSchedule,
      );
    case 'pair':
    case 'call':
      // 依赖服务端端点（P0 派发 / 配对端点改造，另一条并行任务在做）。
      log('[agent_cli] 命令 "${options.command}" 尚未实现（依赖服务端端点，见 P0）');
      emit(<String, dynamic>{
        'event': 'unimplemented',
        'command': options.command,
      });
      return CliExit.usageError;
    default:
      log('[agent_cli] 未知命令 "${options.command}"');
      return CliExit.usageError;
  }
}

Future<void> main(List<String> argv) async {
  final exitCode = await runCli(
    argv,
    emit: (object) => stdout.writeln(_encode(object)),
    log: (message) => stderr.writeln(message),
    helpOut: (text) => stdout.write(text),
  );
  await stdout.flush();
  await stderr.flush();
  exit(exitCode);
}

/// 统一的 JSON 编码（与 stdout 出口共用同一实现，避免两处口径漂移）。
String _encode(Map<String, dynamic> object) => encodeJsonl(object);

// ===========================================================================
// watch
// ===========================================================================

/// 连上 WS，逐帧打印 JSONL；收到 SIGINT 或超时后优雅 `stop()` 退出。
Future<int> _runWatch({
  required Uri baseUrl,
  required String? token,
  required int? timeoutSeconds,
  required DeviceConnectionFactory factory,
  required void Function(Map<String, dynamic> object) emit,
  required void Function(String message) log,
  required int maxRetries,
  required List<Duration>? backoffSchedule,
}) async {
  final client = DeviceWsClient(
    connectionFactory: factory,
    baseUrl: baseUrl,
    deviceToken: token,
    maxRetries: maxRetries,
    backoffSchedule: backoffSchedule,
    onLog: log,
  );

  final done = Completer<int>();
  final subs = <StreamSubscription<Object?>>[];
  var reachedLive = false;

  void finish(int code) {
    if (!done.isCompleted) done.complete(code);
  }

  log('[agent_cli] watch 目标 ${_maskedEndpoint(baseUrl, token)}');

  subs.add(client.states.listen((state) {
    if (state == DeviceWsState.live) reachedLive = true;
    emit(<String, dynamic>{'event': 'state', 'state': stateName(state)});
    if (state == DeviceWsState.dead) {
      // dead 是终态：不会再有任何帧，立即收敛（退出码区分原因）。
      final reason = deadReasonName(client.deadReason);
      log('[agent_cli] 连接终止：$reason');
      finish(CliExit.runtimeError);
    }
  }));

  subs.add(client.frames.listen((Envelope env) {
    emit(<String, dynamic>{'event': 'frame', ...env.toJson()});
  }));

  // SIGINT：headless 下没有 WidgetsBindingObserver，直接 stop 后退出 0。
  StreamSubscription<ProcessSignal>? sigint;
  try {
    sigint = ProcessSignal.sigint.watch().listen((_) {
      log('[agent_cli] 收到 SIGINT，正在停止');
      finish(CliExit.ok);
    });
  } on Object catch (e) {
    // 某些平台/嵌入方式不支持信号监听：不影响主流程，只是不能 Ctrl-C 优雅退。
    log('[agent_cli] 无法监听 SIGINT（$e），只能靠 --timeout-s 收敛');
  }

  Timer? timeoutTimer;
  if (timeoutSeconds != null) {
    timeoutTimer = Timer(Duration(seconds: timeoutSeconds), () {
      emit(<String, dynamic>{
        'event': 'timeout',
        'timeout_s': timeoutSeconds,
        'reached_live': reachedLive,
      });
      if (!reachedLive) {
        log('[agent_cli] 超时退出，且从未进入 live（检查地址 / 令牌 / 服务端）');
      }
      finish(CliExit.ok);
    });
  }

  unawaited(client.start());

  final code = await done.future;

  timeoutTimer?.cancel();
  await sigint?.cancel();
  for (final sub in subs) {
    await sub.cancel();
  }
  // dispose 内部会先 stop（发 cancel、关连接、撤定时器），再关流。
  await client.dispose();
  return code;
}

// ===========================================================================
// status
// ===========================================================================

/// 连上后打印一次状态快照，然后 `stop()` 退出。
///
/// 判定：进入 `live` → 0；转 `dead` → 1；超时未见 live → 1（此时能拿到
/// 卡在哪个状态，比静默退出有用）。
Future<int> _runStatus({
  required Uri baseUrl,
  required String? token,
  required int timeoutSeconds,
  required DeviceConnectionFactory factory,
  required void Function(Map<String, dynamic> object) emit,
  required void Function(String message) log,
  required int maxRetries,
  required List<Duration>? backoffSchedule,
}) async {
  final client = DeviceWsClient(
    connectionFactory: factory,
    baseUrl: baseUrl,
    deviceToken: token,
    maxRetries: maxRetries,
    backoffSchedule: backoffSchedule,
    onLog: log,
  );

  final done = Completer<int>();
  final subs = <StreamSubscription<Object?>>[];

  void emitStatus() {
    final welcome = client.welcome;
    emit(<String, dynamic>{
      'event': 'status',
      'state': stateName(client.state),
      'connected': client.state == DeviceWsState.live,
      'welcome': welcome == null
          ? null
          : <String, dynamic>{
              'device_id': welcome.deviceId,
              'protocol_version': welcome.protocolVersion,
              'heartbeat_s': welcome.heartbeatS,
              'offline_after_s': welcome.offlineAfterS,
              'pending': welcome.pending,
            },
      'heartbeat_interval_ms': client.heartbeatInterval?.inMilliseconds,
      'retry_count': client.retryCount,
      'dead_reason': deadReasonName(client.deadReason),
    });
  }

  log('[agent_cli] status 目标 ${_maskedEndpoint(baseUrl, token)}');

  subs.add(client.states.listen((state) {
    if (state == DeviceWsState.live) {
      emitStatus();
      if (!done.isCompleted) done.complete(CliExit.ok);
    } else if (state == DeviceWsState.dead) {
      emitStatus();
      if (!done.isCompleted) done.complete(CliExit.runtimeError);
    }
  }));

  final timer = Timer(Duration(seconds: timeoutSeconds), () {
    log('[agent_cli] status 超时（${timeoutSeconds}s 未进入 live）');
    emitStatus();
    if (!done.isCompleted) done.complete(CliExit.runtimeError);
  });

  unawaited(client.start());
  final code = await done.future;
  timer.cancel();
  for (final sub in subs) {
    await sub.cancel();
  }
  await client.dispose();
  return code;
}

/// 打日志用的端点表示（**令牌必须打码**）。
String _maskedEndpoint(Uri baseUrl, String? token) {
  final scheme = baseUrl.scheme == 'https' ? 'wss' : 'ws';
  final path = joinUrlPath(baseUrl.path, deviceWsPath);
  if (token == null || token.isEmpty) {
    return '$scheme://${baseUrl.authority}$path (无令牌：服务端将 401，可验证鉴权路径)';
  }
  return '$scheme://${baseUrl.authority}$path?token=${maskToken(token)}';
}
