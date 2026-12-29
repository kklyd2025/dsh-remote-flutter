import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_remote/remote_gateway.dart';
import 'package:dsh_remote/e2ee_platform.dart';

class FakeCrypto implements E2eeCrypto {
  @override
  Future<E2eeKeyPair> generateKeyPair() async =>
      const E2eeKeyPair(privateKey: 'phone-private', publicKey: 'phone-public');

  @override
  Future<String> deriveSessionKey(
    String privateKey,
    String peerPublicKey,
    String context,
  ) async => 'derived-key';

  @override
  Future<Map<String, dynamic>> seal(
    String key,
    String context,
    int sequence,
    Map<String, dynamic> message,
  ) async => {'version': 1, 'sequence': sequence, 'message': message};

  @override
  Future<Map<String, dynamic>> open(
    String key,
    String context,
    Map<String, dynamic> envelope,
  ) async => Map<String, dynamic>.from(envelope['message'] as Map);
}

class RejectingCrypto extends FakeCrypto {
  @override
  Future<Map<String, dynamic>> open(
    String key,
    String context,
    Map<String, dynamic> envelope,
  ) => throw StateError('authentication failed');
}

void main() {
  test('未连接时命令立即失败，而不是等待超时', () async {
    final gateway = RemoteGateway(crypto: FakeCrypto());
    await expectLater(
      gateway.command('session.list'),
      throwsA(
        isA<GatewayError>().having(
          (error) => error.code,
          'code',
          'disconnected',
        ),
      ),
    );
  });

  test('配对、校验、注销走 HTTP 且错误被规范化', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final base = 'http://127.0.0.1:${server.port}';
    final seen = <String>[];
    final subscription = server.listen((request) async {
      seen.add('${request.method} ${request.uri.path}');
      if (request.uri.path == '/api/pairings/exchange') {
        final body = jsonDecode(await utf8.decodeStream(request)) as Map;
        if (body['code'] != 'GOOD') {
          request.response.statusCode = 404;
          request.response.write(
            jsonEncode({
              'error': {'code': 'pairing-invalid', 'message': '配对码无效'},
            }),
          );
          await request.response.close();
          return;
        }
        request.response.write(
          jsonEncode({
            'token': 'tok',
            'deviceId': 'pc-1',
            'device': {'deviceId': 'pc-1', 'name': '工作电脑'},
            'expiresAt': '2026-02-01T00:00:00.000Z',
          }),
        );
      } else if (request.uri.path == '/api/session/refresh') {
        if (request.headers.value('authorization') != 'Bearer tok') {
          request.response.statusCode = 401;
          request.response.write(
            jsonEncode({
              'error': {'code': 'unauthorized', 'message': '令牌无效'},
            }),
          );
        } else {
          request.response.write(
            jsonEncode({
              'deviceId': 'pc-1',
              'expiresAt': '2026-03-01T00:00:00.000Z',
            }),
          );
        }
      } else if (request.uri.path == '/api/session') {
        if (request.headers.value('authorization') != 'Bearer tok') {
          request.response.statusCode = 401;
          request.response.write(
            jsonEncode({
              'error': {'code': 'unauthorized', 'message': '令牌无效'},
            }),
          );
          await request.response.close();
          return;
        }
        if (request.method == 'DELETE') {
          request.response.write(jsonEncode({'revoked': true}));
        } else {
          request.response.write(jsonEncode({'deviceId': 'pc-1'}));
        }
      } else {
        request.response.statusCode = 404;
        request.response.write('{}');
      }
      await request.response.close();
    });

    final gateway = RemoteGateway(crypto: FakeCrypto());
    try {
      final paired = await gateway.exchangePairing(base, 'GOOD');
      expect(paired['token'], 'tok');
      expect(paired['_clientPrivateKey'], 'phone-private');
      expect((paired['device'] as Map)['name'], '工作电脑');

      await expectLater(
        gateway.exchangePairing(base, 'BAD'),
        throwsA(
          isA<GatewayError>()
              .having((error) => error.code, 'code', 'pairing-invalid')
              .having((error) => error.message, 'message', '配对码无效'),
        ),
      );

      final info = await gateway.sessionInfo(base, 'tok');
      expect(info['deviceId'], 'pc-1');
      final refreshed = await gateway.refreshSession(base, 'tok');
      expect(refreshed['expiresAt'], '2026-03-01T00:00:00.000Z');
      expect(seen, contains('POST /api/session/refresh'));

      await expectLater(
        gateway.sessionInfo(base, 'wrong'),
        throwsA(
          isA<GatewayError>().having(
            (error) => error.code,
            'code',
            'unauthorized',
          ),
        ),
      );

      await gateway.revokeSession(base, 'tok');
      expect(seen, contains('DELETE /api/session'));
    } finally {
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('Relay 不可达时给出 network 错误', () async {
    final gateway = RemoteGateway(crypto: FakeCrypto());
    await expectLater(
      gateway.exchangePairing('http://127.0.0.1:1', 'X'),
      throwsA(
        isA<GatewayError>().having(
          (error) => ['network', 'timeout'].contains(error.code),
          'code',
          isTrue,
        ),
      ),
    );
  });

  test('尚未完成握手的连接可被新选择取消且不会复活', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final requestSeen = Completer<void>();
    final allowUpgrade = Completer<void>();
    WebSocket? peer;
    final subscription = server.listen((request) async {
      if (!requestSeen.isCompleted) requestSeen.complete();
      await allowUpgrade.future;
      peer = await WebSocketTransformer.upgrade(request);
    });
    final gateway = RemoteGateway(crypto: FakeCrypto());
    addTearDown(() async {
      if (!allowUpgrade.isCompleted) allowUpgrade.complete();
      await gateway.close();
      await peer?.close();
      await subscription.cancel();
      await server.close(force: true);
    });

    final connecting = gateway.connect(
      relayUrl: 'ws://127.0.0.1:${server.port}/ws',
      token: 'old-device-token',
      e2eePrivateKey: 'phone-private',
      bridgePublicKey: 'bridge-public',
    );
    final connectionFailure = expectLater(
      connecting,
      throwsA(
        isA<GatewayError>().having(
          (error) => error.code,
          'code',
          'connection-cancelled',
        ),
      ),
    );
    await requestSeen.future;
    final closing = gateway.close();
    allowUpgrade.complete();
    await closing;
    await connectionFailure;
    expect(gateway.connected, isFalse);
  });

  test('缺少任一端到端加密密钥时连接失败关闭', () async {
    final gateway = RemoteGateway(crypto: FakeCrypto());

    await expectLater(
      gateway.connect(
        relayUrl: 'wss://relay.example.com/ws',
        token: 'legacy-token',
      ),
      throwsA(
        isA<GatewayError>().having(
          (error) => error.code,
          'code',
          'e2ee-key-missing',
        ),
      ),
    );
    expect(gateway.connected, isFalse);
  });

  test('E2EE 配对拒绝 Relay 注入的明文业务响应', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    WebSocket? peer;
    final subscription = server.listen((request) async {
      peer = await WebSocketTransformer.upgrade(request);
      peer!.listen((raw) {
        final message = jsonDecode('$raw') as Map;
        if (message['type'] == 'hello') {
          peer!.add(
            jsonEncode({'type': 'ready', 'role': 'client', 'id': 'client-1'}),
          );
          return;
        }
        if (message['type'] == 'sealed') {
          final envelope = message['envelope'] as Map;
          final command = envelope['message'] as Map;
          peer!.add(
            jsonEncode({
              'type': 'response',
              'requestId': command['requestId'],
              'result': {'forged': true},
            }),
          );
        }
      });
    });
    final gateway = RemoteGateway(crypto: FakeCrypto());
    addTearDown(() async {
      await gateway.close();
      await peer?.close();
      await subscription.cancel();
      await server.close(force: true);
    });

    final securityEvent = gateway.events.firstWhere(
      (event) =>
          event['type'] == 'error' &&
          (event['error'] as Map?)?['code'] == 'e2ee-plaintext-rejected',
    );
    await gateway.connect(
      relayUrl: 'ws://127.0.0.1:${server.port}/ws',
      token: 'phone-token',
      e2eePrivateKey: 'phone-private',
      bridgePublicKey: 'bridge-public',
    );
    await expectLater(
      gateway.command('session.list'),
      throwsA(
        isA<GatewayError>().having(
          (error) => error.code,
          'code',
          'e2ee-plaintext-rejected',
        ),
      ),
    );
    expect((await securityEvent)['type'], 'error');
  });

  test('E2EE 密文认证失败时立即关闭连接', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    WebSocket? peer;
    final subscription = server.listen((request) async {
      peer = await WebSocketTransformer.upgrade(request);
      peer!.listen((raw) {
        final message = jsonDecode('$raw') as Map;
        if (message['type'] == 'hello') {
          peer!.add(
            jsonEncode({
              'type': 'ready',
              'role': 'client',
              'id': 'client-auth-failure',
            }),
          );
        }
      });
    });
    final gateway = RemoteGateway(crypto: RejectingCrypto());
    addTearDown(() async {
      await gateway.close();
      await peer?.close();
      await subscription.cancel();
      await server.close(force: true);
    });
    await gateway.connect(
      relayUrl: 'ws://127.0.0.1:${server.port}/ws',
      token: 'phone-token',
      e2eePrivateKey: 'phone-private',
      bridgePublicKey: 'bridge-public',
    );
    final authFailure = gateway.events.firstWhere(
      (event) =>
          event['type'] == 'error' &&
          (event['error'] as Map?)?['code'] == 'e2ee-auth-failed',
    );
    final disconnected = gateway.events.firstWhere(
      (event) => event['type'] == 'disconnected',
    );
    peer!.add(
      jsonEncode({
        'type': 'sealed',
        'envelope': {'version': 1, 'sequence': 1, 'ciphertext': 'tampered'},
      }),
    );

    expect((await authFailure)['type'], 'error');
    await disconnected.timeout(const Duration(seconds: 2));
    expect(gateway.connected, isFalse);
  });

  test('E2EE 配对接受 sealed 响应且主动关闭立即结束挂起请求', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    WebSocket? peer;
    var respond = true;
    final subscription = server.listen((request) async {
      peer = await WebSocketTransformer.upgrade(request);
      peer!.listen((raw) {
        final message = jsonDecode('$raw') as Map;
        if (message['type'] == 'hello') {
          peer!.add(
            jsonEncode({'type': 'ready', 'role': 'client', 'id': 'client-2'}),
          );
          return;
        }
        if (message['type'] != 'sealed' || !respond) return;
        final envelope = message['envelope'] as Map;
        final command = envelope['message'] as Map;
        peer!.add(
          jsonEncode({
            'type': 'sealed',
            'envelope': {
              'version': 1,
              'sequence': 1,
              'message': {
                'type': 'response',
                'requestId': command['requestId'],
                'result': {'items': <dynamic>[]},
              },
            },
          }),
        );
      });
    });
    final gateway = RemoteGateway(crypto: FakeCrypto());
    addTearDown(() async {
      await gateway.close();
      await peer?.close();
      await subscription.cancel();
      await server.close(force: true);
    });

    await gateway.connect(
      relayUrl: 'ws://127.0.0.1:${server.port}/ws',
      token: 'phone-token',
      e2eePrivateKey: 'phone-private',
      bridgePublicKey: 'bridge-public',
    );
    expect(await gateway.command('session.list'), {'items': <dynamic>[]});

    respond = false;
    final pending = gateway.command(
      'bridge.info',
      const {},
      const Duration(seconds: 10),
    );
    final pendingExpectation = expectLater(
      pending,
      throwsA(
        isA<GatewayError>().having(
          (error) => error.code,
          'code',
          'disconnected',
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await gateway.close();
    await pendingExpectation;
  });
}
