import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter, PointerDeviceKind;
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/gestures.dart' show TapGestureRecognizer;
import 'workspace_document.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:file_picker/file_picker.dart';
import 'package:image_picker/image_picker.dart';
import 'package:cross_file/cross_file.dart' as cross_file;
import 'package:share_plus/share_plus.dart';
import 'package:local_auth/local_auth.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:flutter/services.dart';
import 'app_controller.dart';
import 'remote_gateway.dart' show GatewayError, RemoteGateway;
import 'voice_composer.dart';
import 'composer_suggestions.dart';
import 'app_lifecycle_policy.dart';
import 'chat_activity.dart';
import 'device_authenticator.dart';
import 'dsh_theme.dart';
import 'models.dart';
import 'pairing_link.dart';

part 'interaction_surface.dart';
part 'interaction_sheet.dart';
part 'composer_picker.dart';
part 'mobile_surfaces.dart';
part 'composer_surface.dart';
part 'goal_surface.dart';
part 'recent_sessions.dart';
part 'pairing_guide.dart';
part 'legal.dart';
part 'offline_demo.dart';
part 'workspace_menu.dart';
part 'session_drawer.dart';
part 'new_session.dart';
part 'file_viewer.dart';

void main() => runApp(const DshRemoteApp());

const defaultRelayHttp = String.fromEnvironment(
  'DSH_RELAY_HTTP_URL',
  defaultValue: '',
);
const defaultRelayWs = String.fromEnvironment(
  'DSH_RELAY_WS_URL',
  defaultValue: '',
);

/// DSH 桌面端同样的 24 小时时钟；跨天时带上日期，避免把旧消息误读成刚刚。
String formatMessageClock(int at) {
  if (at <= 0) return '';
  final time = DateTime.fromMillisecondsSinceEpoch(at);
  final now = DateTime.now();
  final clock =
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
  final sameDay =
      time.year == now.year && time.month == now.month && time.day == now.day;
  if (sameDay) return clock;
  return '${time.month}月${time.day}日 $clock';
}

/// 对齐 DSH 的「深度求索中，用时 3小时18分33秒 ···」时长格式。
String formatRunDurationMs(int elapsedMs) {
  final seconds = (elapsedMs < 1000 ? 1000 : elapsedMs) ~/ 1000;
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  final rest = seconds % 60;
  if (hours > 0) return '$hours小时$minutes分$rest秒';
  if (minutes > 0) return '$minutes分$rest秒';
  return '$rest秒';
}

String formatCompactTokens(int value) {
  if (value >= 1000000000) return '${(value / 1000000000).toStringAsFixed(1)}B';
  if (value >= 1000000) return '${(value / 1000000).toStringAsFixed(1)}M';
  if (value >= 1000) {
    return '${(value / 1000).toStringAsFixed(value >= 100000 ? 0 : 1)}K';
  }
  return '$value';
}

String formatExactTokens(int value) {
  final text = '$value';
  final buffer = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    if (i > 0 && (text.length - i) % 3 == 0) buffer.write(',');
    buffer.write(text[i]);
  }
  return buffer.toString();
}

IconData _toolCategoryIcon(String category) => switch (category) {
  'execute' => Icons.terminal_rounded,
  'read' => Icons.description_outlined,
  'edit' => Icons.edit_outlined,
  'search' => Icons.search,
  'task' => Icons.account_tree_outlined,
  'plan' => Icons.checklist_outlined,
  _ => Icons.build_outlined,
};

class DshRemoteApp extends StatefulWidget {
  const DshRemoteApp({super.key, this.controller, this.authenticator});

  /// 仅为测试注入；生产环境由 App 自己创建并释放。
  final AppController? controller;
  final DeviceAuthenticator? authenticator;

  @override
  State<DshRemoteApp> createState() => _DshRemoteAppState();
}

class _DshRemoteAppState extends State<DshRemoteApp>
    with WidgetsBindingObserver {
  static const links = MethodChannel('com.dshremote/links');
  final navigatorKey = GlobalKey<NavigatorState>();
  late final AppController controller = widget.controller ?? AppController();
  late final DeviceAuthenticator auth =
      widget.authenticator ?? LocalDeviceAuthenticator();
  final handledLinks = <String>{};
  bool unlocked = false;
  bool authenticating = false;
  bool clearingPairings = false;
  bool restored = false;
  bool pairingRouteOpen = false;
  AppLifecycleState lifecycleState =
      WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
  bool resumeSyncPending = false;
  String? pendingLink;
  String? unlockError;
  bool credentialUnavailable = false;
  String _themePreference = 'dark';

  /// 用户取消或认证失败后暂停由状态通知触发的自动弹窗，避免控制器每次刷新
  /// 都再次弹出系统认证；手动重试以及从系统设置返回前台时恢复自动解锁。
  bool autoUnlockSuppressed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    controller.addListener(_controllerChanged);
    links.setMethodCallHandler((call) async {
      if (call.method == 'link' && call.arguments is String) {
        await _receivePairingLink(call.arguments as String);
      }
    });
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    await controller.restore();
    if (mounted && controller.themePreference != _themePreference) {
      setState(() => _themePreference = controller.themePreference);
    }
    restored = true;
    final initial = await links.invokeMethod<String>('initialLink');
    final link = initial ?? pendingLink;
    pendingLink = null;
    if (link != null) await _receivePairingLink(link);
  }

  Future<void> _receivePairingLink(String raw) async {
    if (!restored) {
      pendingLink = raw;
      return;
    }
    if (controller.active != null && !unlocked) {
      pendingLink = raw;
      return;
    }
    final link = PairingLink.parse(
      raw,
      fallbackRelayHttp: defaultRelayHttp,
      fallbackRelayWs: defaultRelayWs,
    );
    if (link == null) return;
    if (handledLinks.contains(raw)) return;
    if (pairingRouteOpen) {
      pendingLink = raw;
      return;
    }
    if (!handledLinks.add(raw)) return;
    pairingRouteOpen = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final navigator = navigatorKey.currentState;
      if (navigator == null) {
        pairingRouteOpen = false;
        handledLinks.remove(raw);
        pendingLink = raw;
        return;
      }
      unawaited(
        navigator
            .push<void>(
              MaterialPageRoute(
                fullscreenDialog: true,
                builder: (_) =>
                    PairPage(controller, addOnly: true, initialLink: raw),
              ),
            )
            .whenComplete(() {
              pairingRouteOpen = false;
              handledLinks.remove(raw);
              final next = pendingLink;
              pendingLink = null;
              if (next != null) unawaited(_receivePairingLink(next));
            }),
      );
    });
  }

  void _controllerChanged() {
    if (controller.themePreference != _themePreference && mounted) {
      setState(() => _themePreference = controller.themePreference);
    }
    if (controller.active != null &&
        !unlocked &&
        !authenticating &&
        !clearingPairings &&
        // 设备缺少锁屏凭据或用户刚取消验证时，不再跟随状态通知反复触发系统
        // 认证，否则每次会话刷新都会弹出同一个失败结果。
        !credentialUnavailable &&
        !autoUnlockSuppressed &&
        lifecycleAllowsAuthentication(lifecycleState)) {
      unawaited(_unlock());
    }
  }

  Future<void> _unlock({bool manual = false}) async {
    if (authenticating ||
        clearingPairings ||
        controller.active == null ||
        !lifecycleAllowsAuthentication(lifecycleState)) {
      return;
    }
    if (manual) autoUnlockSuppressed = false;
    setState(() {
      authenticating = true;
      unlockError = null;
    });
    try {
      final supported = await auth.isDeviceSupported();
      if (!mounted) return;
      if (!supported) {
        // 设备既没有锁屏密码，也没有已录入的指纹/面容：local_auth 在这里
        // 永远不会弹出系统认证，锁定页必须给出可执行的下一步。
        setState(() {
          credentialUnavailable = true;
          autoUnlockSuppressed = true;
          unlockError = '请先在系统设置中启用锁屏密码或生物识别';
        });
        return;
      }
      if (credentialUnavailable) {
        setState(() => credentialUnavailable = false);
      }
      final ok = await auth.authenticate();
      if (mounted) {
        final mayRemainUnlocked = !lifecycleRequiresLock(lifecycleState);
        setState(() {
          unlocked = ok && mayRemainUnlocked;
          if (!ok) {
            autoUnlockSuppressed = true;
            unlockError = '未通过身份验证，请再次点击解锁';
          }
        });
        if (ok) {
          if (mayRemainUnlocked && pendingLink != null) {
            final link = pendingLink!;
            pendingLink = null;
            unawaited(_receivePairingLink(link));
          }
          if (mayRemainUnlocked) unawaited(_syncAfterResume());
        }
      }
    } on LocalAuthException catch (error) {
      if (!mounted) return;
      setState(() {
        autoUnlockSuppressed = true;
        switch (error.code) {
          case LocalAuthExceptionCode.noCredentialsSet:
            credentialUnavailable = true;
            unlockError = '请先在系统设置中启用锁屏密码或生物识别';
          case LocalAuthExceptionCode.userCanceled:
            unlockError = '已取消身份验证，可再次点击解锁';
          case LocalAuthExceptionCode.temporaryLockout:
            unlockError = '尝试次数过多，请稍后再试';
          case LocalAuthExceptionCode.biometricLockout:
            unlockError = '生物识别已锁定，请改用锁屏密码解锁';
          default:
            unlockError = '身份验证失败：${error.description ?? error.code.name}';
        }
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          autoUnlockSuppressed = true;
          unlockError = '身份验证失败：$error';
        });
      }
    } finally {
      if (mounted) setState(() => authenticating = false);
    }
  }

  /// 锁定期间唯一的出口：本机无法完成系统身份验证时，只能清除本机凭据回到
  /// 扫码页重新配对。该操作只删除本机保存的令牌与端到端密钥，不会解锁、
  /// 导出或上传任何已锁定的会话内容，也不影响电脑端。
  Future<void> _clearPairingsWhileLocked(BuildContext context) async {
    if (authenticating || clearingPairings) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清除本机配对'),
        content: const Text(
          '这台设备无法完成系统身份验证，因此不能解锁已保存的会话。\n\n'
          '清除后会删除全部已配对电脑的设备令牌与端到端加密密钥，并回到扫码配对页。'
          '已锁定的会话内容不会被解锁或导出，电脑端与 Relay 状态保持不变。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      clearingPairings = true;
      unlockError = null;
    });
    try {
      await controller.clearPairingsForLockedRecovery();
    } catch (error) {
      if (mounted) {
        setState(() {
          clearingPairings = false;
          unlockError = '清除本机配对失败：$error';
        });
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      clearingPairings = false;
      credentialUnavailable = false;
      autoUnlockSuppressed = false;
      unlockError = null;
    });
  }

  Future<void> _syncAfterResume() async {
    if (!resumeSyncPending ||
        !unlocked ||
        !lifecycleAllowsAuthentication(lifecycleState)) {
      return;
    }
    resumeSyncPending = false;
    await controller.resumeFromBackground();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final previous = lifecycleState;
    lifecycleState = state;
    if (lifecycleRequiresLock(state) && controller.active != null) {
      resumeSyncPending = true;
      if (unlocked) setState(() => unlocked = false);
      return;
    }
    if (lifecycleAllowsAuthentication(state)) {
      unawaited(controller.push.refreshLocal().catchError((_) {}));
      if (!unlocked) {
        // 从系统设置返回前台后重新允许自动解锁；inactive（如系统认证弹窗
        // 或通知栏）本身不解除用户取消后的抑制。
        if (lifecycleRequiresLock(previous)) {
          autoUnlockSuppressed = false;
        }
        if (!autoUnlockSuppressed) unawaited(_unlock());
      } else {
        unawaited(_syncAfterResume());
      }
    }
  }

  @override
  void dispose() {
    links.setMethodCallHandler(null);
    WidgetsBinding.instance.removeObserver(this);
    controller.removeListener(_controllerChanged);
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    navigatorKey: navigatorKey,
    debugShowCheckedModeBanner: false,
    title: 'DSH Remote',
    locale: const Locale.fromSubtags(
      languageCode: 'zh',
      scriptCode: 'Hans',
      countryCode: 'CN',
    ),
    supportedLocales: const [
      Locale.fromSubtags(
        languageCode: 'zh',
        scriptCode: 'Hans',
        countryCode: 'CN',
      ),
    ],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: buildDshTheme(Brightness.light),
    darkTheme: buildDshTheme(Brightness.dark),
    themeMode: _themePreference == 'light' ? ThemeMode.light : ThemeMode.dark,
    builder: (_, child) => AnimatedBuilder(
      animation: controller,
      child: child,
      builder: (_, page) => Stack(
        fit: StackFit.expand,
        children: [
          ?page,
          if (unlocked &&
              controller.active != null &&
              controller.connectionProblem != null &&
              !controller.retryMinimized)
            _RetryOverlay(controller),
        ],
      ),
    ),
    home: AnimatedBuilder(
      animation: controller,
      builder: (_, _) => controller.active == null
          ? PairPage(controller)
          : unlocked
          ? HomePage(controller, retryAtRoot: true)
          : _LockPage(
              authenticating: authenticating,
              clearing: clearingPairings,
              error: unlockError,
              recoverable: credentialUnavailable,
              onUnlock: () => _unlock(manual: true),
              onClearPairings: _clearPairingsWhileLocked,
            ),
    ),
  );
}

class _LockPage extends StatelessWidget {
  const _LockPage({
    required this.authenticating,
    required this.clearing,
    required this.error,
    required this.recoverable,
    required this.onUnlock,
    required this.onClearPairings,
  });
  final bool authenticating;
  final bool clearing;
  final String? error;

  /// 设备没有任何可用的系统凭据：解锁不可能成功，需要展示设置指引并把主按钮
  /// 改为重新检测。清除配对的退出路径始终可见，避免其他认证异常同样造成死路。
  final bool recoverable;
  final Future<void> Function() onUnlock;
  final Future<void> Function(BuildContext context) onClearPairings;

