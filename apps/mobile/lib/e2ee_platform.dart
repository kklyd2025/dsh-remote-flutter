import 'dart:convert';
import 'package:flutter/services.dart';

class E2eeKeyPair {
  const E2eeKeyPair({required this.privateKey, required this.publicKey});
  final String privateKey;
  final String publicKey;
}

abstract class E2eeCrypto {
  Future<E2eeKeyPair> generateKeyPair();
  Future<String> deriveSessionKey(
    String privateKey,
    String peerPublicKey,
    String context,
  );
  Future<Map<String, dynamic>> seal(
    String key,
    String context,
    int sequence,
    Map<String, dynamic> message,
  );
  Future<Map<String, dynamic>> open(
    String key,
    String context,
    Map<String, dynamic> envelope,
  );
}

class PlatformE2eeCrypto implements E2eeCrypto {
  const PlatformE2eeCrypto();
  static const _channel = MethodChannel('com.dshremote/e2ee');

  @override
  Future<E2eeKeyPair> generateKeyPair() async {
    final value = Map<String, dynamic>.from(
      await _channel.invokeMapMethod<String, dynamic>('generateKeyPair') ??
          const {},
    );
    return E2eeKeyPair(
      privateKey: '${value['privateKey'] ?? ''}',
      publicKey: '${value['publicKey'] ?? ''}',
    );
  }

  @override
  Future<String> deriveSessionKey(
    String privateKey,
    String peerPublicKey,
    String context,
  ) async {
    return await _channel.invokeMethod<String>('deriveSessionKey', {
          'privateKey': privateKey,
          'peerPublicKey': peerPublicKey,
          'context': context,
        }) ??
        '';
  }

  @override
  Future<Map<String, dynamic>> seal(
    String key,
    String context,
    int sequence,
    Map<String, dynamic> message,
  ) async {
    return Map<String, dynamic>.from(
      await _channel.invokeMapMethod<String, dynamic>('seal', {
            'key': key,
            'context': context,
            'sequence': sequence,
            'plaintext': jsonEncode(message),
          }) ??
          const {},
    );
  }

  @override
  Future<Map<String, dynamic>> open(
    String key,
    String context,
    Map<String, dynamic> envelope,
  ) async {
    final plaintext = await _channel.invokeMethod<String>('open', {
      'key': key,
      'context': context,
      'envelope': envelope,
    });
    return Map<String, dynamic>.from(jsonDecode(plaintext ?? '{}') as Map);
  }
}

class MobileSecureChannel {
  MobileSecureChannel(this.crypto, this.key, this.context);
  final E2eeCrypto crypto;
  final String key;
  final String context;
  int _sendSequence = 0;
  int _receiveSequence = 0;
  Future<void> _sendTail = Future<void>.value();
  Future<void> _receiveTail = Future<void>.value();

  /// 原生密码调用是异步的；并发 seal 若按完成顺序直接发往 WebSocket，
  /// sequence=2 可能先于 sequence=1 抵达，导致对端将正常报文判作重放。
  /// 每个方向分别排队，既保持吞吐隔离，也保证线路顺序与序号一致。
  Future<Map<String, dynamic>> seal(Map<String, dynamic> message) {
    final operation = _sendTail.then(
      (_) => crypto.seal(key, context, ++_sendSequence, message),
    );
    _sendTail = operation.then<void>(
      (_) {},
      onError: (_, _) {},
    );
    return operation;
  }

  Future<Map<String, dynamic>> open(Map<String, dynamic> envelope) {
    final operation = _receiveTail.then((_) async {
      final sequence = (envelope['sequence'] as num?)?.toInt() ?? 0;
      if (sequence <= _receiveSequence) {
        throw StateError('e2ee-replay');
      }
      final message = await crypto.open(key, context, envelope);
      _receiveSequence = sequence;
      return message;
    });
    // 单个坏信封失败关闭当前调用，但不能把通道队列永久毒死；后续调用
    // 仍需走正常的序号/认证检查，由上层决定是否关闭连接。
    _receiveTail = operation.then<void>(
      (_) {},
      onError: (_, _) {},
    );
    return operation;
  }
}
