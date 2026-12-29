import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:http/http.dart' as http;
import 'models.dart';

const _apiKey = String.fromEnvironment('DSH_FIREBASE_API_KEY');
const _projectId = String.fromEnvironment('DSH_FIREBASE_PROJECT_ID');
const _senderId = String.fromEnvironment('DSH_FIREBASE_SENDER_ID');
const _androidAppId = String.fromEnvironment('DSH_FIREBASE_ANDROID_APP_ID');
const _iosAppId = String.fromEnvironment('DSH_FIREBASE_IOS_APP_ID');
const _iosBundleId = String.fromEnvironment('DSH_IOS_BUNDLE_ID');
const _iosPushProvider = String.fromEnvironment(
  'DSH_IOS_PUSH_PROVIDER',
  defaultValue: 'fcm',
);

String normalizeIosPushProvider(String value) =>
    value.trim().toLowerCase() == 'apns' ? 'apns' : 'fcm';

class PushOpenTarget {
  const PushOpenTarget({
    required this.sessionId,
    this.deviceId = '',
    this.eventId = '',
    this.kind = '',
  });

  final String deviceId;
  final String sessionId;
  final String eventId;
  final String kind;
}

PushOpenTarget? pushOpenTargetFromData(Map<String, dynamic> data) {
  final sessionId = '${data['sessionId'] ?? ''}'.trim();
  if (sessionId.isEmpty) return null;
  return PushOpenTarget(
    deviceId: '${data['deviceId'] ?? ''}'.trim(),
    sessionId: sessionId,
    eventId: '${data['eventId'] ?? ''}'.trim(),
    kind: '${data['kind'] ?? ''}'.trim(),
  );
}

class PushOpenDeduper {
  PushOpenDeduper({this.capacity = 128});

  final int capacity;
  final _seen = <String>{};
  final _order = <String>[];

  bool accept(PushOpenTarget target) {
    if (target.eventId.isEmpty) return true;
    final key = '${target.deviceId}\n${target.eventId}';
    if (!_seen.add(key)) return false;
    _order.add(key);
    while (_order.length > capacity) {
      _seen.remove(_order.removeAt(0));
    }
    return true;
  }
}

List<Pairing> pushRegistrationPairings(Iterable<Pairing> pairings) {
  final unique = <String, Pairing>{};
  for (final pairing in pairings) {
    if (pairing.isLan ||
        pairing.deviceId.isEmpty ||
        pairing.relayHttp.isEmpty ||
        pairing.token.isEmpty) {
      continue;
    }
    unique['${pairing.relayHttp}\n${pairing.token}'] = pairing;
  }
  return unique.values.toList(growable: false);
}

/// Android/默认 iOS 使用构建参数注入的 Firebase；iOS 也可选择原生 APNs。
/// 未配置时安全禁用，不影响配对和远程主链路。
class PushService {
  final registrationStatus = ValueNotifier<String>('尚未注册');
  void _report(String status) {
    if (!_disposed) registrationStatus.value = status;
  }

  static const _nativePush = MethodChannel('com.dshremote/push');
  StreamSubscription<String>? _refresh;
  StreamSubscription<RemoteMessage>? _openedSubscription;
  final _openedTargets = StreamController<PushOpenTarget>.broadcast();
  final _openDeduper = PushOpenDeduper();
  final _alertDeduper = PushOpenDeduper();
  bool get localAndroid => Platform.isAndroid && !configured;

  Future<void> refreshLocal() async {
    if (!localAndroid || _disposed) return;
    final enabled = await _nativePush.invokeMethod<bool>('enabled') == true;
    _report(enabled ? '本机提醒已开启 · 仅在后台保持连接时接收' : '未开启 · 无需 Google 服务');
  }

