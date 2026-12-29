import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'models.dart';

class PendingRevocation {
  const PendingRevocation({
    required this.deviceId,
    required this.relayHttp,
    required this.token,
    required this.queuedAt,
    this.lanPin = '',
  });

  final String deviceId;
  final String relayHttp;
  final String token;
  final int queuedAt;
  final String lanPin;

  String get key => '$relayHttp\n$token';

  Map<String, dynamic> toJson() => {
    'deviceId': deviceId,
    'relayHttp': relayHttp,
    'token': token,
    'queuedAt': queuedAt,
    if (lanPin.isNotEmpty) 'lanPin': lanPin,
  };

  factory PendingRevocation.fromJson(Map<String, dynamic> json) =>
      PendingRevocation(
        deviceId: '${json['deviceId'] ?? ''}'.trim(),
        relayHttp: '${json['relayHttp'] ?? ''}'.trim(),
        token: '${json['token'] ?? ''}'.trim(),
        lanPin: '${json['lanPin'] ?? ''}',
        queuedAt: (json['queuedAt'] as num?)?.toInt() ?? 0,
      );
}

/// 已配对电脑的持久化列表。token 只落在系统安全存储里。
///
/// 兼容读取旧版本的单个 `accessToken`/`deviceId`，由 AppController 在恢复时
/// 识别为缺少 E2EE 密钥并安全移除，提示用户重新扫码。
class PairingStore {
  PairingStore(this.storage);
  final FlutterSecureStorage storage;

  static const _pairingsKey = 'pairings';
  static const _activeKey = 'activeDeviceId';
  static const _pendingRevocationsKey = 'pendingRevocations';

  Future<List<Pairing>> load() async {
    final raw = await storage.read(key: _pairingsKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        return asList(jsonDecode(raw))
            .map(asMap)
            .where((item) => '${item['deviceId'] ?? ''}'.isNotEmpty)
            .map(Pairing.fromJson)
            .toList();
      } catch (_) {
        // 存储损坏时按空列表处理，让用户重新配对，而不是白屏。
      }
    }
    return _migrateLegacy();
  }

  Future<List<Pairing>> _migrateLegacy() async {
    final token = await storage.read(key: 'accessToken') ?? '';
    final deviceId = await storage.read(key: 'deviceId') ?? '';
    if (token.isEmpty || deviceId.isEmpty) return const [];
    final relayHttp = await storage.read(key: 'relayHttp') ?? '';
    final relayUrl = await storage.read(key: 'relayUrl') ?? '';
    final migrated = Pairing(
      deviceId: deviceId,
      name: deviceId,
      platform: '',
      relayHttp: relayHttp,
      relayUrl: relayUrl,
      token: token,
      lastUsedAt: DateTime.now().millisecondsSinceEpoch,
    );
    await save([migrated]);
    await setActive(deviceId);
    for (final key in ['accessToken', 'deviceId', 'relayUrl', 'relayHttp']) {
      await storage.delete(key: key);
    }
    return [migrated];
  }

  Future<void> save(List<Pairing> pairings) => storage.write(
    key: _pairingsKey,
    value: jsonEncode(pairings.map((item) => item.toJson()).toList()),
  );

  Future<String?> activeDeviceId() => storage.read(key: _activeKey);

  Future<void> setActive(String deviceId) =>
      storage.write(key: _activeKey, value: deviceId);

  Future<void> clearActive() => storage.delete(key: _activeKey);

  Future<List<PendingRevocation>> loadPendingRevocations() async {
    final raw = await storage.read(key: _pendingRevocationsKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final unique = <String, PendingRevocation>{};
      for (final item in asList(jsonDecode(raw)).map(asMap)) {
        final pending = PendingRevocation.fromJson(item);
        if (pending.relayHttp.isEmpty || pending.token.isEmpty) continue;
        unique[pending.key] = pending;
      }
      return unique.values.toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<void> savePendingRevocations(
    Iterable<PendingRevocation> pending,
  ) async {
    final unique = <String, PendingRevocation>{
      for (final item in pending)
        if (item.relayHttp.isNotEmpty && item.token.isNotEmpty) item.key: item,
    };
    if (unique.isEmpty) {
      await storage.delete(key: _pendingRevocationsKey);
      return;
    }
    await storage.write(
      key: _pendingRevocationsKey,
      value: jsonEncode(unique.values.map((item) => item.toJson()).toList()),
    );
  }

  Future<void> queueRevocation(PendingRevocation pending) async {
    final items = await loadPendingRevocations();
    await savePendingRevocations([...items, pending]);
  }

  Future<void> clear() async {
    await storage.delete(key: _pairingsKey);
    await storage.delete(key: _activeKey);
    // 待吊销 token 不能随本地配对一起丢弃，否则远端会话可能继续有效。
  }
}
