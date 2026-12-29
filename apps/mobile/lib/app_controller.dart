import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'chat_projector.dart';
import 'models.dart';
import 'pairing_link.dart';
import 'pairing_store.dart';
import 'remote_gateway.dart';
import 'secure_storage.dart';
import 'push_service.dart';

class _PendingPromptSubmission {
  const _PendingPromptSubmission({
    required this.deviceId,
    required this.session,
    required this.promptId,
    required this.text,
    required this.mode,
    required this.attachments,
    this.onRejected,
  });

  final String deviceId;
  final SessionSummary session;
  final String promptId;
  final String text;
  final String mode;
  final List<Map<String, dynamic>> attachments;
  final VoidCallback? onRejected;
}

class AppController extends ChangeNotifier {
  static const _promptModeKey = 'defaultPromptMode';
  static const _themeKey = 'appearanceTheme';
  AppController({
    RemoteGateway? gateway,
    FlutterSecureStorage? storage,
    PushService? push,
  }) : gateway = gateway ?? RemoteGateway(),
       storage = storage ?? appSecureStorage,
       push = push ?? PushService() {
    _subscription = this.gateway.events.listen(_handleEvent);
    _pushSubscription = this.push.openedTargets.listen((target) {
      _pushOpenChain = _pushOpenChain
          .then((_) => _openFromPush(target))
          .catchError((Object error) => _fail(error));
    });
  }
  final RemoteGateway gateway;
  final FlutterSecureStorage storage;
  late final PairingStore pairings = PairingStore(storage);
  final projector = ChatProjector();
  final PushService push;
  late final StreamSubscription _subscription;
  late final StreamSubscription<PushOpenTarget> _pushSubscription;
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;
  String? connectionProblem;
  bool retryMinimized = false;
  bool get retryInProgress => _connecting;

  void minimizeRetry() {
    retryMinimized = true;
    notifyListeners();
  }

  void retryNow() {
    if (_connecting || active == null) return;
    retryMinimized = false;
    _reconnectTimer?.cancel();
    unawaited(connect());
  }

  void _connectionLost({bool bridge = false}) {
    if (active == null || _disposed) return;
    connectionProblem = bridge
        ? '电脑端已离线'
        : active!.isLan
        ? '局域网直连已断开'
        : '未能通过中继连接电脑';
    status = connectionProblem!;
    if (!(_reconnectTimer?.isActive ?? false)) _scheduleReconnect();
    notifyListeners();
  }

  void _clearRetry() {
    _reconnectTimer?.cancel();
    connectionProblem = null;
    retryMinimized = false;

    _reconnectAttempt = 0;
  }

  bool _connecting = false;
  bool _connectAgain = false;
  bool _resumingFromBackground = false;
  Future<void> _revocationWork = Future<void>.value();
  String? _connectingDeviceId;
  Completer<void>? _connectionSettled;
  Future<void> _pushOpenChain = Future<void>.value();
  bool _disposed = false;
  int _activityRevision = 0;
  int _navigationRevision = 0;
  int _sessionsRevision = 0;
  int _changesRevision = 0;
  int _directoryRevision = 0;
  int _fileRevision = 0;
  int _diffRevision = 0;
  bool _followFailed = false;
  bool get sessionLoading => _followingSessionId != null;
  bool get sessionReady => current != null && !sessionLoading && !_followFailed;
  String? changesError;
  int _followRevision = 0;
  String? _historyCursor;
  bool loadingOlder = false;
  bool olderHistoryFailed = false;
  int olderMessageCount = 0;
  bool get hasOlderHistory => _historyCursor != null;

  void _resetHistoryPages() {
    _historyCursor = null;
    loadingOlder = false;
    olderHistoryFailed = false;
    olderMessageCount = 0;
  }

  Future<void> loadOlderHistory() async {
    final cursor = _historyCursor;
    final sessionId = current?.id;
    if (cursor == null || sessionId == null || loadingOlder || !sessionReady) {
      return;
    }
    final revision = _followRevision;
    final device = deviceId;
    bool valid() =>
        !_disposed &&
        revision == _followRevision &&
        device == deviceId &&
        current?.id == sessionId;
    loadingOlder = true;
    olderHistoryFailed = false;
    notifyListeners();
    try {
      final page = asMap(
        await gateway.command('session.history', {
          'sessionId': sessionId,
          'cursor': cursor,
        }),
      );
      if (!valid()) return;
      final entries = asList(page['history']);
      final next = page['historyCursor'] as String?;
      if (entries.isEmpty || next == cursor) throw StateError('历史分页无效');
      olderMessageCount += projector.prependRemoteHistory(entries);
      messages = projector.project();
      _historyCursor = next;
    } catch (_) {
      if (valid()) olderHistoryFailed = true;
    } finally {
      if (valid()) {
        loadingOlder = false;
        notifyListeners();
      }
    }
  }

  String? _followingSessionId;
  List<Map<String, dynamic>> _pendingFollowEvents = [];
  String? _lastAppliedRewindCursor;
  final Map<String, _PendingPromptSubmission> _pendingPromptSubmissions = {};
  final Set<String> _submittingPromptIds = {};

  List<Pairing> devices = const [];
  Pairing? active;
  String status = '未连接';
  String? errorMessage;
  bool busy = false;

  List<SessionSummary> sessions = const [];
  Map<String, DesktopWorkspace> workspaces = const {};
  bool hasWorkspaceCatalog = false;
  bool hasSessionList = false;
  bool _creatingSession = false;
  String sessionFilter = '';
  SessionSummary? current;
  List<ChatItem> messages = const [];
  final Map<String, PendingInteraction> interactions = {};
  final Set<String> answeringInteractions = {};
  List<WorkspaceEntry> files = const [];
  String currentDirectory = '.';
  FilePreview? preview;
  List<ChangedFile> changes = const [];
  List<Map<String, dynamic>> activities = const [];
  String diffText = '';
  String diffPath = '';
  bool diffTruncated = false;
  List<Map<String, dynamic>> queuedPrompts = const [];
  // Desktop owns its queue and does not expose ACP edit/remove handles.
  // Show only submissions from this view until the desktop echoes them.
  final Map<String, String> _desktopWaiting = {};
  int get waitingCount => queuedPrompts.length + _desktopWaiting.length;
  String? get waitingPreview => _desktopWaiting.values.firstOrNull;
  List<Map<String, dynamic>> sessionConfigOptions = const [];
  List<Map<String, dynamic>> availableCommands = const [];
  Map<String, dynamic>? sessionUsage;
  Map<String, dynamic>? sessionRuntime;
  List<Map<String, dynamic>> subagents = const [];
  final Set<String> settingSessionOptions = {};
  bool turnRunning = false;
  int? turnStartedAt;
  bool sessionReadOnly = false;
  bool desktopSession = false;
  bool nativeGoals = false;
  bool goalPending = false;
  bool forking = false;
  bool get canFork =>
      sessionReady &&
      !forking &&
      bridgeInfo?.supportsFork == true &&
      (!turnRunning || bridgeInfo?.supportsForkAt == true);
  String sessionReadOnlyReason = '';
  Map<String, dynamic> nativeState = const {};
  BridgeInfo? bridgeInfo;
  Map<String, dynamic>? goal;
  String defaultPromptMode = 'queue';
  String themePreference = 'dark';
  String? editablePromptCursor;

  bool get connected => gateway.connected && connectionProblem == null;
  int get pendingPromptCount => _pendingPromptSubmissions.length;
  bool get canPrompt => active != null && sessionReady && !sessionReadOnly;
  bool get canEditLatestPrompt =>
      bridgeInfo?.supportsPromptEdit == true &&
      editablePromptCursor?.isNotEmpty == true &&
      !turnRunning &&
      queuedPrompts.isEmpty &&
      !sessionReadOnly &&
      gateway.connected;
  String get deviceId => active?.deviceId ?? '';
  String get deviceLabel => active?.label ?? '未连接';
  String get workspace => bridgeInfo?.workspace ?? current?.cwd ?? '';

  bool _isCurrent(SessionSummary session) => current?.id == session.id;
  bool _creationContextIsCurrent(String deviceId, int navigationRevision) =>
      active?.deviceId == (deviceId.isEmpty ? null : deviceId) &&
      _navigationRevision == navigationRevision;

  /// 侧栏和键盘切换始终只处理未归档会话。归档页独立维护自己的搜索。
  List<SessionSummary> get visibleSessions =>
      filteredSessions(sessionFilter, archived: false);

  List<SessionSummary> filteredSessions(
    String query, {
    required bool archived,
  }) {
    final needle = query.trim().toLowerCase();
    return sessions.where((item) {
      // 子代理会话是父会话的内部执行细节，由会话里的子任务卡片呈现；不能和
      // 用户会话一起平铺成「新会话」刷屏，也不属于独立的顶层入口。
      if (item.isSubagent) return false;
      if (item.archived != archived) return false;
      if (needle.isEmpty) return true;
      return item.title.toLowerCase().contains(needle) ||
          (workspaces[item.workspaceId]?.title.toLowerCase().contains(needle) ??
              false) ||
          item.cwd.toLowerCase().contains(needle) ||
          item.preview.toLowerCase().contains(needle);
    }).toList();
  }

  int get rootSessionCount =>
      sessions.where((item) => !item.isSubagent && !item.archived).length;
  int get archivedCount =>
      sessions.where((item) => !item.isSubagent && item.archived).length;
  int get activeTaskCount => activities
      .where(
        (item) => [
          'running',
          'queued',
          'waiting_approval',
          'waiting_input',
        ].contains(item['status']),
      )
      .length;

