import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show Endian;

import 'package:dsh_remote/app_controller.dart';
import 'package:dsh_remote/main.dart';
import 'package:dsh_remote/voice_composer.dart';
import 'package:dsh_remote/models.dart';
import 'package:dsh_remote/pairing_store.dart';
import 'package:dsh_remote/push_service.dart';
import 'package:dsh_remote/remote_gateway.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

const _verifiedBridgeKey =
    'BAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE';
const _differentBridgeKey =
    'BAICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI';

class _FakeGateway extends RemoteGateway {
  final controller = StreamController<Map<String, dynamic>>.broadcast();
  final follows = <String, Completer<dynamic>>{};
  Map<String, dynamic>? worktreeResult;
  Completer<dynamic>? worktreeCompleter;
  final worktreePayloads = <Map<String, dynamic>>[];
  GatewayError? promptFailure;
  GatewayError? gitFailure;
  final gitDiffs = <String, String>{};
  GatewayError? eventAnswerError;
  Completer<dynamic>? eventAnswerCompleter;
  int eventAnswerCount = 0;
  final eventAnswerPayloads = <Map<String, dynamic>>[];
  final promptPayloads = <Map<String, dynamic>>[];
  final rewindPayloads = <Map<String, dynamic>>[];
  final configPayloads = <Map<String, dynamic>>[];
  List<Map<String, dynamic>>? configResultItems;
  Completer<dynamic>? speechCatalog;
  final goalPayloads = <Map<String, dynamic>>[];
  final forkPayloads = <Map<String, dynamic>>[];
  Map<String, dynamic>? forkResult;
  final subagentCancelPayloads = <Map<String, dynamic>>[];
  final toolCancelPayloads = <Map<String, dynamic>>[];
  final terminalCancelPayloads = <Map<String, dynamic>>[];
  final sideChatPayloads = <Map<String, dynamic>>[];
  Map<String, dynamic>? sideChatResult;
  final immediateFollowResults = <String, Map<String, dynamic>>{};
  final commandActions = <String>[];
  final olderPages = <Completer<dynamic>>[];
  List<Map<String, dynamic>> activityItems = const [];

  @override
  Stream<Map<String, dynamic>> get events => controller.stream;

  @override
  bool get connected => true;

  @override
  Future<dynamic> command(
    String action, [
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    commandActions.add(action);
    switch (action) {
      case 'event.answer':
        eventAnswerCount++;
        eventAnswerPayloads.add(Map<String, dynamic>.from(payload));
        final error = eventAnswerError;
        if (error != null) throw error;
        final completer = eventAnswerCompleter;
        if (completer != null) return completer.future;
        return <String, dynamic>{'answered': true};
      case 'session.history':
        final pending = Completer<dynamic>();
        olderPages.add(pending);
        return pending.future;
      case 'session.follow':
        final immediate = immediateFollowResults['${payload['sessionId']}'];
        if (immediate != null) return immediate;
        return (follows['${payload['sessionId']}'] ??= Completer<dynamic>())
            .future;
      case 'sidechat.create':
        sideChatPayloads.add(payload);
        return sideChatResult ?? <String, dynamic>{};
      case 'session.prompt':
        if (promptFailure != null) throw promptFailure!;
        promptPayloads.add(payload);
        return <String, dynamic>{};
      case 'session.prompt.rewind':
        rewindPayloads.add(payload);
        return <String, dynamic>{'rewound': true};
      case 'session.config.set':
        configPayloads.add(payload);
        final configured = configResultItems;
        if (configured != null) {
          for (final item in configured) {
            if ('${item['id']}' == '${payload['configId']}') {
              item['currentValue'] = payload['value'];
            }
          }
          return {'items': configured};
        }
        return {
          'items': [
            {
              'id': payload['configId'],
              'name': '工作模式',
              'category': 'mode',
              'type': 'select',
              'currentValue': payload['value'],
              'options': [
                {'value': 'code', 'name': 'Code'},
                {'value': 'plan', 'name': 'Plan'},
              ],
            },
          ],
        };
      case 'goal.update':
        goalPayloads.add(payload);
        return {
          'goal': payload['operation'] == 'clear'
              ? null
              : {
                  'id': 'g',
                  'revision': goalPayloads.length + 1,
                  'objective': '目标',
                  'status': payload['operation'] == 'pause'
                      ? 'paused'
                      : 'active',
                  'activation': 'armed',
                },
        };
      case 'speech.catalog':
        if (speechCatalog != null) return speechCatalog!.future;
        return {
          'location': 'cloud',
          'providerId': 'example',
          'name': '测试识别',
          'seconds': 60,
        };
      case 'session.fork':
        forkPayloads.add(payload);
        return forkResult ?? <String, dynamic>{};
      case 'subagent.cancel':
        subagentCancelPayloads.add(payload);
        return <String, dynamic>{'cancelled': true};
      case 'tool.cancel':
        toolCancelPayloads.add(payload);
        return <String, dynamic>{'accepted': true};
      case 'terminal.cancel':
        terminalCancelPayloads.add(payload);
        return <String, dynamic>{'accepted': true};
      case 'session.list':
        return {'items': <dynamic>[]};
      case 'activity.list':
        return {'items': activityItems};
      case 'file.search':
        return {
          'items': [
            {'path': 'src/main file.dart', 'match': 'name'},
          ],
        };
      case 'file.list':
        return {'items': <dynamic>[]};
      case 'git.diff':
        return {'text': gitDiffs[payload['path'] ?? ''] ?? ''};
      case 'git.status':
        if (gitFailure != null) throw gitFailure!;
        return {'items': <dynamic>[]};
      case 'worktree.create':
        worktreePayloads.add(payload);
        return worktreeCompleter?.future ?? worktreeResult!;
      default:
        return <String, dynamic>{};
    }
  }

  @override
  Future<void> close() async {}

  Future<void> disposeFake() => controller.close();
}

class _SwitchingGateway extends _FakeGateway {
  final firstStarted = Completer<void>();
  final firstRelease = Completer<void>();
  final secondStarted = Completer<void>();
  final tokens = <String>[];
  bool isConnected = false;

  @override
  bool get connected => isConnected;

  @override
  bool get encrypted => true;

  @override
  Future<Map<String, dynamic>> sessionInfo(
    String httpBase,
    String token, {
    String lanPin = '',
  }) async => {'deviceId': token};

  @override
  Future<void> connect({
    required String relayUrl,
    required String token,
    String e2eePrivateKey = '',
    String bridgePublicKey = '',
    String lanPin = '',
  }) async {
    tokens.add(token);
    if (tokens.length == 1) {
      firstStarted.complete();
      await firstRelease.future;
    } else if (!secondStarted.isCompleted) {
      secondStarted.complete();
    }
    isConnected = true;
  }

  @override
  Future<void> close() async {
    isConnected = false;
    if (firstStarted.isCompleted && !firstRelease.isCompleted) {
      firstRelease.complete();
    }
  }
}

class _LegacyPairingGateway extends _FakeGateway {
  @override
  Future<Map<String, dynamic>> exchangePairing(
    String httpBase,
    String code, {
    String lanPin = '',
  }) async => {
    'deviceId': 'pc-legacy',
    'device': {'deviceId': 'pc-legacy', 'name': '旧电脑'},
    'token': 'legacy-token',
    '_clientPrivateKey': 'phone-private',
    '_clientPublicKey': 'phone-public',
  };

  @override
  Future<void> revokeSession(
    String httpBase,
    String token, {
    String lanPin = '',
  }) async {}
}

class _ResumeGateway extends _FakeGateway {
  FutureOr<Map<String, dynamic>> info = const {};
  final infoRequested = Completer<void>();
  bool isConnected = true;
  bool failNextPing = false;
  int connectCount = 0;
  int closeCount = 0;

  @override
  bool get connected => isConnected;

  @override
  bool get encrypted => isConnected;

  @override
  Future<Map<String, dynamic>> sessionInfo(
    String httpBase,
    String token, {
    String lanPin = '',
  }) async => {'deviceId': 'pc-resume'};

  @override
  Future<void> connect({
    required String relayUrl,
    required String token,
    String e2eePrivateKey = '',
    String bridgePublicKey = '',
    String lanPin = '',
  }) async {
    connectCount++;
    isConnected = true;
  }

  @override
  Future<void> close() async {
    closeCount++;
    isConnected = false;
  }

  @override
  Future<dynamic> command(
    String action, [
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) {
    if (action == 'bridge.info') {
      commandActions.add(action);
      if (!infoRequested.isCompleted) infoRequested.complete();
      return Future.value(info);
    }
    if (action == 'ping' && failNextPing) {
      failNextPing = false;
      commandActions.add(action);
      throw GatewayError('timeout', '旧连接已失效');
    }
    return super.command(action, payload, timeout);
  }
}

class _RetryPromptGateway extends _FakeGateway {
  int attempts = 0;

  @override
  Future<dynamic> command(
    String action, [
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    if (action == 'session.prompt') {
      commandActions.add(action);
      promptPayloads.add(Map<String, dynamic>.from(payload));
      attempts++;
      if (attempts == 1) {
        throw GatewayError('disconnected', '响应前连接中断');
      }
      return {'accepted': true, 'duplicate': true, 'state': 'completed'};
    }
    return super.command(action, payload, timeout);
  }
}

class _RevocationGateway extends _FakeGateway {
  GatewayError? revokeError;
  final revokedTokens = <String>[];
  final revokeCalled = Completer<void>();
  bool closed = false;

  @override
  Future<void> close() async {
    closed = true;
  }

  @override
  Future<void> revokeSession(
    String httpBase,
    String token, {
    String lanPin = '',
  }) async {
    revokedTokens.add(token);
    if (!revokeCalled.isCompleted) revokeCalled.complete();
    final error = revokeError;
    if (error != null) throw error;
  }
}

class _RePairGateway extends _FakeGateway {
  bool isConnected = true;
  final connectionPins = <String>[];
  final revocationPins = <String>[];
  final revokedTokens = <String>[];

  @override
  bool get connected => isConnected;

  @override
  bool get encrypted => isConnected;

  @override
  Future<Map<String, dynamic>> exchangePairing(
    String httpBase,
    String code, {
    String lanPin = '',
  }) async => {
    'deviceId': lanPin.isEmpty ? 'same-pc' : 'lan:same-pc',
    'device': {
      'deviceId': lanPin.isEmpty ? 'same-pc' : 'lan:same-pc',
      'name': '同一台电脑',
      'platform': 'win32',
    },
    'token': 'new-token',
    '_clientPrivateKey': 'new-phone-private',
    '_clientPublicKey': 'new-phone-public',
    'e2ee': {'bridgePublicKey': _verifiedBridgeKey},
    'expiresAt': '2099-01-01T00:00:00.000Z',
  };

  @override
  Future<Map<String, dynamic>> sessionInfo(
    String httpBase,
    String token, {
    String lanPin = '',
  }) async => {'deviceId': lanPin.isEmpty ? 'same-pc' : 'lan:same-pc'};

  @override
  Future<void> revokeSession(
    String httpBase,
    String token, {
    String lanPin = '',
  }) async {
    revokedTokens.add(token);
    revocationPins.add(lanPin);
  }

  @override
  Future<void> connect({
    required String relayUrl,
    required String token,
    String e2eePrivateKey = '',
    String bridgePublicKey = '',
    String lanPin = '',
  }) async {
    connectionPins.add(lanPin);
    isConnected = true;
  }

  @override
  Future<void> close() async {
    isConnected = false;
  }
}

class _NewPairingGateway extends _RePairGateway {
  @override
  Future<Map<String, dynamic>> exchangePairing(
    String httpBase,
    String code, {
    String lanPin = '',
  }) async => {
    'deviceId': 'pc-new',
    'device': {'deviceId': 'pc-new', 'name': '新电脑', 'platform': 'darwin'},
    'token': 'new-pc-token',
    '_clientPrivateKey': 'new-pc-phone-private',
    '_clientPublicKey': 'new-pc-phone-public',
    'e2ee': {'bridgePublicKey': _verifiedBridgeKey},
    'expiresAt': '2099-01-01T00:00:00.000Z',
  };
}

class _PushGateway extends _FakeGateway {
  final opened = Completer<void>();
  String connectedToken = '';
  bool isConnected = false;

  @override
  bool get connected => isConnected;

  @override
  bool get encrypted => true;

  @override
  Future<Map<String, dynamic>> sessionInfo(
    String httpBase,
    String token, {
    String lanPin = '',
  }) async => {'deviceId': token};

  @override
  Future<void> connect({
    required String relayUrl,
    required String token,
    String e2eePrivateKey = '',
    String bridgePublicKey = '',
    String lanPin = '',
  }) async {
    connectedToken = token;
    isConnected = true;
  }

  @override
  Future<void> close() async {
    isConnected = false;
  }

  @override
  Future<dynamic> command(
    String action, [
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    if (action == 'session.list') {
      return {
        'items': connectedToken == 'token-b'
            ? [
                {'sessionId': 'session-b', 'title': '通知会话', 'cwd': '/repo/b'},
              ]
            : <dynamic>[],
      };
    }
    if (action == 'session.follow') {
      if (!opened.isCompleted) opened.complete();
      return _followResult('来自通知');
    }
    return super.command(action, payload, timeout);
  }
}

class _FakePushService extends PushService {
  final localEvents = <String>[];
  @override
  Future<void> notifyLocal(
    String deviceId,
    String sessionId,
    String kind,
    String eventId,
  ) async {
    localEvents.add('$deviceId/$sessionId/$kind');
  }

  final targets = StreamController<PushOpenTarget>.broadcast();
  final configuredDevices = <List<String>>[];

  @override
  Stream<PushOpenTarget> get openedTargets => targets.stream;

  @override
  Future<void> configureAll(Iterable<Pairing> pairings) async {
    configuredDevices.add(
      pairings.map((pairing) => pairing.deviceId).toList(growable: false),
    );
  }

  void emit(PushOpenTarget target) => targets.add(target);

  @override
  Future<void> dispose() => targets.close();
}

class _OfflineConnectGateway extends _FakeGateway {
  @override
  Future<Map<String, dynamic>> sessionInfo(
    String httpBase,
    String token, {
    String lanPin = '',
  }) async => {'deviceId': 'pc-offline'};

  @override
  bool get connected => false;

