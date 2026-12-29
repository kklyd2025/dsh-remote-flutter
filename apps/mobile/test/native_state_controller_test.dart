import 'dart:async';

import 'package:dsh_remote/app_controller.dart';
import 'package:dsh_remote/models.dart';
import 'package:dsh_remote/remote_gateway.dart';
import 'package:flutter_test/flutter_test.dart';

class _FollowGateway extends RemoteGateway {
  final controller = StreamController<Map<String, dynamic>>.broadcast();
  Map<String, dynamic> followResult = const {};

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
    if (action == 'session.follow') return followResult;
    if (action == 'workspace.changes') return {'changes': <dynamic>[]};
    if (action == 'workspace.list') {
      return {
        'entries': <dynamic>[],
        'directory': '.',
        'root': r'D:\demo\sample',
      };
    }
    return <String, dynamic>{};
  }

  Future<void> closeFake() => controller.close();
}

void main() {
  test('只读跟随读取 nativeState / readOnlyReason 并处理实时 native_state 与时间戳', () async {
    final gateway = _FollowGateway()
      ..followResult = {
        'resumable': false,
        'readOnlyReason': 'session-busy',
        'nativeState': {
          'running': true,
          'turnStartedAt': 1798182943820,
          'turns': 8,
          'steps': 732,
          'turnSteps': 135,
          'turnTokens': 64237850,
          'retries': 2,
          'provider': 'opencode',
          'model': 'deepseek-v4.1-flash',
          'contextWindow': 1000000,
          'cacheHitPercent': 100,
          'contextRemainingPercent': 45,
          'usage': {
            'inputTokens': 257,
            'outputTokens': 159,
            'totalTokens': 548768,
            'cacheReadTokens': 548352,
          },
        },
        'history': [
          {
            'at': 1000,
            'kind': 'user',
            'text': '桌面端消息',
            'content': [
              {'type': 'text', 'text': '桌面端消息'},
            ],
          },
        ],
        'queue': {'running': false, 'items': <dynamic>[]},
        'configOptions': <dynamic>[],
        'availableCommands': <dynamic>[],
        'subagents': <dynamic>[],
        'pendingInteractions': <dynamic>[],
      };
    final controller = AppController(gateway: gateway);
    try {
      await controller.openSession(
        const SessionSummary(
          id: 'session-active',
          title: '运行中的会话',
          cwd: r'D:\demo\sample',
          running: true,
          pinned: false,
          archived: false,
        ),
      );
      expect(controller.sessionReadOnly, isTrue);
      expect(controller.sessionReadOnlyReason, 'session-busy');
      expect(controller.turnRunning, isTrue);
      expect(controller.turnStartedAt, 1798182943820);
      expect(controller.nativeState['turnSteps'], 135);
      expect(controller.messages.single.at, 1000);

      gateway.controller.add({
        'type': 'acp.update',
        'sessionId': 'session-active',
        'update': {
          'sessionUpdate': 'native_state',
          'running': false,
          'turnStartedAt': null,
          'turns': 8,
          'steps': 733,
          'turnSteps': 136,
          'turnTokens': 65000000,
          'contextRemainingPercent': 44,
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(controller.turnRunning, isFalse);
      expect(controller.turnStartedAt, isNull);
      expect(controller.nativeState['steps'], 733);
      expect(controller.nativeState['contextRemainingPercent'], 44);

      gateway.controller.add({
        'type': 'acp.update',
        'sessionId': 'session-active',
        'update': {
          'sessionUpdate': 'model_retry',
          'retryId': 'retry-1',
          'retry': 2,
          'maxRetries': 5,
          'delayMs': 600,
          'at': 2222,
        },
      });
      await Future<void>.delayed(Duration.zero);
      final retry = controller.messages.last;
      expect(retry.role, MessageRole.retry);
      expect(retry.at, 2222);
      expect(retry.meta?['retry'], 2);
    } finally {
      controller.dispose();
      await gateway.closeFake();
    }
  });
}
