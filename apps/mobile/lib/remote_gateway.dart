import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient, SecurityContext, HandshakeException;
import 'package:http/io_client.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'pairing_link.dart';
import 'package:web_socket_channel/io.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'e2ee_platform.dart';

/// 统一的远程错误。code 与 `docs/PROTOCOL.md` 一致，UI 只按 code 做分支。
class GatewayError implements Exception {
  GatewayError(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => message;
}

// A QR pin is scoped to this connection. Never change the platform trust
// store or let a redirect forward a LAN token to a different authority.
HttpClient _directClient(Uri endpoint, String pin) {
  if (!validLanEndpoint(endpoint.authority, pin) ||
      !{'https', 'wss'}.contains(endpoint.scheme)) {
    throw GatewayError('invalid-lan-endpoint', '直连地址无效，请重新扫描电脑上的二维码');
  }
  return HttpClient(context: SecurityContext(withTrustedRoots: false))
    ..connectionTimeout = const Duration(seconds: 6)
    ..findProxy = (uri) {
      if (uri.scheme != 'https' || uri.authority != endpoint.authority) {
        throw GatewayError('lan-redirect', '直连不允许跳转到其它地址');
      }
      return 'DIRECT';
    }
    ..badCertificateCallback = (cert, host, port) =>
        host == endpoint.host &&
        port == endpoint.port &&
        DateTime.now().isAfter(cert.startValidity) &&
        DateTime.now().isBefore(cert.endValidity) &&
        sha256.convert(cert.der).toString() == pin;
}

class RemoteGateway {
  RemoteGateway({E2eeCrypto crypto = const PlatformE2eeCrypto()})
    : _crypto = crypto;
  final E2eeCrypto _crypto;
  WebSocketChannel? _channel;
  WebSocketChannel? _openingChannel;
  StreamSubscription? _subscription;
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final _pending = <String, Completer<dynamic>>{};
  final _uuid = const Uuid();
  Completer<void>? _ready;
  String _e2eePrivateKey = '';
  String _bridgePublicKey = '';
  MobileSecureChannel? _outbound;
  MobileSecureChannel? _inbound;
  bool _e2eeRequired = false;
  int _generation = 0;
  Stream<Map<String, dynamic>> get events => _events.stream;
  bool get connected => _channel != null;
  bool get encrypted => _outbound != null && _inbound != null;
  String createRequestId() => _uuid.v4();