  Future<void> testLocal() async {
    if (!localAndroid || _disposed) return;
    try {
      if (await _nativePush.invokeMethod<bool>('permission') != true) {
        _report('请在系统设置中允许通知');
        await _nativePush.invokeMethod<void>('settings');
        return;
      }
      await _nativePush.invokeMethod<bool>('notify', {'kind': 'test'});
      await refreshLocal();
    } catch (_) {
      _report('无法发送测试通知，请检查系统设置');
    }
  }

  Future<void> notifyLocal(
    String deviceId,
    String sessionId,
    String kind,
    String eventId,
  ) async {
    if (!localAndroid || _disposed || deviceId.isEmpty || sessionId.isEmpty) {
      return;
    }
    final data = {
      'deviceId': deviceId,
      'sessionId': sessionId,
      'kind': kind,
      'eventId': eventId,
    };
    if (!_alertDeduper.accept(pushOpenTargetFromData(data)!)) return;
    try {
      await _nativePush.invokeMethod<bool>('notify', data);
    } catch (_) {
      _report('系统通知发送失败');
    }
  }

  List<Pairing> _pairings = const [];
  bool _initialMessageHandled = false;
  String _registeredKey = '';
  int _configurationVersion = 0;
  bool _nativeHandlerInstalled = false;
  bool _disposed = false;
  Future<void> _configurationWork = Future<void>.value();

  Stream<PushOpenTarget> get openedTargets => _openedTargets.stream;

  bool get _usesDirectApns =>
      Platform.isIOS && normalizeIosPushProvider(_iosPushProvider) == 'apns';

  bool get configured =>
      (Platform.isAndroid || Platform.isIOS) &&
      (_usesDirectApns ||
          (_apiKey.isNotEmpty &&
              _projectId.isNotEmpty &&
              _senderId.isNotEmpty &&
              (Platform.isAndroid
                  ? _androidAppId.isNotEmpty
                  : _iosAppId.isNotEmpty)));

  Future<void> configure(Pairing pairing) => configureAll([pairing]);

  Future<void> configureAll(Iterable<Pairing> pairings) {
    if (_disposed) return Future<void>.value();
    final snapshot = List<Pairing>.of(pairings);
    final result = _configurationWork.then((_) async {
      if (_disposed) return;
      try {
        await _configureAll(snapshot);
      } catch (_) {
        _report('注册失败，请检查通知权限和网络连接。');
        rethrow;
      }
    });
    // 后一次配置必须等待前一次结束；单次失败仍返回给调用方，但不能把
    // 整条队列永久置为失败状态。
    _configurationWork = result.then<void>((_) {}, onError: (_, _) {});
    return result;
  }