  Future<void> restore() async {
    final storedPromptMode = await storage.read(key: _promptModeKey);
    defaultPromptMode = storedPromptMode == 'steer' ? 'steer' : 'queue';
    final storedTheme = await storage.read(key: _themeKey);
    themePreference = storedTheme == 'light' ? 'light' : 'dark';
    final stored = await pairings.load();
    devices = stored.where((item) => item.hasE2eeKeys).toList();
    final activeId = await pairings.activeDeviceId();
    active = _pick(devices, activeId);
    if (devices.length != stored.length) {
      await pairings.save(devices);
      if (active == null) {
        await pairings.clearActive();
        status = '旧配对缺少端到端加密密钥，请重新扫码';
      } else {
        await pairings.setActive(active!.deviceId);
      }
    }
    notifyListeners();
    _refreshPushRegistrations();
    unawaited(_flushPendingRevocations());
    if (active != null) await connect();
  }

  Future<void> setDefaultPromptMode(String mode) async {
    if (!{'queue', 'steer'}.contains(mode) || mode == defaultPromptMode) {
      return;
    }
    try {
      await storage.write(key: _promptModeKey, value: mode);
      defaultPromptMode = mode;
      notifyListeners();
    } catch (error) {
      _fail(error);
    }
  }

  /// 与 DSH 桌面端一样提供深色/浅色两套外观，选择保存在本机。
  Future<void> setThemePreference(String preference) async {
    if (!{'dark', 'light'}.contains(preference) ||
        preference == themePreference) {
      return;
    }
    themePreference = preference;
    notifyListeners();
    try {
      await storage.write(key: _themeKey, value: preference);
    } catch (_) {
      // 外观偏好写入失败不影响当前会话；下次启动回退到默认深色。
    }
  }

  Pairing? _pick(List<Pairing> list, String? deviceId) {
    if (list.isEmpty) return null;
    for (final item in list) {
      if (item.deviceId == deviceId) return item;
    }
    return list.first;
  }

  void clearError() {
    if (errorMessage == null) return;
    errorMessage = null;
    notifyListeners();
  }

  void _fail(Object error) {
    if (error is GatewayError &&
        error.code == 'device-offline' &&
        active != null) {
      _connectionLost(bridge: true);
      return;
    }
    errorMessage = error is GatewayError ? error.message : '$error';
    notifyListeners();
  }

  void _applyRuntime(Map<String, dynamic> state) {
    if (nativeState.isNotEmpty && (desktopSession || sessionReadOnly)) return;
    final phase = state['state'];
    if (phase == 'running' || phase == 'requires_action') {
      turnRunning = true;
      turnStartedAt ??= DateTime.now().millisecondsSinceEpoch;
    } else if (phase == 'idle') {
      turnRunning = false;
      turnStartedAt = null;
    }
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    final open = current;
    if (open != null && sessionReady && open.running != turnRunning) {
      current = open.copyWith(running: turnRunning);
      sessions = [
        for (final row in sessions)
          if (row.id == open.id) row.copyWith(running: turnRunning) else row,
      ];
    }
    super.notifyListeners();
  }