  Future<void> connect({
    required String relayUrl,
    required String token,
    String e2eePrivateKey = '',
    String bridgePublicKey = '',
    String lanPin = '',
  }) async {
    if (e2eePrivateKey.isEmpty || bridgePublicKey.isEmpty) {
      throw GatewayError('e2ee-key-missing', '配对的端到端加密密钥不完整，请重新配对');
    }
    await close();
    final generation = ++_generation;
    final base = Uri.parse(relayUrl);
    final query = Map<String, String>.from(base.queryParameters)
      ..remove('token')
      ..['role'] = 'client';
    final url = base.replace(queryParameters: query);
    final direct = lanPin.isEmpty ? null : _directClient(url, lanPin);
    final channel = IOWebSocketChannel.connect(
      url,
      customClient: direct,
      headers: {'authorization': 'Bearer $token'},
      connectTimeout: const Duration(seconds: 12),
      pingInterval: const Duration(seconds: 10),
    );
    _openingChannel = channel;
    try {
      await channel.ready;
    } catch (_) {
      if (generation != _generation) {
        throw GatewayError('connection-cancelled', '连接已被新的设备选择取消');
      }
      rethrow;
    } finally {
      direct?.close();
      if (identical(_openingChannel, channel)) _openingChannel = null;
    }
    if (generation != _generation) {
      try {
        await channel.sink.close();
      } catch (_) {
        // 连接已由 close() 取消。
      }
      throw GatewayError('connection-cancelled', '连接已被新的设备选择取消');
    }
    _channel = channel;
    _e2eePrivateKey = e2eePrivateKey;
    _bridgePublicKey = bridgePublicKey;
    _e2eeRequired = true;
    _outbound = null;
    _inbound = null;
    _ready = Completer<void>();
    _subscription = channel.stream.listen(
      (raw) => unawaited(_onMessage(raw, generation)),
      onDone: () => _onClosed(generation),
      onError: (_) => _onClosed(generation),
    );
    channel.sink.add(jsonEncode({'type': 'hello', 'protocol': 1}));
    try {
      await _ready!.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          throw GatewayError('handshake-timeout', 'Relay 握手超时');
        },
      );
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<dynamic> command(
    String action, [
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    final channel = _channel;
    if (channel == null) {
      throw GatewayError('disconnected', '远程连接已断开，请等待重连');
    }
    final id = _uuid.v4();
    final completer = Completer<dynamic>();
    _pending[id] = completer;
    final message = <String, dynamic>{
      'type': 'command',
      'requestId': id,
      'action': action,
      'payload': payload,
    };
    final secure = _outbound;
    if (_e2eeRequired && secure == null) {
      _pending.remove(id);
      throw GatewayError('e2ee-not-ready', '端到端加密通道尚未建立');
    }
    try {
      channel.sink.add(
        jsonEncode(
          secure == null
              ? message
              : {'type': 'sealed', 'envelope': await secure.seal(message)},
        ),
      );
    } catch (error) {
      _pending.remove(id);
      throw GatewayError('e2ee-seal-failed', '消息加密失败：$error');
    }
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        throw GatewayError('timeout', '$action 请求超时');
      },
    );
  }

  Future<Map<String, dynamic>> exchangePairing(
    String httpBase,
    String code, {
    String lanPin = '',
  }) async {
    final pair = await _crypto.generateKeyPair();
    final body = await _httpJson(
      'POST',
      '$httpBase/api/pairings/exchange',
      body: {'code': code, 'clientPublicKey': pair.publicKey},
      lanPin: lanPin,
    );
    body['_clientPrivateKey'] = pair.privateKey;
    body['_clientPublicKey'] = pair.publicKey;
    return body;
  }

  /// 校验本地 token 是否仍有效，返回设备信息。
  Future<Map<String, dynamic>> sessionInfo(
    String httpBase,
    String token, {
    String lanPin = '',
  }) => _httpJson('GET', '$httpBase/api/session', token: token, lanPin: lanPin);

  /// 活跃设备在到期前延长同一个 token，不打断现有 WebSocket 与 E2EE 身份。
  Future<Map<String, dynamic>> refreshSession(
    String httpBase,
    String token, {
    String lanPin = '',
  }) => _httpJson(
    'POST',
    '$httpBase/api/session/refresh',
    token: token,
    lanPin: lanPin,
  );

  /// 注销设备 token（取消配对）。
  Future<void> revokeSession(
    String httpBase,
    String token, {
    String lanPin = '',
  }) => _httpJson(
    'DELETE',
    '$httpBase/api/session',
    token: token,
    lanPin: lanPin,
  );

