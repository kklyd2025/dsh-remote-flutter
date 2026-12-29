import 'package:dsh_remote/push_service.dart';
import 'package:dsh_remote/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iOS 推送提供方只接受 apns，否则安全回退 fcm', () {
    expect(normalizeIosPushProvider(' APNS '), 'apns');
    expect(normalizeIosPushProvider('fcm'), 'fcm');
    expect(normalizeIosPushProvider('unknown'), 'fcm');
  });

  test('通知打开目标包含来源设备与会话', () {
    final target = pushOpenTargetFromData({
      'deviceId': 'office-pc',
      'sessionId': 'session-1',
      'kind': 'completed',
    });

    expect(target, isNotNull);
    expect(target!.deviceId, 'office-pc');
    expect(target.sessionId, 'session-1');
    expect(target.kind, 'completed');
  });

  test('同一设备的相同 eventId 只打开一次，旧通知保持兼容', () {
    final deduper = PushOpenDeduper(capacity: 2);
    const first = PushOpenTarget(
      deviceId: 'pc-1',
      sessionId: 'session-1',
      eventId: 'event-1',
    );
    expect(deduper.accept(first), isTrue);
    expect(deduper.accept(first), isFalse);
    expect(
      deduper.accept(
        const PushOpenTarget(
          deviceId: 'pc-2',
          sessionId: 'session-1',
          eventId: 'event-1',
        ),
      ),
      isTrue,
    );
    expect(deduper.accept(const PushOpenTarget(sessionId: 'legacy')), isTrue);
  });

  test('兼容旧通知并拒绝没有会话标识的通知', () {
    final legacy = pushOpenTargetFromData({'sessionId': 'legacy-session'});
    expect(legacy, isNotNull);
    expect(legacy!.deviceId, isEmpty);
    expect(pushOpenTargetFromData({'deviceId': 'office-pc'}), isNull);
  });

  test('推送刷新覆盖所有有效配对并去除重复会话', () {
    const first = Pairing(
      deviceId: 'office-pc',
      name: '办公室',
      platform: 'win32',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'token-a',
    );
    const second = Pairing(
      deviceId: 'home-pc',
      name: '家里',
      platform: 'darwin',
      relayHttp: 'https://relay.example.com',
      relayUrl: 'wss://relay.example.com/ws',
      token: 'token-b',
    );
    final pairings = pushRegistrationPairings([
      first,
      second,
      first,
      const Pairing(
        deviceId: '',
        name: '',
        platform: '',
        relayHttp: '',
        relayUrl: '',
        token: '',
      ),
    ]);

    expect(pairings.map((item) => item.deviceId), ['office-pc', 'home-pc']);
  });
}