  @override
  Future<void> connect({
    required String relayUrl,
    required String token,
    String e2eePrivateKey = '',
    String bridgePublicKey = '',
    String lanPin = '',
  }) async {
    throw GatewayError('device-offline', '电脑当前离线');
  }
}

SessionSummary _session(String id, String cwd) => SessionSummary(
  id: id,
  title: id,
  cwd: cwd,
  running: false,
  pinned: false,
  archived: false,
  updatedAt: 1,
);

Map<String, dynamic> _followResult(String objective) => {
  'history': <dynamic>[],
  'resumable': true,
  'queue': {'running': false, 'items': <dynamic>[]},
  'goal': {'objective': objective, 'status': 'active'},
  'pendingInteractions': <dynamic>[],
};

void main() {
  test('历史翻页保留实时消息，合并跨页工具，切换会话丢弃旧页', () async {
    final g = _FakeGateway()
      ..immediateFollowResults['a'] = {
        'historyCursor': 'before-a',
        'history': [
          {
            'kind': 'update',
            'update': {
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 'one',
              'status': 'completed',
            },
          },
        ],
      }
      ..immediateFollowResults['b'] = _followResult('other');
    final c = AppController(gateway: g);
    addTearDown(() async {
      c.dispose();
      await g.disposeFake();
    });
    await c.openSession(_session('a', '/repo'));
    final p = c.loadOlderHistory();
    await c.loadOlderHistory();
    expect(g.olderPages, hasLength(1));
    g.controller.add({
      'type': 'acp.update',
      'sessionId': 'a',
      'update': {
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': '实时回复'},
      },
    });
    await Future<void>.delayed(Duration.zero);
    g.olderPages.single.complete({
      'historyCursor': 'earlier',
      'history': [
        {'kind': 'user', 'text': '上一轮', 'messageId': 'u1'},
        {
          'kind': 'update',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'one',
            'title': '执行命令',
          },
        },
      ],
    });
    await p;
    expect(c.messages, hasLength(3));
    expect(c.messages.first.text, '上一轮');
    expect(c.messages[1].meta?['status'], 'completed');
    expect(c.messages[1].text, contains('执行命令'));
    expect(c.messages.last.text, '实时回复');
    final second = c.loadOlderHistory();
    await c.openSession(_session('b', '/repo'));
    g.olderPages.last.complete({
      'history': [
        {'kind': 'user', 'text': '旧会话'},
      ],
    });
    await second;
    expect(c.messages, isEmpty);
    expect(c.hasOlderHistory, isFalse);
  });

  testWidgets('窄屏上翻自动读取上一页，能回到首条消息', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 780);
    addTearDown(tester.view.reset);
    final g = _FakeGateway()
      ..immediateFollowResults['a'] = {
        'historyCursor': 'older',
        'history': List.generate(
          22,
          (i) => {'kind': 'user', 'text': '近消息 $i', 'messageId': 'm$i'},
        ),
      };
    final c = AppController(gateway: g);
    addTearDown(() async {
      c.dispose();
      await g.disposeFake();
    });
    await c.openSession(_session('a', '/repo'));
    await tester.pumpWidget(
      MaterialApp(
        home: AnimatedBuilder(animation: c, builder: (_, _) => HomePage(c)),
      ),
    );
    await tester.pumpAndSettle();
    final list = find.byKey(const ValueKey('current-history-page'));
    expect(list, findsOneWidget);
    for (var i = 0; i < 8 && g.olderPages.isEmpty; i++) {
      await tester.dragFrom(const Offset(190, 250), const Offset(0, 360));
      await tester.pump(const Duration(milliseconds: 300));
    }
    expect(g.olderPages, hasLength(1));
    g.olderPages.single.complete({
      'history': [
        {'kind': 'user', 'text': '最早一条', 'messageId': 'first'},
      ],
    });
    await tester.pumpAndSettle();
    await tester.dragFrom(const Offset(190, 250), const Offset(0, 360));
    await tester.pumpAndSettle();
    expect(c.messages.first.text, '最早一条');
    final firstRow = find.byKey(const ValueKey('acp-user-first'));
    expect(firstRow, findsOneWidget);
    expect(tester.getCenter(firstRow).dy, inInclusiveRange(64, 650));
    expect(
      find.descendant(
        of: firstRow,
        matching: find.byWidgetPredicate(
          (w) => w is SelectableText && w.data == '最早一条',
        ),
      ),
      findsOneWidget,
    );
    expect(c.hasOlderHistory, isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('桌面队列逐条回显，同文消息不合并，其他会话不消耗等待项', () async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('a', '/repo')
      ..desktopSession = true
      ..turnRunning = true;
    addTearDown(() async {
      c.dispose();
      await gateway.disposeFake();
    });
    await c.sendPrompt('下一条');
    await c.sendPrompt('下一条');
    expect(c.waitingCount, 2);
    expect(c.waitingPreview, '下一条');
    Future<void> echo(String session) async {
      gateway.controller.add({
        'type': 'acp.update',
        'sessionId': session,
        'update': {
          'sessionUpdate': 'user_message',
          'content': {'type': 'text', 'text': '下一条'},
        },
      });
      await Future<void>.delayed(Duration.zero);
    }

    await echo('b');
    expect(c.waitingCount, 2);
    await echo('a');
    expect(c.waitingCount, 1);
    await echo('a');
    expect(c.waitingPreview, isNull);
  });

  test('等待发送不打断流式回复，队列启动才显示编辑后的提示', () async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('a', '/repo')
      ..bridgeInfo = BridgeInfo.fromJson({
        'capabilities': {'queueStart': true},
      })
      ..turnRunning = true;
    void emit(Map<String, dynamic> message) =>
        gateway.controller.add({'sessionId': 'a', ...message});
    void reply(String text) => emit({
      'type': 'acp.update',
      'update': {
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': text},
      },
    });
    reply('前');
    await Future<void>.delayed(Duration.zero);
    await c.sendPrompt('排队内容');
    final id = gateway.promptPayloads.single['promptId'];
    emit({
      'type': 'queue.update',
      'running': true,
      'items': [
        {'id': id, 'text': '排队内容'},
      ],
    });
    reply('后');
    await Future<void>.delayed(Duration.zero);
    expect(c.messages.single.text, '前后');
    emit({
      'type': 'queue.update',
      'running': true,
      'items': [],
      'started': {'id': id, 'text': '最终正文'},
    });
    await Future<void>.delayed(Duration.zero);
    expect(c.messages.map((m) => m.text), ['前后', '最终正文']);
    c.dispose();
    await gateway.disposeFake();
  });

  test('会话加载中禁止提前发送，失败后清除旧状态并允许重新加载', () async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..sessionReadOnly = true
      ..goal = {'objective': '旧会话目标'}
      ..currentDirectory = 'previous';
    final session = _session('next', '/next');
    final opening = c.openSession(session);
    expect(c.sessionLoading, isTrue);
    expect(c.goal, isNull);
    expect(c.currentDirectory, '.');
    expect(c.sessionReadOnly, isFalse);
    await c.sendPrompt('不应发送');
    expect(gateway.promptPayloads, isEmpty);
    gateway.follows['next']!.completeError(GatewayError('timeout', '加载失败'));
    await opening;
    expect(c.sessionReady, isFalse);
    gateway.immediateFollowResults['next'] = _followResult('新的目标');
    await c.openSession(session);
    expect(c.sessionReady, isTrue);
    expect(c.goal?['objective'], '新的目标');
    c.dispose();
    await gateway.disposeFake();
  });

  test('进入 Side chat 期间切走时，不得把问题发送给新会话', () async {
    final gateway = _FakeGateway()
      ..sideChatResult = {'sessionId': 'side'}
      ..immediateFollowResults['other'] = _followResult('另一个会话');
    final c = AppController(gateway: gateway)
      ..current = _session('first', '/repo');
    final opening = c.createSideChat('仅发送给 side');
    await Future<void>.delayed(Duration.zero);
    await c.openSession(_session('other', '/repo'));
    gateway.follows['side']!.complete(_followResult('side'));
    await opening;
    expect(c.current?.id, 'other');
    expect(gateway.promptPayloads, isEmpty);
    c.dispose();
    await gateway.disposeFake();
  });

  test('非 Git 仓库不能显示为没有变更，成功刷新后错误消失', () async {
    final gateway = _FakeGateway()
      ..gitFailure = GatewayError('git-error', 'fatal: not a git repository');
    final c = AppController(gateway: gateway)..current = _session('a', '/repo');
    await c.loadChanges();
    expect(c.changesError, contains('不是 Git 仓库'));
    gateway.gitFailure = null;
    await c.loadChanges();
    expect(c.changesError, isNull);
    c.dispose();
    await gateway.disposeFake();
  });