  Future<void> _configureAll(List<Pairing> pairings) async {
    if (localAndroid) {
      if (!_nativeHandlerInstalled) {
        _nativeHandlerInstalled = true;
        _nativePush.setMethodCallHandler(_handleNativePushCall);
        final initial = await _nativePush.invokeMapMethod<String, dynamic>(
          'initialNotification',
        );
        if (initial != null) _emitOpenedData(initial);
      }
      await refreshLocal();
      return;
    }
    if (!configured || (!Platform.isAndroid && !Platform.isIOS)) return;
    _pairings = pushRegistrationPairings(pairings);
    final configurationVersion = ++_configurationVersion;
    if (_pairings.isEmpty) {
      _registeredKey = '';
      _report('尚未配对');
      return;
    }
    _report('正在注册…');
    if (_usesDirectApns) {
      if (!_nativeHandlerInstalled) {
        _nativeHandlerInstalled = true;
        _nativePush.setMethodCallHandler(_handleNativePushCall);
      }
      final initial = await _nativePush.invokeMapMethod<String, dynamic>(
        'initialNotification',
      );
      if (initial != null) _emitOpenedData(initial);
      final token = await _nativePush.invokeMethod<String>('configure');
      if (token != null && token.isNotEmpty) {
        await _registerAll(token, configurationVersion, platform: 'apns');
      }
      return;
    }
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(
        options: FirebaseOptions(
          apiKey: _apiKey,
          appId: Platform.isAndroid ? _androidAppId : _iosAppId,
          messagingSenderId: _senderId,
          projectId: _projectId,
          iosBundleId: Platform.isIOS && _iosBundleId.isNotEmpty
              ? _iosBundleId
              : null,
        ),
      );
    }
    final messaging = FirebaseMessaging.instance;
    _openedSubscription ??= FirebaseMessaging.onMessageOpenedApp.listen(
      _emitOpenedSession,
    );
    if (!_initialMessageHandled) {
      _initialMessageHandled = true;
      final initial = await messaging.getInitialMessage();
      if (initial != null) _emitOpenedSession(initial);
    }
    final settings = await messaging.requestPermission(
      alert: true,
      badge: true,
      sound: true,
    );
    if (settings.authorizationStatus == AuthorizationStatus.denied) {
      _report('系统通知权限未开启');
      return;
    }
    final token = await messaging.getToken();
    if (token != null && token.isNotEmpty) {
      await _registerAll(token, configurationVersion, platform: 'fcm');
    } else {
      _report('尚未获取设备通知令牌');
    }
    _refresh ??= messaging.onTokenRefresh.listen((token) {
      _registeredKey = '';
      unawaited(
        _registerAll(
          token,
          _configurationVersion,
          platform: 'fcm',
        ).catchError((_) {}),
      );
    });
  }

  Future<dynamic> _handleNativePushCall(MethodCall call) async {
    if (call.method == 'token') {
      final token = '${call.arguments ?? ''}'.trim();
      if (token.isNotEmpty) {
        _registeredKey = '';
        unawaited(
          _registerAll(
            token,
            _configurationVersion,
            platform: 'apns',
          ).catchError((_) {}),
        );
      }
    } else if (call.method == 'opened' && call.arguments is Map) {
      _emitOpenedData((call.arguments as Map).cast<String, dynamic>());
    }
    return null;
  }

  void _emitOpenedSession(RemoteMessage message) {
    _emitOpenedData(message.data);
  }

  void _emitOpenedData(Map<String, dynamic> data) {
    final target = pushOpenTargetFromData(data);
    if (target != null && _openDeduper.accept(target)) {
      _openedTargets.add(target);
    }
  }

  Future<void> _register(
    Pairing pairing,
    String token, {
    required String platform,
  }) async {
    final endpoint = Uri.parse(
      '${pairing.relayHttp.replaceAll(RegExp(r'/+$'), '')}/api/push',
    );
    final response = await http
        .post(
          endpoint,
          headers: {
            'authorization': 'Bearer ${pairing.token}',
            'content-type': 'application/json',
          },
          body: jsonEncode({'platform': platform, 'token': token}),
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('push registration failed: ${response.statusCode}');
    }
  }

  Future<void> _registerAll(
    String token,
    int configurationVersion, {
    required String platform,
  }) async {
    if (token.isEmpty || _pairings.isEmpty) return;
    final pairings = List<Pairing>.of(_pairings);
    final key = [
      platform,
      token,
      ...(pairings
          .map((pairing) => '${pairing.relayHttp}\n${pairing.token}')
          .toList()
        ..sort()),
    ].join('\n---\n');
    if (_registeredKey == key) {
      _report('已向中继注册');
      return;
    }
    await Future.wait(
      pairings.map((pairing) => _register(pairing, token, platform: platform)),
    );
    if (_configurationVersion == configurationVersion) {
      _registeredKey = key;
      _report('已向中继注册');
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    registrationStatus.dispose();
    await _configurationWork;
    await _refresh?.cancel();
    await _openedSubscription?.cancel();
    _refresh = null;
    _openedSubscription = null;
    _pairings = const [];
    _registeredKey = '';
    _configurationVersion++;
    if (_nativeHandlerInstalled) {
      _nativePush.setMethodCallHandler(null);
      _nativeHandlerInstalled = false;
    }
    await _openedTargets.close();
  }
}
