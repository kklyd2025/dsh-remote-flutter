import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_remote/models.dart';
import 'package:dsh_remote/pairing_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const storage = FlutterSecureStorage();

  test('空存储返回空列表', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = PairingStore(storage);
    expect(await store.load(), isEmpty);
    expect(await store.activeDeviceId(), isNull);
  });

  test('保存后可读回，并记住当前电脑', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = PairingStore(storage);
    const pairing = Pairing(
      deviceId: 'office-pc',
      name: '工作电脑',
      platform: 'win32',
      relayHttp: 'http://127.0.0.1:8787',
      relayUrl: 'ws://127.0.0.1:8787/ws',
      token: 'tok',
    );
    await store.save([pairing]);
    await store.setActive(pairing.deviceId);
    final restored = await store.load();
    expect(restored.single.deviceId, 'office-pc');
    expect(restored.single.token, 'tok');
    expect(await store.activeDeviceId(), 'office-pc');
    await store.clearActive();
    expect(await store.activeDeviceId(), isNull);
  });

  test('旧版单 token 数据自动迁移成配对记录', () async {
    FlutterSecureStorage.setMockInitialValues({
      'accessToken': 'legacy-token',
      'deviceId': 'legacy-pc',
      'relayHttp': 'https://relay.example.com',
      'relayUrl': 'wss://relay.example.com/ws',
    });
    final store = PairingStore(storage);
    final restored = await store.load();
    expect(restored.single.deviceId, 'legacy-pc');
    expect(restored.single.token, 'legacy-token');
    expect(restored.single.relayUrl, 'wss://relay.example.com/ws');
    expect(await store.activeDeviceId(), 'legacy-pc');
    // 迁移后旧键必须清掉，避免下次启动重复迁移。
    expect(await storage.read(key: 'accessToken'), isNull);
    expect(await storage.read(key: 'deviceId'), isNull);
  });

  test('损坏的存储不会抛错', () async {
    FlutterSecureStorage.setMockInitialValues({'pairings': '{not-json'});
    final store = PairingStore(storage);
    expect(await store.load(), isEmpty);
  });

  test('忽略缺少 deviceId 的记录', () async {
    FlutterSecureStorage.setMockInitialValues({
      'pairings': jsonEncode([
        {'deviceId': 'pc-1', 'token': 'a'},
        {'token': 'missing-id'},
      ]),
    });
    final store = PairingStore(storage);
    final restored = await store.load();
    expect(restored.length, 1);
    expect(restored.single.deviceId, 'pc-1');
  });

  test('待吊销 token 以最小字段持久化、去重并可清空', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = PairingStore(storage);
    const first = PendingRevocation(
      deviceId: 'pc-1',
      relayHttp: 'https://relay.example.com',
      token: 'old-token',
      queuedAt: 1,
    );
    const replacement = PendingRevocation(
      deviceId: 'pc-1',
      relayHttp: 'https://relay.example.com',
      token: 'old-token',
      queuedAt: 2,
    );

    await store.queueRevocation(first);
    await store.queueRevocation(replacement);

    final restored = await store.loadPendingRevocations();
    expect(restored, hasLength(1));
    expect(restored.single.deviceId, 'pc-1');
    expect(restored.single.queuedAt, 2);
    final raw = await storage.read(key: 'pendingRevocations');
    expect(raw, isNot(contains('phone-private')));

    await store.savePendingRevocations(const []);
    expect(await store.loadPendingRevocations(), isEmpty);
    expect(await storage.read(key: 'pendingRevocations'), isNull);
  });

  test('损坏或字段不完整的待吊销记录安全忽略', () async {
    FlutterSecureStorage.setMockInitialValues({
      'pendingRevocations': jsonEncode([
        {'deviceId': 'missing-token', 'relayHttp': 'https://relay.example.com'},
        {'deviceId': 'missing-relay', 'token': 'token'},
      ]),
    });
    final store = PairingStore(storage);
    expect(await store.loadPendingRevocations(), isEmpty);

    await storage.write(key: 'pendingRevocations', value: '{broken');
    expect(await store.loadPendingRevocations(), isEmpty);
  });
}