  testWidgets('关闭队列编辑框的退出动画保留输入状态直到弹窗卸载', (tester) async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('s', '/repo')
      ..queuedPrompts = [
        {'id': 'q', 'text': '保留原消息', 'mode': 'queue'},
      ];
    addTearDown(() async {
      c.dispose();
      await gateway.disposeFake();
    });
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ChatView(c))));
    await tester.tap(find.byTooltip('编辑'));
    await tester.pumpAndSettle();
    expect(find.text('编辑待发送消息'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('保留原消息'), findsOneWidget);
  });

  testWidgets('明确发送失败时恢复输入并撤回未发送气泡', (tester) async {
    final gateway = _FakeGateway()
      ..promptFailure = GatewayError('session-busy', '会话被占用');
    final c = AppController(gateway: gateway)..current = _session('a', '/repo');
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ChatView(c))));
    final field = find.byType(TextField);
    await tester.enterText(field, '保留这段文字');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, '保留这段文字');
    expect(c.pendingPromptCount, 0);
    expect(c.messages, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    await gateway.disposeFake();
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  test('恢复时移除缺少 E2EE 密钥的旧配对并保留安全设备', () async {
    const secure = Pairing(
      deviceId: 'pc-secure',
      name: '安全电脑',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'secure-token',
      e2eePrivateKey: 'phone-private',
      e2eePublicKey: 'phone-public',
      bridgePublicKey: 'bridge-public',
      expiresAt: '2099-01-01T00:00:00.000Z',
    );
    const legacy = Pairing(
      deviceId: 'pc-legacy',
      name: '旧电脑',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'legacy-token',
    );
    FlutterSecureStorage.setMockInitialValues({
      'pairings': jsonEncode([legacy.toJson(), secure.toJson()]),
      'activeDeviceId': legacy.deviceId,
    });
    final storage = const FlutterSecureStorage();
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway, storage: storage);

    await controller.restore();

    expect(controller.devices.map((item) => item.deviceId), [secure.deviceId]);
    expect(controller.active?.deviceId, secure.deviceId);
    expect(await storage.read(key: 'activeDeviceId'), secure.deviceId);
    final persisted =
        jsonDecode((await storage.read(key: 'pairings'))!) as List<dynamic>;
    expect(persisted, hasLength(1));
    expect((persisted.single as Map)['deviceId'], secure.deviceId);

    controller.dispose();
    await gateway.disposeFake();
  });

  test('电脑离线时仍独立刷新全部已配对设备的推送注册', () async {
    const pairing = Pairing(
      deviceId: 'pc-offline',
      name: '离线电脑',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'offline-token',
      e2eePrivateKey: 'phone-private',
      e2eePublicKey: 'phone-public',
      bridgePublicKey: 'bridge-public',
      expiresAt: '2099-01-01T00:00:00.000Z',
    );
    FlutterSecureStorage.setMockInitialValues({
      'pairings': jsonEncode([pairing.toJson()]),
      'activeDeviceId': pairing.deviceId,
    });
    const storage = FlutterSecureStorage();
    final gateway = _OfflineConnectGateway();
    final push = _FakePushService();
    final controller = AppController(
      gateway: gateway,
      storage: storage,
      push: push,
    );

    await controller.restore();
    await Future<void>.delayed(Duration.zero);

    expect(
      push.configuredDevices.any(
        (deviceIds) =>
            deviceIds.length == 1 && deviceIds.single == 'pc-offline',
      ),
      isTrue,
    );
    expect(controller.status, '电脑端已离线');

    controller.dispose();
    await gateway.disposeFake();
  });

  test('Queue 或 Steer 默认跟进方式跨控制器恢复', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    final firstGateway = _FakeGateway();
    final first = AppController(gateway: firstGateway, storage: storage);
    await first.setDefaultPromptMode('steer');
    first.dispose();
    await firstGateway.disposeFake();

    final secondGateway = _FakeGateway();
    final second = AppController(gateway: secondGateway, storage: storage);
    addTearDown(() async {
      second.dispose();
      await secondGateway.disposeFake();
    });
    await second.restore();

    expect(second.defaultPromptMode, 'steer');
  });

  test('外观默认深色，浅色选择可持久化并在下次启动恢复', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    final firstGateway = _FakeGateway();
    final first = AppController(gateway: firstGateway, storage: storage);
    expect(first.themePreference, 'dark');
    await first.setThemePreference('light');
    expect(first.themePreference, 'light');
    await first.setThemePreference('sepia');
    expect(first.themePreference, 'light');
    first.dispose();
    await firstGateway.disposeFake();

    final secondGateway = _FakeGateway();
    final second = AppController(gateway: secondGateway, storage: storage);
    addTearDown(() async {
      second.dispose();
      await secondGateway.disposeFake();
    });
    await second.restore();
    expect(second.themePreference, 'light');
  });

  group('电脑名同步', () {
    const first = Pairing(
      deviceId: 'pc-resume',
      name: '工作电脑',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'token-a',
      e2eePrivateKey: 'phone-private',
      e2eePublicKey: 'phone-public',
      bridgePublicKey: 'bridge-public',
      expiresAt: '2099-01-01T00:00:00.000Z',
    );
    const second = Pairing(
      deviceId: 'pc-b',
      name: '电脑 B',
      hostname: 'SECOND-PC',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'token-b',
      e2eePrivateKey: 'private-b',
      bridgePublicKey: 'bridge-b',
      expiresAt: '2099-01-01T00:00:00.000Z',
    );
    late _ResumeGateway gateway;
    late AppController c;
    setUp(() async {
      FlutterSecureStorage.setMockInitialValues({});
      gateway = _ResumeGateway()
        ..info = {
          'deviceId': first.deviceId,
          'name': first.name,
          'hostname': 'STUDIO-PC',
        };
      c = AppController(gateway: gateway, push: _FakePushService());
      await c.pairings.save([first, second]);
      await c.pairings.setActive(first.deviceId);
    });
    tearDown(() async {
      c.dispose();
      await gateway.disposeFake();
    });

    test('恢复旧配对后自动更新当前电脑，保留别名、密钥和其他设备，前台同步改名', () async {
      await c.restore();
      expect(c.deviceLabel, 'STUDIO-PC');
      expect(c.bridgeInfo?.hostname, 'STUDIO-PC');
      expect(c.devices.first, same(c.active));
      final saved = await c.pairings.load();
      expect(saved.first.toJson(), {
        ...first.toJson(),
        'hostname': 'STUDIO-PC',
      });
      expect(saved.last.toJson(), second.toJson());
      gateway.info = {'deviceId': first.deviceId, 'hostname': 'NEW-PC'};
      await c.resumeFromBackground();
      expect(c.deviceLabel, 'NEW-PC');
      expect((await c.pairings.load()).first.label, 'NEW-PC');
    });

    test('旧版、空主机名或不匹配的设备响应不覆盖已有记录', () async {
      gateway.info = {'deviceId': first.deviceId, 'name': '旧版'};
      await c.restore();
      expect(c.deviceLabel, first.name);
      await c.switchDevice(c.devices.last);
      expect(c.deviceLabel, second.hostname);
      expect(c.bridgeInfo, isNull);
      for (final result in [
        {'deviceId': first.deviceId, 'hostname': 'OTHER'},
        {'hostname': 'MISSING-ID'},
        {'deviceId': second.deviceId, 'hostname': '  '},
        {'deviceId': second.deviceId, 'name': '旧版'},
      ]) {
        gateway.info = result;
        await c.resumeFromBackground();
        expect(c.deviceLabel, second.hostname);
        expect((await c.pairings.load()).last.toJson(), second.toJson());
      }
    });

    test('切换电脑时丢弃上一台电脑迟到的响应', () async {
      final pending = Completer<Map<String, dynamic>>();
      gateway.info = pending.future;
      final loading = c.restore();
      await gateway.infoRequested.future;
      gateway.info = {'deviceId': second.deviceId, 'hostname': 'NEW-B'};
      final switching = c.switchDevice(c.devices.last);
      pending.complete({'deviceId': first.deviceId, 'hostname': 'LATE-A'});
      await Future.wait([loading, switching]);
      expect(c.deviceLabel, 'NEW-B');
      expect(c.bridgeInfo?.deviceId, second.deviceId);
      final saved = await c.pairings.load();
      expect(saved.first.toJson(), first.toJson());
      expect(saved.last.label, 'NEW-B');
    });

    testWidgets('手机的会话副标题、抽屉、工作区菜单和电脑列表使用同一主机名', (tester) async {
      await c.restore();
      c.current = _session('test', '/repo');
      await tester.pumpWidget(MaterialApp(home: HomePage(c)));
      expect(find.text('STUDIO-PC · repo'), findsOneWidget);
      tester.state<ScaffoldState>(find.byType(Scaffold).first).openDrawer();
      await tester.pumpAndSettle();
      expect(find.text('STUDIO-PC'), findsOneWidget);
      tester.state<ScaffoldState>(find.byType(Scaffold).first).closeDrawer();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('会话与工作区'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('STUDIO-PC'));
      await tester.pumpAndSettle();
      expect(find.text('电脑管理'), findsOneWidget);
      expect(find.text('STUDIO-PC'), findsOneWidget);
      expect(find.text('SECOND-PC'), findsOneWidget);
      expect(find.text('工作电脑'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  test('前台恢复先校验连接并重新获取当前会话快照', () async {
    final gateway = _FakeGateway()
      ..immediateFollowResults['session-resume'] = _followResult('恢复后的目标');
    final controller = AppController(gateway: gateway)
      ..active = const Pairing(
        deviceId: 'pc-resume',
        name: '开发电脑',
        platform: 'win32',
        relayHttp: 'https://relay.example.com',
        relayUrl: 'wss://relay.example.com/ws',
        token: 'resume-token',
        e2eePrivateKey: 'phone-private',
        e2eePublicKey: 'phone-public',
        bridgePublicKey: 'bridge-public',
      )
      ..current = _session('session-resume', '/repo');
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.resumeFromBackground();

    expect(
      gateway.commandActions,
      containsAllInOrder([
        'ping',
        'session.list',
        'activity.list',
        'session.follow',
      ]),
    );
    expect(controller.goal?['objective'], '恢复后的目标');
  });

  test('直连失败只提示局域网通道', () async {
    final g = _ResumeGateway();
    final c = AppController(gateway: g, push: _FakePushService())
      ..active = const Pairing(
        deviceId: 'local',
        name: '电脑',
        platform: 'win32',
        relayHttp: 'https://192.168.1.2',
        relayUrl: 'wss://192.168.1.2/ws',
        token: 'test',
        lanPin: 'test',
      );
    g.controller.add({'type': 'disconnected'});
    await Future<void>.delayed(Duration.zero);
    expect(c.connectionProblem, '局域网直连已断开');
    c.dispose();
    await g.disposeFake();
  });
  testWidgets('断网只弹一次，手动重试恢复草稿和目标，电脑离线可收起并自动重试', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final gateway = _ResumeGateway()
      ..immediateFollowResults['session-resume'] = _followResult('重连目标');
    final c = AppController(gateway: gateway, push: _FakePushService())
      ..active = const Pairing(
        deviceId: 'pc-resume',
        name: '测试电脑',
        platform: 'win32',
        relayHttp: 'https://relay.example.com',
        relayUrl: 'wss://relay.example.com/ws',
        token: 'test',
        e2eePrivateKey: 'phone-private',
        e2eePublicKey: 'phone-public',
        bridgePublicKey: 'bridge-public',
        expiresAt: '2099-01-01T00:00:00.000Z',
      )
      ..current = _session('session-resume', '/repo');
    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: c,
          builder: (_, child) => HomePage(c),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField).first, '断网时的草稿');
    gateway.isConnected = false;
    gateway.controller.add({'type': 'disconnected'});
    gateway.controller.add({'type': 'disconnected'});
    await tester.pumpAndSettle();
    expect(find.text('立即重试'), findsOneWidget);
    expect(find.text('未能通过中继连接电脑'), findsWidgets);
    expect(find.textContaining('已连接中继'), findsOneWidget);
    await tester.tap(find.text('立即重试'));
    await tester.pumpAndSettle();
    expect(gateway.connectCount, 1);
    expect(c.connectionProblem, isNull);
    expect(c.goal?['objective'], '重连目标');
    expect(find.text('断网时的草稿'), findsOneWidget);
    gateway.controller.add({'type': 'bridge.status', 'acp': 'offline'});
    gateway.controller.add({'type': 'disconnected'});
    await tester.pumpAndSettle();
    expect(find.text('电脑端已离线'), findsWidgets);
    expect(c.connected, isFalse);
    await tester.tap(find.text('稍后再试'));
    await tester.pump();
    expect(find.text('立即重试'), findsNothing);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(gateway.connectCount, 2);
    expect(c.connected, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    await gateway.disposeFake();
  });

  test('前台恢复发现假在线连接失效时关闭旧通道并完整重连', () async {
    final gateway = _ResumeGateway()
      ..failNextPing = true
      ..immediateFollowResults['session-resume'] = _followResult('重连后的目标');
    final controller = AppController(gateway: gateway)
      ..active = const Pairing(
        deviceId: 'pc-resume',
        name: '开发电脑',
        platform: 'win32',
        relayHttp: 'https://relay.example.com',
        relayUrl: 'wss://relay.example.com/ws',
        token: 'resume-token',
        e2eePrivateKey: 'phone-private',
        e2eePublicKey: 'phone-public',
        bridgePublicKey: 'bridge-public',
        expiresAt: '2099-01-01T00:00:00.000Z',
      )
      ..current = _session('session-resume', '/repo');
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.resumeFromBackground();

    expect(gateway.closeCount, 1);
    expect(gateway.connectCount, 1);
    expect(controller.connected, isTrue);
    expect(controller.goal?['objective'], '重连后的目标');
  });

  test('提示响应前断线时前台恢复使用同一 promptId 安全重试', () async {
    final gateway = _RetryPromptGateway()
      ..immediateFollowResults['session-retry'] = _followResult('恢复目标');
    final controller = AppController(gateway: gateway)
      ..active = const Pairing(
        deviceId: 'pc-retry',
        name: '开发电脑',
        platform: 'win32',
        relayHttp: 'https://relay.example.com',
        relayUrl: 'wss://relay.example.com/ws',
        token: 'retry-token',
        e2eePrivateKey: 'phone-private',
        e2eePublicKey: 'phone-public',
        bridgePublicKey: 'bridge-public',
        expiresAt: '2099-01-01T00:00:00.000Z',
      )
      ..current = _session('session-retry', '/repo');
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.sendPrompt('只执行一次');
    await Future<void>.delayed(Duration.zero);
    expect(controller.pendingPromptCount, 1);
    expect(gateway.promptPayloads, hasLength(1));

    await controller.resumeFromBackground();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(gateway.promptPayloads, hasLength(2));
    expect(
      gateway.promptPayloads[1]['promptId'],
      gateway.promptPayloads[0]['promptId'],
    );
    expect(controller.pendingPromptCount, 0);
  });

  test('离线取消配对持久保存 token，并在下次启动自动完成吊销', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    const pairing = Pairing(
      deviceId: 'pc-revoke',
      name: '待删除电脑',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'revoke-later-token',
      e2eePrivateKey: 'phone-private',
      e2eePublicKey: 'phone-public',
      bridgePublicKey: 'bridge-public',
    );
    final offline = _RevocationGateway()
      ..revokeError = GatewayError('network', 'Relay 暂时不可达');
    final first = AppController(gateway: offline, storage: storage)
      ..devices = const [pairing]
      ..active = pairing;

    await first.unpair(pairing);

    expect(first.devices, isEmpty);
    final pendingStore = PairingStore(storage);
    expect(
      (await pendingStore.loadPendingRevocations()).single.token,
      'revoke-later-token',
    );
    first.dispose();
    await offline.disposeFake();

    final online = _RevocationGateway();
    final second = AppController(gateway: online, storage: storage);
    addTearDown(() async {
      second.dispose();
      await online.disposeFake();
    });
    await second.restore();
    await online.revokeCalled.future.timeout(const Duration(seconds: 1));
    for (var attempt = 0; attempt < 20; attempt++) {
      if ((await pendingStore.loadPendingRevocations()).isEmpty) break;
      await Future<void>.delayed(Duration.zero);
    }

    expect(online.revokedTokens, ['revoke-later-token']);
    expect(await pendingStore.loadPendingRevocations(), isEmpty);
  });

  test('Relay 已认为 token 失效时取消配对不会留下重试凭据', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    const pairing = Pairing(
      deviceId: 'pc-expired',
      name: '过期电脑',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'expired-token',
      e2eePrivateKey: 'phone-private',
      e2eePublicKey: 'phone-public',
      bridgePublicKey: 'bridge-public',
    );
    final gateway = _RevocationGateway()
      ..revokeError = GatewayError('unauthorized', 'token 已过期');
    final controller = AppController(gateway: gateway, storage: storage)
      ..devices = const [pairing]
      ..active = pairing;
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.unpair(pairing);

    expect(await PairingStore(storage).loadPendingRevocations(), isEmpty);
  });

  test('锁定恢复一次性清空全部配对，不切回剩余设备且逐台吊销 token', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    const first = Pairing(
      deviceId: 'pc-lock-a',
      name: '电脑 A',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'lock-token-a',
      e2eePrivateKey: 'phone-private-a',
      e2eePublicKey: 'phone-public-a',
      bridgePublicKey: 'bridge-public-a',
    );
    const second = Pairing(
      deviceId: 'pc-lock-b',
      name: '电脑 B',
      platform: 'darwin',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'lock-token-b',
      e2eePrivateKey: 'phone-private-b',
      e2eePublicKey: 'phone-public-b',
      bridgePublicKey: 'bridge-public-b',
    );
    final store = PairingStore(storage);
    await store.save(const [first, second]);
    await store.setActive(first.deviceId);
    final gateway = _RevocationGateway();
    final controller = AppController(gateway: gateway, storage: storage)
      ..devices = const [first, second]
      ..active = first;
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.clearPairingsForLockedRecovery();

    expect(controller.devices, isEmpty);
    expect(controller.active, isNull);
    expect(gateway.revokedTokens.toSet(), {'lock-token-a', 'lock-token-b'});
    expect(gateway.closed, isTrue);
    expect(controller.status, '已取消配对');
    expect(await store.load(), isEmpty);
    expect(await store.activeDeviceId(), isNull);
    expect(await store.loadPendingRevocations(), isEmpty);
  });

  test('锁定恢复离线时仍清空本机配对，并为每台电脑保留待吊销凭据', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    const first = Pairing(
      deviceId: 'pc-offline-a',
      name: '离线电脑 A',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'offline-token-a',
      e2eePrivateKey: 'phone-private-a',
      e2eePublicKey: 'phone-public-a',
      bridgePublicKey: 'bridge-public-a',
    );
    const second = Pairing(
      deviceId: 'pc-offline-b',
      name: '离线电脑 B',
      platform: 'linux',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'offline-token-b',
      e2eePrivateKey: 'phone-private-b',
      e2eePublicKey: 'phone-public-b',
      bridgePublicKey: 'bridge-public-b',
    );
    final store = PairingStore(storage);
    await store.save(const [first, second]);
    await store.setActive(first.deviceId);
    final gateway = _RevocationGateway()
      ..revokeError = GatewayError('network', 'Relay 暂时不可达');
    final controller = AppController(gateway: gateway, storage: storage)
      ..devices = const [first, second]
      ..active = first;
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.clearPairingsForLockedRecovery();

    expect(controller.devices, isEmpty);
    expect(controller.active, isNull);
    expect(gateway.closed, isTrue);
    final pending = await store.loadPendingRevocations();
    expect(pending.map((item) => item.token).toSet(), {
      'offline-token-a',
      'offline-token-b',
    });
    expect(await store.load(), isEmpty);
    expect(await store.activeDeviceId(), isNull);
  });

  test('同一台电脑的直连与中继分别保存、切换和注销，直连不注册推送', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    const relay = Pairing(
      deviceId: 'same-pc',
      name: '同一台电脑',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'relay-token',
      e2eePrivateKey: 'private',
      e2eePublicKey: 'public',
      bridgePublicKey: _verifiedBridgeKey,
      expiresAt: '2099-01-01T00:00:00.000Z',
    );
    final gateway = _RePairGateway();
    final controller = AppController(gateway: gateway, storage: storage)
      ..devices = const [relay]
      ..active = relay;
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });
    final pin = 'b' * 64;
    await controller.pair(
      'a' * 32,
      relayHttp: 'https://192.168.8.10:49732',
      relayUrl: 'wss://192.168.8.10:49732/ws',
      expectedBridgePublicKey: _verifiedBridgeKey,
      lanPin: pin,
    );
    expect(gateway.revokedTokens, isEmpty);
    expect(controller.active?.deviceId, 'lan:same-pc');
    final saved = await PairingStore(storage).load();
    expect(saved, hasLength(2));
    final direct = saved.singleWhere((p) => p.isLan);
    expect(direct.lanPin, pin);
    expect(pushRegistrationPairings(saved).single.token, 'relay-token');
    await controller.switchDevice(relay);
    await controller.switchDevice(direct);
    expect(gateway.connectionPins, [pin, '', pin]);
    await controller.unpair(direct);
    expect(gateway.revocationPins, [pin]);
    expect(gateway.revokedTokens, ['new-token']);
    expect((await PairingStore(storage).load()).single.token, 'relay-token');
  });

  test('重新配对同一电脑时先吊销被替换的旧设备 token', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    const old = Pairing(
      deviceId: 'same-pc',
      name: '同一台电脑',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'old-token',
      e2eePrivateKey: 'old-phone-private',
      e2eePublicKey: 'old-phone-public',
      bridgePublicKey: 'old-bridge-public',
    );
    final gateway = _RePairGateway();
    final controller = AppController(gateway: gateway, storage: storage)
      ..devices = const [old]
      ..active = old;
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.pair(
      'new-code',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      expectedBridgePublicKey: _verifiedBridgeKey,
    );

    expect(gateway.revokedTokens, ['old-token']);
    expect(controller.devices, hasLength(1));
    expect(controller.active?.token, 'new-token');
    expect((await PairingStore(storage).load()).single.token, 'new-token');
  });

  test('扫码配对新电脑前清空旧电脑会话且不跟随旧 sessionId', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const storage = FlutterSecureStorage();
    const old = Pairing(
      deviceId: 'pc-old',
      name: '旧电脑',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'old-token',
      e2eePrivateKey: 'old-phone-private',
      e2eePublicKey: 'old-phone-public',
      bridgePublicKey: 'old-bridge-public',
    );
    final gateway = _NewPairingGateway();
    final controller = AppController(gateway: gateway, storage: storage)
      ..devices = const [old]
      ..active = old
      ..current = _session('same-id-on-two-computers', '/old/repo')
      ..messages = const [
        ChatItem(id: 'old-message', role: MessageRole.assistant, text: '旧电脑内容'),
      ]
      ..goal = {'objective': '旧电脑目标', 'status': 'active'};
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.pair(
      'new-pc-code',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      expectedBridgePublicKey: _verifiedBridgeKey,
    );

    expect(controller.active?.deviceId, 'pc-new');
    expect(controller.current, isNull);
    expect(controller.messages, isEmpty);
    expect(controller.goal, isNull);
    expect(gateway.commandActions, isNot(contains('session.follow')));
  });

  testWidgets('Home 电脑菜单可打开应用内新增电脑扫码页', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway);
    const pairing = Pairing(
      deviceId: 'pc-a',
      name: '电脑 A',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'token-a',
    );
    controller.devices = const [pairing];
    controller.active = pairing;

    await tester.pumpWidget(MaterialApp(home: HomePage(controller)));
    await tester.tap(find.byTooltip('会话与工作区'));
    await tester.pumpAndSettle();
    expect(find.text('pc-a'), findsNothing);
    await tester.tap(find.text('电脑 A'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('配对新电脑'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('配对新电脑'));
    await tester.pumpAndSettle();

    expect(find.text('添加另一台电脑'), findsOneWidget);
    expect(find.text('扫描电脑上的配对二维码'), findsOneWidget);
    expect(find.text('已配对的电脑'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('外部配对深链只预填确认页且不会自动替换当前电脑', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway);
    const pairing = Pairing(
      deviceId: 'pc-a',
      name: '电脑 A',
      platform: 'win32',
      relayHttp: 'https://old-relay.example.com',
      relayUrl: 'wss://old-relay.example.com/ws',
      token: 'token-a',
    );
    controller.devices = const [pairing];
    controller.active = pairing;

    await tester.pumpWidget(
      MaterialApp(
        home: PairPage(
          controller,
          addOnly: true,
          initialLink:
              'dsh-remote://pair?code=ABC123&relay=https%3A%2F%2Frelay.example.com&ws=wss%3A%2F%2Frelay.example.com%2Fws&key=$_verifiedBridgeKey',
        ),
      ),
    );
    await tester.pump();

    final pairingField = tester.widget<TextField>(find.byType(TextField).first);
    expect(pairingField.controller?.text, 'ABC123');
    expect(find.text('连接电脑'), findsOneWidget);
    expect(controller.active, pairing);
    expect(controller.busy, isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('$platform 首次连接展示插件安装步骤、本机配对页及失效处理', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 640);
      addTearDown(tester.view.reset);
      final gateway = _FakeGateway();
      final c = AppController(gateway: gateway);
      addTearDown(() async {
        c.dispose();
        await gateway.disposeFake();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: platform),
          home: PairPage(c),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('扫描电脑上的配对二维码').hitTestable(), findsOneWidget);
      await tester.tap(find.text('如何安装电脑插件'));
      await tester.pumpAndSettle();
      expect(find.textContaining('「添加插件」'), findsOneWidget);
      expect(find.textContaining('.tgz 安装包的完整路径'), findsOneWidget);
      expect(find.text('启用「DSH 远程连接」'), findsOneWidget);
      expect(find.text('@dsh-remote/bridge'), findsOneWidget);
      expect(find.text('http://127.0.0.1:49731/'), findsOneWidget);
      await tester.ensureVisible(find.text('找不到二维码？'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('找不到二维码？'));
      await tester.pumpAndSettle();
      expect(find.textContaining('刷新配对码'), findsOneWidget);
      if (defaultRelayHttp.isEmpty || defaultRelayWs.isEmpty) {
        expect(find.textContaining('无需中继'), findsOneWidget);
        Navigator.pop(tester.element(find.text('开始扫码')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('手动配对'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('自托管 / 开发者设置'),
          120,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('仅输入配对码时'), findsOneWidget);
      }
      expect(gateway.commandActions, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('推进目标显示本轮耗时，收起和停止当前轮次均不会更改目标', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.reset);
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('s', '/test')
      ..nativeGoals = true
      ..desktopSession = true
      ..turnRunning = true
      ..turnStartedAt = DateTime.now().millisecondsSinceEpoch - 125000
      ..goal = {
        'id': 'a',
        'revision': 1,
        'status': 'active',
        'activation': 'armed',
        'objective': '核对示例清单。' * 38,
        'roundsStarted': 2,
        'maxGoalRounds': 12,
      };
    addTearDown(() async {
      c.dispose();
      await gateway.disposeFake();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: c,
            builder: (_, _) => ChatView(c),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('正在推进目标'), findsOneWidget);
    expect(find.textContaining('本轮 2分'), findsOneWidget);
    expect(find.text('2 / 12 轮'), findsOneWidget);
    await tester.tap(find.byTooltip('收起目标'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('暂停目标'), findsNothing);
    expect(find.text('正在推进目标'), findsOneWidget);
    await tester.tap(find.byTooltip('展开目标'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('停止任务'));
    await tester.pumpAndSettle();
    expect(
      gateway.commandActions.where((action) => action == 'session.cancel'),
      hasLength(1),
    );
    expect(gateway.goalPayloads, isEmpty);
    await tester.enterText(find.byType(TextField), '跟进草稿');
    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    await tester.pumpAndSettle();
    expect(find.byTooltip('目标详情'), findsOneWidget);
    expect(find.byTooltip('发送方式'), findsOneWidget);
    expect(find.byTooltip('发送'), findsOneWidget);
    expect(find.byTooltip('停止任务'), findsOneWidget);
    expect(find.byKey(const ValueKey('stop-square')), findsNothing);
    expect(gateway.promptPayloads, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('待继续和旧版附加目标不冒充自动推进，清除确认期间换会话不会串改', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 690);
    addTearDown(tester.view.reset);
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('a', '/test')
      ..turnRunning = true
      ..nativeGoals = true
      ..goal = {
        'id': 'g1',
        'revision': 3,
        'objective': '测试',
        'status': 'active',
        'activation': 'disarmed',
      };
    addTearDown(() async {
      c.dispose();
      await gateway.disposeFake();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: c,
            builder: (_, _) => ChatView(c),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('待继续的目标'), findsOneWidget);
    expect(find.text('正在推进目标'), findsNothing);
    expect(find.textContaining('本轮 '), findsNothing);
    await tester.tap(find.byTooltip('清除目标'));
    await tester.pumpAndSettle();
    c.current = _session('b', '/test');
    c.notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(find.text('清除'));
    await tester.pumpAndSettle();
    expect(gateway.goalPayloads, isEmpty);
    c.nativeGoals = false;
    c.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('随消息附加的目标'), findsOneWidget);
    expect(find.byTooltip('恢复目标'), findsNothing);
    expect(find.byTooltip('暂停目标'), findsNothing);
    expect(find.text('完成'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('原生目标显示真实状态并携带版本暂停恢复和清除', (tester) async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('s', '/repo/a')
      ..desktopSession = true
      ..nativeGoals = true
      ..goal = {
        'objective': '目标',
        'id': 'g',
        'revision': 1,
        'status': 'active',
        'activation': 'armed',
      };
    addTearDown(() async {
      c.dispose();
      await gateway.disposeFake();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: c,
            builder: (_, child) => ChatView(c),
          ),
        ),
      ),
    );
    expect(find.text('进行中的目标'), findsOneWidget);
    await tester.tap(find.byTooltip('暂停目标'));
    await tester.pumpAndSettle();
    expect(find.text('已暂停的目标'), findsOneWidget);
    expect(gateway.goalPayloads.single['ref'], {'id': 'g', 'revision': 1});
    await tester.tap(find.byTooltip('恢复目标'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('清除目标'));
    await tester.pumpAndSettle();
    expect(gateway.goalPayloads.length, 2);
    await tester.tap(find.text('清除'));
    await tester.pumpAndSettle();
    expect(c.goal, isNull);
    expect(gateway.goalPayloads.map((v) => v['operation']), [
      'pause',
      'resume',
      'clear',
    ]);
  });

  testWidgets('审批接管输入区，记住选项只用上游提供的 ID，回答后恢复草稿', (tester) async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('s', '/repo/a');
    addTearDown(() async {
      c.dispose();
      await gateway.disposeFake();
    });
    Widget page() => MaterialApp(
      home: Scaffold(
        body: ListenableBuilder(
          listenable: c,
          builder: (_, child) => ChatView(c),
        ),
      ),
    );
    await tester.pumpWidget(page());
    await tester.enterText(find.byType(TextField), '用户未发送的草稿');
    c.interactions['e'] = PendingInteraction(
      eventId: 'e',
      event: 'approval/request',
      request: {
        'title': '执行工具',
        'options': [
          for (final kind in [
            'allow_once',
            'reject_once',
            'allow_always',
            'reject_always',
          ])
            {'optionId': 'id-$kind', 'kind': kind, 'name': kind},
        ],
      },
    );
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('记住我的选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('allow_always'));
    await tester.pumpAndSettle();
    expect(gateway.eventAnswerPayloads.single['optionId'], 'id-allow_always');
    expect(find.text('用户未发送的草稿'), findsOneWidget);
  });

  for (final approve in [false, true]) {
    testWidgets('普通审批并排，只有点中的${approve ? '允许' : '拒绝'}按钮显示提交进度', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final gateway = _FakeGateway()
        ..eventAnswerCompleter = Completer<dynamic>();
      final c = AppController(gateway: gateway)
        ..current = _session('s', '/repo');
      addTearDown(() async {
        c.dispose();
        await gateway.disposeFake();
      });
      c.interactions['a'] = const PendingInteraction(
        eventId: 'a',
        event: 'approval/request',
        request: {
          'title': '允许运行测试？',
          'options': [
            {'kind': 'allow_once', 'optionId': 'yes', 'name': '允许一次'},
            {'kind': 'reject_once', 'optionId': 'no', 'name': '拒绝'},
          ],
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: c,
              builder: (_, _) => ChatView(c),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final yes = tester.getRect(find.widgetWithText(FilledButton, '允许一次'));
      final no = tester.getRect(find.widgetWithText(OutlinedButton, '拒绝'));
      expect(yes.width, no.width);
      expect(yes.center.dy, no.center.dy);
      expect(no.right, lessThan(yes.left));
      final button = find.text(approve ? '允许一次' : '拒绝');
      final untouched = find.text(approve ? '拒绝' : '允许一次');
      final gesture = await tester.startGesture(tester.getCenter(button));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.getTopLeft(button).dy, greaterThan(yes.top));
      await gesture.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('提交中…'), findsOneWidget);
      expect(untouched, findsOneWidget);
      expect(
        tester.getCenter(find.text('提交中…')).dx,
        closeTo((approve ? yes : no).center.dx + 12, 1),
      );
      await tester.tap(untouched);
      expect(
        gateway.eventAnswerPayloads.single['optionId'],
        approve ? 'yes' : 'no',
      );
      gateway.eventAnswerCompleter!.complete(<String, dynamic>{});
      await tester.pumpAndSettle();
      expect(find.text('提交中…'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('对话、问题卡与展开表单使用同一左右边线，键盘出现后仍可编辑', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)..current = _session('s', '/repo');
    addTearDown(() async {
      c.dispose();
      await gateway.disposeFake();
    });
    Widget page() => MaterialApp(home: Scaffold(body: ChatView(c)));
    Rect bounds(String key) => tester.getRect(find.byKey(ValueKey(key)));
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    final composer = bounds('composer-surface');
    c.interactions['form'] = const PendingInteraction(
      eventId: 'form',
      event: 'elicitation/request',
      request: {
        'title': '补充回答',
        'native': true,
        'schema': {
          'properties': {
            'q': {'type': 'question', 'title': '补充意见'},
          },
        },
      },
    );
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    final card = bounds('request-card');
    expect(card.left, composer.left);
    expect(card.right, composer.right);
    await tester.tap(find.text('回答'));
    await tester.pumpAndSettle();
    final sheet = bounds('request-sheet');
    expect(sheet.left, card.left);
    expect(sheet.right, card.right);
    expect(sheet.bottom, card.bottom);
    addTearDown(tester.view.resetViewInsets);
    tester.view.viewInsets = FakeViewPadding(
      bottom: 350 * tester.view.devicePixelRatio,
    );
    await tester.pumpAndSettle();
    expect(bounds('request-sheet').bottom, lessThanOrEqualTo(410));
    await tester.enterText(find.byType(TextFormField), '保持对齐');
    await tester.pumpAndSettle();
    expect(find.text('保持对齐'), findsOneWidget);
    expect(gateway.eventAnswerPayloads, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('缺少服务端审批选项时不伪造允许或拒绝操作', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway);
    controller.current = _session('session-a', '/repo/a');
    controller.interactions['approval-a'] = const PendingInteraction(
      eventId: 'approval-a',
      event: 'approval/request',
      request: {'title': '执行命令'},
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ChatView(controller))),
    );

    expect(find.text('执行命令'), findsOneWidget);
    expect(find.text('此审批未提供可验证的选项，请回到电脑端处理。'), findsOneWidget);
    expect(find.text('允许一次'), findsNothing);
    expect(find.text('拒绝'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('竖屏高权限命令显示完整命令，长理由在详情中，两个操作等宽纵排', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = AppController(gateway: _FakeGateway())
      ..current = _session('session-a', '/repo/a');
    const reason =
        '允许本次操作使用 danger-full-access 权限：To request your approval for running the exact command Write-Output QA311ONCE_OK with escalated sandbox permissions, as requested.';
    controller.interactions['demo'] = const PendingInteraction(
      eventId: 'demo',
      event: 'approval/request',
      request: {
        'title': reason,
        'description': 'pwsh',
        'subject': {
          'type': 'command',
          'command': 'Write-Output QA311ONCE_OK',
          'cwd': r'D:\demo\sample',
        },
        'options': [
          {'kind': 'reject_once', 'name': '拒绝', 'optionId': 'no'},
          {'kind': 'allow_once', 'name': '允许一次', 'optionId': 'yes'},
        ],
      },
    );
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ChatView(controller))),
    );
    await tester.pumpAndSettle();
    expect(find.text('允许在沙箱外运行命令？'), findsOneWidget);
    expect(find.text('此命令将获得完全访问权限'), findsOneWidget);
    expect(find.textContaining('danger-full-access'), findsNothing);
    expect(find.text('Write-Output QA311ONCE_OK'), findsOneWidget);
    expect(find.textContaining('To request your approval'), findsNothing);
    final allow = tester.getRect(find.widgetWithText(FilledButton, '允许一次'));
    final reject = tester.getRect(find.widgetWithText(OutlinedButton, '拒绝'));
    expect(allow.width, equals(reject.width));
    expect(allow.width, greaterThan(260));
    expect(allow.bottom, lessThan(reject.top));
    expect(reject.bottom, lessThanOrEqualTo(720));
    await tester.tap(find.byTooltip('审批详情'));
    await tester.pumpAndSettle();
    expect(find.textContaining(reason), findsOneWidget);
    expect(find.text('工作目录'), findsOneWidget);
    expect(find.text('执行工具'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('长命令和大字号可独立滚动，审批操作保持可见', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = AppController(gateway: _FakeGateway())
      ..current = _session('session-a', '/repo/a');
    final command = List.filled(18, 'Write-Output test').join('\n');
    controller.interactions['long'] = PendingInteraction(
      eventId: 'long',
      event: 'approval/request',
      request: {
        'title': '允许本次操作使用 danger-full-access 权限',
        'subject': {'type': 'command', 'command': command, 'cwd': '/repo/a'},
        'options': [
          {'kind': 'allow_once', 'name': '允许一次', 'optionId': 'yes'},
          {'kind': 'reject_once', 'name': '拒绝', 'optionId': 'no'},
        ],
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(1.6),
          ),
          child: Scaffold(body: ChatView(controller)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final allow = find.text('允许一次');
    final reject = find.text('拒绝');
    final start = tester.getCenter(allow);
    expect(tester.getBottomLeft(reject).dy, lessThan(640));
    final top = tester.getTopLeft(find.text(command)).dy;
    await tester.drag(find.text('此命令将获得完全访问权限'), const Offset(0, -155));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text(command)).dy, lessThan(top));
    expect(tester.getCenter(allow), start);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ACP v2 审批完整展示命令上下文和自定义选项', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a');
    controller.interactions['approval-v2'] = const PendingInteraction(
      eventId: 'approval-v2',
      event: 'approval/request',
      request: {
        'title': '运行发布测试？',
        'description': '该命令将运行完整发布门禁。',
        'subject': {
          'type': 'command',
          'command': 'npm run verify -- --full',
          'cwd': r'D:\repo',
        },
        'options': [
          {'optionId': 'allow-once', 'name': '仅本次允许', 'kind': 'allow_once'},
          {'optionId': '_inspect', 'name': '先查看配置', 'kind': '_inspect'},
        ],
      },
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ChatView(controller))),
    );
    expect(find.text('运行发布测试？'), findsOneWidget);
    expect(find.text('该命令将运行完整发布门禁。'), findsOneWidget);
    expect(find.textContaining('npm run verify -- --full'), findsOneWidget);
    expect(find.textContaining(r'D:\repo'), findsOneWidget);
    expect(find.text('仅本次允许'), findsOneWidget);
    expect(find.text('先查看配置'), findsOneWidget);

    await tester.tap(find.text('先查看配置'));
    await tester.pump();
    expect(gateway.eventAnswerPayloads.single['optionId'], '_inspect');

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  test('审批中的 tool_call subject 先进入工具时间线', () async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a');
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    gateway.controller.add({
      'type': 'event',
      'sessionId': 'session-a',
      'event': {
        'type': 'waterfall',
        'event': 'approval/request',
        'eventId': 'approval-tool',
        'request': {
          'title': '允许修改文件？',
          'subject': {
            'type': 'tool_call',
            'toolCall': {
              'toolCallId': 'tool-edit',
              'title': '修改配置文件',
              'kind': 'edit',
              'status': 'pending',
              'locations': [
                {'path': '/repo/config.json', 'line': 7},
              ],
            },
          },
          'options': [
            {'optionId': 'allow-once', 'kind': 'allow_once'},
          ],
        },
      },
    });
    await Future<void>.delayed(Duration.zero);

    final tool = controller.messages.singleWhere(
      (item) => item.id == 'acp-tool-tool-edit',
    );
    expect(tool.text, contains('修改配置文件'));
    expect(tool.text, contains('/repo/config.json:7'));
    expect(controller.interactions, contains('approval-tool'));
  });

  testWidgets('原生自填替代单选，多选和补充文字、独立输入共同回传', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('source', '/repo/a');
    await tester.binding.setSurfaceSize(const Size(420, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    controller.interactions['batch'] = const PendingInteraction(
      eventId: 'batch',
      event: 'elicitation/request',
      request: {
        'native': true,
        'title': '选择方向',
        'schema': {
          'required': ['q0', 'q1', 'q2'],
          'properties': {
            'q0': {
              'type': 'question',
              'title': '选择方向',
              'choices': [
                {'value': '原方案'},
              ],
            },
            'q1': {
              'type': 'question',
              'title': '验证范围',
              'multiple': true,
              'choices': [
                {'value': '界面'},
                {'value': '连接'},
              ],
            },
            'q2': {'type': 'question', 'title': '补充意见', 'choices': []},
          },
        },
      },
    );
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ChatView(controller))),
    );
    await tester.tap(find.text('回答'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('原方案'));
    await tester.enterText(find.byType(TextFormField).at(0), '新方案');
    await tester.tap(find.text('界面'));
    await tester.tap(find.text('连接'));
    await tester.enterText(find.byType(TextFormField).at(1), '测试');
    await tester.enterText(find.byType(TextFormField).at(2), '竖屏');
    await tester.tap(find.byTooltip('返回').last);
    await tester.pumpAndSettle();
    expect(gateway.eventAnswerPayloads, isEmpty);
    await tester.tap(find.text('回答'));
    await tester.pumpAndSettle();
    expect(find.text('新方案'), findsOneWidget);
    expect(find.text('竖屏'), findsOneWidget);
    await tester.tap(find.text('提交回答'));
    await tester.pumpAndSettle();
    expect(gateway.eventAnswerPayloads.single['content'], {
      'q0': {'selected': [], 'custom': '新方案'},
      'q1': {
        'selected': ['界面', '连接'],
        'custom': '测试',
      },
      'q2': {'selected': [], 'custom': '竖屏'},
    });
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('结构化问题卡片可填写单选、数字和开关后提交', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a');
    controller.interactions['question-a'] = const PendingInteraction(
      eventId: 'question-a',
      event: 'elicitation/request',
      request: {
        'title': '选择实现方向',
        'message': '请决定如何继续',
        'schema': {
          'type': 'object',
          'properties': {
            'strategy': {
              'type': 'string',
              'title': '策略',
              'choices': [
                {'value': 'safe', 'title': '保守'},
                {'value': 'broad', 'title': '全面'},
              ],
            },
            'retries': {'type': 'integer', 'title': '重试次数'},
            'includeTests': {
              'type': 'boolean',
              'title': '包含测试',
              'default': false,
            },
          },
          'required': ['strategy', 'retries'],
        },
      },
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ChatView(controller))),
    );
    expect(find.text('选择实现方向'), findsOneWidget);
    expect(find.text('明确拒绝'), findsOneWidget);
    expect(find.text('暂不回答'), findsOneWidget);

    await tester.tap(find.text('回答'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('策略 *'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保守').last);
    await tester.enterText(find.byType(TextFormField), '2');
    await tester.tap(find.byType(SwitchListTile));
    await tester.tap(find.text('提交回答'));
    await tester.pumpAndSettle();

    expect(gateway.eventAnswerPayloads.single, {
      'eventId': 'question-a',
      'action': 'accept',
      'content': {'strategy': 'safe', 'retries': 2, 'includeTests': true},
    });
    expect(controller.interactions, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  test('审批网络失败时保留卡片供重试，明确失效时才移除', () async {
    final gateway = _FakeGateway()
      ..eventAnswerError = GatewayError('network', '网络暂时不可用');
    final controller = AppController(gateway: gateway);
    const item = PendingInteraction(
      eventId: 'approval-a',
      event: 'approval/request',
      request: {
        'options': [
          {'optionId': 'allow-once', 'kind': 'allow_once', 'name': '允许一次'},
        ],
      },
    );
    controller.interactions[item.eventId] = item;

    await controller.answer(item, true, optionId: 'allow-once');
    expect(controller.interactions.containsKey(item.eventId), isTrue);

    gateway.eventAnswerError = GatewayError('permission-expired', '审批已失效');
    await controller.answer(item, true, optionId: 'allow-once');
    expect(controller.interactions.containsKey(item.eventId), isFalse);

    controller.dispose();
    await gateway.disposeFake();
  });

  test('同一审批连续点击只发送一次回答', () async {
    final gateway = _FakeGateway()..eventAnswerCompleter = Completer<dynamic>();
    final controller = AppController(gateway: gateway);
    const item = PendingInteraction(
      eventId: 'approval-a',
      event: 'approval/request',
      request: <String, dynamic>{},
    );
    controller.interactions[item.eventId] = item;

    final first = controller.answer(item, true, optionId: 'allow-once');
    final second = controller.answer(item, true, optionId: 'allow-once');
    await Future<void>.delayed(Duration.zero);

    expect(gateway.eventAnswerCount, 1);
    expect(controller.answeringInteractions, contains(item.eventId));

    gateway.eventAnswerCompleter!.complete({'answered': true});
    await Future.wait([first, second]);
    expect(controller.answeringInteractions, isEmpty);
    expect(controller.interactions, isEmpty);

    controller.dispose();
    await gateway.disposeFake();
  });

  test('结构化问题按 accept/decline/cancel 语义提交且避免重复点击', () async {
    final gateway = _FakeGateway()..eventAnswerCompleter = Completer<dynamic>();
    final controller = AppController(gateway: gateway);
    const item = PendingInteraction(
      eventId: 'question-a',
      event: 'elicitation/request',
      request: {
        'schema': {
          'type': 'object',
          'properties': {
            'strategy': {'type': 'string'},
          },
          'required': ['strategy'],
        },
      },
    );
    controller.interactions[item.eventId] = item;

    final first = controller.answerElicitation(
      item,
      action: 'accept',
      content: {'strategy': 'safe'},
    );
    final duplicate = controller.answerElicitation(item, action: 'decline');
    await Future<void>.delayed(Duration.zero);

    expect(gateway.eventAnswerCount, 1);
    expect(gateway.eventAnswerPayloads.single, {
      'eventId': 'question-a',
      'action': 'accept',
      'content': {'strategy': 'safe'},
    });
    gateway.eventAnswerCompleter!.complete({'answered': true});
    await Future.wait([first, duplicate]);
    expect(controller.interactions, isEmpty);

    controller.dispose();
    await gateway.disposeFake();
  });

  test('审批到达、取消和回答都会同步刷新任务活动状态', () async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a');
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    gateway.activityItems = [
      {'sessionId': 'session-a', 'status': 'waiting_approval'},
    ];
    gateway.controller.add({
      'type': 'event',
      'sessionId': 'session-a',
      'event': {
        'type': 'waterfall',
        'event': 'approval/request',
        'eventId': 'approval-a',
        'request': {
          'options': [
            {'optionId': 'allow-once', 'kind': 'allow_once'},
          ],
        },
      },
    });
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(controller.activeTaskCount, 1);

    gateway.activityItems = [
      {'sessionId': 'session-a', 'status': 'idle'},
    ];
    final interaction = controller.interactions['approval-a']!;
    await controller.answer(interaction, true, optionId: 'allow-once');
    await Future<void>.delayed(Duration.zero);
    expect(controller.activeTaskCount, 0);
    expect(
      gateway.commandActions.where((item) => item == 'activity.list').length,
      2,
    );

    gateway.controller.add({
      'type': 'event',
      'sessionId': 'session-a',
      'event': {
        'type': 'waterfall',
        'event': 'approval/request',
        'eventId': 'approval-b',
        'request': <String, dynamic>{},
      },
    });
    await Future<void>.delayed(Duration.zero);
    gateway.controller.add({
      'type': 'event',
      'sessionId': 'session-a',
      'event': {'type': 'cancel', 'eventId': 'approval-b'},
    });
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(controller.interactions.containsKey('approval-b'), isFalse);
    expect(
      gateway.commandActions.where((item) => item == 'activity.list').length,
      4,
    );
  });

  test('连接旧电脑期间切换设备时最终只保留新电脑', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final gateway = _SwitchingGateway();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });
    const first = Pairing(
      deviceId: 'pc-a',
      name: '电脑 A',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'token-a',
      e2eePrivateKey: 'phone-private-a',
      e2eePublicKey: 'phone-public-a',
      bridgePublicKey: 'bridge-public',
      expiresAt: '2099-01-01T00:00:00.000Z',
    );
    const second = Pairing(
      deviceId: 'pc-b',
      name: '电脑 B',
      platform: 'darwin',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'token-b',
      e2eePrivateKey: 'phone-private-b',
      e2eePublicKey: 'phone-public-b',
      bridgePublicKey: 'bridge-public',
      expiresAt: '2099-01-01T00:00:00.000Z',
    );
    controller.devices = const [first, second];
    controller.active = first;

    unawaited(controller.connect());
    await gateway.firstStarted.future;
    await controller.switchDevice(second);

    expect(gateway.secondStarted.isCompleted, isTrue);
    expect(gateway.tokens, ['token-a', 'token-b']);
    expect(controller.active?.deviceId, 'pc-b');
    expect(controller.status, contains('已连接'));
  });

  test('点击其他电脑的推送会等待切换完成再打开目标会话', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final gateway = _PushGateway();
    final push = _FakePushService();
    final controller = AppController(gateway: gateway, push: push);
    const first = Pairing(
      deviceId: 'pc-a',
      name: '电脑 A',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'token-a',
      e2eePrivateKey: 'phone-private-a',
      bridgePublicKey: 'bridge-public',
      expiresAt: '2099-01-01T00:00:00.000Z',
    );
    const second = Pairing(
      deviceId: 'pc-b',
      name: '电脑 B',
      platform: 'darwin',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'token-b',
      e2eePrivateKey: 'phone-private-b',
      bridgePublicKey: 'bridge-public',
      expiresAt: '2099-01-01T00:00:00.000Z',
    );
    controller.devices = const [first, second];
    controller.active = first;

    push.emit(const PushOpenTarget(deviceId: 'pc-b', sessionId: 'session-b'));
    await gateway.opened.future.timeout(const Duration(seconds: 2));
    await Future<void>.delayed(Duration.zero);

    expect(controller.active?.deviceId, 'pc-b');
    expect(gateway.connectedToken, 'token-b');
    expect(controller.current?.id, 'session-b');

    controller.dispose();
    await gateway.disposeFake();
  });

  test('手动配对拒绝明文或跨主机 Relay 地址', () async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.pair(
      'PAIRING-CODE',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://evil.example.com/ws',
      expectedBridgePublicKey: _verifiedBridgeKey,
    );
    expect(controller.active, isNull);
    expect(controller.status, '配对失败');
    expect(controller.errorMessage, contains('同一主机'));
  });

  test('新配对缺少 Bridge E2EE 公钥时拒绝保存明文会话', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final gateway = _LegacyPairingGateway();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.pair(
      'LEGACY-CODE',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      expectedBridgePublicKey: _verifiedBridgeKey,
    );
    expect(controller.active, isNull);
    expect(controller.devices, isEmpty);
    expect(controller.errorMessage, contains('加密身份'));
  });

  test('Relay 替换 Bridge 公钥时立即吊销新 token 且拒绝保存', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final gateway = _RePairGateway();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.pair(
      'PAIRING-CODE',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      expectedBridgePublicKey: _differentBridgeKey,
    );

    expect(controller.active, isNull);
    expect(controller.devices, isEmpty);
    expect(gateway.revokedTokens, ['new-token']);
    expect(controller.errorMessage, contains('加密身份校验失败'));
  });

  test('直接输入一次性配对码时采用 Relay 返回的 Bridge 加密身份', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final gateway = _RePairGateway();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.pair(
      'PAIRING-CODE',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      expectedBridgePublicKey: '',
    );

    expect(controller.active?.bridgePublicKey, _verifiedBridgeKey);
    expect(controller.devices, hasLength(1));
    expect(controller.errorMessage, isNull);
  });

  test('切换会话后忽略旧会话的实时输出、队列、Goal 与审批', () async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });
    controller.current = _session('session-b', '/repo/b');
    controller.queuedPrompts = [
      {'id': 'queue-b', 'text': '保留 B'},
    ];
    controller.goal = {'objective': '目标 B', 'status': 'active'};

    gateway.controller.add({
      'type': 'acp.update',
      'sessionId': 'session-a',
      'update': {
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': '来自 A'},
      },
    });
    gateway.controller.add({
      'type': 'queue.update',
      'sessionId': 'session-a',
      'running': true,
      'items': [
        {'id': 'queue-a', 'text': '来自 A'},
      ],
    });
    gateway.controller.add({
      'type': 'goal.update',
      'sessionId': 'session-a',
      'goal': {'objective': '目标 A', 'status': 'active'},
    });
    gateway.controller.add({
      'type': 'event',
      'sessionId': 'session-a',
      'event': {
        'type': 'waterfall',
        'event': 'approval/request',
        'eventId': 'approval-a',
        'request': <String, dynamic>{},
      },
    });
    await Future<void>.delayed(Duration.zero);

    expect(controller.messages, isEmpty);
    expect(controller.queuedPrompts.single['id'], 'queue-b');
    expect(controller.goal?['objective'], '目标 B');
    expect(controller.interactions, isEmpty);

    gateway.controller.add({
      'type': 'event',
      'sessionId': 'session-b',
      'event': {
        'type': 'waterfall',
        'event': 'approval/request',
        'eventId': 'approval-b',
        'request': <String, dynamic>{},
      },
    });
    await Future<void>.delayed(Duration.zero);
    expect(controller.interactions.keys, ['approval-b']);
  });

  test('较慢的旧会话 follow 不覆盖已经切换的新会话', () async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    final openingA = controller.openSession(_session('session-a', '/repo/a'));
    await Future<void>.delayed(Duration.zero);
    final openingB = controller.openSession(_session('session-b', '/repo/b'));
    await Future<void>.delayed(Duration.zero);

    gateway.follows['session-b']!.complete(_followResult('目标 B'));
    await openingB;
    gateway.follows['session-a']!.complete(_followResult('目标 A'));
    await openingA;

    expect(controller.current?.id, 'session-b');
    expect(controller.goal?['objective'], '目标 B');
  });

  test('follow 期间的补发与实时事件按序合并且相同 updateSeq 只应用一次', () async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });
    final session = _session('session-race', '/repo/race');
    controller.current = session;

    final opening = controller.openSession(session);
    await Future<void>.delayed(Duration.zero);
    gateway.controller.add({
      'type': 'acp.update',
      'sessionId': session.id,
      'updateSeq': 7,
      'update': {
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': '窗口内回复'},
      },
    });
    gateway.controller.add({
      'type': 'queue.update',
      'sessionId': session.id,
      'running': true,
      'items': <dynamic>[],
    });
    await Future<void>.delayed(Duration.zero);
    gateway.follows[session.id]!.complete({
      ..._followResult('恢复目标'),
      'queue': {'running': false, 'items': <dynamic>[]},
      'catchUpUpdates': [
        {
          'updateSeq': 7,
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': '窗口内回复'},
          },
        },
      ],
    });
    await opening;

    expect(
      controller.messages.where((item) => item.text == '窗口内回复'),
      hasLength(1),
    );
    expect(
      controller.turnRunning,
      isTrue,
      reason: '实时 Queue 状态不得被旧 follow 快照覆盖',
    );
  });

  test('语音封装为单声道 PCM WAV，转写只替换选区', () {
    final wave = encodeVoiceWave(Uint8List.fromList([1, 2, 3, 4, 5]));
    final header = ByteData.sublistView(wave);
    expect(ascii.decode(wave.take(4).toList()), 'RIFF');
    expect(header.getUint32(24, Endian.little), 16000);
    expect(header.getUint16(22, Endian.little), 1);
    expect(header.getUint32(40, Endian.little), 4);
    expect(wave.skip(44), [1, 2, 3, 4]);
    final draft = insertTranscript(
      const TextEditingValue(
        text: '前后文',
        selection: TextSelection(baseOffset: 1, extentOffset: 2),
      ),
      '识别',
    );
    expect(draft.text, '前识别文');
    expect(draft.selection.extentOffset, 3);
  });

  testWidgets('系统文件选择器触发锁屏后仅原会话恢复输入草稿', (tester) async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('one', '/repo/a');
    addTearDown(() async {
      c.dispose();
      await gateway.disposeFake();
    });
    Widget chat() => MaterialApp(home: Scaffold(body: ChatView(c)));
    await tester.pumpWidget(chat());
    await tester.enterText(find.byType(TextField).first, '附件说明');
    await tester.pumpWidget(const SizedBox.shrink());
    c.current = _session('two', '/repo/a');
    await tester.pumpWidget(chat());
    expect(find.text('附件说明'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    c.current = _session('one', '/repo/a');
    await tester.pumpWidget(chat());
    expect(find.text('附件说明'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('隐藏聊天时取消语音请求，迟到的识别服务信息不会再触发录音', (tester) async {
    final gateway = _FakeGateway()..speechCatalog = Completer<dynamic>();
    final c = AppController(gateway: gateway)
      ..current = _session('source', '/repo/a');
    c.bridgeInfo = BridgeInfo.fromJson({
      'capabilities': {'speech': false},
    });
    final input = TextEditingController();
    addTearDown(() async {
      input.dispose();
      c.dispose();
      await gateway.disposeFake();
    });
    Widget page(bool visible) => MaterialApp(
      home: Scaffold(
        body: TickerMode(
          enabled: visible,
          child: VoiceComposer(
            controller: c,
            input: input,
            builder: (mic) => mic,
          ),
        ),
      ),
    );
    await tester.pumpWidget(page(true));
    await tester.tap(find.byTooltip('语音输入'));
    await tester.pump();
    expect(find.text('检查语音服务'), findsOneWidget);
    await tester.pumpWidget(page(false));
    gateway.speechCatalog!.complete({
      'location': 'cloud',
      'providerId': 'test',
      'seconds': 20,
    });
    await tester.pumpWidget(page(true));
    await tester.pumpAndSettle();
    expect(find.byTooltip('语音输入'), findsOneWidget);
    expect(find.text('使用云端语音识别？'), findsNothing);
    expect(gateway.commandActions, ['speech.catalog']);
  });

  testWidgets('云端听写取消保留草稿，回复分叉携带原生位置并进入新会话', (tester) async {
    final gateway = _FakeGateway()
      ..forkResult = {'sessionId': 'child', 'cwd': '/repo/a'};
    gateway.immediateFollowResults['child'] = {
      ..._followResult('新分支'),
      'transport': 'dsh-desktop',
    };
    final c = AppController(gateway: gateway)
      ..current = _session('source', '/repo/a')
      ..bridgeInfo = BridgeInfo.fromJson({
        'capabilities': {
          'desktop': true,
          'fork': true,
          'forkAt': true,
          'speech': true,
        },
      })
      ..messages = [
        ChatItem(
          id: 'reply',
          role: MessageRole.assistant,
          text: '已经完成',
          at: 1,
          meta: {'atSeq': 42},
        ),
      ];
    addTearDown(() async {
      c.dispose();
      await gateway.disposeFake();
    });
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ChatView(c))));
    await tester.enterText(find.byType(TextField), '草稿');
    await tester.tap(find.byTooltip('语音输入'));
    await tester.pumpAndSettle();
    expect(find.text('使用云端语音识别？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('草稿'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '请看 @main');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    await tester.tap(find.text('src/main file.dart'));
    await tester.pumpAndSettle();
    expect(find.text('请看 @"src/main file.dart" '), findsOneWidget);
    await tester.enterText(find.byType(TextField), '/fo');
    await tester.pumpAndSettle();
    await tester.tap(find.text('/fork'));
    await tester.pumpAndSettle();
    expect(find.text('/fork '), findsOneWidget);
    expect(gateway.forkPayloads, isEmpty);
    expect(gateway.commandActions, isNot(contains('speech.transcribe')));
    expect(gateway.promptPayloads, isEmpty);
    await tester.tap(find.byTooltip('更多操作').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('从这条回复分叉').last);
    await tester.pumpAndSettle();
    expect(gateway.forkPayloads.single, {'sessionId': 'source', 'atSeq': 42});
    expect(c.current?.id, 'child');
    expect(c.desktopSession, isTrue);
  });

  test('只有 Bridge 公布原生能力时才调用 session.fork 并进入真实新会话', () async {
    final gateway = _FakeGateway()
      ..forkResult = {
        'sessionId': 'forked-session',
        'cwd': '/repo/a',
        'title': '分支 · 原会话',
      };
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });
    controller.current = _session('source-session', '/repo/a');

    await controller.forkCurrentSession();
    expect(gateway.forkPayloads, isEmpty, reason: '能力缺失时不得探测性调用 Draft 方法');

    controller.bridgeInfo = const BridgeInfo(
      deviceId: 'pc-a',
      name: '电脑 A',
      workspace: '/repo/a',
      version: '0.2.0',
      acpName: 'forking-acp',
      acpVersion: '1.0',
      supportsFork: true,
    );
    final forking = controller.forkCurrentSession();
    await Future<void>.delayed(Duration.zero);
    gateway.follows['forked-session']!.complete(_followResult('分支目标'));
    await forking;

    expect(gateway.forkPayloads.single['sessionId'], 'source-session');
    expect(controller.current?.id, 'forked-session');
  });

  test('follow 与实时事件同步 ACP 任务状态和子任务列表', () async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });
    final session = _session('session-state', '/repo/state');
    controller.sessions = [session, _session('other', '/repo/state')];
    final opening = controller.openSession(session);
    await Future<void>.delayed(Duration.zero);
    gateway.follows[session.id]!.complete({
      ..._followResult('状态目标'),
      'runtimeState': {'state': 'running'},
      'subagents': [
        {
          'sessionId': 'child-1',
          'title': '测试调查',
          'state': {'state': 'running'},
        },
      ],
      'subagentUpdates': [
        {
          'childSessionId': 'child-1',
          'updateSeq': 3,
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': '已定位失败原因'},
          },
        },
      ],
    });
    await opening;
    expect(controller.sessionRuntime?['state'], 'running');
    expect(controller.turnRunning, isTrue);
    expect(controller.sessions.first.running, isTrue);
    gateway.controller.add({
      'type': 'sessions.running',
      'items': [
        {'id': 'other', 'running': true},
        {'id': session.id, 'running': false},
      ],
    });
    await Future<void>.delayed(Duration.zero);
    expect(controller.sessions.last.running, isTrue);
    expect(controller.turnRunning, isTrue);
    expect(controller.subagents.single['title'], '测试调查');
    expect(
      controller.messages
          .singleWhere((item) => item.role == MessageRole.subagent)
          .text,
      contains('已定位失败原因'),
    );

    gateway.controller.add({
      'type': 'session.state.update',
      'sessionId': session.id,
      'state': {'state': 'requires_action'},
    });
    gateway.controller.add({
      'type': 'session.subagents.update',
      'sessionId': session.id,
      'items': [
        {
          'sessionId': 'child-1',
          'title': '测试调查',
          'state': {'state': 'idle', 'stopReason': 'end_turn'},
        },
      ],
    });
    gateway.controller.add({
      'type': 'acp.child.update',
      'sessionId': session.id,
      'childSessionId': 'child-1',
      'updateSeq': 4,
      'update': {
        'sessionUpdate': 'tool_call_update',
        'title': '运行测试',
        'status': 'completed',
      },
    });
    await Future<void>.delayed(Duration.zero);

    expect(controller.sessionRuntime?['state'], 'requires_action');
    expect(asMap(controller.subagents.single['state'])['state'], 'idle');
    expect(
      controller.messages
          .singleWhere((item) => item.role == MessageRole.subagent)
          .text,
      contains('工具：运行测试 · completed'),
    );

    await controller.cancelSubagent('child-1');
    expect(gateway.subagentCancelPayloads.single, {
      'parentSessionId': session.id,
      'sessionId': 'child-1',
    });
  });

  test('可分别停止当前会话中的工具调用和终端进程', () async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-cancel-work', '/repo/state');
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.cancelToolCall('tool-1');
    await controller.cancelTerminal('terminal-1');

    expect(gateway.toolCancelPayloads.single, {
      'sessionId': 'session-cancel-work',
      'toolCallId': 'tool-1',
    });
    expect(gateway.terminalCancelPayloads.single, {
      'sessionId': 'session-cancel-work',
      'terminalId': 'terminal-1',
    });
  });

  test('Worktree 索引尚未刷新时立即打开占位会话', () async {
    final gateway = _FakeGateway()
      ..worktreeResult = {
        'sessionId': 'worktree-session',
        'path': '/repo-worktrees/feature-a',
      };
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    final creating = controller.createWorktreeSession(
      'feature-a',
      base: 'origin/main',
    );
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    gateway.follows['worktree-session']!.complete(_followResult('Worktree 目标'));
    await creating;

    expect(controller.current?.id, 'worktree-session');
    expect(controller.current?.cwd, '/repo-worktrees/feature-a');
    expect(controller.current?.title, 'feature-a');
    expect(gateway.worktreePayloads.single['base'], 'origin/main');
  });

  test('发送图片附件时立即投影本地图片并保留协议内容块', () async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a');
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });

    await controller.sendPrompt(
      '',
      attachments: [
        {
          'type': 'image',
          'mimeType': 'image/png',
          'name': 'capture.png',
          'data': 'AQID',
        },
      ],
    );
    await Future<void>.delayed(Duration.zero);

    expect(controller.messages.single.role, MessageRole.user);
    expect(controller.messages.single.media.single.name, 'capture.png');
    expect(
      asList(gateway.promptPayloads.single['content']).single,
      containsPair('data', 'AQID'),
    );
    expect('${gateway.promptPayloads.single['promptId']}', isNotEmpty);
  });

  test('Worktree 创建晚返回时不覆盖用户后来打开的会话', () async {
    final gateway = _FakeGateway()..worktreeCompleter = Completer<dynamic>();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });
    final first = _session('session-a', '/repo/a');
    final second = _session('session-b', '/repo/b');
    controller.current = first;

    final creating = controller.createWorktreeSession('late-worktree');
    await Future<void>.delayed(Duration.zero);
    final openingSecond = controller.openSession(second);
    await Future<void>.delayed(Duration.zero);
    gateway.worktreeCompleter!.complete({
      'sessionId': 'worktree-late',
      'path': '/repo-worktrees/late',
    });
    await creating;

    expect(controller.current?.id, second.id);
    expect(gateway.follows.containsKey('worktree-late'), isFalse);

    gateway.follows[second.id]!.complete(_followResult('第二个会话'));
    await openingSecond;
  });

  test('单文件 diff 行级评论作为精确审查上下文发送', () async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });
    controller.current = _session('session-a', '/repo/a');
    controller.diffPath = 'lib/example.dart';

    controller.submitReviewComment(42, '这里需要保留旧协议兼容。');
    await Future<void>.delayed(Duration.zero);

    expect(gateway.promptPayloads, hasLength(1));
    expect(gateway.promptPayloads.single['sessionId'], 'session-a');
    expect(
      gateway.promptPayloads.single['text'],
      contains('`lib/example.dart:42`'),
    );
    expect(gateway.promptPayloads.single['text'], contains('这里需要保留旧协议兼容。'));
  });

  test('旧 Bridge 的单文件重命名差异仅恢复目标文件', () async {
    final gateway = _FakeGateway();
    const rename =
        'diff --git a/old.txt b/new.txt\nsimilarity index 100%\nrename from old.txt\nrename to new.txt\n';
    gateway.gitDiffs['new.txt'] =
        'diff --git a/new.txt b/new.txt\nnew file mode 100644\n';
    gateway.gitDiffs[''] =
        'diff --git a/a b/a\n$rename'
        'diff --git a/z b/z\n';
    final c = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a')
      ..changes = const [
        ChangedFile(path: 'new.txt', oldPath: 'old.txt', status: 'R '),
      ];
    await c.loadDiff('new.txt');
    expect(c.diffText, rename);
    c.dispose();
    await gateway.disposeFake();
  });

  testWidgets('差异末尾换行不产生虚构的评论行', (tester) async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a')
      ..diffPath = 'file.txt'
      ..diffText = '@@ -0,0 +1 @@\n+++counter;\n';
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ChangesView(c))));
    expect(find.byTooltip('评论新版本第 1 行'), findsOneWidget);
    expect(find.byTooltip('评论新版本第 2 行'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    await gateway.disposeFake();
  });

  test('本机通知仅处理当前会话的实时结束事件，重复空闲不重复提醒', () async {
    final push = _FakePushService();
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway, push: push)
      ..active = const Pairing(
        deviceId: 'pc',
        name: '电脑',
        platform: 'win32',
        relayHttp: 'https://relay.example.com',
        relayUrl: 'wss://relay.example.com/ws',
        token: 'test',
        e2eePrivateKey: 'test',
        e2eePublicKey: 'test',
        bridgePublicKey: 'test',
      )
      ..current = _session('a', '/repo')
      ..turnRunning = true;
    for (final id in ['other', 'a', 'a']) {
      gateway.controller.add({
        'sessionId': id,
        'type': 'queue.update',
        'running': false,
        'items': [],
      });
    }
    await Future<void>.delayed(Duration.zero);
    expect(push.localEvents, ['pc/a/completed']);
    c.dispose();
    await gateway.disposeFake();
  });

  testWidgets('单文件 diff 可点选新旧行并批量提交审查意见', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a')
      ..diffPath = 'lib/example.dart'
      ..diffText = '@@ -40,2 +40,2 @@\n-旧实现\n+新实现\n 保留上下文';

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ChangesView(controller))),
    );

    expect(find.text('example.dart'), findsOneWidget);
    expect(find.text('+1'), findsOneWidget);
    expect(find.text('−1'), findsOneWidget);
    expect(find.byTooltip('关闭长行换行'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭长行换行'));
    await tester.pump();
    expect(find.byTooltip('开启长行换行'), findsOneWidget);

    await tester.tap(find.byTooltip('评论新版本第 40 行'));
    await tester.pumpAndSettle();
    expect(find.text('新版本第 40 行'), findsOneWidget);
    expect(find.text('源码行号'), findsOneWidget);
    expect(find.text('审查意见'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '新逻辑必须校验输入');
    await tester.tap(find.text('加入审查'));
    await tester.pumpAndSettle();
    expect(find.text('新 40: 新逻辑必须校验输入'), findsOneWidget);

    await tester.tap(find.byTooltip('评论旧版本第 40 行'));
    await tester.pumpAndSettle();
    expect(find.text('旧版本第 40 行'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '删除前确认兼容路径');
    await tester.tap(find.text('加入审查'));
    await tester.pumpAndSettle();
    expect(find.text('旧 40: 删除前确认兼容路径'), findsOneWidget);

    await tester.tap(find.byTooltip('提交 2 条审查意见'));
    await tester.pump();
    expect(gateway.promptPayloads, hasLength(1));
    final prompt = '${gateway.promptPayloads.single['text']}';
    expect(prompt, contains('`lib/example.dart:40`'));
    expect(prompt, contains('旧版本第 40 行'));
    expect(prompt, contains('新逻辑必须校验输入'));
    expect(prompt, contains('删除前确认兼容路径'));
    expect(find.text('新 40: 新逻辑必须校验输入'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('/status 展示真实本机会话状态且不发送远程 prompt', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway);
    controller.active = const Pairing(
      deviceId: 'pc-a',
      name: '电脑 A',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'token-a',
      e2eePrivateKey: 'phone-private',
      bridgePublicKey: 'bridge-public',
      expiresAt: '2099-01-01T00:00:00.000Z',
    );
    controller.current = _session('session-a', '/repo/a');
    controller.status = '已连接 · 端到端加密';
    controller.goal = {'objective': '完成远程闭环', 'status': 'active'};
    controller.sessionUsage = {
      'used': 53000,
      'size': 200000,
      'cost': {'amount': 0.045, 'currency': 'USD'},
    };
    controller.bridgeInfo = const BridgeInfo(
      deviceId: 'pc-a',
      name: '电脑 A',
      workspace: '/repo/a',
      version: '0.2.0',
      acpName: 'DSH',
      acpVersion: '1.0',
    );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ChatView(controller))),
    );
    await tester.tap(find.byTooltip('附件与命令'));
    await tester.pumpAndSettle();
    expect(find.text('相机'), findsOneWidget);
    expect(find.text('照片'), findsOneWidget);
    expect(find.text('文件'), findsOneWidget);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '/status');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    expect(find.text('会话状态'), findsOneWidget);
    expect(find.text('电脑 A'), findsOneWidget);
    expect(find.text('完成远程闭环'), findsAtLeastNWidgets(1));
    await tester.drag(find.text('会话状态'), const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(find.text('上下文用量'), findsOneWidget);
    expect(
      find.textContaining('26.5% · 53000 / 200000 tokens'),
      findsOneWidget,
    );
    expect(find.textContaining('累计成本 0.045 USD'), findsOneWidget);
    expect(find.text('Bridge 0.2.0'), findsOneWidget);
    expect(gateway.promptPayloads, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('竖屏浮层按提供商分组，搜索与权限切换不混用模型值', (tester) async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('source', '/repo')
      ..sessionConfigOptions = [
        {
          'id': 'desktop.permission',
          'name': '权限',
          'category': 'permission',
          'currentValue': 'workspace-write',
          'options': [
            for (final mode in [
              'read-only',
              'workspace-write',
              'danger-full-access',
            ])
              {'value': mode, 'name': mode},
          ],
        },
        {
          'id': 'desktop.model',
          'name': '模型',
          'category': 'model',
          'currentValue': 'flash',
          'options': [
            {
              'value': 'flash',
              'name': 'DeepSeek-V4.1-Flash',
              'description': 'DeepSeek Account',
            },
            {
              'value': 'pro',
              'name': 'DeepSeek-V4-Pro',
              'description': 'DeepSeek Account',
            },
            {'value': 'other', 'name': 'Gemini 4', 'description': 'opencode'},
          ],
        },
        {
          'id': 'desktop.reasoning',
          'category': 'thought_level',
          'name': '思考',
          'currentValue': 'high',
          'options': [
            {'name': 'High', 'value': 'high'},
          ],
        },
        {
          'id': 'desktop.team',
          'category': 'agent_team',
          'name': '智能体团队协作',
          'currentValue': 'on',
          'options': [
            {'name': '开启', 'value': 'on'},
            {'name': '关闭', 'value': 'off'},
          ],
        },
      ];
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 711);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ChatView(c))));
    expect(find.byIcon(Icons.shield_outlined), findsNothing);
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.shield_outlined), findsOneWidget);
    expect(find.byIcon(Icons.tune_rounded), findsOneWidget);
    for (final label in [
      '工作区内修改',
      'High',
      'DeepSeek-V4.1-Flash',
      'V4.1 Flash',
    ]) {
      expect(find.text(label), findsNothing);
    }
    await tester.tap(find.byTooltip('权限 · 工作区内修改'));
    await tester.pumpAndSettle();
    void checkPanelEdges() {
      final composer = tester.getRect(
        find.byKey(const ValueKey('composer-surface')),
      );
      final card = tester.getRect(
        find.byKey(const ValueKey('composer-picker')),
      );
      expect(card.left, closeTo(composer.left, .1));
      expect(card.right, closeTo(composer.right, .1));
      expect(composer.top - card.bottom, closeTo(8, .1));
    }

    checkPanelEdges();
    expect(find.text('仅可查看'), findsOneWidget);
    expect(find.text('完全权限'), findsOneWidget);
    expect(find.text('workspace-write'), findsNothing);
    await tester.tapAt(const Offset(20, 90));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('模型与思考强度 · DeepSeek-V4.1-Flash · High'));
    await tester.pumpAndSettle();
    checkPanelEdges();
    tester.view.viewInsets = const FakeViewPadding(bottom: 265);
    await tester.pumpAndSettle();
    checkPanelEdges();
    tester.view.physicalSize = const Size(360, 680);
    tester.view.viewInsets = const FakeViewPadding(bottom: 0);
    await tester.pumpAndSettle();
    checkPanelEdges();
    expect(find.text('推理等级'), findsOneWidget);
    expect(find.text('智能体团队协作'), findsOneWidget);
    expect(find.byIcon(Icons.memory_outlined), findsOneWidget);
    expect(find.byIcon(Icons.psychology_outlined), findsOneWidget);
    expect(find.byIcon(Icons.groups_outlined), findsOneWidget);
    final beforeSync = c.sessionConfigOptions;
    void desktopUpdate(String id, String value) {
      gateway.controller.add({
        'type': 'session.config.update',
        'sessionId': id,
        'items': [
          for (final option in beforeSync)
            if (option['id'] == 'desktop.model')
              {...option, 'currentValue': value}
            else
              option,
        ],
      });
    }

    desktopUpdate('other', 'pro');
    await tester.pumpAndSettle();
    expect(find.text('DeepSeek-V4-Pro'), findsNothing);
    desktopUpdate('source', 'pro');
    await tester.pumpAndSettle();
    expect(find.text('DeepSeek-V4-Pro'), findsOneWidget);
    desktopUpdate('source', 'flash');
    await tester.pumpAndSettle();
    expect(find.text('DeepSeek-V4.1-Flash'), findsOneWidget);
    c.sessionConfigOptions = beforeSync
        .where((o) => o['id'] != 'desktop.team')
        .toList();
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    c.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('智能体团队协作'), findsNothing);
    c.sessionConfigOptions = beforeSync;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    c.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.text('智能体团队协作'), findsOneWidget);
    await tester.tap(find.text('模型'));
    await tester.pumpAndSettle();
    checkPanelEdges();
    expect(find.text('DeepSeek Account'), findsOneWidget);
    expect(find.text('opencode'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'Gemini');
    await tester.pumpAndSettle();
    expect(find.text('DeepSeek Account'), findsNothing);
    expect(find.text('Gemini 4'), findsOneWidget);
    expect(gateway.configPayloads, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    await gateway.disposeFake();
  });

  testWidgets('输入栏合并模型与思考强度，窄屏不足时显示图标', (tester) async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('source', '/repo/a')
      ..sessionConfigOptions = [
        {
          'category': 'model',
          'id': 'model',
          'name': '模型',
          'currentValue': 'd',
          'options': [
            {'value': 'd', 'name': 'DeepSeek'},
          ],
        },
        {
          'category': 'thought_level',
          'id': 'reasoning_effort',
          'name': '思考强度',
          'currentValue': 'high',
          'options': [
            {'value': 'high', 'name': '高'},
          ],
        },
      ];
    addTearDown(() async {
      c.dispose();
      await gateway.disposeFake();
    });
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ChatView(c))));
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    expect(find.text('DeepSeek · 高'), findsNothing);
    expect(find.byTooltip('模型与思考强度 · DeepSeek · 高'), findsOneWidget);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(290, 680);
    addTearDown(tester.view.reset);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.tune_rounded), findsOneWidget);
    await tester.tap(find.byIcon(Icons.tune_rounded));
    await tester.pumpAndSettle();
    expect(find.text('思考强度'), findsOneWidget);
  });

  testWidgets('会话配置只呈现 ACP 提供的模式并回传所选值', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a')
      ..sessionConfigOptions = [
        {
          'id': 'mode',
          'name': '工作模式',
          'category': 'mode',
          'type': 'select',
          'currentValue': 'code',
          'options': [
            {'value': 'code', 'name': 'Code'},
            {'value': 'plan', 'name': 'Plan'},
          ],
        },
      ];

    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => Scaffold(body: ChatView(controller)),
        ),
      ),
    );
    expect(find.text('工作模式: Code'), findsNothing);
    await tester.tap(find.byTooltip('附件与命令'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部会话设置'));
    await tester.pumpAndSettle();
    expect(find.text('工作模式: Code'), findsOneWidget);
    await tester.tap(find.text('工作模式: Code'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Plan'));
    await tester.pumpAndSettle();

    expect(gateway.configPayloads, hasLength(1));
    expect(gateway.configPayloads.single['configId'], 'mode');
    expect(gateway.configPayloads.single['value'], 'plan');
    expect(find.text('工作模式: Plan'), findsOneWidget);
    Navigator.of(tester.element(find.text('工作模式: Plan'))).pop();
    await tester.pumpAndSettle();
    expect(find.byTooltip('退出计划模式'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('命令面板按 ACP 能力提供 Plan、Fast 与原生 Fork', (tester) async {
    final options = <Map<String, dynamic>>[
      {
        'id': 'mode',
        'name': '工作模式',
        'category': 'mode',
        'type': 'select',
        'currentValue': 'code',
        'options': [
          {'value': 'code', 'name': 'Code'},
          {'value': 'plan', 'name': 'Plan'},
        ],
      },
      {
        'id': 'speed',
        'name': '执行速度',
        'category': 'speed',
        'type': 'select',
        'currentValue': 'standard',
        'options': [
          {'value': 'standard', 'name': 'Standard'},
          {'value': 'fast', 'name': 'Fast'},
        ],
      },
    ];
    final gateway = _FakeGateway()
      ..forkResult = {
        'sessionId': 'forked-session',
        'title': '会话分支',
        'cwd': '/repo/a',
      }
      ..configResultItems = options;
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a')
      ..bridgeInfo = const BridgeInfo(
        deviceId: 'pc-a',
        name: '电脑 A',
        workspace: '/repo/a',
        version: '0.2.0',
        acpName: 'DSH',
        acpVersion: '1.0',
        supportsFork: true,
      )
      ..sessionConfigOptions = options;

    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => Scaffold(body: ChatView(controller)),
        ),
      ),
    );
    await tester.tap(find.byTooltip('附件与命令').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('命令').last);
    await tester.pumpAndSettle();
    expect(find.text('/plan'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('/fast'),
      120,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('/fast'), findsOneWidget);
    await tester.tap(find.text('/fast'));
    await tester.pumpAndSettle();
    expect(gateway.configPayloads.single['configId'], 'speed');
    expect(gateway.configPayloads.single['value'], 'fast');

    await tester.tap(find.byTooltip('附件与命令').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('命令').last);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('/fork'),
      120,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('/fork'), findsOneWidget);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('附件与命令').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('命令').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('/plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('/plan'));
    await tester.pumpAndSettle();
    expect(gateway.configPayloads.last['configId'], 'mode');
    expect(gateway.configPayloads.last['value'], 'plan');

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('会话用量菜单展示 ACP 上报的剩余上下文', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a')
      ..sessionUsage = {'used': 53000, 'size': 200000};

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ChatView(controller))),
    );
    expect(find.text('上下文剩余 73.5%'), findsNothing);
    await tester.tap(find.byTooltip('附件与命令'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('会话用量'));
    await tester.pumpAndSettle();
    expect(find.text('上下文剩余 73.5%'), findsOneWidget);
    final indicator = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator).first,
    );
    expect(indicator.value, closeTo(0.265, 0.0001));

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('设置页选择 Steer 后 Composer 默认按 Steer 发送', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a');

    tester.view.physicalSize = const Size(1200, 900);
    addTearDown(tester.view.resetPhysicalSize);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => HomePage(controller),
        ),
      ),
    );
    await tester.tap(find.byTooltip('设置'));
    await tester.pumpAndSettle();
    expect(find.textContaining('未提供原生 Steer'), findsOneWidget);
    await tester.tap(find.text('Steer'));
    await tester.pumpAndSettle();
    expect(controller.defaultPromptMode, 'steer');
    await tester.tapAt(const Offset(8, 100));
    await tester.pumpAndSettle();
    final composer = find.byWidgetPredicate(
      (widget) =>
          widget is TextField && widget.decoration?.hintText == '给 DSH 发消息…',
    );
    await tester.enterText(composer, '立即纠偏');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pump();

    expect(gateway.promptPayloads.single['mode'], 'steer');

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('实体键盘可切换会话并直接打开变更页', (tester) async {
    final gateway = _FakeGateway()
      ..immediateFollowResults['session-b'] = _followResult('');
    final sessionA = _session('session-a', '/repo/a');
    final sessionB = _session('session-b', '/repo/b');
    final controller = AppController(gateway: gateway)
      ..sessions = [sessionA, sessionB]
      ..current = sessionA;

    tester.view.physicalSize = const Size(1200, 900);
    addTearDown(tester.view.resetPhysicalSize);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => HomePage(controller),
        ),
      ),
    );

    var shortcuts = tester.widget<CallbackShortcuts>(
      find.byType(CallbackShortcuts),
    );
    shortcuts.bindings[const SingleActivator(
      LogicalKeyboardKey.bracketRight,
      control: true,
    )]!();
    await tester.pumpAndSettle();
    expect(controller.current?.id, 'session-b');
    expect(find.byType(NavigationBar), findsNothing);

    shortcuts = tester.widget<CallbackShortcuts>(
      find.byType(CallbackShortcuts),
    );
    shortcuts.bindings[const SingleActivator(
      LogicalKeyboardKey.keyD,
      control: true,
      shift: true,
    )]!();
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      2,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('ACP 公布 rewind 时可真实编辑最近已发送提示', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a')
      ..bridgeInfo = const BridgeInfo(
        deviceId: 'pc-a',
        name: '电脑 A',
        workspace: '/repo/a',
        version: '0.2.0',
        acpName: 'rewind-acp',
        acpVersion: '2.12.0',
        supportsPromptEdit: true,
      )
      ..editablePromptCursor = 'before:turn-2'
      ..messages = const [
        ChatItem(id: 'latest-user', role: MessageRole.user, text: '旧提示'),
        ChatItem(id: 'latest-answer', role: MessageRole.assistant, text: '旧回答'),
      ];

    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => Scaffold(body: ChatView(controller)),
        ),
      ),
    );
    await tester.tap(find.byTooltip('编辑最近已发送提示'));
    await tester.pumpAndSettle();
    expect(find.textContaining('工作区文件不会自动还原'), findsOneWidget);
    await tester.enterText(find.byType(TextFormField), '修正后的提示');
    await tester.tap(find.text('回滚并重新发送'));
    await tester.pumpAndSettle();

    expect(gateway.rewindPayloads.single['cursorId'], 'before:turn-2');
    expect(gateway.promptPayloads.single['text'], '修正后的提示');
    expect(find.text('旧回答'), findsNothing);
    expect(find.text('修正后的提示'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('消息选中内容可带问题创建独立 Side chat', (tester) async {
    final gateway = _FakeGateway()
      ..sideChatResult = {
        'sessionId': 'side-selected',
        'title': 'Side chat · 选中内容',
        'cwd': '/repo/a',
      }
      ..immediateFollowResults['side-selected'] = _followResult('');
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a')
      ..messages = const [
        ChatItem(
          id: 'message-a',
          role: MessageRole.assistant,
          text: '先检查断线恢复，再修改界面。',
        ),
      ];

    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => Scaffold(body: ChatView(controller)),
        ),
      ),
    );
    await tester.tap(find.byTooltip('更多操作').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('在 Side chat 中提问').last);
    await tester.pumpAndSettle();
    expect(find.text('从选中内容发起 Side chat'), findsOneWidget);
    await tester.tap(find.text('使用整段'));
    await tester.pump();
    await tester.enterText(
      find.widgetWithText(TextField, '补充问题（可选）'),
      '为什么先检查恢复？',
    );
    await tester.tap(find.text('新建 Side chat'));
    await tester.pumpAndSettle();

    expect(gateway.sideChatPayloads, hasLength(1));
    final question = '${gateway.sideChatPayloads.single['question']}';
    expect(question, contains('为什么先检查恢复？'));
    expect(question, contains('> 先检查断线恢复，再修改界面。'));
    expect(controller.current?.id, 'side-selected');
    expect(gateway.promptPayloads.single['text'], question);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('命令面板只展示 ACP 提供的 Slash Command 并原样发送', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a')
      ..availableCommands = [
        {
          'name': 'compact',
          'description': '压缩当前上下文',
          'inputHint': '',
          'acceptsInput': false,
        },
        {
          'name': 'plan',
          'description': '由 DSH Slash Command 提供的计划模式',
          'inputHint': '',
          'acceptsInput': false,
        },
      ];

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ChatView(controller))),
    );
    await tester.tap(find.byTooltip('附件与命令').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('命令').last);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView).last, const Offset(0, -300));
    await tester.pumpAndSettle();
    expect(find.text('DSH 提供的命令'), findsOneWidget);
    expect(find.text('/compact'), findsOneWidget);
    expect(find.text('压缩当前上下文'), findsOneWidget);
    expect(find.text('/plan'), findsOneWidget);
    expect(find.text('由 DSH Slash Command 提供的计划模式'), findsOneWidget);

    await tester.tap(find.text('/compact'));
    await tester.pumpAndSettle();
    expect(find.text('/compact'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pump();

    expect(gateway.promptPayloads, hasLength(1));
    expect(gateway.promptPayloads.single['text'], '/compact');

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('文件搜索单条结果按内容收起，展示时停止加载', (tester) async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('source', '/repo/a');
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: FileBrowser(c))));
    await tester.enterText(find.byType(TextField), 'main');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.text('src/main file.dart'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(tester.getSize(find.byType(BottomSheet)).height, lessThan(250));
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    await gateway.disposeFake();
  });
  testWidgets('文件名即时筛选，目录可进入且不残留筛选条件', (tester) async {
    final gateway = _FakeGateway();
    final c = AppController(gateway: gateway)
      ..current = _session('source', '/repo/a')
      ..files = const [
        WorkspaceEntry(name: 'docs', path: 'docs', directory: true, bytes: 0),
        WorkspaceEntry(
          name: 'README.md',
          path: 'README.md',
          directory: false,
          bytes: 5,
        ),
      ];
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: FileBrowser(c))));
    await tester.enterText(find.byType(TextField), 'DOC');
    await tester.pump();
    expect(find.text('README.md'), findsNothing);
    await tester.tap(find.text('docs'));
    await tester.pumpAndSettle();
    expect(c.currentDirectory, 'docs');
    expect(find.text('DOC'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    await gateway.disposeFake();
  });

  testWidgets('图片预览提供系统保存或分享入口', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..preview = const FilePreview(
        path: 'screenshots/result.png',
        kind: 'image',
        bytes: 68,
        data:
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        mediaType: 'image/png',
      );

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: FileBrowser(controller))),
    );

    expect(find.byTooltip('保存或分享图片'), findsOneWidget);
    expect(find.text('screenshots/result.png'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  testWidgets('聊天时间线渲染图片并提供系统保存分享入口', (tester) async {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway)
      ..current = _session('session-a', '/repo/a')
      ..messages = const [
        ChatItem(
          id: 'image-message',
          role: MessageRole.assistant,
          text: '渲染结果',
          media: [
            ChatMedia(
              name: 'result.png',
              mediaType: 'image/png',
              data:
                  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
            ),
          ],
        ),
      ];

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ChatView(controller))),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(find.byTooltip('保存或分享聊天图片'), findsOneWidget);
    expect(find.text('渲染结果'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.disposeFake();
  });

  test('会话列表隐藏子代理会话，归档/搜索计数也不再混入子会话', () {
    final gateway = _FakeGateway();
    final controller = AppController(gateway: gateway);
    addTearDown(() async {
      controller.dispose();
      await gateway.disposeFake();
    });
    const user = SessionSummary(
      id: 'user-session',
      title: '继续开发工具',
      cwd: '/repo',
      running: false,
      pinned: false,
      archived: false,
    );
    const subagent = SessionSummary(
      id: 'child-session',
      title: '新会话',
      cwd: '/repo',
      running: false,
      pinned: false,
      archived: false,
      origin: 'subagent',
    );
    const archivedUser = SessionSummary(
      id: 'archived-user',
      title: '旧会话',
      cwd: '/repo',
      running: false,
      pinned: false,
      archived: true,
    );
    const archivedSubagent = SessionSummary(
      id: 'archived-child',
      title: '新会话',
      cwd: '/repo',
      running: false,
      pinned: false,
      archived: true,
      origin: 'subagent',
    );
    controller.sessions = const [
      user,
      subagent,
      archivedUser,
      archivedSubagent,
    ];

    expect(controller.visibleSessions.map((item) => item.id), ['user-session']);
    expect(controller.rootSessionCount, 1);
    expect(controller.archivedCount, 1);

    expect(
      controller.filteredSessions('', archived: true).map((item) => item.id),
      ['archived-user'],
    );
    expect(controller.rootSessionCount, 1);

    controller.setSessionFilter('新会话');
    expect(controller.visibleSessions, isEmpty);
  });
}
