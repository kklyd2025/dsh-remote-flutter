import 'dart:async';

import 'package:dsh_remote/app_controller.dart';
import 'package:dsh_remote/device_authenticator.dart';
import 'package:dsh_remote/main.dart';
import 'package:dsh_remote/models.dart';
import 'package:dsh_remote/pairing_store.dart';
import 'package:dsh_remote/remote_gateway.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_auth/local_auth.dart';

const _pairing = Pairing(
  deviceId: 'pc-lock-test',
  name: '锁定测试电脑',
  platform: 'win32',
  relayHttp: 'https://relay.example.com',
  relayUrl: 'wss://relay.example.com/ws',
  token: 'lock-device-token',
  e2eePrivateKey: 'phone-private',
  e2eePublicKey: 'phone-public',
  bridgePublicKey: 'bridge-public',
);

class _LockTestGateway extends RemoteGateway {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final revokedTokens = <String>[];
  GatewayError? revokeError;
  int closeCalls = 0;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  bool get connected => true;

  @override
  bool get encrypted => true;

  @override
  Future<void> connect({
    required String relayUrl,
    required String token,
    String e2eePrivateKey = '',
    String bridgePublicKey = '',
    String lanPin = '',
  }) async {}

  @override
  Future<void> close() async {
    closeCalls++;
  }

  @override
  Future<void> revokeSession(
    String httpBase,
    String token, {
    String lanPin = '',
  }) async {
    revokedTokens.add(token);
    final error = revokeError;
    if (error != null) throw error;
  }

  @override
  Future<dynamic> command(
    String action, [
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    switch (action) {
      case 'session.list':
      case 'activity.list':
      case 'file.list':
      case 'git.status':
        return {'items': <dynamic>[]};
      default:
        return <String, dynamic>{};
    }
  }

  Future<void> disposeFake() => _events.close();
}

/// 跳过真实安全存储/网络恢复，仅把一台已配对电脑放进控制器，便于聚焦
/// 锁定页的状态机与恢复路径。
class _LockTestController extends AppController {
  _LockTestController({
    required List<Pairing> initialDevices,
    super.gateway,
    super.storage,
  }) : _initialDevices = initialDevices;

  final List<Pairing> _initialDevices;

  @override
  Future<void> restore() async {
    devices = _initialDevices;
    active = _initialDevices.isEmpty ? null : _initialDevices.first;
    notifyListeners();
  }
}

class _FakeAuthenticator implements DeviceAuthenticator {
  _FakeAuthenticator({required this.supported});

  bool supported;
  bool authentication = true;
  Object? error;
  Completer<bool>? pendingAuthentication;
  int supportedCalls = 0;
  int authenticateCalls = 0;

  @override
  Future<bool> isDeviceSupported() async {
    supportedCalls++;
    return supported;
  }

  @override
  Future<bool> authenticate() async {
    authenticateCalls++;
    final pending = pendingAuthentication;
    if (pending != null) {
      pendingAuthentication = null;
      return pending.future;
    }
    final failure = error;
    if (failure != null) throw failure;
    return authentication;
  }
}

typedef _Harness = ({
  _LockTestController controller,
  _LockTestGateway gateway,
  FlutterSecureStorage storage,
});

Future<_Harness> _pumpLockedApp(
  WidgetTester tester, {
  required _FakeAuthenticator auth,
  Size surfaceSize = const Size(774, 440),
}) async {
  await tester.binding.setSurfaceSize(surfaceSize);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  FlutterSecureStorage.setMockInitialValues({});
  const storage = FlutterSecureStorage();
  final gateway = _LockTestGateway();
  final controller = _LockTestController(
    initialDevices: const [_pairing],
    gateway: gateway,
    storage: storage,
  );
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await gateway.disposeFake();
  });

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const links = MethodChannel('com.dshremote/links');
  messenger.setMockMethodCallHandler(links, (call) async => null);
  addTearDown(() => messenger.setMockMethodCallHandler(links, null));

  await tester.pumpWidget(
    DshRemoteApp(controller: controller, authenticator: auth),
  );
  await _pumpFrames(tester);
  return (controller: controller, gateway: gateway, storage: storage);
}

