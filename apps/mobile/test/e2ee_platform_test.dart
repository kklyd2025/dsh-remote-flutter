import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_remote/e2ee_platform.dart';

class EchoCrypto implements E2eeCrypto {
  @override
  Future<E2eeKeyPair> generateKeyPair() async =>
      const E2eeKeyPair(privateKey: 'private', publicKey: 'public');
  @override
  Future<String> deriveSessionKey(
    String privateKey,
    String peerPublicKey,
    String context,
  ) async => 'key';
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

class ReorderingCrypto extends EchoCrypto {
  final sealCompletionOrder = <int>[];
  final openCompletionOrder = <int>[];

  @override
  Future<Map<String, dynamic>> seal(
    String key,
    String context,
    int sequence,
    Map<String, dynamic> message,
  ) async {
    await Future<void>.delayed(
      sequence == 1
          ? const Duration(milliseconds: 30)
          : Duration.zero,
    );
    sealCompletionOrder.add(sequence);
    return super.seal(key, context, sequence, message);
  }

  @override
  Future<Map<String, dynamic>> open(
    String key,
    String context,
    Map<String, dynamic> envelope,
  ) async {
    final sequence = (envelope['sequence'] as num).toInt();
    await Future<void>.delayed(
      sequence == 1
          ? const Duration(milliseconds: 30)
          : Duration.zero,
    );
    openCompletionOrder.add(sequence);
    return super.open(key, context, envelope);
  }
}

void main() {
  test('MobileSecureChannel 序号递增并拒绝重放', () async {
    final sender = MobileSecureChannel(EchoCrypto(), 'key', 'client/out');
    final receiver = MobileSecureChannel(EchoCrypto(), 'key', 'client/out');
    final first = await sender.seal({'type': 'command'});
    final second = await sender.seal({'type': 'command-2'});
    expect(first['sequence'], 1);
    expect(second['sequence'], 2);
    expect((await receiver.open(first))['type'], 'command');
    await expectLater(receiver.open(first), throwsStateError);
    expect((await receiver.open(second))['type'], 'command-2');
  });

  test('MobileSecureChannel 串行处理并发原生密码调用，保持线路序号', () async {
    final crypto = ReorderingCrypto();
    final sender = MobileSecureChannel(crypto, 'key', 'client/out');
    final sealed = await Future.wait([
      sender.seal({'type': 'first'}),
      sender.seal({'type': 'second'}),
    ]);
    expect(crypto.sealCompletionOrder, [1, 2]);
    expect(sealed.map((item) => item['sequence']), [1, 2]);

    final receiver = MobileSecureChannel(crypto, 'key', 'client/out');
    final opened = await Future.wait([
      receiver.open(sealed[0]),
      receiver.open(sealed[1]),
    ]);
    expect(crypto.openCompletionOrder, [1, 2]);
    expect(opened.map((item) => item['type']), ['first', 'second']);
    await expectLater(receiver.open(sealed[1]), throwsStateError);
  });
}