  @override
  Widget build(BuildContext context) {
    final palette = DshPalette.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 28,
                  vertical: 20,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.lock_outline, size: 56),
                    const SizedBox(height: 16),
                    const Text(
                      'DSH Remote 已锁定',
                      style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '使用锁屏密码、Face ID 或指纹后才能查看会话和处理审批。',
                      textAlign: TextAlign.center,
                    ),
                    if (error != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        error!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: palette.error),
                      ),
                    ],
                    const SizedBox(height: 20),
                    FilledButton.icon(
                      onPressed: authenticating || clearing ? null : onUnlock,
                      icon: const Icon(Icons.fingerprint),
                      label: Text(
                        authenticating
                            ? '正在验证…'
                            : (clearing
                                  ? '正在清除…'
                                  : (recoverable ? '重新检测' : '解锁')),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: authenticating || clearing
                          ? null
                          : () => onClearPairings(context),
                      child: Text(clearing ? '正在清除本机配对…' : '清除本机配对并重新扫码'),
                    ),
                    // 把主要操作放在设置指引前面：短屏/横屏（如 774×440）下，
                    // 用户无需先滚动才能点「重新检测」或退出锁定页。
                    if (recoverable) ...[
                      const SizedBox(height: 16),
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: palette.bgLayer1,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              '在这台设备上设置锁屏后即可解锁：',
                              style: TextStyle(fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(height: 8),
                            for (final (index, step) in _setupSteps(
                              context,
                            ).indexed) ...[
                              if (index > 0) const SizedBox(height: 2),
                              Text('${index + 1}. $step'),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<String> _setupSteps(BuildContext context) {
    switch (Theme.of(context).platform) {
      case TargetPlatform.iOS:
        return const [
          '打开系统「设置 → Face ID 与密码」（或 Touch ID 与密码），设置密码',
          '可选：录入 Face ID 或 Touch ID，用于快速解锁',
          '回到本页面会自动重新检测，也可点「重新检测」',
        ];
      case TargetPlatform.android:
        return const [
          '打开系统「设置 → 安全 → 屏幕锁定」，设置 PIN、图案或密码',
          '可选：录入指纹或面容，用于快速解锁',
          '回到本页面会自动重新检测，也可点「重新检测」',
        ];
      default:
        return const [
          '先在系统设置中设置屏幕锁定密码、PIN 或 Windows Hello',
          '可选：录入指纹或面容，用于快速解锁',
          '回到本页面会自动重新检测，也可点「重新检测」',
        ];
    }
  }
}

// ---------------------------------------------------------------------------
// 配对 / 电脑管理
// ---------------------------------------------------------------------------

class PairPage extends StatefulWidget {
  const PairPage(
    this.controller, {
    this.addOnly = false,
    this.initialLink,
    super.key,
  });
  final AppController controller;
  final bool addOnly;
  final String? initialLink;
  @override
  State<PairPage> createState() => _PairPageState();
}

class _PairPageState extends State<PairPage> {
  final code = TextEditingController();
  late final TextEditingController relayHttp;
  late final TextEditingController relayWs;
  bool adding = false;
  bool showAdvancedRelay = false;
  String expectedBridgePublicKey = '';
  String expectedLanPin = '';

  @override
  void initState() {
    super.initState();
    adding = widget.addOnly;
    widget.controller.addListener(_controllerChanged);
    relayHttp = TextEditingController(text: defaultRelayHttp);
    relayWs = TextEditingController(text: defaultRelayWs);
    final initialLink = widget.initialLink;
    if (initialLink != null) {
      final link = PairingLink.parse(
        initialLink,
        fallbackRelayHttp: relayHttp.text,
        fallbackRelayWs: relayWs.text,
      );
      if (link != null) {
        code.text = link.code;
        relayHttp.text = link.relayHttp;
        relayWs.text = link.relayWs;
        expectedBridgePublicKey = link.bridgePublicKey;
        expectedLanPin = link.lanPin;
      }
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_controllerChanged);
    code.dispose();
    relayHttp.dispose();
    relayWs.dispose();
    super.dispose();
  }

  void _controllerChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _submit() async {
    final previousToken = widget.controller.active?.token;
    var pairingCode = code.text.trim();
    var http = relayHttp.text.trim();
    var ws = relayWs.text.trim();
    var bridgePublicKey = expectedBridgePublicKey;
    var lanPin = expectedLanPin;
    final link = PairingLink.parse(
      pairingCode,
      fallbackRelayHttp: http,
      fallbackRelayWs: ws,
    );
    if (link == null && pairingCode.toLowerCase().startsWith('dsh-remote:')) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('配对链接无效，请重新扫描电脑上的二维码')));
      return;
    }
    if (link != null) {
      lanPin = link.lanPin;
      pairingCode = link.code;
      http = link.relayHttp;
      ws = link.relayWs;
      bridgePublicKey = link.bridgePublicKey;
      relayHttp.text = http;
      relayWs.text = ws;
    }
    if (!await _confirmRemoteUse(context) || !mounted) return;
    await widget.controller.pair(
      pairingCode,
      relayHttp: http,
      relayUrl: ws,
      expectedBridgePublicKey: bridgePublicKey,
      lanPin: lanPin,
    );
    if (!mounted) return;
    code.clear();
    expectedBridgePublicKey = '';
    expectedLanPin = '';
    if (widget.addOnly &&
        mounted &&
        widget.controller.active?.token != previousToken) {
      Navigator.pop(context);
    }
  }

  Future<void> _scan() async {
    final value = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => const _PairScanner(),
      ),
    );
    if (value == null || !mounted) return;
    code.text = value;
    await _submit();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final addingAnother = widget.addOnly && controller.devices.isNotEmpty;
    final palette = DshPalette.of(context);
    if (!widget.addOnly &&
        widget.initialLink == null &&
        controller.devices.isEmpty) {
      return _Welcome(controller, _scan);
    }
    final guide =
        widget.initialLink == null && (adding || controller.devices.isEmpty);
    final safe = MediaQuery.paddingOf(context);
    return Scaffold(
      appBar: widget.addOnly
          ? AppBar(
              title: Text(
                addingAnother
                    ? '配对新电脑'
                    : guide
                    ? '手动配对'
                    : '确认配对',
              ),
            )
          : null,
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: ListView(
            shrinkWrap: true,
            padding: guide
                ? EdgeInsets.fromLTRB(
                    22,
                    widget.addOnly ? 12 : safe.top + 14,
                    22,
                    safe.bottom + 16,
                  )
                : const EdgeInsets.all(28),
            children: [
              if (!guide)
                Icon(Icons.hub_rounded, size: 62, color: palette.accent),
              SizedBox(height: guide ? 8 : 20),
              Text(
                addingAnother ? '添加另一台电脑' : '连接你的 DSH',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: guide ? 24 : 28,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (!guide) ...[
                const SizedBox(height: 8),
                Text(
                  expectedLanPin.isNotEmpty
                      ? '局域网直连 · ${Uri.tryParse(relayHttp.text)?.authority ?? ''}，请确认来自你的电脑。'
                      : '同一网络下扫描电脑端的直连二维码。跨网络使用时，请扫描中继二维码。',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: palette.textSecondary, height: 1.5),
                ),
              ],
              if (!widget.addOnly && controller.devices.isNotEmpty) ...[
                const SizedBox(height: 24),
                const Text(
                  '已配对的电脑',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 8),
                ...controller.devices.map(
                  (pairing) => Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      leading: const Icon(Icons.computer),
                      title: Text(pairing.label),
                      subtitle: Text(
                        '${pairing.connectionLabel} · ${Uri.tryParse(pairing.relayHttp)?.authority ?? pairing.deviceId}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Wrap(
                        children: [
                          TextButton(
                            onPressed: controller.busy
                                ? null
                                : () => controller.unpair(pairing),
                            child: const Text('取消配对'),
                          ),
                          FilledButton(
                            onPressed: controller.busy
                                ? null
                                : () => controller.switchDevice(pairing),
                            child: const Text('连接'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
              if (guide)
                const SizedBox(height: 14)
              else
                const SizedBox(height: 20),
              if (!adding && controller.devices.isNotEmpty)
                OutlinedButton.icon(
                  onPressed: () => setState(() => adding = true),
                  icon: const Icon(Icons.add),
                  label: const Text('配对新电脑'),
                )
              else ...[
                if (guide && controller.devices.isNotEmpty)
                  const _PairingGuide(),
                FilledButton.icon(
                  onPressed: controller.busy ? null : _scan,
                  icon: const Icon(Icons.qr_code_scanner),
                  label: Padding(
                    padding: EdgeInsets.symmetric(
                      vertical: 14,
                      horizontal: guide ? 0 : 14,
                    ),
                    child: const Text(
                      '扫描电脑上的配对二维码',
                      textAlign: TextAlign.center,
                    ),
                  ),
                ),
                const _LegalLinks(),
                const SizedBox(height: 10),
                Row(
                  children: [
                    const Expanded(child: Divider()),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Text(
                        '或输入配对码',
                        style: TextStyle(color: palette.textTertiary),
                      ),
                    ),
                    const Expanded(child: Divider()),
                  ],
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: code,
                  textAlign: TextAlign.center,
                  textCapitalization: TextCapitalization.characters,
                  onSubmitted: (_) => _submit(),
                  onChanged: (_) {
                    expectedBridgePublicKey = '';
                    expectedLanPin = '';
                  },
                  decoration: InputDecoration(
                    labelText: '配对码或完整配对链接',
                    helperText: guide
                        ? '局域网请扫码或粘贴完整链接。仅中继支持手输短码。'
                        : '输入电脑插件显示的一次性配对码，或粘贴完整链接',
                    helperMaxLines: 2,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 14),
                OutlinedButton(
                  onPressed: controller.busy ? null : _submit,
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Text(controller.busy ? '连接中…' : '连接电脑'),
                  ),
                ),
                const SizedBox(height: 8),
                if (guide) const _PairingHelp(),
                ExpansionTile(
                  initiallyExpanded: showAdvancedRelay,
                  onExpansionChanged: (value) =>
                      setState(() => showAdvancedRelay = value),
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(bottom: 8),
                  leading: const Icon(Icons.tune, size: 20),
                  title: const Text('自托管 / 开发者设置'),
                  subtitle: Text(
                    defaultRelayHttp.isEmpty || defaultRelayWs.isEmpty
                        ? '扫码可自动读取地址。仅输入配对码时，请先填写中继地址。'
                        : '普通用户无需修改',
                  ),
                  children: [
                    TextField(
                      controller: relayHttp,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      decoration: const InputDecoration(
                        labelText: 'Relay HTTPS 地址',
                        hintText: 'https://relay.example.com',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: relayWs,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      decoration: const InputDecoration(
                        labelText: 'Relay WSS 地址',
                        hintText: 'wss://relay.example.com/ws',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ],
                ),
              ],
              if (!guide || controller.status != '未连接') ...[
                const SizedBox(height: 12),
                Text(
                  controller.status,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: palette.warning),
                ),
              ],
              if (controller.errorMessage != null) ...[
                const SizedBox(height: 8),
                Text(
                  controller.errorMessage!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: palette.error),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _PairScanner extends StatefulWidget {
  const _PairScanner();
  @override
  State<_PairScanner> createState() => _PairScannerState();
}

class _PairScannerState extends State<_PairScanner> {
  bool handled = false;

  void _detected(BarcodeCapture capture) {
    if (handled) return;
    for (final barcode in capture.barcodes) {
      final value = barcode.rawValue?.trim() ?? '';
      final uri = Uri.tryParse(value);
      if (uri == null ||
          uri.scheme != 'dsh-remote' ||
          !{'pair', 'lan'}.contains(uri.host)) {
        continue;
      }
      handled = true;
      Navigator.pop(context, value);
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = DshPalette.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('扫描配对二维码')),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(onDetect: _detected, tapToFocus: true),
          Center(
            child: Container(
              width: 250,
              height: 250,
              decoration: BoxDecoration(
                border: Border.all(color: palette.accent, width: 3),
                borderRadius: BorderRadius.circular(20),
              ),
            ),
          ),
          const Positioned(
            left: 24,
            right: 24,
            bottom: 42,
            child: Text(
              '将电脑端 DSH Remote 插件显示的二维码放入框内',
              textAlign: TextAlign.center,
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 主界面
// ---------------------------------------------------------------------------

class HomePage extends StatefulWidget {
  const HomePage(this.controller, {super.key, this.retryAtRoot = false});
  final bool retryAtRoot;
  final AppController controller;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final workspaceTabsKey = GlobalKey<_WorkspaceTabsState>();
  AppController get controller => widget.controller;

  Map<ShortcutActivator, VoidCallback> get _keyboardShortcuts => {
    const SingleActivator(LogicalKeyboardKey.keyN, meta: true): _newSession,
    const SingleActivator(LogicalKeyboardKey.keyN, control: true): _newSession,
    const SingleActivator(LogicalKeyboardKey.bracketRight, meta: true): () =>
        _cycleSession(1),
    const SingleActivator(LogicalKeyboardKey.bracketRight, control: true): () =>
        _cycleSession(1),
    const SingleActivator(LogicalKeyboardKey.bracketLeft, meta: true): () =>
        _cycleSession(-1),
    const SingleActivator(LogicalKeyboardKey.bracketLeft, control: true): () =>
        _cycleSession(-1),
    const SingleActivator(LogicalKeyboardKey.keyD, meta: true, shift: true):
        _openChanges,
    const SingleActivator(LogicalKeyboardKey.keyD, control: true, shift: true):
        _openChanges,
    const SingleActivator(LogicalKeyboardKey.keyP, meta: true, shift: true):
        _togglePinned,
    const SingleActivator(LogicalKeyboardKey.keyP, control: true, shift: true):
        _togglePinned,
    const SingleActivator(LogicalKeyboardKey.keyR, meta: true, shift: true):
        _renameCurrent,
    const SingleActivator(LogicalKeyboardKey.keyR, control: true, shift: true):
        _renameCurrent,
    const SingleActivator(LogicalKeyboardKey.keyA, meta: true, shift: true):
        _toggleArchived,
    const SingleActivator(LogicalKeyboardKey.keyA, control: true, shift: true):
        _toggleArchived,
  };

  Future<void> _deviceAction(String value) async {
    if (value == 'unpair') {
      final pairing = controller.active;
      if (pairing == null) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('取消配对？'),
          content: Text('再次连接「${pairing.label}」需要重新配对。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('保留'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(
                '取消配对',
                style: TextStyle(color: DshPalette.of(dialog).error),
              ),
            ),
          ],
        ),
      );
      if (confirmed == true && mounted && controller.active == pairing) {
        await controller.unpair(pairing);
      }
      return;
    }
    if (value == 'pair') {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => PairPage(controller, addOnly: true),
        ),
      );
      return;
    }
    for (final pairing in controller.devices) {
      if (pairing.deviceId == value) {
        await controller.switchDevice(pairing);
        return;
      }
    }
  }

  List<PopupMenuEntry<String>> _deviceItems() => [
    for (final pairing in controller.devices)
      PopupMenuItem(
        value: pairing.deviceId,
        child: ListTile(
          leading: Icon(
            pairing.deviceId == controller.deviceId
                ? Icons.check_circle
                : Icons.computer,
          ),
          title: Text(pairing.label),
          subtitle: Text(
            '${pairing.connectionLabel} · ${Uri.tryParse(pairing.relayHttp)?.authority ?? pairing.deviceId}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    const PopupMenuDivider(),
    const PopupMenuItem(
      value: 'pair',
      child: ListTile(leading: Icon(Icons.add_link), title: Text('配对新电脑')),
    ),
    const PopupMenuItem(
      value: 'unpair',
      child: ListTile(leading: Icon(Icons.link_off), title: Text('取消配对')),
    ),
  ];

  Future<void> _openWorkspaceMenu(BuildContext anchor) async {
    final sessionId = controller.current?.id;
    final deviceId = controller.deviceId;
    final value = await _showWorkspaceMenu(
      anchor,
      controller,
      workspaceTabsKey.currentState?.index ?? 0,
    );
    if (!mounted ||
        value == null ||
        deviceId != controller.deviceId ||
        sessionId != controller.current?.id) {
      return;
    }
    switch (value) {
      case ':chat':
        workspaceTabsKey.currentState?.select(0);
        return;
      case ':files':
        workspaceTabsKey.currentState?.select(1);
        return;
      case ':changes':
        workspaceTabsKey.currentState?.select(2);
        return;
      case ':tasks':
        workspaceTabsKey.currentState?.select(3);
        return;
      case ':goal':
        _editGoal(context, controller);
        return;
      case ':side':
        _createSideChat(context);
        return;
      case ':fork':
        await controller.forkCurrentSession();
        return;
      case ':desktop':
        await _chooseNewSession(context, controller, desktop: true);
        return;
      case ':worktree':
        await _createWorktree(context);
        return;
      case ':settings':
        _showSettings(context);
        return;
      case ':refresh':
        await controller.refreshSessions();
        return;
    }
    await _deviceAction(value);
  }

  void _newSession() => unawaited(_chooseNewSession(context, controller));

  void _cycleSession(int direction) {
    final items = controller.visibleSessions;
    if (items.isEmpty) return;
    final currentIndex = items.indexWhere(
      (item) => item.id == controller.current?.id,
    );
    final nextIndex = currentIndex < 0
        ? (direction > 0 ? 0 : items.length - 1)
        : (currentIndex + direction) % items.length;
    unawaited(controller.openSession(items[nextIndex]));
  }

  void _openChanges() {
    workspaceTabsKey.currentState?.select(2);
    unawaited(controller.loadChanges());
  }

  void _togglePinned() {
    final session = controller.current;
    if (session == null) return;
    unawaited(controller.updateSessionMeta(session, pinned: !session.pinned));
  }

  void _toggleArchived() {
    final session = controller.current;
    if (session == null) return;
    unawaited(
      controller.updateSessionMeta(session, archived: !session.archived),
    );
  }

  Future<void> _renameCurrent() async {
    final session = controller.current;
    if (session == null || !mounted) return;
    var field = session.title;
    final title = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('重命名会话'),
        content: TextFormField(
          initialValue: field,
          onChanged: (v) => field = v,
          autofocus: true,
          maxLength: 160,
          decoration: const InputDecoration(labelText: '标题'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, field.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (title != null && title.isNotEmpty) {
      await controller.updateSessionMeta(session, title: title);
    }
  }

  Future<void> _showSettings(
    BuildContext context,
  ) => showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (_) => ListenableBuilder(
      listenable: controller,
      builder: (context, _) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '远程设置',
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
              ),
              const _LegalLinks(),
              const SizedBox(height: 16),
              const Text('外观', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(
                    value: 'dark',
                    icon: Icon(Icons.dark_mode_outlined),
                    label: Text('深色'),
                  ),
                  ButtonSegment(
                    value: 'light',
                    icon: Icon(Icons.light_mode_outlined),
                    label: Text('浅色'),
                  ),
                ],
                selected: {controller.themePreference},
                onSelectionChanged: (values) {
                  if (values.isNotEmpty) {
                    unawaited(controller.setThemePreference(values.first));
                  }
                },
              ),
              const SizedBox(height: 20),
              const Text(
                '任务运行时的默认跟进方式',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Text(
                controller.bridgeInfo?.supportsSteer == true
                    ? 'Queue 会等待当前任务完成；Steer 会把指导注入正在运行的 turn。'
                    : 'Queue 会等待当前任务完成；当前 DSH 未提供原生 Steer，纠偏会取消当前 turn 后优先重新发送。',
              ),
              const SizedBox(height: 12),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(
                    value: 'queue',
                    icon: Icon(Icons.queue),
                    label: Text('Queue'),
                  ),
                  ButtonSegment(
                    value: 'steer',
                    icon: Icon(Icons.turn_sharp_right),
                    label: Text('Steer'),
                  ),
                ],
                selected: {controller.defaultPromptMode},
                onSelectionChanged: (values) {
                  if (values.isNotEmpty) {
                    controller.setDefaultPromptMode(values.first);
                  }
                },
              ),
              const Divider(height: 28),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.archive_outlined),
                title: const Text('已归档会话'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () {
                  final navigator = Navigator.of(context);
                  navigator.pop();
                  navigator.push<void>(
                    MaterialPageRoute(
                      builder: (_) => Scaffold(
                        appBar: AppBar(title: const Text('已归档会话')),
                        body: ListenableBuilder(
                          listenable: controller,
                          builder: (_, _) => SessionDrawer(
                            controller: controller,
                            embedded: false,
                            archived: true,
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
              ValueListenableBuilder<String>(
                valueListenable: controller.push.registrationStatus,
                builder: (_, status, _) => ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.notifications_outlined),
                  title: const Text('推送通知'),
                  trailing: controller.push.localAndroid
                      ? TextButton(
                          onPressed: controller.push.testLocal,
                          child: const Text('发送测试'),
                        )
                      : null,
                  subtitle: Text(
                    controller.push.configured || controller.push.localAndroid
                        ? status
                        : '当前安装包未配置推送，无法接收离线通知。',
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Future<void> _createWorktree(BuildContext context) async {
    var nameField = '';
    var baseField = 'HEAD';
    final value = await showDialog<({String name, String base})>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('新建隔离 Worktree'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextFormField(
              initialValue: nameField,
              onChanged: (v) => nameField = v,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '名称',
                hintText: 'feature-login',
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              initialValue: baseField,
              onChanged: (v) => baseField = v,
              decoration: const InputDecoration(
                labelText: '基线分支或提交',
                hintText: 'HEAD、main、origin/main 或提交 SHA',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, (
              name: nameField.trim(),
              base: baseField.trim(),
            )),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    if (value != null && value.name.isNotEmpty) {
      await controller.createWorktreeSession(
        value.name,
        base: value.base.isEmpty ? 'HEAD' : value.base,
      );
    }
  }

  Future<void> _createSideChat(BuildContext context) async {
    var field = '';
    final question = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('新建 Side chat'),
        content: TextFormField(
          initialValue: field,
          onChanged: (v) => field = v,
          autofocus: true,
          minLines: 2,
          maxLines: 7,
          decoration: const InputDecoration(
            hintText: '临时提问；不会打断当前任务',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, field.trim()),
            child: const Text('开始'),
          ),
        ],
      ),
    );
    if (question != null && question.isNotEmpty) {
      await controller.createSideChat(question);
    }
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: _keyboardShortcuts,
    child: LayoutBuilder(
      builder: (_, constraints) {
        final wide = constraints.maxWidth >= 820;
        final workspace = controller.current?.cwd ?? controller.workspace;
        final registered =
            controller.workspaces[controller.current?.workspaceId];
        final folder = registered?.title.isNotEmpty == true
            ? registered!.title
            : workspace
                  .split(RegExp(r'[/\\]'))
                  .where((part) => part.isNotEmpty)
                  .lastOrNull;
        final subtitle = [
          if (controller.current != null && controller.active != null)
            controller.deviceLabel,
          if (wide && workspace.isNotEmpty)
            workspace
          else if (controller.current != null && folder != null)
            folder,
        ].join(' · ');
        final title = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              controller.current?.title ?? 'DSH Remote',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                color: DshPalette.of(context).textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            if (subtitle.isNotEmpty &&
                MediaQuery.textScalerOf(context).scale(16) <= 21)
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: DshPalette.of(context).textTertiary,
                ),
              ),
          ],
        );
        final sessions = SessionDrawer(controller: controller, embedded: wide);
        final overlap =
            !wide &&
            !controller.sessionReadOnly &&
            controller.connectionProblem == null &&
            controller.errorMessage == null;
        final inset = overlap
            ? MediaQuery.paddingOf(context).top + _PhoneHeader.height
            : 0.0;
        return Stack(
          fit: StackFit.expand,
          children: [
            Scaffold(
              extendBodyBehindAppBar: overlap,
              appBar: !wide
                  ? _PhoneHeader(
                      title: title,
                      inSession: controller.current != null,
                      onNew: _newSession,
                      onMenu: _openWorkspaceMenu,
                    )
                  : AppBar(
                      centerTitle: false,
                      titleSpacing: 16,
                      title: title,
                      actions: [
                        Center(
                          child: Text(
                            controller.status,
                            style: Theme.of(context).textTheme.labelSmall,
                          ),
                        ),
                        IconButton(
                          onPressed: controller.current == null
                              ? null
                              : () => _editGoal(context, controller),
                          tooltip: '持续目标',
                          icon: Icon(
                            controller.goal?['status'] == 'active'
                                ? Icons.flag
                                : Icons.outlined_flag,
                          ),
                        ),
                        IconButton(
                          onPressed: controller.current == null
                              ? null
                              : () => _createSideChat(context),
                          tooltip: 'Side chat（不打断当前任务）',
                          icon: const Icon(Icons.forum_outlined),
                        ),
                        if (controller.bridgeInfo?.supportsFork == true)
                          IconButton(
                            onPressed: controller.canFork
                                ? controller.forkCurrentSession
                                : null,
                            tooltip: '分叉会话',
                            icon: const Icon(Icons.call_split_outlined),
                          ),
                        IconButton(
                          onPressed: () => _showSettings(context),
                          tooltip: '设置',
                          icon: const Icon(Icons.settings_outlined),
                        ),
                        PopupMenuButton<String>(
                          tooltip: '电脑',
                          icon: const Icon(Icons.computer),
                          onSelected: _deviceAction,
                          itemBuilder: (_) => _deviceItems(),
                        ),
                        PopupMenuButton<String>(
                          tooltip: '新建',
                          icon: const Icon(Icons.add),
                          onSelected: (value) {
                            if (value == 'desktop' || value == 'session') {
                              unawaited(
                                _chooseNewSession(
                                  context,
                                  controller,
                                  desktop: value == 'desktop',
                                ),
                              );
                            }
                            if (value == 'worktree') {
                              unawaited(_createWorktree(context));
                            }
                          },
                          itemBuilder: (_) => [
                            if (!controller.hasWorkspaceCatalog &&
                                controller.bridgeInfo?.supportsDesktop == true)
                              const PopupMenuItem(
                                value: 'desktop',
                                child: Text('新建 DSH 桌面会话'),
                              ),
                            PopupMenuItem(
                              value: 'session',
                              child: ListTile(
                                leading: const Icon(Icons.add_comment_outlined),
                                title: Text(
                                  controller.hasWorkspaceCatalog
                                      ? '新建会话'
                                      : '普通会话',
                                ),
                              ),
                            ),
                            const PopupMenuItem(
                              value: 'worktree',
                              child: ListTile(
                                leading: Icon(Icons.account_tree_outlined),
                                title: Text('隔离 Worktree'),
                              ),
                            ),
                          ],
                        ),
                        IconButton(
                          onPressed: controller.refreshSessions,
                          tooltip: '刷新会话',
                          icon: const Icon(Icons.refresh),
                        ),
                      ],
                    ),
              drawer: wide ? null : Drawer(child: sessions),
              onDrawerChanged: (open) {
                if (!open) controller.setSessionFilter('');
              },
              body: Column(
                children: [
                  if (controller.connectionProblem != null &&
                      controller.retryMinimized)
                    _ErrorBanner(
                      message: controller.connectionProblem!,
                      onRetry: controller.retryNow,
                    )
                  else if (controller.errorMessage != null &&
                      controller.connectionProblem == null)
                    _ErrorBanner(
                      message: controller.errorMessage!,
                      onDismiss: controller.clearError,
                      onRetry: controller.connect,
                    ),
                  Expanded(
                    child: Row(
                      children: [
                        if (wide) SizedBox(width: 320, child: sessions),
                        if (wide) const VerticalDivider(width: 1),
                        Expanded(
                          child: controller.current == null
                              ? !wide &&
                                        controller.active != null &&
                                        controller.rootSessionCount > 0
                                    ? _RecentSessions(
                                        controller,
                                        key: ValueKey(controller.deviceId),
                                        topInset: inset,
                                      )
                                    : const _EmptyState()
                              : WorkspaceTabs(
                                  controller,
                                  topInset: inset,
                                  key: workspaceTabsKey,
                                ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (!widget.retryAtRoot &&
                controller.connectionProblem != null &&
                !controller.retryMinimized)
              _RetryOverlay(controller),
          ],
        );
      },
    ),
  );
}

class _RetryOverlay extends StatelessWidget {
  const _RetryOverlay(this.controller);
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final retrying = controller.retryInProgress;
    final offline = controller.connectionProblem == '电脑端已离线';
    final message = controller.active?.isLan == true
        ? '草稿已保留。请确认手机和电脑在同一局域网，且 DSH 已开启直连。'
        : '草稿已保留。请检查电脑端 DSH Remote 插件是否显示“已连接中继”。';
    final dismiss = TextButton(
      onPressed: controller.minimizeRetry,
      style: TextButton.styleFrom(
        foregroundColor: p.textPrimary,
        backgroundColor: p.hover,
        shape: const StadiumBorder(),
        minimumSize: const Size(0, 46),
        padding: const EdgeInsets.symmetric(horizontal: 8),
      ),
      child: const Text('稍后再试'),
    );
    final retry = FilledButton(
      onPressed: retrying ? null : controller.retryNow,
      style: FilledButton.styleFrom(
        shape: const StadiumBorder(),
        foregroundColor: p.bgBase,
        backgroundColor: p.textPrimary,
        minimumSize: const Size(0, 46),
        padding: const EdgeInsets.symmetric(horizontal: 8),
      ),
      child: Text(retrying ? '正在重试…' : '立即重试'),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        const ModalBarrier(dismissible: false, color: Colors.black45),
        SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 344),
                child: Material(
                  color: p.bgLayer1,
                  borderRadius: BorderRadius.circular(26),
                  clipBehavior: Clip.antiAlias,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Center(
                          child: Container(
                            width: 48,
                            height: 48,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: p.accent.withValues(alpha: .12),
                            ),
                            child: retrying
                                ? SizedBox.square(
                                    dimension: 22,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.2,
                                      color: p.accent,
                                    ),
                                  )
                                : Icon(
                                    offline
                                        ? Icons.desktop_access_disabled_outlined
                                        : Icons.link_off_rounded,
                                    size: 24,
                                    color: p.accent,
                                  ),
                          ),
                        ),
                        const SizedBox(height: 14),
                        Text(
                          controller.connectionProblem!,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 19,
                            height: 1.35,
                            color: p.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 7),
                        Text(
                          message,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 14,
                            height: 1.5,
                            color: p.textSecondary,
                            letterSpacing: 0,
                          ),
                        ),
                        const SizedBox(height: 22),
                        LayoutBuilder(
                          builder: (context, box) =>
                              box.maxWidth <
                                  MediaQuery.textScalerOf(context).scale(196)
                              ? Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    retry,
                                    const SizedBox(height: 8),
                                    dismiss,
                                  ],
                                )
                              : Row(
                                  children: [
                                    Expanded(child: dismiss),
                                    const SizedBox(width: 10),
                                    Expanded(child: retry),
                                  ],
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({
    required this.message,
    this.onDismiss,
    required this.onRetry,
  });
  final String message;
  final VoidCallback? onDismiss;
  final VoidCallback onRetry;
  @override
  Widget build(BuildContext context) {
    final palette = DshPalette.of(context);
    return Material(
      color: palette.errorSurface,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
        child: Row(
          children: [
            Icon(Icons.error_outline, color: palette.error, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                message,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            TextButton(onPressed: onRetry, child: const Text('重连')),
            if (onDismiss != null)
              IconButton(
                onPressed: onDismiss,
                tooltip: '忽略',
                icon: const Icon(Icons.close, size: 18),
              ),
          ],
        ),
      ),
    );
  }
}

class WorkspaceTabs extends StatefulWidget {
  const WorkspaceTabs(this.controller, {super.key, this.topInset = 0});
  final double topInset;
  final AppController controller;
  @override
  State<WorkspaceTabs> createState() => _WorkspaceTabsState();
}

class _WorkspaceTabsState extends State<WorkspaceTabs> {
  int index = 0;
  String? _sessionId;

  @override
  void initState() {
    super.initState();
    _sessionId = widget.controller.current?.id;
  }

  @override
  void didUpdateWidget(covariant WorkspaceTabs oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.controller.current?.id;
    if (next != _sessionId) index = 0;
    _sessionId = next;
  }

  void select(int value) {
    if (value < 0 || value > 3) return;
    if (mounted && index != value) {
      FocusScope.of(context).unfocus();
      setState(() => index = value);
    }
    if (value == 3) unawaited(widget.controller.loadActivities());
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Expanded(
        child: IndexedStack(
          index: index,
          children: [
            TickerMode(
              enabled: index == 0,
              child: ChatView(widget.controller, topInset: widget.topInset),
            ),
            for (final tab in [
              FileBrowser(widget.controller),
              ChangesView(widget.controller),
              TaskStatusView(widget.controller),
            ])
              Padding(
                padding: EdgeInsets.only(top: widget.topInset),
                child: tab,
              ),
          ],
        ),
      ),
      if (index != 0)
        NavigationBar(
          selectedIndex: index,
          onDestinationSelected: select,
          destinations: [
            const NavigationDestination(
              icon: Icon(Icons.chat_bubble_outline),
              selectedIcon: Icon(Icons.chat_bubble),
              label: '对话',
            ),
            const NavigationDestination(
              icon: Icon(Icons.folder_outlined),
              selectedIcon: Icon(Icons.folder),
              label: '文件',
            ),
            NavigationDestination(
              icon: Badge(
                isLabelVisible: widget.controller.changes.isNotEmpty,
                label: Text('${widget.controller.changes.length}'),
                child: const Icon(Icons.difference_outlined),
              ),
              selectedIcon: const Icon(Icons.difference),
              label: '变更',
            ),
            NavigationDestination(
              icon: Badge(
                isLabelVisible: widget.controller.activeTaskCount > 0,
                label: Text('${widget.controller.activeTaskCount}'),
                child: const Icon(Icons.task_alt_outlined),
              ),
              selectedIcon: const Icon(Icons.task_alt),
              label: '任务',
            ),
          ],
        ),
    ],
  );
}

class TaskStatusView extends StatelessWidget {
  const TaskStatusView(this.controller, {super.key});
  final AppController controller;

  static (String, IconData, Color) _label(String status, DshPalette p) =>
      switch (status) {
        'waiting_approval' => ('等待审批', Icons.shield_outlined, p.warning),
        'waiting_input' => ('等待回答', Icons.help_outline, p.accent),
        'running' => ('运行中', Icons.play_circle_outline, p.success),
        'queued' => ('已排队', Icons.queue_outlined, p.accent),
        'complete' => ('目标已完成', Icons.check_circle_outline, p.success),
        _ => ('空闲', Icons.pause_circle_outline, p.textTertiary),
      };

  @override
  Widget build(BuildContext context) {
    final palette = DshPalette.of(context);
    return RefreshIndicator(
      onRefresh: controller.loadActivities,
      child: controller.activities.isEmpty
          ? ListView(
              children: const [
                Padding(
                  padding: EdgeInsets.all(48),
                  child: Center(child: Text('暂无任务状态')),
                ),
              ],
            )
          : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: controller.activities.length,
              itemBuilder: (_, index) {
                final item = controller.activities[index];
                final status = _label('${item['status']}', palette);
                final goal = asMap(item['goal']);
                final details = <String>[
                  status.$1,
                  if ((item['pendingApprovals'] as num?)?.toInt()
                      case final count? when count > 0)
                    '$count 个审批',
                  if ((item['pendingQuestions'] as num?)?.toInt()
                      case final count? when count > 0)
                    '$count 个问题',
                  if ((item['queuedPrompts'] as num?)?.toInt() case final count?
                      when count > 0)
                    '$count 条排队消息',
                  if (asList(item['subagents']).isNotEmpty)
                    '${asList(item['subagents']).length} 个子任务',
                ];
                return Card(
                  child: ListTile(
                    leading: Icon(status.$2, color: status.$3),
                    title: Text(
                      '${item['title'] ?? '新会话'}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(details.join(' · ')),
                        if (goal.isNotEmpty)
                          Text(
                            'Goal：${goal['objective'] ?? ''}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                      ],
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => controller.openSessionById(
                      '${item['sessionId'] ?? item['id']}',
                    ),
                  ),
                );
              },
            ),
    );
  }
}

// ---------------------------------------------------------------------------
// 对话
// ---------------------------------------------------------------------------

class ChatView extends StatefulWidget {
  const ChatView(
    this.controller, {
    super.key,
    this.topInset = 0,
    this.imagePicker,
  });
  final ImagePicker? imagePicker;
  final double topInset;
  final AppController controller;
  @override
  State<ChatView> createState() => _ChatViewState();
}

class _PickedAttachment {
  const _PickedAttachment({
    required this.name,
    required this.extension,
    required this.bytes,
  });

  final String name;
  final String? extension;
  final Uint8List bytes;
  int get size => bytes.length;
  String? get imageType => const {
    'png': 'image/png',
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'gif': 'image/gif',
    'webp': 'image/webp',
  }[extension?.toLowerCase()];
}

class _SideChatSelection {
  const _SideChatSelection({required this.passage, required this.question});

  final String passage;
  final String question;
}

String _sideChatPrompt(_SideChatSelection selection) {
  final quoted = selection.passage
      .split('\n')
      .map((line) => '> $line')
      .join('\n');
  final question = selection.question.trim();
  return [
    if (question.isNotEmpty) question else '请解释这段主会话内容。',
    '',
    '主会话选中内容：',
    '',
    quoted,
  ].join('\n');
}

class _SideChatSelectionSheet extends StatefulWidget {
  const _SideChatSelectionSheet({required this.source});

  final String source;

  @override
  State<_SideChatSelectionSheet> createState() =>
      _SideChatSelectionSheetState();
}

class _SideChatSelectionSheetState extends State<_SideChatSelectionSheet> {
  final question = TextEditingController();
  var selection = const TextSelection.collapsed(offset: -1);

  String get selected {
    final start = selection.start.clamp(0, widget.source.length);
    final end = selection.end.clamp(0, widget.source.length);
    return selection.isValid && start != end
        ? widget.source.substring(start, end).trim()
        : '';
  }

  @override
  void dispose() {
    question.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        0,
        20,
        20 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              '从选中内容发起 Side chat',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            const Text('长按并选择下面的文字，Side chat 会保留这段上下文。'),
            const SizedBox(height: 12),
            Container(
              constraints: const BoxConstraints(maxHeight: 260),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: DshPalette.of(context).bgLayer1,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: DshPalette.of(context).border),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  widget.source,
                  onSelectionChanged: (value, _) {
                    setState(() => selection = value);
                  },
                ),
              ),
            ),
            Row(
              children: [
                TextButton(
                  onPressed: () => setState(
                    () => selection = TextSelection(
                      baseOffset: 0,
                      extentOffset: widget.source.length,
                    ),
                  ),
                  child: const Text('使用整段'),
                ),
                const Spacer(),
                Text(
                  selected.isEmpty ? '尚未选择' : '已选择 ${selected.length} 字',
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ],
            ),
            const SizedBox(height: 6),
            TextField(
              controller: question,
              minLines: 1,
              maxLines: 4,
              decoration: const InputDecoration(
                labelText: '补充问题（可选）',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: selected.isEmpty
                  ? null
                  : () => Navigator.pop(
                      context,
                      _SideChatSelection(
                        passage: selected,
                        question: question.text,
                      ),
                    ),
              icon: const Icon(Icons.forum_outlined),
              label: const Text('新建 Side chat'),
            ),
          ],
        ),
      ),
    ),
  );
}

Future<void> _editGoal(BuildContext context, AppController controller) async {
  final before = controller.goal;
  final origin = (
    controller.deviceId,
    controller.current?.id,
    before?['id'],
    before?['revision'],
  );
  var text = before?['status'] == 'complete'
      ? ''
      : '${before?['objective'] ?? ''}';
  final objective = await showDialog<String>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('持续目标'),
      content: TextFormField(
        initialValue: text,
        onChanged: (v) => text = v,
        autofocus: true,
        minLines: 3,
        maxLines: 8,
        decoration: InputDecoration(
          helperMaxLines: 3,
          helperText: controller.nativeGoals
              ? "DSH 将按目标轮次推进，可暂停或清除。"
              : "当前连接仅在后续消息中附加目标。自动推进需要支持目标的桌面会话。",
          hintText: '描述完成标准',
          border: OutlineInputBorder(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext, text.trim()),
          child: const Text('保存'),
        ),
      ],
    ),
  );
  if (!context.mounted ||
      origin !=
          (
            controller.deviceId,
            controller.current?.id,
            controller.goal?['id'],
            controller.goal?['revision'],
          )) {
    return;
  }
  if (objective != null && objective.isNotEmpty) {
    await controller.updateGoal(objective);
  }
}

String _goalStatusLabel(Map<String, dynamic> goal) => switch (goal['status']) {
  'blocked' => '受阻',
  'paused' => '已暂停',
  'complete' => '已完成',
  'active' when goal['activation'] != 'disarmed' => '进行中',
  _ => '待继续',
};

// File and camera activities can outlive the authenticated widget tree.
// Keep only in-memory drafts scoped to this controller, device and session.
class _ComposerDrafts {
  final saved =
      <(String, String), (TextEditingValue, List<_PickedAttachment>)>{};
  _ChatViewState? visible;

  void append((String, String) key, List<_PickedAttachment> files) {
    if (files.isEmpty) return;
    final target = visible;
    if (target != null &&
        target.mounted &&
        target._session == key &&
        target._currentKey == key) {
      target._appendFiles(files);
      return;
    }
    final draft = saved[key];
    saved[key] = (
      draft?.$1 ?? TextEditingValue.empty,
      [...?draft?.$2, ...files],
    );
  }
}

final _composerDrafts = Expando<_ComposerDrafts>();

class _ChatViewState extends State<ChatView> {
  final input = TextEditingController();
  final scroll = ScrollController();
  late final imagePicker = widget.imagePicker ?? ImagePicker();
  final List<_PickedAttachment> attachments = [];
  final Map<String, String> _feedbackRatings = {};
  final _rejected =
      <(String, String), List<(TextEditingValue, List<_PickedAttachment>)>>{};
  late final _ComposerDrafts _store;
  Map<(String, String), (TextEditingValue, List<_PickedAttachment>)>
  get _drafts => _store.saved;

  void _appendFiles(List<_PickedAttachment> files) {
    setState(() => attachments.addAll(files));
  }

  (String, String) get _currentKey =>
      (widget.controller.deviceId, widget.controller.current?.id ?? '');
  late (String, String) _session;
  bool _pinned = true;
  final _showJump = ValueNotifier<bool>(false);

  // 开始上翻就停止跟随；离底部足够远才显示按钮，避免小幅滚动时闪烁。
  void _updateJump(ScrollMetrics metrics) {
    _showJump.value = !_pinned && metrics.extentAfter > 112;
  }

  void _requestOlder() {
    final controller = widget.controller;
    if (controller.loadingOlder || !controller.hasOlderHistory) return;
    _pinned = false;
    unawaited(controller.loadOlderHistory());
  }

  void _resumeFollowing() {
    _pinned = true;
    _showJump.value = false;
    _readingHistory = false;
    _scrollToEnd();
  }

  late List<Object> _timeline;
  bool _scrollScheduled = false;
  bool _readingHistory = false;
  List<ChatItem>? _lastMessages;
  int _lastPending = 0;

  @override
  void initState() {
    super.initState();
    _session = _currentKey;
    _store = _composerDrafts[widget.controller] ??= _ComposerDrafts();
    _store.visible = this;
    final saved = _drafts.remove(_session);
    if (saved != null) {
      input.value = saved.$1;
      attachments.addAll(saved.$2);
    }
    _lastMessages = widget.controller.messages;
    _timeline = buildChatTimeline(widget.controller.messages);
    _scrollToEnd();
    unawaited(_recoverLostPhoto());
  }

  Future<void> _recoverLostPhoto() async {
    final origin = _session;
    try {
      final response = await imagePicker.retrieveLostData();
      if (!mounted ||
          origin != _currentKey ||
          response.isEmpty ||
          response.files == null) {
        return;
      }
      await _addPhotos(response.files!, origin);
    } catch (_) {
      // 没有遗失结果或平台不支持恢复时保持正常主流程。
    }
  }

  Future<void> _addPhotos(
    Iterable<XFile> files,
    (String, String) origin,
  ) async {
    final accepted = <_PickedAttachment>[];
    var rejected = 0;
    var unsupported = false;
    for (final file in files) {
      final length = await file.length();
      if (length > 10 * 1024 * 1024) {
        rejected++;
        continue;
      }
      final bytes = await file.readAsBytes();
      if (bytes.length > 10 * 1024 * 1024) {
        rejected++;
        continue;
      }
      final name = file.name.isEmpty
          ? 'camera-${DateTime.now().millisecondsSinceEpoch}.jpg'
          : file.name;
      final attachment = _PickedAttachment(
        name: name,
        extension: name.contains('.')
            ? name.split('.').last
            : file.mimeType?.split('/').last,
        bytes: bytes,
      );
      if (attachment.imageType == null) {
        unsupported = true;
        continue;
      }
      accepted.add(attachment);
    }
    _store.append(origin, accepted);
    if (!mounted || origin != _currentKey) return;
    if (rejected > 0 || unsupported) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            unsupported
                ? '已跳过不支持的照片，请选用 10 MiB 以内的 JPEG、PNG、GIF 或 WebP'
                : '照片超过 10 MiB，未添加',
          ),
        ),
      );
    }
  }

  Future<void> _choosePhotos({required bool camera}) async {
    final origin = _session;
    try {
      if (camera) {
        final photo = await imagePicker.pickImage(
          source: ImageSource.camera,
          imageQuality: 88,
          requestFullMetadata: false,
        );
        if (photo != null) await _addPhotos([photo], origin);
      } else {
        final photos = await imagePicker.pickMultiImage(
          imageQuality: 88,
          requestFullMetadata: false,
        );
        if (photos.isNotEmpty) await _addPhotos(photos, origin);
      }
    } catch (_) {
      if (!mounted || origin != _currentKey) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(camera ? '无法打开相机或读取照片' : '无法读取所选照片')),
      );
    }
  }

  Future<void> _showAttachmentMenu(BuildContext anchor) async {
    final origin = _session;
    final controller = widget.controller;
    final action = await _pickComposeAction(anchor, controller);
    if (!mounted ||
        origin != _currentKey ||
        action == null ||
        controller.sessionReadOnly) {
      return;
    }
    switch (action) {
      case _ComposeAction.camera:
        await _choosePhotos(camera: true);
      case _ComposeAction.gallery:
        await _choosePhotos(camera: false);
      case _ComposeAction.file:
        await pickAttachments();
      case _ComposeAction.goal:
        await _editGoal(context, controller);
      case _ComposeAction.commands:
        await _showCommands();
      case _ComposeAction.settings:
        await _showComposerSettings();
      case _ComposeAction.status:
        await _showStatus();
      case _ComposeAction.usage:
        await _showUsageSheet();
      case _ComposeAction.fork:
        if (controller.canFork) await controller.forkCurrentSession();
      case _ComposeAction.desktop:
        await _chooseNewSession(context, controller, desktop: true);
    }
  }

  Future<void> _askSelectionInSideChat(ChatItem item) async {
    final source = item.text.trim();
    if (source.isEmpty) return;
    final result = await showModalBottomSheet<_SideChatSelection>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _SideChatSelectionSheet(source: source),
    );
    if (result != null && mounted) {
      await widget.controller.createSideChat(_sideChatPrompt(result));
    }
  }

  void _setFeedback(String messageId, String rating) {
    final next = _feedbackRatings[messageId] == rating ? '' : rating;
    setState(() {
      if (next.isEmpty) {
        _feedbackRatings.remove(messageId);
      } else {
        _feedbackRatings[messageId] = next;
      }
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          next.isEmpty
              ? '已取消标记'
              : next == 'positive'
              ? '已标记为好的回答（仅记录在本机）'
              : '已标记为有问题的回答（仅记录在本机）',
        ),
      ),
    );
  }

  Future<void> _showUsageSheet() async {
    final controller = widget.controller;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) => _UsageSheet(controller: controller),
    );
  }

  Future<void> pickAttachments() async {
    final origin = _session;
    final files = await FilePicker.pickFiles();
    if (files.isEmpty) return;
    final accepted = <_PickedAttachment>[];
    for (final file in files) {
      final reportedSize = file.lengthSync() ?? await file.length();
      if (reportedSize != null && reportedSize > 10 * 1024 * 1024) continue;
      final bytes = await file.readAsBytes();
      if (bytes.length <= 10 * 1024 * 1024) {
        accepted.add(
          _PickedAttachment(
            name: file.name,
            extension: file.extension,
            bytes: bytes,
          ),
        );
      }
    }
    _store.append(origin, accepted);
    if (!mounted || origin != _currentKey) return;
    if (accepted.length < files.length) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('部分附件超过 10 MiB 已跳过')));
    }
  }

  List<Map<String, dynamic>> attachmentBlocks() => attachments.map((file) {
    final media = file.imageType;
    if (media != null) {
      return <String, dynamic>{
        'type': 'image',
        'mimeType': media,
        'data': base64Encode(file.bytes),
        'name': file.name,
      };
    }
    final text = utf8.decode(file.bytes, allowMalformed: true);
    return <String, dynamic>{
      'type': 'text',
      'text': '附件 `${file.name}`：\n\n$text',
    };
  }).toList();

  void _scrollToEnd() {
    if (_scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      if (!mounted || !_pinned || !scroll.hasClients) return;
      final position = scroll.position;
      if (!_readingHistory && position.extentAfter > 0.5) {
        scroll.jumpTo(position.maxScrollExtent);
      }
    });
  }

  @override
  void didUpdateWidget(covariant ChatView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final controller = widget.controller;
    if (_session != _currentKey) {
      if (input.text.isNotEmpty || attachments.isNotEmpty) {
        _drafts[_session] = (input.value, List.of(attachments));
      }
      _session = _currentKey;
      _readingHistory = false;
      final draft = _drafts.remove(_session);
      input.value = draft?.$1 ?? TextEditingValue.empty;
      attachments
        ..clear()
        ..addAll(draft?.$2 ?? const []);
      _feedbackRatings.clear();
      _resumeFollowing();
    }
    final changed = !identical(controller.messages, _lastMessages);
    if (changed) _timeline = buildChatTimeline(controller.messages);
    if (_pinned &&
        (changed ||
            _lastPending !=
                controller.interactions.length + controller.waitingCount)) {
      _scrollToEnd();
    }
    _lastMessages = controller.messages;
    _lastPending = controller.interactions.length + controller.waitingCount;
  }

  @override
  void dispose() {
    if (identical(_store.visible, this)) {
      _store.visible = null;
      if (input.text.isNotEmpty || attachments.isNotEmpty) {
        _drafts[_session] = (input.value, List.of(attachments));
      }
    }
    input.dispose();
    _showJump.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> _showStatus() => showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (_) {
      final controller = widget.controller;
      final pairing = controller.active;
      final bridge = controller.bridgeInfo;
      final session = controller.current;
      return SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
          children: [
            const Text(
              '会话状态',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
            ),
            if (controller.sessionReadOnly)
              Text(switch (controller.sessionReadOnlyReason) {
                'session-provider-missing' =>
                  '电脑端 Bridge 未加载这个会话使用的模型服务商。补齐 ACP 配置后重试。',
                'session-busy' => '暂时无法获得写入权限。可以重试，或稍后回来查看。',
                'session-resume-failed' => 'DSH 暂时无法恢复会话。可重试，历史消息仍可查看。',
                _ => '此会话无法通过 ACP 恢复，可查看历史或新建会话。',
              }),
            const SizedBox(height: 12),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.computer),
              title: Text(controller.deviceLabel),
              subtitle: Text(
                '${controller.status}${pairing == null ? '' : '\n${pairing.deviceId}'}',
              ),
            ),
            if (controller.sessionRuntime != null)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.monitor_heart_outlined),
                title: const Text('ACP 实时状态'),
                subtitle: Text(
                  '${controller.sessionRuntime?['state'] ?? 'unknown'}'
                  '${controller.sessionRuntime?['stopReason'] == null ? '' : ' · ${controller.sessionRuntime?['stopReason']}'}',
                ),
              ),
            if (controller.subagents.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  '${controller.subagents.length} 个子任务',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
            ...controller.subagents.map((item) {
              final state = asMap(item['state']);
              final capabilities = asMap(item['capabilities']);
              final childSessionId = '${item['sessionId'] ?? ''}';
              final cancellable =
                  capabilities.containsKey('cancel') &&
                  {'running', 'requires_action'}.contains('${state['state']}');
              return ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.account_tree_outlined),
                title: Text('${item['title'] ?? childSessionId}'),
                subtitle: Text(
                  '${state['state'] ?? 'unknown'}'
                  '${item['description'] == null ? '' : ' · ${item['description']}'}',
                ),
                trailing: cancellable
                    ? IconButton(
                        tooltip: '停止子任务',
                        onPressed: () =>
                            controller.cancelSubagent(childSessionId),
                        icon: const Icon(Icons.stop_circle_outlined),
                      )
                    : null,
              );
            }),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.chat_bubble_outline),
              title: Text(session?.title ?? '未打开会话'),
              subtitle: Text(
                session == null ? '—' : '${session.id}\n${session.cwd}',
              ),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.queue),
              title: Text(controller.turnRunning ? '任务运行中' : '当前没有运行中的任务'),
              subtitle: Text(
                '${controller.waitingCount} 条排队消息 · ${controller.interactions.length} 个待处理',
              ),
            ),
            if (controller.goal != null)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.flag_outlined),
                title: Text('${controller.goal?['objective'] ?? ''}'),
                subtitle: Text('Goal · ${controller.goal?['status'] ?? ''}'),
              ),
            if (controller.sessionUsage != null)
              Builder(
                builder: (_) {
                  final usage = controller.sessionUsage!;
                  final used = (usage['used'] as num?)?.toInt() ?? 0;
                  final size = (usage['size'] as num?)?.toInt() ?? 0;
                  final percent = size <= 0
                      ? 0.0
                      : (used / size * 100).clamp(0, 999).toDouble();
                  final cost = asMap(usage['cost']);
                  final costText = cost.isEmpty
                      ? ''
                      : '\n累计成本 ${cost['amount']} ${cost['currency']}';
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.donut_large_outlined),
                    title: const Text('上下文用量'),
                    subtitle: Text(
                      '${percent.toStringAsFixed(1)}% · $used / $size tokens$costText',
                    ),
                  );
                },
              ),
            if (bridge != null)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.hub_outlined),
                title: Text('Bridge ${bridge.version}'),
                subtitle: Text(
                  '${bridge.acpName} ${bridge.acpVersion}\n${bridge.workspace}',
                ),
              ),
            if (pairing != null && pairing.expiresAt.isNotEmpty)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.key_outlined),
                title: const Text('配对身份'),
                subtitle: Text(
                  '${pairing.connectionLabel} · 端到端加密 · 到期 ${pairing.expiresAt}',
                ),
              ),
          ],
        ),
      );
    },
  );

  Map<String, dynamic>? _configFor(String category) {
    for (final option in widget.controller.sessionConfigOptions) {
      if ('${option['category'] ?? ''}' == category) return option;
    }
    return null;
  }

  Map<String, dynamic>? _choiceContaining(
    Map<String, dynamic>? option,
    String keyword,
  ) {
    if (option == null) return null;
    final needle = keyword.toLowerCase();
    for (final raw in asList(option['options'])) {
      final choice = asMap(raw);
      final value = '${choice['value'] ?? ''}'.toLowerCase();
      final name = '${choice['name'] ?? ''}'.toLowerCase();
      if (value.contains(needle) || name.contains(needle)) return choice;
    }
    return null;
  }

  Future<void> _toggleConfigChoice(
    String category,
    String keyword,
    String fallbackKeyword,
  ) async {
    final option = _configFor(category);
    final preferred = _choiceContaining(option, keyword);
    if (option == null || preferred == null) return;
    final choices = asList(option['options']).map(asMap).toList();
    final preferredValue = '${preferred['value'] ?? ''}';
    final current = '${option['currentValue'] ?? ''}';
    var target = preferredValue;
    if (current == preferredValue) {
      final fallback = _choiceContaining(option, fallbackKeyword);
      final fallbackValue = '${fallback?['value'] ?? ''}';
      if (fallbackValue.isNotEmpty && fallbackValue != preferredValue) {
        target = fallbackValue;
      } else {
        for (final choice in choices) {
          final value = '${choice['value'] ?? ''}';
          if (value.isNotEmpty && value != preferredValue) {
            target = value;
            break;
          }
        }
      }
    }
    if (target.isNotEmpty && target != current) {
      await widget.controller.setSessionConfigOption('${option['id']}', target);
    }
  }

  Future<void> _showComposerSettings({bool modelsOnly = false}) async {
    final origin = _session;
    final controller = widget.controller;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (_) => SafeArea(
        child: ListenableBuilder(
          listenable: controller,
          builder: (_, child) {
            if (!mounted || _currentKey != origin) {
              return const ListTile(title: Text('会话已切换'));
            }
            return ListView(
              shrinkWrap: true,
              children: [
                for (final option in controller.sessionConfigOptions)
                  if (modelsOnly
                      ? const {
                          'model',
                          'thought_level',
                          'model_config',
                          'speed',
                        }.contains(option['category'])
                      : !(option['id'] == 'desktop.mode'))
                    ListTile(
                      leading: Icon(_configIcon('${option['category']}')),
                      title: Text('${option['name'] ?? option['id']}'),
                      trailing: _sessionConfigControl(controller, option),
                    ),
              ],
            );
          },
        ),
      ),
    );
  }

  Future<void> _showCommands() async {
    final planOption = _configFor('mode');
    final speedOption = _configFor('speed');
    final supportsPlan = _choiceContaining(planOption, 'plan') != null;
    final supportsFast = _choiceContaining(speedOption, 'fast') != null;
    final supportsFork = widget.controller.bridgeInfo?.supportsFork == true;
    final localNames = <String>{'status', 'side', 'goal', 'review'};
    if (supportsPlan) localNames.add('plan');
    if (supportsFast) localNames.add('fast');
    if (supportsFork) localNames.add('fork');
    final remoteCommands = widget.controller.availableCommands.where((item) {
      final name = '${item['name'] ?? ''}';
      return name.isNotEmpty && !localNames.contains(name);
    }).toList();
    final command = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (_) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.only(bottom: 12),
          children: [
            ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('/status'),
              subtitle: const Text('查看电脑、会话、Queue、Goal 与 ACP 状态'),
              onTap: () => Navigator.pop(context, '/status'),
            ),
            ListTile(
              leading: const Icon(Icons.forum_outlined),
              title: const Text('/side <问题>'),
              subtitle: const Text('创建不打断主任务的 Side chat'),
              onTap: () => Navigator.pop(context, '/side '),
            ),
            ListTile(
              leading: const Icon(Icons.flag_outlined),
              title: const Text('/goal <目标>'),
              subtitle: const Text('创建或更新持续目标'),
              onTap: () => Navigator.pop(context, '/goal '),
            ),
            ListTile(
              leading: const Icon(Icons.rate_review_outlined),
              title: const Text('/review'),
              subtitle: const Text('让 DSH 审查当前工作区变更'),
              onTap: () => Navigator.pop(context, '/review'),
            ),
            if (supportsPlan)
              ListTile(
                leading: const Icon(Icons.account_tree_outlined),
                title: const Text('/plan'),
                subtitle: Text(
                  '${planOption?['currentValue'] ?? ''}' ==
                          '${_choiceContaining(planOption, 'plan')?['value'] ?? ''}'
                      ? '退出 Plan 模式'
                      : '进入 Plan 模式',
                ),
                onTap: () => Navigator.pop(context, '/plan'),
              ),
            if (supportsFast)
              ListTile(
                leading: const Icon(Icons.speed_outlined),
                title: const Text('/fast'),
                subtitle: const Text('切换 DSH 提供的快速执行模式'),
                onTap: () => Navigator.pop(context, '/fast'),
              ),
            if (supportsFork)
              ListTile(
                leading: const Icon(Icons.call_split_outlined),
                title: const Text('/fork'),
                subtitle: const Text('从最近完成的一轮分叉，保留原会话'),
                onTap: !widget.controller.canFork
                    ? null
                    : () => Navigator.pop(context, '/fork'),
              ),
            if (remoteCommands.isNotEmpty) const Divider(),
            if (remoteCommands.isNotEmpty)
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 6, 16, 4),
                child: Text(
                  'DSH 提供的命令',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ...remoteCommands.map((item) {
              final name = '${item['name']}';
              final description = '${item['description'] ?? ''}';
              final acceptsInput = item['acceptsInput'] == true;
              final inputHint = '${item['inputHint'] ?? ''}';
              final suffix = acceptsInput && inputHint.isNotEmpty
                  ? ' <$inputHint>'
                  : '';
              return ListTile(
                leading: const Icon(Icons.terminal),
                title: Text('/$name$suffix'),
                subtitle: description.isEmpty ? null : Text(description),
                onTap: () =>
                    Navigator.pop(context, '/$name${acceptsInput ? ' ' : ''}'),
              );
            }),
          ],
        ),
      ),
    );
    if (command == null || !mounted) return;
    if (command == '/status') {
      await _showStatus();
      return;
    }
    if (command == '/plan') {
      await _toggleConfigChoice('mode', 'plan', 'code');
      return;
    }
    if (command == '/fast') {
      await _toggleConfigChoice('speed', 'fast', 'standard');
      return;
    }
    if (command == '/fork') {
      await widget.controller.forkCurrentSession();
      return;
    }
    input.text = command;
    input.selection = TextSelection.collapsed(offset: command.length);
  }

  void _send() {
    final text = input.text;
    if (!widget.controller.sessionReady) return;
    final blocks = attachmentBlocks();
    // Relay 单帧上限 16 MiB。密文还会进行 base64 编码，为信封与请求字段留出余量。
    if ((blocks.isNotEmpty || text.length > 900000) &&
        utf8.encode(jsonEncode([text, text, blocks])).length >
            12 * 1024 * 1024 - 4096) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('附件总量超过加密传输上限，请压缩或分次发送。草稿已保留。')),
      );
      return;
    }
    if (text.trim().isEmpty && blocks.isEmpty) return;
    if (!widget.controller.connected ||
        widget.controller.sessionReadOnly ||
        _session != _currentKey) {
      return;
    }
    final origin = _session;
    final draft = (input.value, List<_PickedAttachment>.of(attachments));
    void restore() {
      if (!mounted) return;
      if (origin == _session &&
          origin == _currentKey &&
          input.text.isEmpty &&
          attachments.isEmpty) {
        setState(() {
          input.value = draft.$1;
          attachments.addAll(draft.$2);
        });
      } else if (origin != _session && !_drafts.containsKey(origin)) {
        _drafts[origin] = draft;
      } else {
        setState(() => _rejected.putIfAbsent(origin, () => []).add(draft));
      }
    }

    input.clear();
    setState(attachments.clear);
    _resumeFollowing();
    final command = text.trim();
    if (blocks.isEmpty &&
        command == '/fork' &&
        widget.controller.bridgeInfo?.supportsFork == true) {
      input.text = text;
      if (widget.controller.canFork) {
        input.clear();
        unawaited(widget.controller.forkCurrentSession());
      }
      return;
    }
    if (blocks.isEmpty &&
        command == '/plan' &&
        _choiceContaining(_configFor('mode'), 'plan') != null) {
      unawaited(_toggleConfigChoice('mode', 'plan', 'code'));
      return;
    }
    if (blocks.isEmpty &&
        command == '/fast' &&
        _choiceContaining(_configFor('speed'), 'fast') != null) {
      unawaited(_toggleConfigChoice('speed', 'fast', 'standard'));
      return;
    }
    if (blocks.isEmpty && command == '/status') {
      unawaited(_showStatus());
      return;
    }
    if (blocks.isEmpty && command.startsWith('/side ')) {
      unawaited(widget.controller.createSideChat(command.substring(6)));
      return;
    }
    if (blocks.isEmpty && command.startsWith('/goal ')) {
      unawaited(widget.controller.updateGoal(command.substring(6)));
      return;
    }
    if (blocks.isEmpty && command == '/review') {
      widget.controller.sendPrompt(
        '请审查当前工作区 diff，重点检查正确性、回归风险和缺失测试。',
        onRejected: restore,
        mode: widget.controller.defaultPromptMode,
      );
      return;
    }
    widget.controller.sendPrompt(
      text,
      mode: widget.controller.defaultPromptMode,
      attachments: blocks,
      onRejected: restore,
    );
  }

  Future<void> _editQueued(Map<String, dynamic> item) async {
    final origin = _session;
    var field = '${item['text'] ?? ''}';
    final value = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('编辑待发送消息'),
        content: TextFormField(
          initialValue: field,
          onChanged: (v) => field = v,
          autofocus: true,
          minLines: 2,
          maxLines: 8,
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, field.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (mounted && origin == _currentKey && value != null && value.isNotEmpty) {
      await widget.controller.updateQueuedPrompt('${item['id']}', value);
    }
  }

  Future<void> _editLatestPrompt(ChatItem item) async {
    var editedText = item.text;
    final value = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('编辑最近提示'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('会真正回滚这条提示及其后的对话，再用修改后的内容重新执行；工作区文件不会自动还原。'),
            const SizedBox(height: 12),
            TextFormField(
              initialValue: item.text,
              onChanged: (value) => editedText = value,
              autofocus: true,
              minLines: 3,
              maxLines: 10,
              decoration: const InputDecoration(border: OutlineInputBorder()),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, editedText.trim()),
            child: const Text('回滚并重新发送'),
          ),
        ],
      ),
    );
    if (value != null && value.isNotEmpty && value != item.text.trim()) {
      await widget.controller.editLatestPrompt(item, value);
    }
  }

  Widget _composerControls(AppController controller) {
    final permission = _configFor('permission');
    final mode = _configFor('mode');
    final plan = _choiceContaining(mode, 'plan');
    final planning = plan != null && mode?['currentValue'] == plan['value'];
    final model = _configFor('model');
    final settings = _modelSettings(controller);
    String currentName(Map<String, dynamic>? option) {
      if (option == null) return '';
      final current = option['currentValue'];
      final picked = asList(
        option['options'],
      ).map(asMap).where((c) => c['value'] == current).firstOrNull;
      return '${picked?['name'] ?? current ?? option['name'] ?? ''}';
    }

    final label = [
      currentName(model),
      currentName(_configFor('thought_level')),
    ].where((s) => s.isNotEmpty).join(' · ');
    return LayoutBuilder(
      builder: (context, limits) {
        final count =
            (permission != null ? 1 : 0) +
            (planning ? 1 : 0) +
            (settings.isNotEmpty ? 1 : 0);
        if (count == 0) return const SizedBox.shrink();
        final width = (limits.maxWidth / count).clamp(0.0, 44.0);
        return Row(
          children: [
            if (permission != null)
              SizedBox(
                width: width,
                child: _sessionConfigControl(
                  controller,
                  permission,
                  iconOnly: true,
                ),
              ),
            if (planning)
              SizedBox(
                width: width,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  tooltip: '退出计划模式',
                  icon: const Icon(Icons.checklist_rtl, size: 21),
                  onPressed: () => _toggleConfigChoice('mode', 'plan', 'code'),
                ),
              ),
            const Spacer(),
            if (settings.isNotEmpty)
              SizedBox(
                width: width,
                child: Builder(
                  builder: (anchor) => IconButton(
                    padding: EdgeInsets.zero,
                    tooltip: label.isEmpty ? '模型与思考强度' : '模型与思考强度 · $label',
                    icon: const Icon(Icons.tune_rounded, size: 21),
                    onPressed: () => _openDshPicker(
                      anchor,
                      controller,
                      settings,
                      overview: true,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _sessionConfigControl(
    AppController controller,
    Map<String, dynamic> option, {
    bool iconOnly = false,
  }) {
    final id = '${option['id'] ?? ''}';
    final name = '${option['name'] ?? id}';
    final category = '${option['category'] ?? 'other'}';
    final updating = controller.settingSessionOptions.contains(id);
    final enabled =
        controller.sessionReady && !controller.sessionReadOnly && !updating;
    if (option['type'] == 'boolean') {
      return FilterChip(
        avatar: Icon(_configIcon(category), size: 17),
        label: Text(name),
        selected: option['currentValue'] == true,
        onSelected: enabled
            ? (value) => controller.setSessionConfigOption(id, value)
            : null,
      );
    }
    final choices = asList(option['options']).map(asMap).toList();
    final selected = '${option['currentValue'] ?? ''}';
    final selectedChoice = choices.where(
      (item) => '${item['value'] ?? ''}' == selected,
    );
    final valueLabel = selectedChoice.isEmpty
        ? selected
        : '${selectedChoice.first['name'] ?? selected}';
    final label = category == 'permission'
        ? _permissionText(selected, valueLabel)
        : valueLabel;
    final p = DshPalette.of(context);
    return Builder(
      builder: (anchor) {
        void open() => _openDshPicker(anchor, controller, [option]);
        final tap = enabled && choices.isNotEmpty ? open : null;
        if (iconOnly) {
          return IconButton(
            padding: EdgeInsets.zero,
            tooltip: '$name · $label',
            onPressed: tap,
            icon: Icon(
              Icons.shield_outlined,
              size: 21,
              color:
                  selected == 'danger-full-access' || selected == 'full-access'
                  ? p.warning
                  : p.textSecondary,
            ),
          );
        }
        return Tooltip(
          message: name,
          child: InkWell(
            onTap: tap,
            borderRadius: BorderRadius.circular(10),
            child: MediaQuery.sizeOf(context).width < 600
                ? SizedBox(
                    width: MediaQuery.sizeOf(context).width * .42,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        Flexible(
                          child: Text(
                            label,
                            overflow: TextOverflow.ellipsis,
                            maxLines: 1,
                            style: TextStyle(color: p.textSecondary),
                          ),
                        ),
                        const Icon(Icons.chevron_right_rounded, size: 18),
                      ],
                    ),
                  )
                : Chip(
                    avatar: Icon(_configIcon(category), size: 17),
                    label: Text('$name: $label'),
                  ),
          ),
        );
      },
    );
  }

  Widget _messageBubble(ChatItem item, String? editableMessageId) {
    final controller = widget.controller;
    final meta = asMap(item.meta);
    final toolCallId = '${meta['toolCallId'] ?? ''}';
    final cancellableTerminalIds = asList(
      meta['cancellableTerminalIds'],
    ).map((id) => '$id').where((id) => id.isNotEmpty).toList();
    final origin = _session;
    final atSeq = meta['atSeq'];
    return _MessageBubble(
      item,
      onLink: (text, href, title) {
        if (mounted && origin == _currentKey) {
          _openDocumentLink(context, controller, href);
        }
      },
      onFork:
          item.role == MessageRole.assistant &&
              (atSeq is int || item.text.trim().isNotEmpty) &&
              controller.bridgeInfo?.supportsForkAt == true &&
              controller.canFork
          ? () {
              if (mounted && _currentKey == origin) {
                unawaited(
                  controller.forkCurrentSession(
                    atSeq: atSeq is int ? atSeq : null,
                    replyText: atSeq is int ? null : item.text,
                  ),
                );
              }
            }
          : null,
      onEdit: item.id == editableMessageId
          ? () => _editLatestPrompt(item)
          : null,
      onAskSideChat:
          (item.role == MessageRole.user ||
                  item.role == MessageRole.assistant) &&
              item.text.trim().isNotEmpty
          ? () => _askSelectionInSideChat(item)
          : null,
      onCancelTool: meta['cancellableTool'] == true && toolCallId.isNotEmpty
          ? () => unawaited(controller.cancelToolCall(toolCallId))
          : null,
      onCancelTerminal: cancellableTerminalIds.isNotEmpty
          ? (terminalId) => unawaited(controller.cancelTerminal(terminalId))
          : null,
      feedback: _feedbackRatings[item.id] ?? '',
      onFeedback:
          item.role == MessageRole.assistant && item.text.trim().isNotEmpty
          ? (rating) => _setFeedback(item.id, rating)
          : null,
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, limits) => _buildChat(context, limits.maxHeight),
  );

  // Scaffold 已经从正文的 MediaQuery 中扣除了软键盘，按实际可用高度布局。
  Widget _buildChat(BuildContext context, double availableHeight) {
    final controller = widget.controller;
    final palette = DshPalette.of(context);
    final latestUserIndex = controller.messages.lastIndexWhere(
      (item) => item.role == MessageRole.user,
    );
    final editableMessageId =
        controller.canEditLatestPrompt && latestUserIndex >= 0
        ? controller.messages[latestUserIndex].id
        : null;
    final timeline = _timeline;
    final rejected = _rejected[_session];
    final footer = <Widget>[
      if (rejected != null && rejected.isNotEmpty)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('发送失败，点按恢复草稿'),
          subtitle: Text(
            rejected.first.$1.text.isEmpty ? '附件' : rejected.first.$1.text,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          onTap: () => setState(() {
            final draft = rejected.removeAt(0);
            final previous = input.text;
            final recovered = draft.$1.text;
            input.text = [
              previous,
              recovered,
            ].where((s) => s.isNotEmpty).join('\n');
            attachments.addAll(draft.$2);
          }),
          trailing: IconButton(
            icon: const Icon(Icons.close),
            tooltip: '移除失败草稿',
            onPressed: () => setState(() => rejected.removeAt(0)),
          ),
        ),
      if (controller.waitingPreview case final preview?)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
          child: Row(
            children: [
              const Icon(Icons.schedule_rounded, size: 16),
              const SizedBox(width: 8),
              Text(
                '等待发送 · ${controller.waitingCount}',
                style: Theme.of(context).textTheme.labelMedium,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  preview,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ),
        ),
      if (controller.queuedPrompts.isNotEmpty)
        Container(
          width: double.infinity,
          color: palette.infoSurface,
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('等待发送', style: TextStyle(fontWeight: FontWeight.w700)),
              ...controller.queuedPrompts.map(
                (item) => Row(
                  children: [
                    Icon(
                      item['mode'] == 'steer'
                          ? Icons.turn_sharp_right
                          : Icons.queue,
                      size: 18,
                      color: palette.accent,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${item['text'] ?? ''}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '编辑',
                      onPressed: () => _editQueued(item),
                      icon: const Icon(Icons.edit_outlined, size: 19),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '删除',
                      onPressed: () =>
                          controller.removeQueuedPrompt('${item['id']}'),
                      icon: const Icon(Icons.close, size: 19),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
    ];
    final readOnly = controller.sessionReadOnly;
    final reason = controller.sessionReadOnlyReason;
    final canRetry = reason != 'session-not-resumable';
    final approval = controller.interactions.values
        .where((p) => p.isApproval)
        .firstOrNull;
    final question = controller.interactions.values
        .where((p) => p.isElicitation)
        .firstOrNull;
    final empty =
        timeline.isEmpty && footer.isEmpty && !controller.hasOlderHistory;
    Widget buildRow(BuildContext context, int i) {
      if (i >= timeline.length) {
        return footer[i - timeline.length];
      }
      final entry = timeline[i];
      if (entry is ChatActivityGroup) {
        return _ActivityGroupCard(
          key: ValueKey('activity-${entry.key}'),
          group: entry,
          onRead: () => _pinned = false,
          running: controller.turnRunning && i == timeline.length - 1,
          itemBuilder: (item) => _messageBubble(item, editableMessageId),
        );
      }
      final item = entry as ChatItem;
      return _MessageRow(
        key: ValueKey(item.id),
        inputs: (
          item,
          item.id == editableMessageId,
          item.role == MessageRole.assistant &&
              controller.bridgeInfo?.supportsForkAt == true &&
              controller.canFork,
          _feedbackRatings[item.id],
        ),
        builder: () => _messageBubble(item, editableMessageId),
      );
    }

    Widget messageList() {
      if (!controller.hasOlderHistory && controller.olderMessageCount == 0) {
        return ListView.builder(
          key: ValueKey(_session),
          controller: scroll,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          scrollCacheExtent: const ScrollCacheExtent.viewport(.85),
          padding: EdgeInsets.fromLTRB(16, widget.topInset + 14, 16, 20),
          itemCount: timeline.length + footer.length,
          itemBuilder: buildRow,
        );
      }
      // Anchor the original page at offset zero. Earlier pages grow upward
      // without estimating row heights or jumping past the text being read.
      var prefix = 0;
      var remaining = controller.olderMessageCount;
      while (prefix < timeline.length && remaining > 0) {
        final item = timeline[prefix];
        remaining -= item is ChatActivityGroup ? item.items.length : 1;
        if (remaining >= 0) prefix++;
      }
      const center = ValueKey('current-history-page');
      return CustomScrollView(
        key: ValueKey(_session),
        controller: scroll,
        center: center,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        scrollCacheExtent: const ScrollCacheExtent.viewport(.85),
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.only(top: widget.topInset + 14),
              child: controller.hasOlderHistory
                  ? Center(
                      child: TextButton.icon(
                        onPressed: controller.loadingOlder
                            ? null
                            : _requestOlder,
                        icon: controller.loadingOlder
                            ? const SizedBox.square(
                                dimension: 15,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.7,
                                ),
                              )
                            : Icon(
                                controller.olderHistoryFailed
                                    ? Icons.refresh
                                    : Icons.history,
                                size: 17,
                              ),
                        label: Text(
                          controller.loadingOlder
                              ? '正在加载…'
                              : controller.olderHistoryFailed
                              ? '加载失败，点按重试'
                              : '加载更早的消息',
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            sliver: SliverList.builder(
              itemCount: prefix,
              itemBuilder: (context, index) =>
                  buildRow(context, prefix - 1 - index),
            ),
          ),
          SliverPadding(
            key: center,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
            sliver: SliverList.builder(
              itemCount: timeline.length + footer.length - prefix,
              itemBuilder: (context, index) =>
                  buildRow(context, index + prefix),
            ),
          ),
        ],
      );
    }

    return Column(
      children: [
        if (readOnly)
          Material(
            color: palette.infoSurface,
            child: InkWell(
              onTap: _showStatus,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 9,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.visibility_outlined,
                      size: 16,
                      color: palette.textSecondary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        switch (reason) {
                          'session-busy' => '只读 · 暂时无法获取写入权限',
                          'session-provider-missing' => '只读 · 未加载模型服务商',
                          'session-resume-failed' => '只读 · 会话恢复失败',
                          _ => '只读 · 实时同步桌面端会话',
                        },
                        style: TextStyle(
                          fontSize: 13,
                          color: palette.textSecondary,
                        ),
                      ),
                    ),
                    const Icon(Icons.info_outline, size: 16),
                  ],
                ),
              ),
            ),
          ),
        Expanded(
          child: empty
              ? Center(
                  child: controller.sessionLoading
                      ? const CircularProgressIndicator()
                      : controller.current != null && !controller.sessionReady
                      ? TextButton.icon(
                          onPressed: () =>
                              controller.openSession(controller.current!),
                          icon: const Icon(Icons.refresh),
                          label: const Text('重新加载会话'),
                        )
                      : Text(readOnly ? '暂无可显示的历史消息' : '还没有消息，直接开始对话'),
                )
              : Stack(
                  children: [
                    NotificationListener<ScrollMetricsNotification>(
                      onNotification: (event) {
                        if (event.depth == 0) {
                          _updateJump(event.metrics);
                          if (_pinned) _scrollToEnd();
                        }
                        return false;
                      },
                      child: NotificationListener<ScrollNotification>(
                        onNotification: (event) {
                          if (event.depth != 0) return false;
                          if (event is ScrollStartNotification &&
                              event.dragDetails != null) {
                            _readingHistory = true;
                          }
                          if (event is ScrollUpdateNotification) {
                            final away = (event.scrollDelta ?? 0) < 0;
                            if (away &&
                                event.metrics.extentBefore < 96 &&
                                controller.hasOlderHistory &&
                                !controller.loadingOlder &&
                                !controller.olderHistoryFailed) {
                              final key = _session;
                              WidgetsBinding.instance.addPostFrameCallback((_) {
                                if (mounted && _session == key && !_pinned) {
                                  _requestOlder();
                                }
                              });
                            }
                            if (away && event.metrics.extentAfter > 0.5) {
                              _pinned = false;
                            } else if (!away &&
                                event.metrics.extentAfter <= 0.5) {
                              _pinned = true;
                            }
                            _updateJump(event.metrics);
                          }
                          if (event is ScrollEndNotification &&
                              _readingHistory) {
                            _readingHistory = false;
                            if (_pinned) _scrollToEnd();
                          }
                          return false;
                        },
                        child: messageList(),
                      ),
                    ),
                    Positioned(
                      bottom: 0,
                      left: 0,
                      right: 0,
                      height: 18,
                      child: IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                palette.bgBase.withValues(alpha: 0),
                                palette.bgBase,
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      bottom: 10,
                      left: 0,
                      right: 0,
                      child: Center(
                        child: ValueListenableBuilder<bool>(
                          valueListenable: _showJump,
                          builder: (_, visible, child) =>
                              visible ? child! : const SizedBox.shrink(),
                          child: _JumpToLatest(
                            working: controller.turnRunning,
                            onTap: _resumeFollowing,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
        ),
        _resizePanel(
          duration: _motion(context, 250),
          reverseDuration: _motion(context, 190),
          alignment: Alignment.bottomCenter,
          curve: Curves.easeOutCubic,
          clipBehavior: Clip.none,
          child: (approval != null || question != null)
              ? _InteractionDock(
                  key: ObjectKey(approval ?? question),
                  availableHeight: availableHeight,
                  child: approval != null
                      ? _ApprovalCard(item: approval, controller: controller)
                      : _ElicitationCard(
                          item: question!,
                          controller: controller,
                        ),
                )
              : SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _GoalSurface(
                          controller,
                          availableHeight: availableHeight,
                          key: ValueKey(('goal', _session)),
                        ),
                        if (readOnly)
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  canRetry ? '暂时无法输入' : '当前会话无法继续输入',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: palette.textSecondary,
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: '会话用量',
                                icon: const Icon(
                                  Icons.donut_large_outlined,
                                  size: 18,
                                ),
                                onPressed: _showUsageSheet,
                              ),
                              if (canRetry)
                                TextButton(
                                  onPressed: controller.current == null
                                      ? null
                                      : () => controller.openSession(
                                          controller.current!,
                                        ),
                                  child: const Text('重试'),
                                ),
                              TextButton(
                                onPressed: () =>
                                    _chooseNewSession(context, controller),
                                child: const Text('新建会话'),
                              ),
                            ],
                          )
                        else
                          _ComposerSurface(
                            key: ValueKey(_session),
                            availableHeight: availableHeight,
                            controller: controller,
                            input: input,
                            attachments: attachments,
                            onRemove: (file) =>
                                setState(() => attachments.remove(file)),
                            onMenu: _showAttachmentMenu,
                            onSend: _send,
                            controls: _composerControls(controller),
                            suggestions: ComposerSuggestions(
                              key: ValueKey(('suggestions', _session)),
                              input: input,
                              controller: controller,
                              commands: {
                                '/status',
                                '/side',
                                '/goal',
                                '/review',
                                if (controller.bridgeInfo?.supportsFork == true)
                                  '/fork',
                                if (_choiceContaining(
                                      _configFor('mode'),
                                      'plan',
                                    ) !=
                                    null)
                                  '/plan',
                                if (_choiceContaining(
                                      _configFor('speed'),
                                      'fast',
                                    ) !=
                                    null)
                                  '/fast',
                                for (final option
                                    in controller.availableCommands)
                                  if ('${option['name'] ?? ''}'.isNotEmpty)
                                    '/${option['name']}',
                              },
                            ),
                            runningControls: [
                              if (controller.turnRunning)
                                PopupMenuButton<String>(
                                  initialValue: controller.defaultPromptMode,
                                  tooltip: '发送方式',
                                  onSelected: controller.setDefaultPromptMode,
                                  itemBuilder: (_) => [
                                    const PopupMenuItem(
                                      value: 'queue',
                                      child: _ComposerAction(
                                        Icons.queue_outlined,
                                        'Queue · 完成后发送',
                                      ),
                                    ),
                                    PopupMenuItem(
                                      value: 'steer',
                                      child: _ComposerAction(
                                        Icons.turn_sharp_right,
                                        controller.desktopSession ||
                                                controller
                                                        .bridgeInfo
                                                        ?.supportsSteer ==
                                                    true
                                            ? 'Steer · 注入当前任务'
                                            : 'Steer · 取消后优先纠偏',
                                      ),
                                    ),
                                  ],
                                  icon: Icon(
                                    controller.defaultPromptMode == 'steer'
                                        ? Icons.turn_sharp_right
                                        : Icons.queue,
                                  ),
                                ),
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
        ),
      ],
    );
  }
}

class _JumpToLatest extends StatefulWidget {
  const _JumpToLatest({required this.working, required this.onTap});
  final bool working;
  final VoidCallback onTap;

  @override
  State<_JumpToLatest> createState() => _JumpToLatestState();
}

class _JumpToLatestState extends State<_JumpToLatest> {
  bool hovered = false;
  bool pressed = false;
  bool focused = false;

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final dots = widget.working && !hovered && !pressed && !focused;
    final reduced = MediaQuery.disableAnimationsOf(context);
    return RepaintBoundary(
      child: Tooltip(
        message: '回到最新消息',
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            customBorder: const StadiumBorder(),
            onHover: (value) => setState(() => hovered = value),
            onFocusChange: (value) => setState(() => focused = value),
            onHighlightChanged: (value) => setState(() => pressed = value),
            onTap: widget.onTap,
            child: SizedBox.square(
              dimension: 48,
              child: Center(
                child: AnimatedContainer(
                  duration: reduced
                      ? Duration.zero
                      : const Duration(milliseconds: 120),
                  curve: Curves.easeOut,
                  width: dots ? 40 : 32,
                  height: 32,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: p.bgLayer1,
                    border: Border.all(color: p.borderStrong),
                    borderRadius: BorderRadius.circular(16),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x26000000),
                        blurRadius: 8,
                        offset: Offset(0, 2),
                      ),
                    ],
                  ),
                  child: dots
                      ? _WorkingDots(
                          key: const ValueKey('scroll-working-dots'),
                          animate: !reduced,
                        )
                      : Icon(
                          Icons.arrow_downward_rounded,
                          size: 18,
                          color: p.textPrimary,
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WorkingDots extends StatefulWidget {
  const _WorkingDots({super.key, required this.animate, this.color});
  final bool animate;
  final Color? color;

  @override
  State<_WorkingDots> createState() => _WorkingDotsState();
}

class _WorkingDotsState extends State<_WorkingDots>
    with SingleTickerProviderStateMixin {
  late final wave = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 1),
  );

  @override
  void initState() {
    super.initState();
    if (widget.animate) wave.repeat();
  }

  @override
  void didUpdateWidget(_WorkingDots oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animate == widget.animate) return;
    if (widget.animate) {
      wave.repeat();
    } else {
      wave.reset();
    }
  }

  @override
  void dispose() {
    wave.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: const Size(20, 10),
    painter: _DotsPainter(
      wave,
      widget.color ?? DshPalette.of(context).textSecondary,
    ),
  );
}

class _DotsPainter extends CustomPainter {
  _DotsPainter(this.wave, this.color) : super(repaint: wave);
  final Animation<double> wave;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    for (var i = 0; i < 3; i++) {
      final t = (wave.value - .1 * i) % 1;
      final dy = t < .7 ? 1.8 * math.sin(2 * math.pi * t / .7) : 0.0;
      canvas.drawCircle(Offset(2 + i * 8.0, size.height / 2 + dy), 2, paint);
    }
  }

  @override
  bool shouldRepaint(_DotsPainter old) =>
      old.wave != wave || old.color != color;
}

/// 连续的思考/工具调用折叠成桌面端风格的一行活动摘要；点开后才显示原始详情。
class _ActivityGroupCard extends StatefulWidget {
  const _ActivityGroupCard({
    super.key,
    required this.group,
    required this.onRead,
    required this.running,
    required this.itemBuilder,
  });

  final ChatActivityGroup group;
  final VoidCallback onRead;
  final bool running;
  final Widget Function(ChatItem item) itemBuilder;

  @override
  State<_ActivityGroupCard> createState() => _ActivityGroupCardState();
}

class _ActivityGroupCardState extends State<_ActivityGroupCard> {
  bool? _expandedOverride;
  bool _all = false;
  static const _limit = 3;
  bool get expanded => _expandedOverride ?? widget.running;

  @override
  Widget build(BuildContext context) {
    final group = widget.group;
    final extra = math.max(0, group.items.length - _limit);
    final detail = group.detail.replaceAll(' · 点击展开', '');
    final palette = DshPalette.of(context);
    final title = widget.running && !group.processingTool
        ? (group.hasTool ? '${group.summary}，正在思考下一步' : '正在分析请求')
        : group.summary;
    // 与 DSH 桌面端一致：活动摘要是页面上的轻量可展开行，不套厚重卡片。
    return Container(
      constraints: const BoxConstraints(maxWidth: 760),
      margin: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => setState(() {
                if (!expanded) widget.onRead();
                _expandedOverride = !expanded;
                _all = false;
              }),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(2, 5, 4, 7),
                child: Row(
                  children: [
                    if (widget.running)
                      SizedBox.square(
                        dimension: 15,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: palette.accent,
                        ),
                      )
                    else
                      Icon(
                        group.hasTool
                            ? Icons.terminal_rounded
                            : Icons.lightbulb_outline_rounded,
                        size: 17,
                        color: palette.textTertiary,
                      ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: widget.running
                                  ? palette.textPrimary
                                  : palette.textTertiary,
                              fontSize: 14,
                              height: 24 / 14,
                            ),
                          ),
                          if (expanded) ...[
                            const SizedBox(height: 2),
                            Text(
                              title.contains('次工具调用')
                                  ? detail.replaceFirst(
                                      RegExp(r'^\d+ 个工具调用 · '),
                                      '',
                                    )
                                  : detail,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: palette.textTertiary,
                                fontSize: 11.5,
                                height: 1.35,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 5),
                    AnimatedRotation(
                      turns: expanded ? .25 : 0,
                      duration: _motion(context, 185),
                      curve: Curves.easeOutCubic,
                      child: Icon(
                        Icons.chevron_right_rounded,
                        size: 16,
                        color: palette.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(0, 2, 0, 2),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final item in group.items.skip(_all ? 0 : extra))
                    KeyedSubtree(
                      key: ValueKey(item.id),
                      child: widget.itemBuilder(item),
                    ),
                  if (extra > 0)
                    TextButton(
                      key: ValueKey('activity-more-${group.key}'),
                      onPressed: () => setState(() {
                        if (!_all) widget.onRead();
                        _all = !_all;
                      }),
                      style: TextButton.styleFrom(
                        foregroundColor: palette.textTertiary,
                        minimumSize: const Size(0, 36),
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        alignment: Alignment.centerLeft,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _all
                                ? Icons.keyboard_arrow_up_rounded
                                : Icons.more_horiz_rounded,
                            size: 18,
                          ),
                          const SizedBox(width: 10),
                          Text(
                            _all ? '收起' : '显示全部 ${group.items.length} 条',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 文件
// ---------------------------------------------------------------------------

class FileBrowser extends StatefulWidget {
  const FileBrowser(this.controller, {super.key});
  final AppController controller;
  @override
  State<FileBrowser> createState() => _FileBrowserState();
}

class _FileBrowserState extends State<FileBrowser> {
  final search = TextEditingController();

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  bool _searching = false;

  Future<void> _search(String value) async {
    if (_searching || value.trim().isEmpty) return;
    final c = widget.controller;
    final origin = (c.deviceId, c.current?.id, c.currentDirectory);
    bool valid() =>
        mounted && origin == (c.deviceId, c.current?.id, c.currentDirectory);
    setState(() => _searching = true);
    try {
      final results = await c.searchFiles(value, directory: c.currentDirectory);
      if (!valid() || !mounted || search.text.trim() != value.trim()) return;
      setState(() => _searching = false);
      final selected = await showModalBottomSheet<Map<String, dynamic>>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(ctx).height * .62,
            ),
            child: results.isEmpty
                ? const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text('当前目录及子目录中没有匹配结果'),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: results.length,
                    itemBuilder: (_, i) {
                      final item = results[i];
                      return ListTile(
                        leading: Icon(
                          item['directory'] == true
                              ? Icons.folder_outlined
                              : Icons.search,
                        ),
                        title: Text('${item['path']}'),
                        subtitle: item['preview'] == null
                            ? null
                            : Text(
                                '${item['line']}: ${item['preview']}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                        onTap: () => Navigator.pop(ctx, item),
                      );
                    },
                  ),
          ),
        ),
      );
      if (!valid() || selected == null) return;
      if (selected['directory'] == true) {
        search.clear();
        await c.loadDirectory('${selected['path']}');
      } else {
        await c.openFile('${selected['path']}');
      }
    } catch (_) {
      if (mounted && valid()) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('搜索未完成，请检查连接或进入子目录重试')));
      }
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final preview = controller.preview;
    if (preview != null) {
      return Column(
        children: [
          ListTile(
            leading: IconButton(
              onPressed: controller.closePreview,
              icon: const Icon(Icons.arrow_back),
            ),
            title: Text(
              preview.path,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              '${preview.bytes} bytes · ${preview.language ?? preview.kind}',
            ),
            trailing: Wrap(
              children: [
                if (preview.data != null)
                  Builder(
                    builder: (origin) => IconButton(
                      onPressed: () => _shareDocument(origin, preview),
                      icon: const Icon(Icons.ios_share_outlined),
                      tooltip: preview.kind == 'image' ? '保存或分享图片' : '保存或分享文件',
                    ),
                  ),
                IconButton(
                  onPressed: () =>
                      controller.sendPrompt('请检查并说明文件 `${preview.path}`'),
                  icon: const Icon(Icons.add_comment_outlined),
                  tooltip: '链接到对话',
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(child: _documentBody(context, controller, preview, 1)),
        ],
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: TextField(
            controller: search,
            textInputAction: TextInputAction.search,
            onSubmitted: _search,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              hintText: '筛选当前目录，回车搜索内容',
              border: const OutlineInputBorder(),
              suffixIcon: _searching
                  ? const Padding(
                      padding: EdgeInsets.all(14),
                      child: SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  : ValueListenableBuilder<TextEditingValue>(
                      valueListenable: search,
                      builder: (_, value, _) => value.text.isEmpty
                          ? const SizedBox.shrink()
                          : IconButton(
                              tooltip: '清空搜索',
                              icon: const Icon(Icons.close),
                              onPressed: search.clear,
                            ),
                    ),
            ),
          ),
        ),
        ListTile(
          leading: IconButton(
            onPressed: controller.currentDirectory == '.'
                ? null
                : () {
                    final parts = controller.currentDirectory.split('/');
                    parts.removeLast();
                    controller.loadDirectory(
                      parts.isEmpty ? '.' : parts.join('/'),
                    );
                  },
            icon: const Icon(Icons.arrow_upward),
          ),
          title: Text(
            controller.currentDirectory,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: IconButton(
            onPressed: () =>
                controller.loadDirectory(controller.currentDirectory),
            icon: const Icon(Icons.refresh),
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: ValueListenableBuilder<TextEditingValue>(
            valueListenable: search,
            builder: (_, value, _) {
              final q = value.text.trim().toLowerCase();
              final entries = q.isEmpty
                  ? controller.files
                  : controller.files
                        .where((e) => e.name.toLowerCase().contains(q))
                        .toList();
              if (entries.isEmpty && q.isNotEmpty) {
                return const Center(child: Text('当前目录无同名文件，回车搜索子目录和内容'));
              }
              return ListView.builder(
                itemCount: entries.length,
                itemBuilder: (_, index) {
                  final item = entries[index];
                  return ListTile(
                    leading: Icon(
                      item.directory
                          ? Icons.folder
                          : Icons.insert_drive_file_outlined,
                    ),
                    title: Text(item.name),
                    subtitle: item.directory
                        ? null
                        : Text(
                            '${item.bytes} bytes${item.modifiedAt > 0 ? ' · ${relativeTime(item.modifiedAt)}' : ''}',
                          ),
                    onTap: () {
                      if (item.directory) {
                        search.clear();
                        controller.loadDirectory(item.path);
                      } else {
                        controller.openFile(item.path);
                      }
                    },
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 变更
// ---------------------------------------------------------------------------

class ChangesView extends StatefulWidget {
  const ChangesView(this.controller, {super.key});
  final AppController controller;

  @override
  State<ChangesView> createState() => _ChangesViewState();
}

class _ChangesViewState extends State<ChangesView> {
  bool wrapLines = true;
  String _draftPath = '';
  final List<({int line, String side, String comment})> _reviewDrafts = [];

  Future<void> _addReviewComment(
    BuildContext context, {
    int? line,
    String side = 'new',
  }) async {
    var lineText = line?.toString() ?? '';
    var commentText = '';
    final value = await showDialog<({int line, String side, String comment})>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          line == null
              ? '评论 ${widget.controller.diffPath}'
              : '${side == 'old' ? '旧版本' : '新版本'}第 $line 行',
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextFormField(
              initialValue: lineText,
              onChanged: (value) => lineText = value,
              autofocus: line == null,
              enabled: line == null,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '源码行号',
                hintText: '例如 42',
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              initialValue: commentText,
              onChanged: (value) => commentText = value,
              autofocus: line != null,
              minLines: 2,
              maxLines: 6,
              decoration: const InputDecoration(
                labelText: '审查意见',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final line = int.tryParse(lineText.trim());
              final comment = commentText.trim();
              if (line == null || line < 1 || comment.isEmpty) return;
              Navigator.pop(dialogContext, (
                line: line,
                side: side,
                comment: comment,
              ));
            },
            child: const Text('加入审查'),
          ),
        ],
      ),
    );
    if (value != null) {
      setState(() => _reviewDrafts.add(value));
    }
  }

  void _syncDraftPath(String path) {
    if (_draftPath == path) return;
    _draftPath = path;
    _reviewDrafts.clear();
  }

  void _submitReviewDrafts() {
    if (_reviewDrafts.isEmpty) return;
    widget.controller.submitReviewComments(List.of(_reviewDrafts));
    setState(_reviewDrafts.clear);
  }

  List<({String text, int? oldLine, int? newLine, bool header})> _diffLines(
    String diff,
  ) {
    var oldLine = 0;
    var newLine = 0;
    var inHunk = false;
    final hunk = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');
    return const LineSplitter().convert(diff).map((text) {
      if (text.startsWith('diff ')) inHunk = false;
      final match = hunk.firstMatch(text);
      if (match != null) {
        oldLine = int.parse(match.group(1)!);
        newLine = int.parse(match.group(2)!);
        inHunk = true;
        return (text: text, oldLine: null, newLine: null, header: true);
      }
      if (!inHunk) {
        return (text: text, oldLine: null, newLine: null, header: true);
      }
      if (text.startsWith('-')) {
        final row = (
          text: text,
          oldLine: oldLine,
          newLine: null,
          header: false,
        );
        oldLine++;
        return row;
      }
      if (text.startsWith('+')) {
        final row = (
          text: text,
          oldLine: null,
          newLine: newLine,
          header: false,
        );
        newLine++;
        return row;
      }
      if (!text.startsWith(r'\')) {
        final row = (
          text: text,
          oldLine: oldLine,
          newLine: newLine,
          header: false,
        );
        oldLine++;
        newLine++;
        return row;
      }
      return (text: text, oldLine: null, newLine: null, header: true);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final palette = DshPalette.of(context);
    if (controller.diffText.isNotEmpty) {
      _syncDraftPath(controller.diffPath);
      final rows = _diffLines(controller.diffText);
      final added = rows.where((r) => !r.header && r.oldLine == null).length;
      final removed = rows.where((r) => !r.header && r.newLine == null).length;
      final lines = rows.where((r) {
        if (!r.header) return true;
        if (r.text.startsWith('diff --git ')) {
          return controller.diffPath.isEmpty;
        }
        return !RegExp(
          r'^(index |--- |\+\+\+ |similarity index |new file mode |deleted file mode )',
        ).hasMatch(r.text);
      }).toList();
      return Column(
        children: [
          LayoutBuilder(
            builder: (context, bounds) {
              final stacked =
                  bounds.maxWidth < (_reviewDrafts.isEmpty ? 400 : 448);
              final actions = Wrap(
                children: [
                  if (controller.diffPath.isNotEmpty)
                    IconButton(
                      onPressed: () => _addReviewComment(context),
                      tooltip: '添加行级审查意见',
                      icon: const Icon(Icons.add_comment_outlined),
                    ),
                  if (_reviewDrafts.isNotEmpty)
                    Badge.count(
                      count: _reviewDrafts.length,
                      child: IconButton(
                        onPressed: _submitReviewDrafts,
                        tooltip: '提交 ${_reviewDrafts.length} 条审查意见',
                        icon: const Icon(Icons.send_outlined),
                      ),
                    ),
                  IconButton(
                    onPressed: () => setState(() => wrapLines = !wrapLines),
                    tooltip: wrapLines ? '关闭长行换行' : '开启长行换行',
                    icon: Icon(wrapLines ? Icons.wrap_text : Icons.east),
                  ),
                  IconButton(
                    onPressed: () => controller.sendPrompt(
                      '请审查当前工作区 diff，重点检查正确性、回归风险和缺失测试。',
                    ),
                    tooltip: '让 DSH 审查',
                    icon: const Icon(Icons.rate_review_outlined),
                  ),
                ],
              );
              final header = ListTile(
                leading: IconButton(
                  onPressed: controller.closeDiff,
                  icon: const Icon(Icons.arrow_back),
                ),
                title: Text(
                  controller.diffPath.isEmpty
                      ? '全部变更'
                      : controller.diffPath.split('/').last,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: controller.diffTruncated
                    ? Text('内容已截断', style: TextStyle(color: palette.warning))
                    : Wrap(
                        spacing: 10,
                        children: [
                          Text(
                            '+$added',
                            style: TextStyle(
                              color: palette.success,
                              fontSize: 13,
                            ),
                          ),

                          Text(
                            '−$removed',
                            style: TextStyle(
                              color: palette.error,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                trailing: stacked ? null : actions,
              );
              if (!stacked) return header;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  header,
                  Padding(
                    padding: const EdgeInsets.only(right: 16),
                    child: actions,
                  ),
                ],
              );
            },
          ),
          const Divider(height: 1),
          if (_reviewDrafts.isNotEmpty)
            SizedBox(
              height: 48,
              child: ListView.separated(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                scrollDirection: Axis.horizontal,
                itemCount: _reviewDrafts.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (context, index) {
                  final draft = _reviewDrafts[index];
                  return InputChip(
                    label: Text(
                      '${draft.side == 'old' ? '旧' : '新'} ${draft.line}: ${draft.comment}',
                    ),
                    onDeleted: () =>
                        setState(() => _reviewDrafts.removeAt(index)),
                  );
                },
              ),
            ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 10),
              itemCount: lines.length,
              itemBuilder: (context, index) {
                final row = lines[index];
                final side = row.newLine != null ? 'new' : 'old';
                final line = row.newLine ?? row.oldLine;
                if (row.header) {
                  final file = row.text.startsWith('diff --git ');
                  final hunk = RegExp(
                    r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@(.*)',
                  ).firstMatch(row.text);
                  final label = file
                      ? row.text.replaceFirst(
                          RegExp(r'^diff --git a/.*? b/'),
                          '',
                        )
                      : hunk != null
                      ? '第 ${hunk[2]} 行${hunk[3]}'
                      : row.text
                            .replaceFirst('rename from ', '原路径  ')
                            .replaceFirst('rename to ', '新路径  ');
                  return Container(
                    margin: EdgeInsets.only(top: file && index > 0 ? 14 : 0),
                    color: file ? palette.bgLayer2 : null,
                    padding: EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: file ? 12 : 8,
                    ),
                    child: Row(
                      children: [
                        if (file) ...[
                          const Icon(
                            Icons.insert_drive_file_outlined,
                            size: 17,
                          ),
                          const SizedBox(width: 8),
                        ],
                        Expanded(
                          child: SelectableText(
                            label,
                            style: TextStyle(
                              fontSize: file ? 14 : 13,
                              fontWeight: file
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                              color: file ? null : palette.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                }
                final tint = row.oldLine == null
                    ? palette.success
                    : row.newLine == null
                    ? palette.error
                    : null;
                final code = SelectableText(
                  row.text,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 13,
                    height: 1.6,
                  ),
                );
                final content = Container(
                  color: tint?.withValues(alpha: .12),
                  padding: const EdgeInsets.fromLTRB(4, 5, 12, 5),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 42,
                        child: Text(
                          '$line',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.75,
                            fontFamily: 'monospace',
                            color: tint ?? palette.textTertiary,
                          ),
                        ),
                      ),
                      if (wrapLines) Expanded(child: code) else code,
                      if (line != null && controller.diffPath.isNotEmpty)
                        Tooltip(
                          message: '评论${side == 'old' ? '旧' : '新'}版本第 $line 行',
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _addReviewComment(
                              context,
                              line: line,
                              side: side,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(8, 2, 0, 4),
                              child: Icon(
                                Icons.add_comment_outlined,
                                size: 16,
                                color: palette.textTertiary,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                );
                final tappable = line != null && controller.diffPath.isNotEmpty;
                final lineWidget = tappable
                    ? InkWell(
                        onTap: () =>
                            _addReviewComment(context, line: line, side: side),
                        child: content,
                      )
                    : content;
                return wrapLines
                    ? lineWidget
                    : SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: lineWidget,
                      );
              },
            ),
          ),
        ],
      );
    }
    return RefreshIndicator(
      onRefresh: controller.loadChanges,
      child: ListView(
        children: [
          ListTile(
            title: Text(
              controller.changesError == null
                  ? '${controller.changes.length} 个已变更文件'
                  : 'Git 状态不可用',
            ),
            trailing: TextButton.icon(
              onPressed: controller.changesError == null
                  ? () => controller.loadDiff()
                  : controller.loadChanges,
              icon: Icon(
                controller.changesError == null
                    ? Icons.difference
                    : Icons.refresh,
              ),
              label: Text(controller.changesError == null ? '全部变更' : '重试'),
            ),
          ),
          ...controller.changes.map(
            (item) => ListTile(
              leading: Icon(
                item.status.contains('R')
                    ? Icons.drive_file_rename_outline
                    : item.status.contains('D')
                    ? Icons.remove_circle_outline
                    : item.status.contains('A') || item.status == '??'
                    ? Icons.add_circle_outline
                    : Icons.edit_outlined,
                color: item.status.contains('D')
                    ? palette.error
                    : item.status == '??' || item.status.contains('A')
                    ? palette.success
                    : null,
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    item.status.contains('R')
                        ? '重命名'
                        : item.status.contains('D')
                        ? '删除'
                        : item.status == '??'
                        ? '未跟踪'
                        : item.status.contains('A')
                        ? '新增'
                        : item.status.contains('U')
                        ? '冲突'
                        : '修改',
                    style: TextStyle(fontSize: 13, color: palette.textTertiary),
                  ),
                  const SizedBox(width: 6),
                  const Icon(Icons.chevron_right, size: 18),
                ],
              ),
              title: Text(
                item.path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: item.oldPath.isEmpty
                  ? null
                  : Text('原路径 · ${item.oldPath}'),
              onTap: () => controller.loadDiff(item.path),
            ),
          ),
          if (controller.changesError != null)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                controller.changesError!,
                textAlign: TextAlign.center,
              ),
            )
          else if (controller.changes.isEmpty)
            const Padding(
              padding: EdgeInsets.all(40),
              child: Center(child: Text('工作区没有未提交变更')),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 消息与审批
// ---------------------------------------------------------------------------

class _CopyActionButton extends StatefulWidget {
  const _CopyActionButton({required this.text});
  final String text;

  @override
  State<_CopyActionButton> createState() => _CopyActionButtonState();
}

class _CopyActionButtonState extends State<_CopyActionButton> {
  Timer? _reset;
  bool _copied = false;

  @override
  void dispose() {
    _reset?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    setState(() => _copied = true);
    _reset?.cancel();
    _reset = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('已复制到剪贴板'),
        duration: Duration(milliseconds: 1200),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = DshPalette.of(context);
    return IconButton(
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 32, minHeight: 30),
      tooltip: _copied ? '已复制' : '复制',
      onPressed: _copy,
      color: _copied ? palette.success : palette.textTertiary,
      icon: Icon(_copied ? Icons.check : Icons.copy_outlined, size: 16.5),
    );
  }
}

class _UsageSheet extends StatelessWidget {
  const _UsageSheet({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final palette = DshPalette.of(context);
    final native = controller.nativeState;
    final used = asMap(native['usage']);
    final provider = '${native['provider'] ?? ''}';
    final model = '${native['model'] ?? ''}';
    final turns = (native['turns'] as num?)?.toInt() ?? 0;
    final steps = (native['steps'] as num?)?.toInt() ?? 0;
    final turnSteps = (native['turnSteps'] as num?)?.toInt() ?? 0;
    final turnTokens = (native['turnTokens'] as num?)?.toInt() ?? 0;
    final retries = (native['retries'] as num?)?.toInt() ?? 0;
    final contextWindow = (native['contextWindow'] as num?)?.toInt() ?? 0;
    final remaining = (native['contextRemainingPercent'] as num?)?.toInt();
    final cacheHit = (native['cacheHitPercent'] as num?)?.toDouble();
    final sessionUsage = controller.sessionUsage;
    final size = (sessionUsage?['size'] as num?)?.toDouble() ?? 0;
    final fraction = size > 0
        ? (((sessionUsage?['used'] as num?)?.toDouble() ?? 0) / size).clamp(
            0.0,
            1.0,
          )
        : 0.0;

    Widget row(String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 104,
            child: Text(
              label,
              style: TextStyle(color: palette.textTertiary, fontSize: 13),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: TextStyle(color: palette.textPrimary, fontSize: 13.5),
            ),
          ),
        ],
      ),
    );

    final children = <Widget>[
      Text(
        '会话用量',
        style: TextStyle(
          color: palette.textPrimary,
          fontSize: 20,
          fontWeight: FontWeight.w700,
        ),
      ),
      const SizedBox(height: 6),
      if (provider.isNotEmpty || model.isNotEmpty)
        row(
          '提供方 / 模型',
          [provider, model].where((v) => v.isNotEmpty).join(' / '),
        ),
      if (turns > 0 || steps > 0)
        row(
          '轮次与步数',
          '$turns 轮 · $steps 步${turnSteps > 0 ? '（当前轮 $turnSteps 步）' : ''}${retries > 0 ? ' · 重试 $retries 次' : ''}',
        ),
      if (turnTokens > 0) row('当前轮用量', '${formatExactTokens(turnTokens)} tok'),
      if (used.isNotEmpty) ...[
        if ((used['inputTokens'] as num?) != null)
          row(
            '未缓存输入',
            '${formatExactTokens((used['inputTokens'] as num).toInt())} tok',
          ),
        if ((used['cacheReadTokens'] as num?) != null)
          row(
            '缓存读取',
            '${formatExactTokens((used['cacheReadTokens'] as num).toInt())} tok',
          ),
        if ((used['cacheWriteTokens'] as num?) != null)
          row(
            '缓存写入',
            '${formatExactTokens((used['cacheWriteTokens'] as num).toInt())} tok',
          ),
        if ((used['outputTokens'] as num?) != null)
          row(
            '输出',
            '${formatExactTokens((used['outputTokens'] as num).toInt())} tok',
          ),
      ],
      if (used['totalTokens'] != null || contextWindow > 0 || remaining != null)
        row(
          '上下文',
          [
            if (used['totalTokens'] != null)
              '${formatExactTokens((used['totalTokens'] as num).toInt())} tok',
            if (contextWindow > 0)
              '窗口 ${formatCompactTokens(contextWindow)} tok',
            if (remaining != null) '剩余 $remaining%',
          ].join(' · '),
        ),
      if (cacheHit != null)
        row(
          '缓存命中',
          '${cacheHit.toStringAsFixed(cacheHit == cacheHit.roundToDouble() ? 0 : 1)}%',
        ),
      if (size > 0) ...[
        Text('上下文剩余 ${(100 * (1 - fraction)).toStringAsFixed(1)}%'),
        LinearProgressIndicator(value: fraction),
      ],
      if (sessionUsage != null) ...[
        if ((sessionUsage['size'] as num?) != null &&
            (sessionUsage['size'] as num).toDouble() > 0)
          row(
            'ACP 上下文',
            '已用 ${formatCompactTokens((sessionUsage['used'] as num?)?.toInt() ?? 0)} / ${formatCompactTokens((sessionUsage['size'] as num).toInt())} tok',
          ),
      ],
      if (native.isEmpty && sessionUsage == null)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 16),
          child: Text(
            '还没有可用的用量数据。',
            style: TextStyle(color: palette.textSecondary),
          ),
        ),
      const SizedBox(height: 8),
      Text(
        native.isNotEmpty
            ? '数据来自桌面端 DSH 原生日志（只读实时同步），与桌面端底部状态一致。'
            : '数据来自 ACP 会话状态；重新连接或开始新一轮后会更新。',
        style: TextStyle(
          color: palette.textTertiary,
          fontSize: 11.5,
          height: 1.4,
        ),
      ),
    ];
    return SafeArea(
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        children: children,
      ),
    );
  }
}

/// 只在消息内容或可用操作改变时更新行。离开列表缓存后随行释放，
/// 不把整段历史、附件和回调留在全局缓存中。
class _MessageRow extends StatefulWidget {
  const _MessageRow({super.key, required this.inputs, required this.builder});
  final (ChatItem, bool, bool, String?) inputs;
  final Widget Function() builder;

  @override
  State<_MessageRow> createState() => _MessageRowState();
}

class _MessageRowState extends State<_MessageRow> {
  late Widget bubble = widget.builder();

  @override
  void didUpdateWidget(_MessageRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.inputs != oldWidget.inputs) bubble = widget.builder();
  }

  @override
  Widget build(BuildContext context) => bubble;
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble(
    this.item, {
    required this.onLink,
    this.onAskSideChat,
    this.onFork,
    this.onEdit,
    this.onCancelTool,
    this.onCancelTerminal,
    this.feedback = '',
    this.onFeedback,
  });
  final ChatItem item;
  final void Function(String, String?, String) onLink;
  final VoidCallback? onAskSideChat;
  final VoidCallback? onFork;
  final VoidCallback? onEdit;
  final VoidCallback? onCancelTool;
  final void Function(String terminalId)? onCancelTerminal;
  final String feedback;
  final ValueChanged<String>? onFeedback;

  Future<void> _shareImage(BuildContext context, ChatMedia media) async {
    final bytes = base64Decode(media.data);
    final box = context.findRenderObject() as RenderBox?;
    try {
      await SharePlus.instance.share(
        ShareParams(
          title: '分享 ${media.name}',
          files: [
            cross_file.XFile.fromData(
              bytes,
              mimeType: media.mediaType,
              name: media.name,
            ),
          ],
          fileNameOverrides: [media.name],
          sharePositionOrigin: box == null
              ? null
              : box.localToGlobal(Offset.zero) & box.size,
        ),
      );
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('无法分享图片：$error')));
    }
  }

  Future<void> _copyText(BuildContext context) async {
    if (item.text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: item.text));
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('已复制到剪贴板')));
  }

  Future<void> _shareText(BuildContext context) async {
    if (item.text.trim().isEmpty) return;
    final box = context.findRenderObject() as RenderBox?;
    try {
      await SharePlus.instance.share(
        ShareParams(
          text: item.text,
          title: item.role == MessageRole.user ? '分享消息' : '分享 DSH 回复',
          sharePositionOrigin: box == null
              ? null
              : box.localToGlobal(Offset.zero) & box.size,
        ),
      );
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('无法分享：$error')));
    }
  }

  /// 手机端没有桌面 hover 栏，用「更多」按钮提供等价的右键/上下文操作。
  Future<void> _showMessageMenu(BuildContext context) async {
    final palette = DshPalette.of(context);
    final role = item.role == MessageRole.user ? '你' : '助手';
    final clock = formatMessageClock(item.at);
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    clock.isEmpty ? role : '$role · $clock',
                    style: TextStyle(color: palette.textTertiary, fontSize: 12),
                  ),
                  if (item.text.trim().isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      item.text.trim(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: palette.textPrimary,
                        fontSize: 14,
                        height: 1.4,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (item.text.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.copy_outlined),
                title: const Text('复制'),
                onTap: () => Navigator.pop(sheetContext, 'copy'),
              ),
            if (item.text.trim().isNotEmpty)
              ListTile(
                leading: const Icon(Icons.ios_share_outlined),
                title: const Text('分享…'),
                onTap: () => Navigator.pop(sheetContext, 'share'),
              ),
            if (onFeedback != null) ...[
              ListTile(
                leading: Icon(
                  feedback == 'positive'
                      ? Icons.thumb_up
                      : Icons.thumb_up_outlined,
                ),
                title: Text(feedback == 'positive' ? '取消「好的回答」标记' : '好的回答'),
                trailing: feedback == 'positive'
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.pop(sheetContext, 'positive'),
              ),
              ListTile(
                leading: Icon(
                  feedback == 'negative'
                      ? Icons.thumb_down
                      : Icons.thumb_down_outlined,
                ),
                title: Text(feedback == 'negative' ? '取消「有问题的回答」标记' : '有问题的回答'),
                trailing: feedback == 'negative'
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.pop(sheetContext, 'negative'),
              ),
            ],
            if (onFork != null)
              ListTile(
                leading: const Icon(Icons.call_split_outlined),
                title: const Text('从这条回复分叉'),
                subtitle: const Text('继承到此为止的上下文，原会话保持不变'),
                onTap: () => Navigator.pop(sheetContext, 'fork'),
              ),
            if (onAskSideChat != null)
              ListTile(
                leading: const Icon(Icons.forum_outlined),
                title: const Text('在 Side chat 中提问'),
                subtitle: const Text('先选择要引用的内容'),
                onTap: () => Navigator.pop(sheetContext, 'side-chat'),
              ),
            if (onEdit != null)
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: const Text('编辑最近提示'),
                subtitle: const Text('会回滚并重新执行，工作区文件不会自动还原'),
                onTap: () => Navigator.pop(sheetContext, 'edit'),
              ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                '赞踩仅记录在本机；DSH 桌面端的消息反馈需要直连 Host，当前 ACP 通道未提供。',
                style: TextStyle(
                  color: palette.textTertiary,
                  fontSize: 11.5,
                  height: 1.4,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    if (action == null || !context.mounted) return;
    switch (action) {
      case 'copy':
        await _copyText(context);
        break;
      case 'share':
        await _shareText(context);
        break;
      case 'positive':
      case 'negative':
        onFeedback?.call(action);
        break;
      case 'fork':
        onFork?.call();
        break;
      case 'side-chat':
        onAskSideChat?.call();
        break;
      case 'edit':
        onEdit?.call();
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final user = item.role == MessageRole.user;
    final tool = item.role == MessageRole.tool;
    final palette = DshPalette.of(context);
    if (item.role == MessageRole.retry) {
      final retry = (item.meta?['retry'] as num?)?.toInt() ?? 0;
      final maxRetries = (item.meta?['maxRetries'] as num?)?.toInt() ?? 0;
      final delayMs = (item.meta?['delayMs'] as num?)?.toDouble() ?? 0;
      final seconds = delayMs > 0 ? (delayMs / 1000).ceil().clamp(1, 99999) : 0;
      final count = maxRetries > 0 ? ' ($retry/$maxRetries)' : ' ($retry)';
      final suffix = seconds > 0 ? ' · ${seconds}s' : '';
      return Align(
        alignment: Alignment.centerLeft,
        child: Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.wifi_tethering_outlined,
                size: 15,
                color: palette.textTertiary,
              ),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  '已重试模型请求$count$suffix',
                  style: TextStyle(
                    color: palette.textSecondary,
                    fontSize: 12.5,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (item.role == MessageRole.plan) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Material(
              color: palette.bgLayer1,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: palette.border),
              ),
              clipBehavior: Clip.antiAlias,
              child: ExpansionTile(
                initiallyExpanded: true,
                leading: Icon(Icons.checklist_outlined, color: palette.violet),
                title: Text(
                  '计划',
                  style: TextStyle(
                    color: palette.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: _FileReferenceText(
                        item.text,
                        onLink: onLink,
                        style: TextStyle(
                          height: 1.5,
                          color: palette.textPrimary,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    if (item.role == MessageRole.compaction) {
      final status = '${item.meta?['status'] ?? 'in_progress'}';
      final title = switch (status) {
        'completed' => '上下文已压缩',
        'failed' => '上下文压缩失败',
        'cancelled' => '上下文压缩已取消',
        _ => '正在压缩上下文…',
      };
      final error = '${item.meta?['error'] ?? ''}';
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Material(
              color: palette.infoSurface,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: palette.border),
              ),
              clipBehavior: Clip.antiAlias,
              child: ExpansionTile(
                initiallyExpanded: item.text.isNotEmpty || error.isNotEmpty,
                leading: status == 'in_progress'
                    ? SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: palette.accent,
                        ),
                      )
                    : Icon(Icons.compress_outlined, color: palette.accent),
                title: Text(
                  title,
                  style: TextStyle(
                    color: palette.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                children: [
                  if (error.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          error,
                          style: TextStyle(color: palette.error),
                        ),
                      ),
                    ),
                  if (item.text.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                      child: MarkdownBody(
                        onTapLink: onLink,
                        inlineSyntaxes: workspaceFileSyntaxes,
                        data: item.text,
                        selectable: true,
                        styleSheet: dshMarkdownStyle(context),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    if (item.role == MessageRole.notice) {
      final level = '${item.meta?['level'] ?? 'info'}';
      final color = level == 'error'
          ? palette.error
          : level == 'warning'
          ? palette.warning
          : palette.accent;
      return Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: color.withValues(alpha: .10),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: color.withValues(alpha: .45)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.info_outline, color: color),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${item.meta?['title'] ?? 'DSH 通知'}',
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: palette.textPrimary,
                    ),
                  ),
                  if (item.text.isNotEmpty)
                    _FileReferenceText(
                      item.text,
                      onLink: onLink,
                      style: TextStyle(color: palette.textSecondary),
                    ),
                ],
              ),
            ),
          ],
        ),
      );
    }
    if (item.role == MessageRole.subagent) {
      final state = '${asMap(item.meta?['state'])['state'] ?? 'unknown'}';
      final color = state == 'requires_action'
          ? palette.warning
          : state == 'running'
          ? palette.success
          : palette.textTertiary;
      return Align(
        alignment: Alignment.centerLeft,
        child: Container(
          constraints: const BoxConstraints(maxWidth: 760),
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: color.withValues(alpha: .08),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: color.withValues(alpha: .4)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.account_tree_outlined, color: color),
              const SizedBox(width: 10),
              Expanded(
                child: _FileReferenceText(
                  item.text,
                  onLink: onLink,
                  style: TextStyle(color: palette.textPrimary),
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (tool || item.role == MessageRole.system) {
      return Align(
        alignment: Alignment.centerLeft,
        child: Container(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Material(
            color: Colors.transparent,
            child: ExpansionTile(
              dense: true,
              minTileHeight: 36,
              tilePadding: const EdgeInsets.symmetric(horizontal: 2),
              childrenPadding: const EdgeInsets.only(right: 4, bottom: 2),
              shape: const Border(),
              collapsedShape: const Border(),
              backgroundColor: Colors.transparent,
              collapsedBackgroundColor: Colors.transparent,
              title: Row(
                children: [
                  Icon(
                    tool
                        ? _toolCategoryIcon(toolCategory(item))
                        : Icons.blur_on,
                    size: 16,
                    color: palette.textTertiary,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      tool ? displayToolDoneTitle(item) : '已完成分析',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: palette.textSecondary,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
              children: [
                if (tool && (onCancelTool != null || onCancelTerminal != null))
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          if (onCancelTool != null)
                            OutlinedButton.icon(
                              onPressed: onCancelTool,
                              icon: const Icon(Icons.stop_circle_outlined),
                              label: const Text('停止此工具'),
                            ),
                          if (onCancelTerminal != null)
                            for (final terminalId in asList(
                              item.meta?['cancellableTerminalIds'],
                            ).map((id) => '$id').where((id) => id.isNotEmpty))
                              OutlinedButton.icon(
                                onPressed: () =>
                                    onCancelTerminal?.call(terminalId),
                                icon: const Icon(Icons.terminal),
                                label: const Text('停止此进程'),
                              ),
                        ],
                      ),
                    ),
                  ),
                for (final media in item.media)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                    child: Stack(
                      alignment: Alignment.topRight,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: Image.memory(
                            base64Decode(media.data),
                            fit: BoxFit.contain,
                            errorBuilder: (_, _, _) => const SizedBox(
                              height: 72,
                              child: Center(child: Text('截图无法显示')),
                            ),
                          ),
                        ),
                        Builder(
                          builder: (origin) => IconButton.filledTonal(
                            tooltip: '保存或分享工具截图',
                            onPressed: () => _shareImage(origin, media),
                            icon: const Icon(
                              Icons.ios_share_outlined,
                              size: 18,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: tool
                        ? _FileReferenceText(
                            item.text,
                            onLink: onLink,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              height: 1.4,
                              color: palette.textPrimary,
                            ),
                          )
                        : MarkdownBody(
                            onTapLink: onLink,
                            inlineSyntaxes: workspaceFileSyntaxes,
                            data: item.text,
                            selectable: true,
                            styleSheet: dshMarkdownStyle(
                              context,
                              color: palette.textSecondary,
                            ),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    final body = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final media in item.media)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Stack(
              alignment: Alignment.topRight,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Image.memory(
                    base64Decode(media.data),
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => const SizedBox(
                      height: 72,
                      child: Center(child: Text('图片无法显示')),
                    ),
                  ),
                ),
                Builder(
                  builder: (origin) => IconButton.filledTonal(
                    tooltip: '保存或分享聊天图片',
                    onPressed: () => _shareImage(origin, media),
                    icon: const Icon(Icons.ios_share_outlined, size: 18),
                  ),
                ),
              ],
            ),
          ),
        if (item.text.isNotEmpty || item.streaming)
          if (user)
            _FileReferenceText(
              item.text,
              onLink: onLink,
              style: TextStyle(
                color: palette.userBubbleText,
                height: 1.5,
                letterSpacing: 0,
                fontSize: MediaQuery.sizeOf(context).width < 600 ? 16 : 15,
              ),
            )
          else
            DefaultTextStyle.merge(
              style: TextStyle(color: palette.textPrimary),
              child: SelectionArea(
                child: MarkdownBody(
                  onTapLink: onLink,
                  inlineSyntaxes: workspaceFileSyntaxes,
                  data: item.text.isEmpty && item.streaming ? '▌' : item.text,
                  styleSheet: dshMarkdownStyle(
                    context,
                    color: palette.textPrimary,
                  ),
                ),
              ),
            ),
        if (item.streaming)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: LinearProgressIndicator(
              minHeight: 2,
              color: palette.accent,
              backgroundColor: palette.border,
            ),
          ),
      ],
    );

    Widget actionButton(
      IconData icon,
      String tooltip,
      VoidCallback? onPressed, {
      Color? color,
    }) => IconButton(
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 32, minHeight: 30),
      tooltip: tooltip,
      onPressed: onPressed,
      color: color ?? palette.textTertiary,
      icon: Icon(icon, size: 16.5),
    );

    final clock = formatMessageClock(item.at);
    final hasText = item.text.trim().isNotEmpty;
    final showActions = !item.streaming && (hasText || item.media.isNotEmpty);
    final userActions = Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      alignment: WrapAlignment.end,
      children: [
        if (clock.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: Text(
              clock,
              style: TextStyle(color: palette.textTertiary, fontSize: 11.5),
            ),
          ),
        if (hasText) _CopyActionButton(text: item.text),
        if (onEdit != null)
          actionButton(Icons.edit_outlined, '编辑最近已发送提示', onEdit),
        actionButton(
          Icons.more_horiz,
          '更多操作',
          () => unawaited(_showMessageMenu(context)),
        ),
      ],
    );
    final assistantActions = Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      runSpacing: 0,
      spacing: 0,
      children: [
        if (hasText) _CopyActionButton(text: item.text),
        if (onFeedback != null) ...[
          actionButton(
            feedback == 'positive' ? Icons.thumb_up : Icons.thumb_up_outlined,
            feedback == 'positive' ? '取消好的回答标记' : '好的回答',
            () => onFeedback!('positive'),
            color: feedback == 'positive'
                ? palette.accent
                : palette.textTertiary,
          ),
          actionButton(
            feedback == 'negative'
                ? Icons.thumb_down
                : Icons.thumb_down_outlined,
            feedback == 'negative' ? '取消有问题的回答标记' : '有问题的回答',
            () => onFeedback!('negative'),
            color: feedback == 'negative'
                ? palette.accent
                : palette.textTertiary,
          ),
        ],
        actionButton(
          Icons.more_horiz,
          '更多操作',
          () => unawaited(_showMessageMenu(context)),
        ),
        if (clock.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 5),
            child: Text(
              clock,
              style: TextStyle(color: palette.textTertiary, fontSize: 11.5),
            ),
          ),
      ],
    );

    // DSH 桌面端：用户消息是右侧紧凑气泡，assistant 正文直接落在页面背景上，
    // 不再套一整块深色卡片；操作栏位于消息下方，时间与图标对齐桌面端。
    if (!user) {
      return GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTap: () => unawaited(_showMessageMenu(context)),
        child: Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Padding(
              padding: const EdgeInsets.only(left: 2, right: 2, bottom: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [body, if (showActions) assistantActions],
              ),
            ),
          ),
        ),
      );
    }
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onSecondaryTap: () => unawaited(_showMessageMenu(context)),
      child: LayoutBuilder(
        builder: (context, limits) => Align(
          alignment: Alignment.centerRight,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: (limits.maxWidth * .82).clamp(0, 525).toDouble(),
            ),
            child: Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: palette.userBubble,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: body,
                  ),
                  if (showActions)
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: userActions,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ApprovalCard extends StatefulWidget {
  const _ApprovalCard({required this.item, required this.controller});
  final PendingInteraction item;
  final AppController controller;
  @override
  State<_ApprovalCard> createState() => _ApprovalCardState();
}

class _ApprovalCardState extends State<_ApprovalCard> {
  bool remember = false;
  String? submitting;
  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final controller = widget.controller;
    final options = item.options;
    final kinds = {for (final o in options) o['kind']: o};
    final rememberable =
        options.length == 4 &&
        const {
          'allow_once',
          'reject_once',
          'allow_always',
          'reject_always',
        }.every(kinds.containsKey);
    final permissionContext = item.permissionContext;
    final answering = controller.answeringInteractions.contains(item.eventId);
    final palette = DshPalette.of(context);
    final command =
        item.subject['type'] == 'command' &&
        (item.subject['command']?.toString().trim().isNotEmpty ?? false);
    final fullAccess = command && item.title.contains('danger-full-access');
    final choices = rememberable
        ? [
            kinds[remember ? 'allow_always' : 'allow_once']!,
            kinds[remember ? 'reject_always' : 'reject_once']!,
          ]
        : [...options];
    if (choices.length == 2 &&
        choices.first['kind'] == 'reject_once' &&
        choices.last['kind'] == 'allow_once') {
      choices.insert(0, choices.removeLast());
    }
    final cwd = '${item.subject['cwd'] ?? ''}'.trim();
    final secondary = TextStyle(
      fontSize: 14,
      height: 1.45,
      color: palette.textSecondary,
    );
    final code = TextStyle(
      fontFamily: 'monospace',
      fontSize: 13,
      height: 1.5,
      color: palette.textPrimary,
    );
    final commandText = command
        ? item.subject['command'].toString()
        : permissionContext;
    final origin = (controller.deviceId, controller.current?.id);
    void openReference(String _, String? href, String _) {
      if (mounted &&
          origin == (controller.deviceId, controller.current?.id) &&
          identical(controller.interactions[item.eventId], item)) {
        _openDocumentLink(context, controller, href);
      }
    }

    void details() {
      Widget field(String label, String value, {bool mono = false}) => Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(label, style: secondary.copyWith(fontSize: 13)),
            const SizedBox(height: 5),
            SelectableText(
              value,
              style: mono
                  ? code
                  : TextStyle(
                      fontSize: 15,
                      height: 1.5,
                      color: palette.textPrimary,
                    ),
            ),
          ],
        ),
      );
      _showInteractionSheet<void>(
        context,
        (_) => _RequestSheetBody(
          title: '审批详情',
          icon: Icons.terminal_rounded,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              field('命令', commandText, mono: true),
              if (cwd.isNotEmpty) field('工作目录', cwd),
              if (item.description.isNotEmpty)
                field(
                  item.description == 'pwsh' ? '执行工具' : '说明',
                  item.description,
                ),
              field('原始请求', item.title),
            ],
          ),
        ),
      );
    }

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _RequestHeader(
          fullAccess ? '允许在沙箱外运行命令？' : item.title,
          fullAccess
              ? Icons.shield_outlined
              : command
              ? Icons.terminal_rounded
              : item.subject['type'] == 'tool_call'
              ? Icons.edit_note_rounded
              : Icons.lock_outline_rounded,
          warning: fullAccess,
          onDetails: command ? details : null,
        ),
        if (fullAccess)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '此命令将获得完全访问权限',
              style: secondary.copyWith(color: _warningInk(palette)),
            ),
          )
        else if (item.description.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: MarkdownBody(
              data: item.description,
              inlineSyntaxes: workspaceFileSyntaxes,
              onTapLink: openReference,
              selectable: true,
              styleSheet: dshMarkdownStyle(
                context,
                color: palette.textSecondary,
              ).copyWith(p: secondary),
            ),
          ),
        if (permissionContext.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(top: 12),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: palette.brightness == Brightness.light
                  ? palette.bgLayer2
                  : palette.codeBg,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (item.subject['type'] == 'tool_call')
                  _FileReferenceText(
                    commandText,
                    onLink: openReference,
                    style: code,
                  )
                else
                  SelectableText(commandText, style: code),
                if (command && cwd.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 7),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 1),
                          child: Icon(
                            Icons.folder_outlined,
                            semanticLabel: '工作目录',
                            size: 16,
                            color: palette.textTertiary,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: SelectableText(
                            cwd,
                            style: secondary.copyWith(fontSize: 13),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        if (rememberable)
          _RememberChoice(
            value: remember,
            onChanged: answering
                ? null
                : (value) => setState(() => remember = value),
          ),
      ],
    );
    final pair =
        choices.length == 2 &&
        choices.first['kind'] == (remember ? 'allow_always' : 'allow_once') &&
        choices.last['kind'] == (remember ? 'reject_always' : 'reject_once');
    String label(Map<String, dynamic> o) => '${o['name'] ?? o['optionId']}';
    Widget button(Map<String, dynamic> option) {
      final kind = '${option['kind']}';
      final id = '${option['optionId']}';
      final allow = kind.startsWith('allow');
      return _ActionPill(
        label(option),
        primary: kind == 'allow_once',
        icon: !pair
            ? null
            : allow
            ? Icons.check_rounded
            : Icons.close_rounded,
        busy: answering && submitting == id,
        onPressed: answering
            ? null
            : () {
                if (!identical(controller.interactions[item.eventId], item)) {
                  return;
                }
                setState(() => submitting = id);
                controller.answer(item, allow, optionId: id);
              },
      );
    }

    return LayoutBuilder(
      builder: (context, bounds) {
        final scaled = MediaQuery.textScalerOf(context).scale(15);
        final shortLabels = pair && choices.every((o) => label(o).length <= 8);
        final inline =
            shortLabels &&
            !fullAccess &&
            choices.every(
              (o) =>
                  math.max(4, label(o).length) * scaled + 52 <=
                  (bounds.maxWidth - 10) / 2,
            );
        final actions = Padding(
          padding: EdgeInsets.only(top: rememberable ? 4 : 14),
          child: options.isEmpty
              ? Text(
                  '此审批未提供可验证的选项，请回到电脑端处理。',
                  style: TextStyle(color: _warningInk(palette), height: 1.45),
                )
              : answering && submitting == null
              ? const _ActionPill('提交中…', busy: true, onPressed: null)
              : inline
              ? Row(
                  children: [
                    Expanded(child: button(choices.last)),
                    const SizedBox(width: 10),
                    Expanded(child: button(choices.first)),
                  ],
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6,
                  children: choices.map(button).toList(),
                ),
        );
        // Keep long commands scrollable without moving the decision buttons.
        if (!shortLabels ||
            bounds.maxHeight < 240 ||
            bounds.maxWidth < 232 ||
            scaled > 27) {
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [body, actions],
            ),
          );
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: Scrollbar(
                child: SingleChildScrollView(primary: false, child: body),
              ),
            ),
            actions,
          ],
        );
      },
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();
  @override
  Widget build(BuildContext context) => const Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.chat_bubble_outline, size: 52),
        SizedBox(height: 16),
        Text('选择一个 DSH 会话继续工作'),
      ],
    ),
  );
}
