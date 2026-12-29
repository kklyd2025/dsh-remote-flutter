import 'package:dsh_remote/pairing_link.dart';
import 'package:flutter_test/flutter_test.dart';

const bridgeKey =
    'BAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE';

void main() {
  test('直连码仅允许私网地址并且必须包含证书指纹和电脑公钥', () {
    final pin = 'a' * 64;
    final code = 'b' * 32;
    final qr =
        'dsh-remote://lan?address=192.168.1.9%3A49732&key=$bridgeKey&pin=$pin&code=$code';
    final link = PairingLink.parse(
      qr,
      fallbackRelayHttp: 'https://other.test',
      fallbackRelayWs: 'wss://other.test/ws',
    )!;
    expect(link.relayHttp, 'https://192.168.1.9:49732');
    expect(link.relayWs, 'wss://192.168.1.9:49732/ws');
    expect(link.lanPin, pin);
    expect(validLanEndpoint('172.31.3.4:49732', pin), isTrue);
    expect(validLanEndpoint('10.0.0.1:49732', pin), isTrue);
    for (final invalid in [
      for (final h in [
        '127.0.0.1',
        '1.2.3.4',
        '172.32.0.2',
        '10.256.1.1',
        '192.168.01.1',
        '10.0.0.1@evil.test',
        'localhost',
      ])
        qr.replaceFirst('192.168.1.9', h),
      qr.replaceFirst('49732', '443'),
      qr.replaceFirst('49732', '70000'),
      qr.replaceFirst('&pin=$pin', ''),
      qr.replaceFirst('&key=$bridgeKey', ''),
      qr.replaceFirst(pin, 'short'),
      qr.replaceFirst(code, '1234'),
      '$qr&pin=$pin',
      '$qr&relay=https://example.com',
      '$qr#bad',
    ]) {
      expect(
        PairingLink.parse(
          invalid,
          fallbackRelayHttp: 'https://other.test',
          fallbackRelayWs: 'wss://other.test/ws',
        ),
        isNull,
      );
    }
  });

  test('解析 Bridge 生成的安全配对链接', () {
    final link = PairingLink.parse(
      'dsh-remote://pair?relay=https%3A%2F%2Frelay.example.com&ws=wss%3A%2F%2Frelay.example.com%2Fws&code=ABC123&key=$bridgeKey',
    );
    expect(link?.code, 'ABC123');
    expect(link?.relayHttp, 'https://relay.example.com');
    expect(link?.relayWs, 'wss://relay.example.com/ws');
    expect(link?.bridgePublicKey, bridgeKey);
  });

  test('缺少地址时使用编译期默认 Relay', () {
    final link = PairingLink.parse(
      'dsh-remote://pair?code=ABC123&key=$bridgeKey',
      fallbackRelayHttp: 'https://relay.example.com',
      fallbackRelayWs: 'wss://relay.example.com/ws',
    );
    expect(link?.code, 'ABC123');
  });

  test('拒绝非配对链接与明文 Relay', () {
    expect(PairingLink.parse('https://example.com'), isNull);
    expect(
      PairingLink.parse(
        'dsh-remote://pair?code=ABC123&relay=http%3A%2F%2Frelay.example.com&ws=ws%3A%2F%2Frelay.example.com&key=$bridgeKey',
      ),
      isNull,
    );
    expect(
      PairingLink.parse(
        'dsh-remote://pair?code=ABC123&relay=https%3A%2F%2Frelay.example.com&ws=wss%3A%2F%2Fevil.example.com%2Fws&key=$bridgeKey',
      ),
      isNull,
    );
    expect(
      PairingLink.parse(
        'dsh-remote://pair?code=ABC123&relay=https%3A%2F%2Frelay.example.com&ws=wss%3A%2F%2Frelay.example.com%2Fws',
      ),
      isNull,
    );
    expect(validBridgePublicKey('not-a-key'), isFalse);
    expect(validBridgePublicKey(bridgeKey), isTrue);
    expect(
      relayEndpointsAreSecureAndMatched(
        'https://relay.example.com',
        'wss://relay.example.com:8443/ws',
      ),
      isFalse,
    );
    expect(
      relayEndpointsAreSecureAndMatched(
        'https://user:secret@relay.example.com',
        'wss://relay.example.com/ws',
      ),
      isFalse,
    );
  });
}