Future<void> _pumpFrames(WidgetTester tester, {int frames = 8}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void main() {
  testWidgets('无锁屏凭据时锁定页给出设置指引和清除配对出口，状态刷新不再重复认证', (tester) async {
    final auth = _FakeAuthenticator(supported: false);
    final h = await _pumpLockedApp(tester, auth: auth);

    expect(find.text('DSH Remote 已锁定'), findsOneWidget);
    expect(find.text('请先在系统设置中启用锁屏密码或生物识别'), findsOneWidget);
    expect(find.textContaining('屏幕锁定'), findsOneWidget);
    expect(find.text('重新检测'), findsOneWidget);
    expect(find.text('清除本机配对并重新扫码'), findsOneWidget);
    expect(auth.supportedCalls, 1);
    expect(auth.authenticateCalls, 0);

    // 会话状态、重连等通知会触发 _controllerChanged；无凭据状态下不能反复
    // 调用平台认证通道。
    for (var i = 0; i < 3; i++) {
      h.controller.status = '状态刷新 $i';
      h.controller.notifyListeners();
      await tester.pump();
    }
    expect(auth.supportedCalls, 1);
    expect(find.text('DSH Remote 已锁定'), findsOneWidget);

    // 用户按指引设置锁屏后回到锁定页，点「重新检测」应真正解锁。
    auth
      ..supported = true
      ..authentication = true;
    await tester.tap(find.text('重新检测'));
    await _pumpFrames(tester);

    expect(auth.supportedCalls, 2);
    expect(auth.authenticateCalls, 1);
    expect(find.byType(HomePage), findsOneWidget);
    expect(find.text('DSH Remote 已锁定'), findsNothing);
  });

  testWidgets('取消或未通过验证后暂停自动重试，手动点击解锁可再次认证', (tester) async {
    final auth = _FakeAuthenticator(supported: true)
      ..error = const LocalAuthException(
        code: LocalAuthExceptionCode.userCanceled,
      );
    final h = await _pumpLockedApp(tester, auth: auth);

    expect(find.text('DSH Remote 已锁定'), findsOneWidget);
    expect(find.text('已取消身份验证，可再次点击解锁'), findsOneWidget);
    expect(auth.authenticateCalls, 1);

    h.controller.status = '重连状态刷新';
    h.controller.notifyListeners();
    await tester.pump();
    expect(auth.authenticateCalls, 1);

    auth
      ..error = null
      ..authentication = false;
    await tester.tap(find.text('解锁'));
    await _pumpFrames(tester);
    expect(auth.authenticateCalls, 2);
    expect(find.text('未通过身份验证，请再次点击解锁'), findsOneWidget);
    expect(find.byType(HomePage), findsNothing);

    h.controller.notifyListeners();
    await tester.pump();
    expect(auth.authenticateCalls, 2);

    auth.authentication = true;
    await tester.tap(find.text('解锁'));
    await _pumpFrames(tester);
    expect(auth.authenticateCalls, 3);
    expect(find.byType(HomePage), findsOneWidget);
  });

  testWidgets('系统报告 noCredentialsSet 时同样展示设置指引与清除配对入口', (tester) async {
    final auth = _FakeAuthenticator(supported: true)
      ..error = const LocalAuthException(
        code: LocalAuthExceptionCode.noCredentialsSet,
      );
    await _pumpLockedApp(tester, auth: auth);

    expect(find.text('请先在系统设置中启用锁屏密码或生物识别'), findsOneWidget);
    expect(find.text('重新检测'), findsOneWidget);
    expect(find.text('清除本机配对并重新扫码'), findsOneWidget);
    expect(auth.supportedCalls, 1);
    expect(auth.authenticateCalls, 1);
  });

  testWidgets('进入后台立即重新锁定，从系统设置返回前台后自动重新检测并解锁', (tester) async {
    final auth = _FakeAuthenticator(supported: false);
    final h = await _pumpLockedApp(tester, auth: auth);
    expect(find.text('DSH Remote 已锁定'), findsOneWidget);
    expect(auth.supportedCalls, 1);

    auth
      ..supported = true
      ..authentication = true;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _pumpFrames(tester);

    expect(auth.supportedCalls, 2);
    expect(auth.authenticateCalls, 1);
    expect(find.byType(HomePage), findsOneWidget);

    // 已解锁状态进入后台后必须先重新锁定；让系统认证暂时挂起，以确认
    // resumed 会再次发起认证且认证期间显示锁定页而不是旧会话。
    final pending = Completer<bool>();
    auth.pendingAuthentication = pending;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _pumpFrames(tester);
    expect(auth.authenticateCalls, 2);
    expect(find.text('DSH Remote 已锁定'), findsOneWidget);
    expect(find.byType(HomePage), findsNothing);

    pending.complete(true);
    await _pumpFrames(tester);
    expect(find.byType(HomePage), findsOneWidget);
    expect(h.controller.devices, hasLength(1));
  });

  testWidgets('无凭据时可取消清除；确认后清空本机配对、保留待吊销记录并回到扫码页', (tester) async {
    final auth = _FakeAuthenticator(supported: false);
    final h = await _pumpLockedApp(tester, auth: auth);
    expect(find.byType(HomePage), findsNothing);

    await tester.tap(find.text('清除本机配对并重新扫码'));
    await _pumpFrames(tester);
    expect(find.text('清除本机配对'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await _pumpFrames(tester);
    expect(h.controller.devices, hasLength(1));
    expect(find.text('DSH Remote 已锁定'), findsOneWidget);

    // Relay 不可达时也必须能退出锁定页，并把最小待吊销记录留在安全存储。
    h.gateway.revokeError = GatewayError('network', 'Relay 暂时不可达');
    await tester.tap(find.text('清除本机配对并重新扫码'));
    await _pumpFrames(tester);
    await tester.tap(find.text('清除'));
    await _pumpFrames(tester);

    expect(h.controller.devices, isEmpty);
    expect(h.controller.active, isNull);
    expect(h.gateway.revokedTokens, ['lock-device-token']);
    expect(h.gateway.closeCalls, greaterThanOrEqualTo(1));
    expect(find.byType(PairPage), findsOneWidget);
    expect(find.text('DSH Remote 已锁定'), findsNothing);

    final store = PairingStore(h.storage);
    expect(await store.load(), isEmpty);
    expect(await store.activeDeviceId(), isNull);
    final pending = await store.loadPendingRevocations();
    expect(pending.single.token, 'lock-device-token');
  });

  testWidgets('只读会话把思考/工具折叠为活动摘要，展开和前后台切换均不抛框架异常', (tester) async {
    final auth = _FakeAuthenticator(supported: true);
    final h = await _pumpLockedApp(
      tester,
      auth: auth,
      surfaceSize: const Size(430, 900),
    );
    const session = SessionSummary(
      id: 'session-readonly',
      title: '只读会话',
      cwd: r'D:\demo\sample',
      running: false,
      pinned: false,
      archived: false,
    );
    h.controller
      ..current = session
      ..sessionReadOnly = true
      ..messages = [
        const ChatItem(id: 'u1', role: MessageRole.user, text: '接着弄吧，设定一个目标弄完'),
        const ChatItem(id: 's1', role: MessageRole.system, text: '先检查现有实现。'),
        const ChatItem(
          id: 't1',
          role: MessageRole.tool,
          text: 'pwsh\n状态：completed\nGet-ChildItem',
          meta: {'name': 'pwsh', 'kind': 'execute', 'toolCallId': 'call-1'},
        ),
        const ChatItem(
          id: 't2',
          role: MessageRole.tool,
          text: 'read\n状态：completed\nREADME.md',
          meta: {'name': 'read', 'kind': 'read', 'toolCallId': 'call-2'},
        ),
        const ChatItem(
          id: 't3',
          role: MessageRole.tool,
          text: 'pwsh\n状态：completed\nnpm test',
          meta: {'name': 'pwsh', 'kind': 'execute', 'toolCallId': 'call-3'},
        ),
        const ChatItem(
          id: 'a1',
          role: MessageRole.assistant,
          text: '已完成一部分，继续验证。',
        ),
      ];
    h.controller.notifyListeners();
    await _pumpFrames(tester);

    expect(find.text('只读 · 实时同步桌面端会话'), findsOneWidget);
    expect(find.textContaining('执行了命令并已读取文件'), findsOneWidget);
    expect(find.text('pwsh'), findsNothing);
    expect(find.text('已完成分析'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.tap(find.textContaining('执行了命令并已读取文件'));
    await _pumpFrames(tester);
    expect(find.text('执行了命令'), findsNWidgets(2));
    expect(find.text('已读取文件'), findsOneWidget);
    expect(find.text('已完成分析'), findsNothing);
    await tester.tap(find.text('显示全部 4 条'));
    await _pumpFrames(tester);
    expect(find.text('已完成分析'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Flutter 3.50 的构建异常可能延后以 '_dependents.isEmpty' 出现；前后台切换
    // 会重建 MaterialApp/home，用来确保展开工具卡片后不再留下未释放的依赖。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _pumpFrames(tester);
    expect(find.byType(HomePage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