  /// 用一次性配对码把当前 Relay 上的一台电脑加入本机列表。
  Future<void> pair(
    String code, {
    required String relayHttp,
    required String relayUrl,
    required String expectedBridgePublicKey,
    String lanPin = '',
  }) async {
    busy = true;
    errorMessage = null;
    status = '正在配对…';
    notifyListeners();
    try {
      if (!relayEndpointsAreSecureAndMatched(relayHttp, relayUrl)) {
        throw GatewayError(
          'relay-url-invalid',
          '公网 Relay 必须使用同一主机和端口的 HTTPS 与 WSS /ws 地址',
        );
      }
      if (lanPin.isNotEmpty &&
          (!validLanEndpoint(Uri.parse(relayHttp).authority, lanPin) ||
              !validBridgePublicKey(expectedBridgePublicKey))) {
        throw GatewayError('lan-qr-required', '请扫描电脑上显示的局域网二维码');
      }
      final result = await gateway.exchangePairing(
        relayHttp,
        code.trim(),
        lanPin: lanPin,
      );
      final device = asMap(result['device']);
      final returnedBridgePublicKey =
          '${asMap(result['e2ee'])['bridgePublicKey'] ?? ''}';
      final hasExpectedKey = validBridgePublicKey(expectedBridgePublicKey);
      if (!validBridgePublicKey(returnedBridgePublicKey) ||
          (hasExpectedKey &&
              returnedBridgePublicKey != expectedBridgePublicKey)) {
        final token = '${result['token'] ?? ''}';
        if (token.isNotEmpty) {
          try {
            await gateway.revokeSession(relayHttp, token, lanPin: lanPin);
          } catch (_) {
            // Relay 已不可信或网络已断开；本机仍必须失败关闭且不保存 token。
          }
        }
        throw GatewayError(
          'pairing-key-mismatch',
          hasExpectedKey ? '电脑加密身份校验失败，配对已拒绝' : 'Relay 未返回有效的电脑加密身份，配对已拒绝',
        );
      }
      final pairing = Pairing(
        deviceId: '${result['deviceId'] ?? device['deviceId'] ?? ''}',
        lanPin: lanPin,
        name: '${device['name'] ?? result['deviceId'] ?? ''}',
        platform: '${device['platform'] ?? ''}',
        relayHttp: relayHttp,
        relayUrl: relayUrl,
        token: '${result['token'] ?? ''}',
        e2eePrivateKey: '${result['_clientPrivateKey'] ?? ''}',
        e2eePublicKey: '${result['_clientPublicKey'] ?? ''}',
        bridgePublicKey: returnedBridgePublicKey,
        expiresAt: '${result['expiresAt'] ?? ''}',
        lastUsedAt: DateTime.now().millisecondsSinceEpoch,
      );
      if (pairing.deviceId.isEmpty ||
          pairing.token.isEmpty ||
          pairing.isLan != pairing.deviceId.startsWith('lan:')) {
        throw GatewayError('bad-response', 'Relay 返回的配对信息不完整');
      }
      if (pairing.e2eePrivateKey.isEmpty || pairing.bridgePublicKey.isEmpty) {
        throw GatewayError('e2ee-required', '该配对码未提供端到端加密，请使用电脑插件显示的最新二维码重新配对');
      }
      Pairing? replaced;
      for (final item in devices) {
        if (item.deviceId == pairing.deviceId) {
          replaced = item;
          break;
        }
      }
      await gateway.close();
      if (replaced != null && replaced.token != pairing.token) {
        await _revokeOrQueue(replaced);
      }
      devices = [
        pairing,
        ...devices.where((item) => item.deviceId != pairing.deviceId),
      ];
      active = pairing;
      await pairings.save(devices);
      await pairings.setActive(pairing.deviceId);
      _refreshPushRegistrations();
      // 扫码配对也可能把当前电脑切换到另一台设备；旧电脑的会话、审批、
      // Queue、Goal 和文件状态不能带进新加密连接，更不能拿旧 sessionId
      // 在新电脑上自动 follow。
      await _resetSessionState();
      await connect();
    } catch (error) {
      status = '配对失败';
      _fail(error);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> switchDevice(Pairing pairing) async {
    if (pairing.deviceId == active?.deviceId && connected) return;
    active = pairing;
    await gateway.close();
    await pairings.setActive(pairing.deviceId);
    await _resetSessionState();
    await connect();
  }

  Future<void> _serializeRevocationWork(Future<void> Function() action) {
    final result = _revocationWork.then((_) => action());
    _revocationWork = result.catchError((_) {});
    return result;
  }

  bool _revocationAlreadyFinal(GatewayError error) =>
      error.code == 'unauthorized' || error.code == 'session-expired';

  Future<void> _queueRevocation(Pairing pairing) => _serializeRevocationWork(
    () => pairings.queueRevocation(
      PendingRevocation(
        deviceId: pairing.deviceId,
        relayHttp: pairing.relayHttp,
        lanPin: pairing.lanPin,
        token: pairing.token,
        queuedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    ),
  );

  Future<void> _revokeOrQueue(Pairing pairing) async {
    try {
      await gateway.revokeSession(
        pairing.relayHttp,
        pairing.token,
        lanPin: pairing.lanPin,
      );
    } on GatewayError catch (error) {
      if (!_revocationAlreadyFinal(error)) await _queueRevocation(pairing);
    } catch (_) {
      await _queueRevocation(pairing);
    }
  }

  Future<void> _flushPendingRevocations() => _serializeRevocationWork(() async {
    final pending = await pairings.loadPendingRevocations();
    if (pending.isEmpty) return;
    final remaining = <PendingRevocation>[];
    for (final item in pending) {
      try {
        await gateway.revokeSession(
          item.relayHttp,
          item.token,
          lanPin: item.lanPin,
        );
      } on GatewayError catch (error) {
        if (!_revocationAlreadyFinal(error)) remaining.add(item);
      } catch (_) {
        remaining.add(item);
      }
    }
    await pairings.savePendingRevocations(remaining);
  });

  /// 取消配对：Relay 不可达时持久保存最小吊销凭据，网络恢复后继续重试。
  Future<void> unpair(Pairing pairing) async {
    _reconnectTimer?.cancel();
    _pendingPromptSubmissions.removeWhere(
      (_, submission) => submission.deviceId == pairing.deviceId,
    );
    await _revokeOrQueue(pairing);
    devices = devices
        .where((item) => item.deviceId != pairing.deviceId)
        .toList();
    await pairings.save(devices);
    _refreshPushRegistrations();
    if (active?.deviceId == pairing.deviceId) {
      active = devices.isEmpty ? null : devices.first;
      await gateway.close();
      await _resetSessionState();
      status = '已取消配对';
      if (active != null) {
        await pairings.setActive(active!.deviceId);
        await connect();
      }
    }
    notifyListeners();
  }

  /// 锁定页的恢复出口：设备无法完成系统身份验证时清空全部本机配对。
  ///
  /// 与逐台调用 [unpair] 不同，这里不会在删除第一台后切换到剩余设备并尝试
  /// 重连；它先并行尝试注销（离线时写入最小待吊销记录），再一次性清空本机
  /// 令牌、端到端密钥与会话状态，确保界面直接回到扫码页且不保留任何会话。
  Future<void> clearPairingsForLockedRecovery() async {
    final removed = List<Pairing>.of(devices);
    _reconnectTimer?.cancel();
    _pendingPromptSubmissions.clear();
    try {
      await Future.wait(removed.map(_revokeOrQueue));
    } finally {
      // 即使吊销队列写入失败，也必须先清掉本机配对与会话，否则锁定页会
      // 再次成为无法退出的死路。调用方会把存储异常展示给用户。
      devices = const [];
      active = null;
      await pairings.save(devices);
      await pairings.clearActive();
      await gateway.close();
      await _resetSessionState();
      status = '已取消配对';
      _refreshPushRegistrations();
      notifyListeners();
    }
  }

  Future<void> connect() async {
    final selectedPairing = active;
    if (selectedPairing == null) {
      status = '未连接';
      notifyListeners();
      return;
    }
    var pairing = selectedPairing;
    if (_connecting) {
      final replacingDevice = _connectingDeviceId != selectedPairing.deviceId;
      if (replacingDevice) {
        _connectAgain = true;
      }
      final settled = _connectionSettled;
      if (settled != null) await settled.future;
      if (replacingDevice &&
          active?.deviceId == selectedPairing.deviceId &&
          !gateway.connected) {
        await connect();
      }
      return;
    }
    _connecting = true;
    _connectingDeviceId = selectedPairing.deviceId;
    final settled = Completer<void>();
    _connectionSettled = settled;
    _reconnectTimer?.cancel();
    status = '正在连接 ${pairing.label}…';
    notifyListeners();
    try {
      if (!pairing.hasE2eeKeys) {
        throw GatewayError('e2ee-key-missing', '配对缺少端到端加密密钥，请重新扫码');
      }
      pairing = await _refreshPairingIfNeeded(pairing);
      if (active?.deviceId != selectedPairing.deviceId) return;
      await gateway.connect(
        relayUrl: pairing.relayUrl,
        lanPin: pairing.lanPin,
        token: pairing.token,
        e2eePrivateKey: pairing.e2eePrivateKey,
        bridgePublicKey: pairing.bridgePublicKey,
      );
      if (active?.deviceId != selectedPairing.deviceId) {
        await gateway.close();
        return;
      }
      await gateway.command('ping', const {}, const Duration(seconds: 6));
      if (active?.deviceId != selectedPairing.deviceId) return;
      _clearRetry();
      status = active?.isLan == true ? '局域网直连 · 端到端加密' : '已连接 · 端到端加密';
      errorMessage = null;
      notifyListeners();
      await refreshSessions(expectedDeviceId: selectedPairing.deviceId);
      if (active?.deviceId != selectedPairing.deviceId) return;
      await _loadBridgeInfo(pairing);
      if (active?.deviceId != selectedPairing.deviceId) return;
      await loadActivities(expectedDeviceId: selectedPairing.deviceId);
      if (active?.deviceId != selectedPairing.deviceId) return;
      _refreshPushRegistrations();
      unawaited(_flushPendingRevocations());
      final resumed = current;
      if (resumed != null) await _follow(resumed, silent: true);
      _retryPendingPrompts(selectedPairing.deviceId);
    } catch (error) {
      if (active?.deviceId != selectedPairing.deviceId ||
          error is GatewayError && error.code == 'connection-cancelled') {
        return;
      }
      if (error is GatewayError &&
          [
            'unauthorized',
            'session-expired',
            'e2ee-key-missing',
          ].contains(error.code)) {
        await _forgetInvalidPairing(selectedPairing, error);
      } else {
        _connectionLost(
          bridge: error is GatewayError && error.code == 'device-offline',
        );
        errorMessage = null;
      }
    } finally {
      _connecting = false;
      _connectingDeviceId = null;
      if (identical(_connectionSettled, settled)) {
        _connectionSettled = null;
      }
      if (!settled.isCompleted) settled.complete();
      notifyListeners();
      if (_connectAgain) {
        _connectAgain = false;
        unawaited(connect());
      }
    }
  }

  /// 系统可能在后台冻结 Dart，WebSocket 看似存活但已错过事件。
  /// 前台成功解锁后先做端到端 ping；连接健康则重新获取活动与当前会话快照，
  /// 连接失效则关闭旧通道并走完整重连流程。
  Future<void> resumeFromBackground() async {
    final pairing = active;
    if (pairing == null || _resumingFromBackground) return;
    final expectedDeviceId = pairing.deviceId;
    _resumingFromBackground = true;
    _reconnectTimer?.cancel();
    try {
      if (!connected || _connecting) {
        await connect();
        return;
      }
      await gateway.command('ping', const {}, const Duration(seconds: 5));
      unawaited(_flushPendingRevocations());
      if (active?.deviceId != expectedDeviceId) return;
      await refreshSessions(expectedDeviceId: expectedDeviceId);
      if (active?.deviceId != expectedDeviceId) return;
      await _loadBridgeInfo(pairing);
      if (active?.deviceId != expectedDeviceId) return;
      await loadActivities(expectedDeviceId: expectedDeviceId);
      if (active?.deviceId != expectedDeviceId) return;
      final resumedSession = current;
      if (resumedSession != null) {
        await _follow(resumedSession, silent: true);
      }
      _retryPendingPrompts(expectedDeviceId);
    } catch (_) {
      if (active?.deviceId != expectedDeviceId) return;
      await gateway.close();
      await connect();
    } finally {
      _resumingFromBackground = false;
    }
  }

  Future<Pairing> _refreshPairingIfNeeded(Pairing pairing) async {
    final expires = DateTime.tryParse(pairing.expiresAt);
    if (expires != null &&
        expires.isAfter(DateTime.now().add(const Duration(days: 7)))) {
      await gateway.sessionInfo(
        pairing.relayHttp,
        pairing.token,
        lanPin: pairing.lanPin,
      );
      return pairing;
    }
    Map<String, dynamic> result;
    try {
      result = await gateway.refreshSession(
        pairing.relayHttp,
        pairing.token,
        lanPin: pairing.lanPin,
      );
    } on GatewayError catch (error) {
      // 旧 Relay 没有续期接口时仍允许连接；升级 Relay 后会在下次启动自动续期。
      if (error.code == 'not-found') return pairing;
      rethrow;
    }
    final renewed = pairing.copyWith(
      expiresAt: '${result['expiresAt'] ?? pairing.expiresAt}',
      lastUsedAt: DateTime.now().millisecondsSinceEpoch,
    );
    devices = devices
        .map((item) => item.deviceId == renewed.deviceId ? renewed : item)
        .toList();
    if (active?.deviceId == renewed.deviceId) active = renewed;
    await pairings.save(devices);
    return renewed;
  }

  Future<void> _forgetInvalidPairing(
    Pairing pairing,
    GatewayError error,
  ) async {
    _reconnectTimer?.cancel();
    await gateway.close();
    devices = devices
        .where((item) => item.deviceId != pairing.deviceId)
        .toList();
    active = null;
    _pendingPromptSubmissions.removeWhere(
      (_, submission) => submission.deviceId == pairing.deviceId,
    );
    await pairings.save(devices);
    await pairings.clearActive();
    await _resetSessionState();
    status = '配对已失效，请重新扫码';
    errorMessage = error.message;
  }

  void _scheduleReconnect() {
    if (active == null) return;
    _reconnectTimer?.cancel();
    final seconds = [2, 4, 8, 15, 30][_reconnectAttempt.clamp(0, 4)];
    _reconnectAttempt++;

    _reconnectTimer = Timer(Duration(seconds: seconds), () {
      if (_connecting) {
        _connectAgain = true;
        return;
      }
      unawaited(connect());
    });
  }

  Future<void> _loadBridgeInfo(Pairing pairing) async {
    if (!identical(active, pairing) || !gateway.encrypted) return;
    final BridgeInfo info;
    try {
      final result = await gateway.command(
        'bridge.info',
        const {},
        const Duration(seconds: 6),
      );
      info = BridgeInfo.fromJson(asMap(result));
    } catch (_) {
      // 旧版 Bridge 可能没有 bridge.info，保留上次同步的名称。
      return;
    }
    // 切换电脑或重新配对后，旧连接的迟到响应不能更新当前配对。
    if (_disposed || !identical(active, pairing) || !gateway.encrypted) return;
    if (info.deviceId.isNotEmpty && info.deviceId != pairing.deviceId) return;
    bridgeInfo = info;
    final changed =
        info.deviceId == pairing.deviceId &&
        info.hostname.isNotEmpty &&
        info.hostname != pairing.hostname;
    if (changed) {
      final updated = pairing.copyWith(hostname: info.hostname);
      active = updated;
      devices = [
        for (final device in devices)
          if (device.deviceId == pairing.deviceId) updated else device,
      ];
    }
    notifyListeners();
    if (changed) {
      try {
        await pairings.save(devices);
      } catch (_) {
        // 安全存储暂时不可用时仍显示本次连接的主机名。
      }
    }
  }

  Future<void> refreshSessions({String? expectedDeviceId}) async {
    final device = expectedDeviceId ?? deviceId;
    if (device != deviceId) return;
    final revision = ++_sessionsRevision;
    try {
      final value = await gateway.command('session.list', {
        'includeArchived': true,
      });
      if (revision != _sessionsRevision || deviceId != device) {
        return;
      }
      final map = asMap(value);
      hasSessionList = true;
      hasWorkspaceCatalog = map['workspaces'] is List;
      workspaces = {
        for (final w in asList(map['workspaces']).map(asMap))
          if (w['id'] is String && (w['id'] as String).isNotEmpty)
            w['id'] as String: DesktopWorkspace(
              w['id'] as String,
              '${w['title'] ?? ''}',
              '${w['path'] ?? ''}',
              available: w['available'] != false,
            ),
      };
      sessions = asList(
        map['items'] ?? value,
      ).map((item) => SessionSummary.fromJson(asMap(item))).toList();
      final open = current;
      if (open != null) {
        for (final item in sessions) {
          if (item.id == open.id) current = item;
        }
      }
      notifyListeners();
    } catch (error) {
      if (revision != _sessionsRevision || deviceId != device) {
        return;
      }
      _fail(error);
    }
  }

  Future<void> _openFromPush(PushOpenTarget target) async {
    if (target.deviceId.isNotEmpty && target.deviceId != active?.deviceId) {
      Pairing? source;
      for (final pairing in devices) {
        if (pairing.deviceId == target.deviceId) {
          source = pairing;
          break;
        }
      }
      if (source == null) return;
      await switchDevice(source);
    }
    if (!gateway.connected) return;
    await openSessionById(target.sessionId);
  }

  void _refreshPushRegistrations() {
    unawaited(push.configureAll(devices).catchError((_) {}));
  }

  Future<void> openSessionById(String sessionId) async {
    for (final session in sessions) {
      if (session.id == sessionId) {
        await openSession(session);
        return;
      }
    }
    await refreshSessions();
    for (final session in sessions) {
      if (session.id == sessionId) {
        await openSession(session);
        return;
      }
    }
  }

  Future<void> loadActivities({
    String? expectedDeviceId,
    bool silent = false,
  }) async {
    final requestDeviceId = expectedDeviceId ?? active?.deviceId;
    final revision = ++_activityRevision;
    try {
      final result = asMap(await gateway.command('activity.list'));
      if (revision != _activityRevision ||
          active?.deviceId != requestDeviceId) {
        return;
      }
      activities = asList(result['items']).map(asMap).toList();
      notifyListeners();
    } catch (error) {
      if (revision != _activityRevision ||
          active?.deviceId != requestDeviceId) {
        return;
      }
      if (silent) return;
      _fail(error);
    }
  }

  Future<void> updateSessionMeta(
    SessionSummary session, {
    bool? pinned,
    bool? archived,
    String? title,
  }) async {
    try {
      await gateway.command('session.meta.update', {
        'sessionId': session.id,
        'pinned': ?pinned,
        'archived': ?archived,
        'title': ?title,
      });
      await refreshSessions();
    } catch (error) {
      _fail(error);
    }
  }

  Future<void> openSession(SessionSummary session) async {
    final revision = ++_navigationRevision;
    current = session;
    await _follow(session);
    if (revision != _navigationRevision ||
        current?.id != session.id ||
        !sessionReady) {
      return;
    }
    await Future.wait([loadDirectory(), loadChanges()]);
    notifyListeners();
  }

  Future<void> _follow(SessionSummary session, {bool silent = false}) async {
    _desktopWaiting.clear();
    final followRevision = ++_followRevision;
    loadingOlder = false;
    if (!silent) _resetHistoryPages();
    _followingSessionId = session.id;
    _followFailed = false;
    _pendingFollowEvents = [];
    if (silent) notifyListeners();
    if (!silent) {
      sessionReadOnly = false;
      desktopSession = false;
      nativeGoals = false;
      goal = null;
      files = const [];
      currentDirectory = '.';
      changes = const [];
      changesError = null;
      answeringInteractions.clear();
      errorMessage = null;
      projector.reset();
      messages = const [];
      interactions.clear();
      queuedPrompts = const [];
      sessionConfigOptions = const [];
      availableCommands = const [];
      sessionUsage = null;
      sessionRuntime = null;
      subagents = const [];
      settingSessionOptions.clear();
      turnRunning = false;
      turnStartedAt = null;
      nativeState = const {};
      sessionReadOnlyReason = '';
      editablePromptCursor = null;
      _lastAppliedRewindCursor = null;
      preview = null;
      diffText = '';
      diffPath = '';
      diffTruncated = false;
      notifyListeners();
    }
    try {
      final result = asMap(
        await gateway.command('session.follow', {'sessionId': session.id}),
      );
      // 用户可能在网络响应回来前切到另一个会话；旧响应不得覆盖新会话视图。
      if (current?.id != session.id || followRevision != _followRevision) {
        return;
      }
      final history = asList(result['history']);
      _resetHistoryPages();
      _historyCursor = result['historyCursor'] as String?;
      projector.loadRemoteHistory(history);
      // 子会话、已结束会话或正被其他 dsh 进程占用的会话只能看历史，不能继续对话。
      desktopSession = result['transport'] == 'dsh-desktop';
      nativeGoals = desktopSession && result['nativeGoals'] == true;
      sessionReadOnly = result['resumable'] == false;
      sessionReadOnlyReason = '${result['readOnlyReason'] ?? ''}';
      final remoteNativeState = asMap(result['nativeState']);
      nativeState = remoteNativeState;
      if (remoteNativeState.isNotEmpty) {
        turnRunning = remoteNativeState['running'] == true;
        turnStartedAt = (remoteNativeState['turnStartedAt'] as num?)?.toInt();
      }
      final queue = asMap(result['queue']);
      if (queue.isNotEmpty) {
        if ((!desktopSession && !sessionReadOnly) ||
            remoteNativeState.isEmpty) {
          turnRunning = queue['running'] == true;
        }
        queuedPrompts = asList(queue['items']).map(asMap).toList();
      }
      if (turnRunning) {
        turnStartedAt ??= DateTime.now().millisecondsSinceEpoch;
      } else if (remoteNativeState.isEmpty) {
        turnStartedAt = null;
      }
      sessionConfigOptions = asList(
        result['configOptions'],
      ).map(asMap).toList();
      availableCommands = asList(
        result['availableCommands'],
      ).map(asMap).toList();
      final remoteUsage = asMap(result['usage']);
      sessionUsage = remoteUsage.isEmpty ? null : remoteUsage;
      final remoteRuntime = asMap(result['runtimeState']);
      sessionRuntime = remoteRuntime.isEmpty ? null : remoteRuntime;
      if (remoteRuntime['state'] != 'idle' || queue['running'] != true) {
        _applyRuntime(remoteRuntime);
      }
      subagents = asList(result['subagents']).map(asMap).toList();
      final remoteGoal = asMap(result['goal']);
      goal = remoteGoal.isEmpty ? null : remoteGoal;
      final remoteEditablePrompt = asMap(result['editablePrompt']);
      editablePromptCursor = remoteEditablePrompt['cursorId'] is String
          ? '${remoteEditablePrompt['cursorId']}'
          : null;
      interactions.clear();
      for (final raw in asList(result['pendingInteractions'])) {
        final event = asMap(raw);
        final pending = PendingInteraction(
          eventId: '${event['eventId']}',
          event: '${event['event']}',
          request: asMap(event['request']),
        );
        if (pending.eventId.isNotEmpty) {
          _applyInteractionSubject(pending);
          interactions[pending.eventId] = pending;
        }
      }
      final bufferedEvents = List<Map<String, dynamic>>.from(
        _pendingFollowEvents,
      );
      _pendingFollowEvents = [];
      _followingSessionId = null;

      // Bridge 会把历史读取期间的 ACP 更新放进 catchUpUpdates。相同序号也
      // 可能已在实时 WebSocket 缓冲中，只应用一次；随后再按到达顺序套用
      // Queue/Goal/审批等实时状态，保证它们不会被较旧快照覆盖。
      final seenUpdateSeq = <String>{};
      for (final raw in history) {
        final seq = '${asMap(raw)['updateSeq'] ?? ''}';
        if (seq.isNotEmpty) seenUpdateSeq.add('parent:$seq');
      }
      for (final raw in asList(result['catchUpUpdates'])) {
        final item = asMap(raw);
        final seq = '${item['updateSeq'] ?? ''}';
        if (seq.isNotEmpty && !seenUpdateSeq.add('parent:$seq')) continue;
        _handleEvent({
          'type': 'acp.update',
          'sessionId': session.id,
          'updateSeq': item['updateSeq'],
          'update': item['update'],
        }, bypassFollowBuffer: true);
      }
      for (final raw in asList(result['subagentUpdates'])) {
        final item = asMap(raw);
        final childSessionId = '${item['childSessionId'] ?? ''}';
        if (childSessionId.isEmpty) continue;
        final seq = '${item['updateSeq'] ?? ''}';
        if (seq.isNotEmpty &&
            !seenUpdateSeq.add('child:$childSessionId:$seq')) {
          continue;
        }
        _handleEvent({
          'type': 'acp.child.update',
          'sessionId': session.id,
          'childSessionId': childSessionId,
          'updateSeq': item['updateSeq'],
          'update': item['update'],
        }, bypassFollowBuffer: true);
      }
      for (final event in bufferedEvents) {
        final seq = '${event['updateSeq'] ?? ''}';
        if (seq.isNotEmpty) {
          final type = '${event['type']}';
          final key = type == 'acp.child.update'
              ? 'child:${event['childSessionId']}:$seq'
              : type == 'acp.update'
              ? 'parent:$seq'
              : '';
          if (key.isNotEmpty && !seenUpdateSeq.add(key)) continue;
        }
        _handleEvent(event, bypassFollowBuffer: true);
      }
      messages = projector.project();
      notifyListeners();
    } catch (error) {
      if (followRevision == _followRevision) {
        _followFailed = true;
        _followingSessionId = null;
        _pendingFollowEvents = [];
      }
      if (_isCurrent(session) && followRevision == _followRevision) {
        _fail(error);
      }
    }
  }

  Future<void> createSession({
    bool desktop = false,
    DesktopWorkspace? workspace,
  }) async {
    if (_creatingSession) return;
    _creatingSession = true;
    final deviceId = this.deviceId;
    final navigationRevision = _navigationRevision;
    try {
      final group = workspaces[workspace?.id ?? current?.workspaceId];
      if ((hasWorkspaceCatalog || workspace != null) && group == null) {
        throw StateError('请重新选择 DSH 工作区');
      }
      if (group != null && !group.canCreate) {
        throw StateError('此工作区目录不可用，请刷新后选择其他工作区');
      }
      final cwd = group?.path ?? current?.cwd ?? bridgeInfo?.workspace ?? '';
      final result = asMap(
        await gateway.command('session.create', {
          if (group != null) 'workspaceId': group.id else 'cwd': cwd,
          if (desktop || group != null) 'desktop': true,
        }),
      );
      if (!_creationContextIsCurrent(deviceId, navigationRevision)) return;
      final id = '${result['sessionId'] ?? ''}';
      if (id.isEmpty) throw StateError('未收到新会话 ID，请刷新会话');
      sessionFilter = '';
      await refreshSessions();
      if (!_creationContextIsCurrent(deviceId, navigationRevision)) return;
      for (final item in sessions) {
        if (item.id == id) {
          await openSession(item);
          return;
        }
      }
      // 索引还没落盘时先构造一个占位会话，避免点了没反应。
      await openSession(
        SessionSummary(
          id: id,
          title: '新会话',
          cwd: '${result['cwd'] ?? cwd}',
          workspaceId: group?.id ?? '',
          running: false,
          pinned: false,
          archived: false,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    } catch (error) {
      if (_creationContextIsCurrent(deviceId, navigationRevision)) {
        _fail(error);
      }
    } finally {
      _creatingSession = false;
    }
  }

  Future<void> createWorktreeSession(
    String name, {
    String base = 'HEAD',
  }) async {
    final deviceId = this.deviceId;
    final navigationRevision = _navigationRevision;
    try {
      final session = current ?? (sessions.isNotEmpty ? sessions.first : null);
      final result = asMap(
        await gateway.command('worktree.create', {
          'sessionId': session?.id,
          'name': name,
          'base': base.trim().isEmpty ? 'HEAD' : base.trim(),
        }),
      );
      if (!_creationContextIsCurrent(deviceId, navigationRevision)) return;
      await refreshSessions();
      if (!_creationContextIsCurrent(deviceId, navigationRevision)) return;
      final id = '${result['sessionId']}';
      for (final item in sessions) {
        if (item.id == id) {
          await openSession(item);
          return;
        }
      }
      // 与普通新会话相同：索引落盘有延迟时也应立即进入新 worktree 会话。
      await openSession(
        SessionSummary(
          id: id,
          title: name.trim().isEmpty ? 'Worktree' : name.trim(),
          cwd: '${result['path'] ?? result['cwd'] ?? ''}',
          running: false,
          pinned: false,
          archived: false,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    } catch (error) {
      if (_creationContextIsCurrent(deviceId, navigationRevision)) {
        _fail(error);
      }
    }
  }

  /// 从当前主会话派生独立 DSH 会话；它有自己的 prompt 队列，不会取消或 steer 主任务。
  Future<void> createSideChat(String question) async {
    final parent = current;
    final text = question.trim();
    if (parent == null || text.isEmpty) return;
    final deviceId = this.deviceId;
    final navigationRevision = _navigationRevision;
    try {
      final result = asMap(
        await gateway.command('sidechat.create', {
          'parentSessionId': parent.id,
          'question': text,
        }),
      );
      if (!_creationContextIsCurrent(deviceId, navigationRevision)) return;
      final id = '${result['sessionId']}';
      await refreshSessions();
      if (!_creationContextIsCurrent(deviceId, navigationRevision)) return;
      SessionSummary? restored;
      for (final item in sessions) {
        if (item.id == id) {
          restored = item;
          break;
        }
      }
      final side =
          restored ??
          SessionSummary(
            id: id,
            title: '${result['title'] ?? 'Side chat'}',
            cwd: '${result['cwd'] ?? parent.cwd}',
            running: false,
            pinned: false,
            archived: false,
            sideChat: true,
            parentSessionId: parent.id,
            updatedAt: DateTime.now().millisecondsSinceEpoch,
          );
      await openSession(side);
      if (!_creationContextIsCurrent(deviceId, navigationRevision + 1) ||
          !_isCurrent(side) ||
          !sessionReady) {
        return;
      }
      await sendPrompt(text);
    } catch (error) {
      if (_creationContextIsCurrent(deviceId, navigationRevision)) {
        _fail(error);
      }
    }
  }

  Future<void> forkCurrentSession({int? atSeq, String? replyText}) async {
    final source = current;
    if (source == null ||
        !canFork ||
        ((atSeq != null || replyText != null) &&
            bridgeInfo?.supportsForkAt != true)) {
      return;
    }
    forking = true;
    notifyListeners();
    final deviceId = this.deviceId;
    final navigationRevision = _navigationRevision;
    try {
      final result = asMap(
        await gateway.command('session.fork', {
          'sessionId': source.id,
          if (source.title.startsWith('分支 · '))
            'title': source.title.replaceFirst(RegExp(r'^(?:分支 · )+'), '分支 · '),
          'atSeq': ?atSeq,
          'replyText': ?replyText,
        }),
      );
      if (!_creationContextIsCurrent(deviceId, navigationRevision)) return;
      final id = '${result['sessionId'] ?? ''}';
      if (id.isEmpty || id == source.id) {
        throw StateError('DSH 未返回独立分支会话');
      }
      await refreshSessions();
      if (!_creationContextIsCurrent(deviceId, navigationRevision)) return;
      SessionSummary? restored;
      for (final item in sessions) {
        if (item.id == id) {
          restored = item;
          break;
        }
      }
      await openSession(
        restored ??
            SessionSummary(
              id: id,
              title: '${result['title'] ?? '会话分支'}',
              cwd: '${result['cwd'] ?? source.cwd}',
              running: false,
              pinned: false,
              archived: false,
              updatedAt: DateTime.now().millisecondsSinceEpoch,
            ),
      );
    } catch (error) {
      if (_creationContextIsCurrent(deviceId, navigationRevision)) {
        _fail(error);
      }
    } finally {
      forking = false;
      notifyListeners();
    }
  }

  Future<void> closeSession(SessionSummary session) async {
    try {
      await gateway.command('session.close', {'sessionId': session.id});
      if (current?.id == session.id) await _resetSessionState();
      await refreshSessions();
    } catch (error) {
      _fail(error);
    }
  }

  Future<void> sendPrompt(
    String text, {
    String mode = 'queue',
    List<Map<String, dynamic>> attachments = const [],
    VoidCallback? onRejected,
  }) async {
    final session = current;
    final trimmed = text.trim();
    if (session == null || (trimmed.isEmpty && attachments.isEmpty)) return;
    if (!sessionReady) {
      _fail(GatewayError('session-unavailable', '会话尚未就绪，请加载完成后再发送'));
      return;
    }
    if (!connected) {
      _fail(GatewayError('disconnected', '远程连接已断开，消息未发送'));
      return;
    }
    if (sessionReadOnly) {
      _fail(GatewayError('session-readonly', '该会话只读（子会话或正被其他 DSH 进程使用）'));
      return;
    }
    final promptId = gateway.createRequestId();
    // 排队不能截断正在流式输出的回答。旧 Bridge 没有开跑通知，仍走即时回显。
    final deferred =
        turnRunning &&
        (desktopSession && mode == 'queue' ||
            bridgeInfo?.supportsQueueStart == true &&
                (mode != 'steer' || bridgeInfo?.supportsSteer != true));
    if (desktopSession && deferred && mode == 'queue') {
      _desktopWaiting[promptId] = trimmed.isEmpty ? '附件' : trimmed;
    }
    if (!deferred) {
      projector.addLocalUser(
        trimmed.isEmpty ? '（附件）' : trimmed,
        promptId: promptId,
        media: contentMedia(attachments),
      );
      messages = projector.project();
    }
    turnRunning = true;
    turnStartedAt ??= DateTime.now().millisecondsSinceEpoch;
    editablePromptCursor = null;
    notifyListeners();
    final submission = _PendingPromptSubmission(
      deviceId: deviceId,
      session: session,
      promptId: promptId,
      onRejected: onRejected,
      text: trimmed,
      mode: mode,
      attachments: List.unmodifiable(
        attachments.map((item) => Map<String, dynamic>.from(item)),
      ),
    );
    _pendingPromptSubmissions[submission.promptId] = submission;
    unawaited(_submitPrompt(submission));
  }

  Future<void> editLatestPrompt(ChatItem item, String text) async {
    final session = current;
    final cursor = editablePromptCursor;
    final trimmed = text.trim();
    if (session == null || cursor == null || trimmed.isEmpty) return;
    if (!canEditLatestPrompt) {
      _fail(GatewayError('prompt-edit-unavailable', '最近提示目前不能安全改写'));
      return;
    }
    final latestUser = messages.lastIndexWhere(
      (candidate) => candidate.role == MessageRole.user,
    );
    if (latestUser < 0 || messages[latestUser].id != item.id) {
      _fail(GatewayError('prompt-edit-stale', '只能编辑最近一条已发送提示'));
      return;
    }
    try {
      final result = asMap(
        await gateway.command('session.prompt.rewind', {
          'sessionId': session.id,
          'cursorId': cursor,
        }),
      );
      if (result['rewound'] != true || !_isCurrent(session)) return;
      _applySessionRewind(cursor);
      final attachments = item.media
          .map(
            (media) => <String, dynamic>{
              'type': 'image',
              'data': media.data,
              'mimeType': media.mediaType,
              'name': media.name,
            },
          )
          .toList();
      await sendPrompt(
        trimmed,
        mode: defaultPromptMode,
        attachments: attachments,
      );
    } catch (error) {
      if (_isCurrent(session)) _fail(error);
    }
  }

  void _applySessionRewind(String cursor) {
    if (_lastAppliedRewindCursor == cursor) return;
    _lastAppliedRewindCursor = cursor;
    editablePromptCursor = null;
    projector.rewindLatestUser();
    messages = projector.project();
    notifyListeners();
  }

  bool _retryablePromptError(Object error) =>
      error is GatewayError &&
      {
        'disconnected',
        'device-offline',
        'timeout',
        'network',
        'handshake-timeout',
        'rate-limited',
        'e2ee-not-ready',
        'acp-exited',
      }.contains(error.code);

  void _retryPendingPrompts(String expectedDeviceId) {
    if (!connected || active?.deviceId != expectedDeviceId) return;
    for (final submission in List<_PendingPromptSubmission>.from(
      _pendingPromptSubmissions.values,
    )) {
      if (submission.deviceId != expectedDeviceId) continue;
      unawaited(_submitPrompt(submission));
    }
  }

  Future<void> _submitPrompt(_PendingPromptSubmission submission) async {
    if (!_submittingPromptIds.add(submission.promptId)) return;
    try {
      await gateway.command('session.prompt', {
        'sessionId': submission.session.id,
        'promptId': submission.promptId,
        'text': submission.text,
        'mode': submission.mode,
        'content': [
          if (submission.text.isNotEmpty)
            {'type': 'text', 'text': submission.text},
          ...submission.attachments,
        ],
      }, const Duration(hours: 24));
      _pendingPromptSubmissions.remove(submission.promptId);
    } catch (error) {
      if (_disposed ||
          !_pendingPromptSubmissions.containsKey(submission.promptId)) {
        return;
      }
      final visible =
          deviceId == submission.deviceId && _isCurrent(submission.session);
      if (!_retryablePromptError(error)) {
        _pendingPromptSubmissions.remove(submission.promptId);
        _desktopWaiting.remove(submission.promptId);
        if (visible) {
          projector.rejectLocalPrompt(submission.promptId);
          messages = projector.project();
        }
        submission.onRejected?.call();
      }
      if (visible) {
        if (!sessionReadOnly &&
            !_pendingPromptSubmissions.values.any(
              (s) =>
                  s.deviceId == deviceId &&
                  s.session.id == submission.session.id,
            )) {
          turnRunning = false;
          turnStartedAt = null;
        }
        _fail(error);
      }
    } finally {
      _submittingPromptIds.remove(submission.promptId);
    }
  }

  Future<void> cancel() async {
    final session = current;
    if (session == null) return;
    try {
      await gateway.command('session.cancel', {'sessionId': session.id});
    } catch (error) {
      if (_isCurrent(session)) _fail(error);
    }
  }

  Future<void> cancelSubagent(String childSessionId) async {
    final parent = current;
    if (parent == null || childSessionId.isEmpty) return;
    try {
      await gateway.command('subagent.cancel', {
        'parentSessionId': parent.id,
        'sessionId': childSessionId,
      });
    } catch (error) {
      if (_isCurrent(parent)) _fail(error);
    }
  }

  Future<void> cancelToolCall(String toolCallId) async {
    final session = current;
    if (session == null || toolCallId.isEmpty) return;
    try {
      await gateway.command('tool.cancel', {
        'sessionId': session.id,
        'toolCallId': toolCallId,
      });
    } catch (error) {
      if (_isCurrent(session)) _fail(error);
    }
  }

  Future<void> cancelTerminal(String terminalId) async {
    final session = current;
    if (session == null || terminalId.isEmpty) return;
    try {
      await gateway.command('terminal.cancel', {
        'sessionId': session.id,
        'terminalId': terminalId,
      });
    } catch (error) {
      if (_isCurrent(session)) _fail(error);
    }
  }

  Future<void> updateQueuedPrompt(String promptId, String text) async {
    final session = current;
    if (session == null) return;
    try {
      final result = asMap(
        await gateway.command('session.queue.update', {
          'sessionId': session.id,
          'promptId': promptId,
          'text': text,
        }),
      );
      if (!_isCurrent(session)) return;
      queuedPrompts = asList(result['items']).map(asMap).toList();
      turnRunning = result['running'] == true;
      notifyListeners();
    } catch (error) {
      if (_isCurrent(session)) _fail(error);
    }
  }

  Future<void> removeQueuedPrompt(String promptId) async {
    final session = current;
    if (session == null) return;
    try {
      final result = asMap(
        await gateway.command('session.queue.remove', {
          'sessionId': session.id,
          'promptId': promptId,
        }),
      );
      if (!_isCurrent(session)) return;
      queuedPrompts = asList(result['items']).map(asMap).toList();
      turnRunning = result['running'] == true;
      notifyListeners();
    } catch (error) {
      if (_isCurrent(session)) _fail(error);
    }
  }

  Future<void> setSessionConfigOption(String configId, Object value) async {
    final session = current;
    if (session == null ||
        configId.isEmpty ||
        !settingSessionOptions.add(configId)) {
      return;
    }
    notifyListeners();
    try {
      final result = asMap(
        await gateway.command('session.config.set', {
          'sessionId': session.id,
          'configId': configId,
          'value': value,
        }),
      );
      if (current?.id != session.id) return;
      sessionConfigOptions = asList(result['items']).map(asMap).toList();
      notifyListeners();
    } catch (error) {
      if (_isCurrent(session)) _fail(error);
    } finally {
      settingSessionOptions.remove(configId);
      notifyListeners();
    }
  }

  Future<void> updateGoal(String objective) => changeGoal(
    goal == null || goal?['status'] == 'complete' ? 'create' : 'edit',
    objective: objective,
  );
  Future<void> completeGoal() => changeGoal('complete');

  Future<void> changeGoal(String operation, {String? objective}) async {
    final session = current;
    final origin = deviceId;
    final previous = goal;
    if (goalPending ||
        session == null ||
        !sessionReady ||
        sessionReadOnly ||
        (objective != null && objective.trim().isEmpty)) {
      return;
    }
    if (!nativeGoals && !{'create', 'edit', 'complete'}.contains(operation)) {
      return;
    }
    goalPending = true;
    notifyListeners();
    try {
      final result = asMap(
        await gateway.command('goal.update', {
          'sessionId': session.id,
          if (objective != null) 'objective': objective.trim(),
          if (nativeGoals) ...{
            'operation': operation,
            if (previous != null && operation != 'create')
              'ref': {'id': previous['id'], 'revision': previous['revision']},
          } else
            'status': operation == 'complete' ? 'complete' : 'active',
        }),
      );
      if (origin != deviceId ||
          !_isCurrent(session) ||
          !identical(goal, previous)) {
        return;
      }
      final value = asMap(result['goal']);
      goal = value.isEmpty ? null : value;
    } catch (error) {
      if (origin == deviceId && _isCurrent(session)) _fail(error);
    } finally {
      goalPending = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> loadDirectory([String path = '.']) async {
    final session = current;
    if (session == null) return;
    final request = ++_directoryRevision;
    final navigation = _navigationRevision;
    bool valid() =>
        request == _directoryRevision &&
        navigation == _navigationRevision &&
        _isCurrent(session);
    try {
      final result = asMap(
        await gateway.command('file.list', {
          'sessionId': session.id,
          'path': path,
        }),
      );
      if (!valid()) return;
      currentDirectory = path;
      files = asList(
        result['items'],
      ).map((item) => WorkspaceEntry.fromJson(asMap(item))).toList();
      notifyListeners();
    } catch (error) {
      if (valid()) _fail(error);
    }
  }

  Future<FilePreview> readPreview(
    String path, {
    ValueChanged<double>? progress,
    bool Function()? cancelled,
  }) async {
    final session = current;
    if (session == null) throw StateError('请先打开会话');
    final navigation = _navigationRevision;
    final device = deviceId;
    void check() {
      if (device != deviceId ||
          navigation != _navigationRevision ||
          !_isCurrent(session) ||
          cancelled?.call() == true) {
        throw StateError('已离开文件预览');
      }
    }

    Future<Map<String, dynamic>> read(int offset, String? revision) async {
      check();
      final response = asMap(
        await gateway.command('file.read', {
          'sessionId': session.id,
          'path': path,
          'includeBinary': true,
          'parts': true,
          if (offset > 0) 'offset': offset,
          'revision': ?revision,
        }, const Duration(seconds: 45)),
      );
      check();
      return response;
    }

    final result = {...await read(0, null)};
    if (result['partBytes'] != null) {
      final total = result['bytes'] as int;
      final revision = result['revision'] as String;
      final data = StringBuffer();
      if (total <= 0 || total > 10 * 1024 * 1024) {
        throw GatewayError('file-too-large', '文件过大');
      }
      for (int offset = 0; offset < total;) {
        final part = offset == 0 ? result : await read(offset, revision);
        final count = part['partBytes'] as int;
        final encoded = part['data'] as String;
        if (part['offset'] != offset ||
            part['revision'] != revision ||
            count <= 0 ||
            offset + count > total ||
            (offset + count < total && count % 3 != 0) ||
            encoded.length != ((count + 2) ~/ 3) * 4) {
          throw GatewayError('file-changed', '文件读取不完整');
        }
        data.write(encoded);
        offset += count;
        progress?.call(offset / total);
      }
      if (result['kind'] == 'text') {
        result.remove('data');
        result['text'] = utf8.decode(
          base64Decode(data.toString()),
          allowMalformed: true,
        );
      } else {
        result['data'] = data.toString();
      }
    }
    return FilePreview.fromJson(result);
  }

  Future<void> openFile(String path) async {
    final session = current;
    if (session == null) return;
    final request = ++_fileRevision;
    final navigation = _navigationRevision;
    bool valid() =>
        request == _fileRevision &&
        navigation == _navigationRevision &&
        _isCurrent(session);
    try {
      final result = await readPreview(path, cancelled: () => !valid());
      if (!valid()) return;
      preview = result;
      notifyListeners();
    } catch (error) {
      if (valid()) _fail(error);
    }
  }

  void closePreview() {
    _fileRevision++;
    preview = null;
    notifyListeners();
  }

  void closeDiff() {
    _diffRevision++;
    diffText = '';
    diffPath = '';
    diffTruncated = false;
    notifyListeners();
  }

  void submitReviewComment(int line, String comment) {
    submitReviewComments([(line: line, side: 'new', comment: comment)]);
  }

  void submitReviewComments(
    List<({int line, String side, String comment})> comments,
  ) {
    final path = diffPath;
    final valid = comments
        .map(
          (item) => (
            line: item.line,
            side: item.side == 'old' ? 'old' : 'new',
            comment: item.comment.trim(),
          ),
        )
        .where((item) => item.line > 0 && item.comment.isNotEmpty)
        .toList();
    if (path.isEmpty || valid.isEmpty) return;
    final buffer = StringBuffer('代码审查意见（`$path`）：\n');
    for (final item in valid) {
      final location = item.side == 'old'
          ? '旧版本第 ${item.line} 行（已删除或修改前）'
          : '`$path:${item.line}`';
      buffer.writeln('- $location');
      buffer.writeln('  ${item.comment.replaceAll('\n', '\n  ')}');
    }
    buffer.write('\n请逐条定位对应 diff 上下文并处理这些审查意见，然后汇总修改与验证结果。');
    sendPrompt(buffer.toString());
  }

  Future<List<Map<String, dynamic>>> searchFiles(
    String query, {
    bool namesOnly = false,
    String? directory,
  }) async {
    final session = current;
    if (session == null || query.trim().isEmpty) return const [];
    try {
      final result = asMap(
        await gateway.command('file.search', {
          'sessionId': session.id,
          'query': query.trim(),
          'path': ?directory,
          if (namesOnly) 'namesOnly': true,
        }),
      );
      if (current?.id != session.id) return const [];
      return asList(result['items']).map(asMap).toList();
    } catch (error) {
      if (directory != null) rethrow;
      if (_isCurrent(session)) _fail(error);
      return const [];
    }
  }

  Future<void> loadChanges() async {
    final session = current;
    if (session == null) return;
    final revision = ++_changesRevision;
    final navigation = _navigationRevision;
    bool valid() =>
        navigation == _navigationRevision && revision == _changesRevision;
    try {
      final result = asMap(
        await gateway.command('git.status', {'sessionId': session.id}),
      );
      if (!valid()) return;
      changesError = null;
      changes = asList(
        result['items'],
      ).map((item) => ChangedFile.fromJson(asMap(item))).toList();
    } catch (error) {
      if (!valid()) return;
      changes = const [];
      changesError =
          error.toString().toLowerCase().contains('not a git repository')
          ? '此目录不是 Git 仓库，无法显示 Git 变更。'
          : '无法读取 Git 变更，请检查连接和工作区后重试。';
    }
    notifyListeners();
  }

  Future<void> loadDiff([String? path]) async {
    final session = current;
    if (session == null) return;
    final request = ++_diffRevision;
    final navigation = _navigationRevision;
    bool valid() =>
        request == _diffRevision &&
        navigation == _navigationRevision &&
        _isCurrent(session);
    try {
      final result = asMap(
        await gateway.command('git.diff', {
          'sessionId': session.id,
          'path': ?path,
        }),
      );
      if (!valid()) return;
      var text = '${result['text'] ?? ''}';
      var truncated = result['truncated'] == true;
      // Older bridges pass only the destination to git diff. Recover the
      // exact rename section without displaying changes to unrelated files.
      if (path != null && text.contains('\nnew file mode ')) {
        for (final item in changes) {
          if (item.path != path ||
              !item.status.contains('R') ||
              item.oldPath.isEmpty) {
            continue;
          }
          final all = asMap(
            await gateway.command('git.diff', {'sessionId': session.id}),
          );
          if (!valid()) return;
          final sections = '${all['text'] ?? ''}'.split(
            RegExp(r'(?=^diff --git )', multiLine: true),
          );
          final index = sections.indexWhere(
            (section) => section.contains(
              '\nrename from ${item.oldPath}\nrename to $path\n',
            ),
          );
          if (index >= 0 &&
              (index < sections.length - 1 || all['truncated'] != true)) {
            text = sections[index];
            truncated = false;
          }
          break;
        }
      }
      diffText = text;
      diffPath = path ?? '';
      diffTruncated = truncated;
      notifyListeners();
    } catch (error) {
      if (valid()) _fail(error);
    }
  }

  Future<void> answer(
    PendingInteraction item,
    bool allow, {
    String? optionId,
  }) async {
    if (!answeringInteractions.add(item.eventId)) return;
    notifyListeners();
    try {
      await gateway.command('event.answer', {
        'eventId': item.eventId,
        'allow': allow,
        'optionId': ?optionId,
      });
      interactions.remove(item.eventId);
      notifyListeners();
      unawaited(loadActivities(expectedDeviceId: active?.deviceId));
    } catch (error) {
      if (error is GatewayError && error.code == 'permission-expired') {
        interactions.remove(item.eventId);
        unawaited(loadActivities(expectedDeviceId: active?.deviceId));
      }
      _fail(error);
    } finally {
      answeringInteractions.remove(item.eventId);
      notifyListeners();
    }
  }

  Future<void> answerElicitation(
    PendingInteraction item, {
    required String action,
    Map<String, dynamic>? content,
  }) async {
    if (!item.isElicitation ||
        !{'accept', 'decline', 'cancel'}.contains(action) ||
        !answeringInteractions.add(item.eventId)) {
      return;
    }
    notifyListeners();
    try {
      await gateway.command('event.answer', {
        'eventId': item.eventId,
        'action': action,
        if (action == 'accept') 'content': content ?? <String, dynamic>{},
      });
      interactions.remove(item.eventId);
      notifyListeners();
      unawaited(loadActivities(expectedDeviceId: active?.deviceId));
    } catch (error) {
      if (error is GatewayError && error.code == 'interaction-expired') {
        interactions.remove(item.eventId);
        unawaited(loadActivities(expectedDeviceId: active?.deviceId));
      }
      _fail(error);
    } finally {
      answeringInteractions.remove(item.eventId);
      notifyListeners();
    }
  }

  void setSessionFilter(String value) {
    if (sessionFilter == value) return;
    sessionFilter = value;
    notifyListeners();
  }

  Future<void> _resetSessionState() async {
    workspaces = const {};
    hasWorkspaceCatalog = false;
    hasSessionList = false;
    sessionFilter = '';
    _clearRetry();
    _activityRevision++;
    _navigationRevision++;
    _sessionsRevision++;
    _changesRevision++;
    changesError = null;
    _followFailed = false;
    _followRevision++;
    _followingSessionId = null;
    _pendingFollowEvents = [];
    current = null;
    _resetHistoryPages();
    projector.reset();
    messages = const [];
    interactions.clear();
    answeringInteractions.clear();
    _desktopWaiting.clear();
    queuedPrompts = const [];
    sessionConfigOptions = const [];
    availableCommands = const [];
    sessionUsage = null;
    sessionRuntime = null;
    subagents = const [];
    settingSessionOptions.clear();
    turnRunning = false;
    turnStartedAt = null;
    nativeState = const {};
    sessionReadOnlyReason = '';
    editablePromptCursor = null;
    _lastAppliedRewindCursor = null;
    files = const [];
    changes = const [];
    activities = const [];
    preview = null;
    diffText = '';
    diffPath = '';
    currentDirectory = '.';
    bridgeInfo = null;
    goal = null;
    sessionReadOnly = false;
    desktopSession = false;
    nativeGoals = false;
    notifyListeners();
  }

  void _notifyLocal(String kind, [String? eventId]) {
    final session = current;
    if (session == null || active == null) return;
    unawaited(
      push.notifyLocal(
        active!.deviceId,
        session.id,
        kind,
        eventId ?? '$kind-${DateTime.now().microsecondsSinceEpoch}',
      ),
    );
  }

  void _handleEvent(
    Map<String, dynamic> message, {
    bool bypassFollowBuffer = false,
  }) {
    final type = '${message['type']}';
    final sessionId = '${message['sessionId'] ?? ''}';
    final sessionScoped = {
      'acp.update',
      'acp.child.update',
      'queue.update',
      'goal.update',
      'event',
      'session.config.update',
      'session.commands.update',
      'session.usage.update',
      'session.state.update',
      'session.subagents.update',
      'session.rewound',
    }.contains(type);
    if (sessionScoped && sessionId.isNotEmpty && sessionId != current?.id) {
      return;
    }
    if (!bypassFollowBuffer &&
        sessionScoped &&
        sessionId.isNotEmpty &&
        sessionId == _followingSessionId) {
      _pendingFollowEvents.add(Map<String, dynamic>.from(message));
      return;
    }
    switch (type) {
      case 'disconnected':
        // 中继可能先报告电脑离线，再关闭连接，保留更具体的原因。
        if (connectionProblem == null) _connectionLost();
        return;
      case 'ready':
        if (connectionProblem != null) return;
        status = active?.isLan == true ? '局域网直连 · 端到端加密' : '已连接 · 端到端加密';
        notifyListeners();
        return;
      case 'error':
        final error = message['error'];
        if (error is Map) {
          _fail(
            GatewayError(
              '${error['code'] ?? 'remote-error'}',
              '${error['message'] ?? error['code']}',
            ),
          );
        } else {
          _fail('${error ?? '远程错误'}');
        }
        return;
      case 'bridge.status':
        final acp = '${message['acp']}';
        if (acp == 'offline') {
          _connectionLost(bridge: true);
          return;
        }
        status = acp == 'ready'
            ? '已连接'
            : '电脑端 ACP ${message['message'] ?? acp}';
        notifyListeners();
        return;
      case 'event':
        final event = asMap(message['event']);
        if (event['type'] == 'waterfall') {
          final pending = PendingInteraction(
            eventId: '${event['eventId']}',
            event: '${event['event']}',
            request: asMap(event['request']),
          );
          _applyInteractionSubject(pending);
          if (!bypassFollowBuffer &&
              !interactions.containsKey(pending.eventId)) {
            _notifyLocal('approval', pending.eventId);
          }
          interactions[pending.eventId] = pending;
        } else if (event['type'] == 'cancel') {
          interactions.remove('${event['eventId']}');
        }
        notifyListeners();
        unawaited(loadActivities(expectedDeviceId: active?.deviceId));
        return;
      case 'acp.update':
        final update = asMap(message['update']);
        if (update['sessionUpdate'] == 'native_state') {
          nativeState = Map<String, dynamic>.from(update);
          if (update['running'] == false) _desktopWaiting.clear();
          final changed = turnRunning != (update['running'] == true);
          if (!bypassFollowBuffer &&
              turnRunning &&
              update['running'] == false) {
            _notifyLocal('completed');
          }
          turnRunning = update['running'] == true;
          if (changed) unawaited(loadActivities());
          turnStartedAt = (update['turnStartedAt'] as num?)?.toInt();
          notifyListeners();
          return;
        }
        if (_desktopWaiting.isNotEmpty &&
            update['sessionUpdate'] == 'user_message') {
          final id = update['promptId'];
          if (id != null && _desktopWaiting.containsKey(id)) {
            _desktopWaiting.remove(id);
          } else {
            final echo = contentText(update['content']).trim();
            final match = _desktopWaiting.entries
                .where(
                  (e) => e.value == echo || (echo.isEmpty && e.value == '附件'),
                )
                .firstOrNull;
            if (match != null) _desktopWaiting.remove(match.key);
          }
        }
        if (update['sessionUpdate'] == 'cursor_update') {
          final capabilities = asMap(update['capabilities']);
          final cursor = '${update['cursorId'] ?? ''}'.trim();
          editablePromptCursor =
              capabilities.containsKey('rewind') && cursor.isNotEmpty
              ? cursor
              : null;
        }
        projector.applyAcpUpdate(
          update,
          at: (update['at'] as num?)?.toInt() ?? 0,
        );
        messages = projector.project();
        notifyListeners();
        return;
      case 'session.rewound':
        final cursor = '${message['cursorId'] ?? ''}'.trim();
        if (cursor.isNotEmpty) _applySessionRewind(cursor);
        return;
      case 'acp.child.update':
        projector.applySubagentChildUpdate(
          '${message['childSessionId'] ?? ''}',
          asMap(message['update']),
        );
        messages = projector.project();
        notifyListeners();
        return;
      case 'queue.update':
        if (desktopSession || (sessionReadOnly && nativeState.isNotEmpty)) {
          return;
        }
        final started = asMap(message['started']);
        final id = '${started['id'] ?? ''}';
        if (id.isNotEmpty &&
            queuedPrompts.any((entry) => entry['id'] == id) &&
            !messages.any((m) => m.id == 'prompt-$id')) {
          final pending = _pendingPromptSubmissions[id];
          final text = '${started['text'] ?? ''}';
          projector.addLocalUser(
            text.isEmpty ? '（附件）' : text,
            promptId: id,
            media: contentMedia(pending?.attachments),
          );
          messages = projector.project();
        }
        final running = message['running'] == true;
        if (running && !turnRunning) {
          turnStartedAt = DateTime.now().millisecondsSinceEpoch;
        } else if (!running) {
          turnStartedAt = null;
        }
        if (!bypassFollowBuffer &&
            turnRunning &&
            !running &&
            message['running'] == false) {
          _notifyLocal('completed');
        }
        turnRunning = running;
        queuedPrompts = asList(message['items']).map(asMap).toList();
        notifyListeners();
        unawaited(loadActivities());
        return;
      case 'session.config.update':
        sessionConfigOptions = asList(message['items']).map(asMap).toList();
        notifyListeners();
        return;
      case 'session.commands.update':
        availableCommands = asList(message['items']).map(asMap).toList();
        notifyListeners();
        return;
      case 'session.usage.update':
        final value = asMap(message['usage']);
        sessionUsage = value.isEmpty ? null : value;
        notifyListeners();
        return;
      case 'sessions.changed':
        unawaited(refreshSessions());
        unawaited(loadActivities(silent: true));
        return;
      case 'sessions.running':
        final changes = {
          for (final row in asList(message['items']).map(asMap))
            if (row['running'] is bool && row['id'] != current?.id)
              row['id']: row['running'] as bool,
        };
        if (changes.isEmpty) return;
        // 旧快照中的「等待审批」不能盖过刚推送的结束状态。
        activities = [
          for (final activity in activities)
            if (changes[activity['sessionId'] ?? activity['id']]
                case final bool running)
              {
                ...activity,
                'status': running ? 'running' : 'idle',
                'pendingApprovals': 0,
                'pendingQuestions': 0,
              }
            else
              activity,
        ];
        sessions = [
          for (final row in sessions)
            if (changes.containsKey(row.id))
              row.copyWith(running: changes[row.id])
            else
              row,
        ];
        notifyListeners();
        unawaited(loadActivities());
        return;
      case 'session.state.update':
        final value = asMap(message['state']);
        final wasRunning = turnRunning;
        _applyRuntime(value);
        if (!bypassFollowBuffer && wasRunning && !turnRunning) {
          _notifyLocal('completed');
        }
        sessionRuntime = value.isEmpty ? null : value;
        notifyListeners();
        unawaited(loadActivities());
        return;
      case 'session.subagents.update':
        subagents = asList(message['items']).map(asMap).toList();
        notifyListeners();
        unawaited(loadActivities());
        return;
      case 'goal.update':
        final value = asMap(message['goal']);
        if (!bypassFollowBuffer &&
            goal?['status'] == 'active' &&
            value['status'] == 'complete') {
          _notifyLocal('goal');
        }
        goal = value.isEmpty ? null : value;
        notifyListeners();
        unawaited(loadActivities());
        return;
    }
  }

  void _applyInteractionSubject(PendingInteraction interaction) {
    if (!interaction.isApproval || interaction.subject['type'] != 'tool_call') {
      return;
    }
    final tool = asMap(interaction.subject['toolCall']);
    if ('${tool['toolCallId'] ?? ''}'.trim().isEmpty) return;
    projector.applyAcpUpdate({...tool, 'sessionUpdate': 'tool_call_update'});
    messages = projector.project();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _activityRevision++;
    _navigationRevision++;
    _followRevision++;
    _reconnectTimer?.cancel();
    _subscription.cancel();
    _pushSubscription.cancel();
    unawaited(push.dispose());
    gateway.close();
    super.dispose();
  }
}