  Future<Map<String, dynamic>> _httpJson(
    String method,
    String url, {
    Map<String, dynamic>? body,
    String? token,
    String lanPin = '',
  }) async {
    final request = http.Request(method, Uri.parse(url))
      ..headers['content-type'] = 'application/json';
    if (token != null && token.isNotEmpty) {
      request.headers['authorization'] = 'Bearer $token';
    }
    if (body != null) request.body = jsonEncode(body);
    final client = lanPin.isEmpty
        ? http.Client()
        : IOClient(_directClient(request.url, lanPin));
    if (lanPin.isNotEmpty) request.followRedirects = false;
    try {
      final streamed = await client
          .send(request)
          .timeout(const Duration(seconds: 15));
      final text = await streamed.stream.bytesToString();
      Map<String, dynamic> decoded;
      try {
        decoded = (jsonDecode(text) as Map).cast<String, dynamic>();
      } catch (_) {
        throw GatewayError('bad-response', '服务器返回了无法解析的响应');
      }
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        final error = decoded['error'];
        if (error is Map) {
          throw GatewayError(
            '${error['code'] ?? 'request-failed'}',
            '${error['message'] ?? error['code'] ?? '请求失败'}',
          );
        }
        throw GatewayError(
          '${error ?? 'request-failed'}',
          '${decoded['message'] ?? '请求失败（${streamed.statusCode}）'}',
        );
      }
      return decoded;
    } on HandshakeException {
      if (lanPin.isEmpty) rethrow;
      throw GatewayError('lan-certificate', '电脑证书与二维码不符或已过期，请检查电脑并重新扫码');
    } on TimeoutException {
      throw GatewayError(
        'timeout',
        lanPin.isEmpty ? '连接 Relay 超时，请检查地址与网络' : '局域网连接超时，请检查同一网络和电脑防火墙',
      );
    } on GatewayError {
      rethrow;
    } catch (error) {
      throw GatewayError(
        'network',
        lanPin.isEmpty
            ? '无法连接 Relay：$error'
            : '无法直连电脑，请确认手机和电脑在同一局域网，地址变动后请重新扫码',
      );
    } finally {
      client.close();
    }
  }

  Future<void> _onMessage(dynamic raw, int generation) async {
    if (generation != _generation) return;
    Map<String, dynamic> message;
    try {
      message = (jsonDecode('$raw') as Map).cast<String, dynamic>();
    } catch (_) {
      return;
    }
    final type = '${message['type']}';
    if (type == 'ready') {
      final clientId = '${message['id'] ?? ''}';
      if ((_ready?.isCompleted ?? true) ||
          message['role'] != 'client' ||
          clientId.isEmpty) {
        await _securityFailure('handshake-invalid', 'Relay 返回了无效或重复的握手响应');
        return;
      }
      if (_e2eePrivateKey.isNotEmpty && _bridgePublicKey.isNotEmpty) {
        try {
          final key = await _crypto.deriveSessionKey(
            _e2eePrivateKey,
            _bridgePublicKey,
            'dsh-remote/e2ee/v1:$clientId',
          );
          _outbound = MobileSecureChannel(
            _crypto,
            key,
            '$clientId/client-to-bridge',
          );
          _inbound = MobileSecureChannel(
            _crypto,
            key,
            '$clientId/bridge-to-client',
          );
        } catch (error) {
          if (!(_ready?.isCompleted ?? true)) {
            _ready!.completeError(
              GatewayError('e2ee-setup-failed', '端到端加密初始化失败：$error'),
            );
          }
          return;
        }
      }
      if (!(_ready?.isCompleted ?? true)) _ready!.complete();
      _events.add(message);
      return;
    }
    if (type == 'sealed') {
      final secure = _inbound;
      if (secure == null) {
        await _securityFailure('e2ee-not-ready', '收到密文但安全通道尚未建立');
        return;
      }
      try {
        final opened = await secure.open(
          Map<String, dynamic>.from(message['envelope'] as Map),
        );
        if (generation != _generation) return;
        await _dispatch(opened);
      } catch (_) {
        await _securityFailure('e2ee-auth-failed', '加密报文校验失败');
      }
      return;
    }
    // E2EE 配对中，Relay 只能看到并产生握手、心跳和少量传输层失败。
    // 业务成功响应、会话更新、审批等必须来自 Bridge 的 sealed 信封，
    // 否则被攻陷的 Relay 就能伪造模型输出或审批卡片。
    if (_e2eeRequired && !_allowedE2eePlaintext(message)) {
      await _securityFailure('e2ee-plaintext-rejected', '已拒绝未加密的远程业务报文');
      return;
    }
    await _dispatch(message);
  }

  static const _transportErrorCodes = {
    'device-offline',
    'session-expired',
    'rate-limited',
    'invalid-json',
    'e2ee-required',
    'e2ee-not-configured',
  };

  bool _allowedE2eePlaintext(Map<String, dynamic> message) {
    final type = '${message['type']}';
    if (type == 'ping' || type == 'pong') return true;
    // 设备 WebSocket 已断开是 Relay 自己观察到的传输状态，不是 Bridge 业务数据。
    if (type == 'bridge.status' && message['acp'] == 'offline') return true;
    if (type != 'response' && type != 'error') return false;
    final error = message['error'];
    if (error is! Map || message['result'] != null) return false;
    return _transportErrorCodes.contains('${error['code'] ?? ''}');
  }

  Future<void> _securityFailure(String code, String message) async {
    _events.add({
      'type': 'error',
      'error': {'code': code, 'message': message},
    });
    _failPending(code, message);
    if (!(_ready?.isCompleted ?? true)) {
      _ready!.completeError(GatewayError(code, message));
    }
    try {
      await _channel?.sink.close(4008, code);
    } catch (_) {
      // 连接可能已经由对端关闭。
    }
  }

  Future<void> _dispatch(Map<String, dynamic> message) async {
    final type = '${message['type']}';
    if (type == 'response') {
      final pending = _pending.remove('${message['requestId']}');
      final error = message['error'];
      if (error != null) {
        if (error is Map) {
          pending?.completeError(
            GatewayError(
              '${error['code'] ?? 'remote-error'}',
              '${error['message'] ?? error['code'] ?? '远程调用失败'}',
            ),
          );
        } else {
          pending?.completeError(GatewayError('$error', '$error'));
        }
      } else {
        pending?.complete(message['result']);
      }
      return;
    }
    if (type == 'ping') {
      _channel?.sink.add(jsonEncode({'type': 'pong', 'at': message['at']}));
      return;
    }
    if (type == 'pong') return;
    if (type == 'error') {
      final error = message['error'];
      final code = error is Map
          ? '${error['code'] ?? 'remote-error'}'
          : '$error';
      final text = error is Map
          ? '${error['message'] ?? error['code'] ?? '远程错误'}'
          : '$error';
      // Relay 既可能用 response 也可能用 error 回带 requestId 的失败，
      // 两种都要立刻结束挂起请求，不能等到 30 秒超时。
      final requestId = message['requestId'];
      if (requestId != null) {
        _pending.remove('$requestId')?.completeError(GatewayError(code, text));
      } else {
        _events.add({
          'type': 'error',
          'error': {'code': code, 'message': text},
        });
      }
      return;
    }
    _events.add(message);
  }

  void _failPending(String code, String message) {
    for (final pending in _pending.values) {
      if (!pending.isCompleted) {
        pending.completeError(GatewayError(code, message));
      }
    }
    _pending.clear();
  }

  void _onClosed(int generation) {
    if (generation != _generation || _channel == null) return;
    _channel = null;
    _failPending('disconnected', '远程连接已断开');
    if (!(_ready?.isCompleted ?? true)) {
      _ready!.completeError(GatewayError('disconnected', 'Relay 握手前已断开'));
    }
    _outbound = null;
    _inbound = null;
    _e2eeRequired = false;
    _events.add({'type': 'disconnected'});
  }

  Future<void> close() async {
    _generation++;
    final openingChannel = _openingChannel;
    _openingChannel = null;
    if (openingChannel != null) {
      try {
        await openingChannel.sink.close();
      } catch (_) {
        // 尚未完成握手的连接可能已经失败。
      }
    }
    await _subscription?.cancel();
    _subscription = null;
    final channel = _channel;
    _channel = null;
    if (channel != null) {
      try {
        await channel.sink.close();
      } catch (_) {
        // 关闭失败不影响后续重连。
      }
    }
    _failPending('disconnected', '远程连接已关闭');
    if (!(_ready?.isCompleted ?? true)) {
      _ready!.completeError(GatewayError('disconnected', 'Relay 握手已取消'));
    }
    _outbound = null;
    _inbound = null;
    _e2eeRequired = false;
  }
}
