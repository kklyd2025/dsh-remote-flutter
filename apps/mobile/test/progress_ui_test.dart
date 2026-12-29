import 'dart:async';
import 'dart:convert';
import 'dart:ui' show PointerDeviceKind;

import 'package:dsh_remote/app_controller.dart';
import 'package:dsh_remote/dsh_theme.dart';
import 'package:dsh_remote/main.dart';
import 'package:dsh_remote/models.dart';
import 'package:dsh_remote/remote_gateway.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';

class _QuietGateway extends RemoteGateway {
  final _events = StreamController<Map<String, dynamic>>.broadcast();

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  bool get connected => true;

  @override
  Future<dynamic> command(
    String action, [
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async => <String, dynamic>{};

  Future<void> closeFake() => _events.close();
}

class _WorkspaceGateway extends _QuietGateway {
  final creates = <Map<String, dynamic>>[];
  final catalog = [
    {'id': 'a', 'title': '主工程', 'path': '/first/demo'},
    {'id': 'b', 'title': '空工作区', 'path': '/second/demo'},
    {'id': 'offline', 'title': '离线目录', 'path': '/offline', 'available': false},
    for (var i = 0; i < 6; i++)
      {'id': 'w$i', 'title': '目录$i', 'path': '/empty/$i'},
  ];
  @override
  Future<dynamic> command(
    String action, [
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    if (action == 'session.list') {
      return {
        'workspaces': catalog,
        'items': [
          {'id': 's', 'title': '原会话', 'cwd': '/first/demo', 'workspaceId': 'a'},
          {'id': 'old', 'title': '旧归档', 'cwd': '/first/demo', 'archived': true},
        ],
      };
    }
    if (action == 'session.create') {
      creates.add(payload);
      return {'sessionId': 'new', 'cwd': '/second/demo'};
    }
    if (action == 'session.follow') return {'transport': 'dsh-desktop'};
    return <String, dynamic>{};
  }
}

class _PhotoPicker extends ImagePicker {
  final selected = Completer<List<XFile>>();

  @override
  Future<List<XFile>> pickMultiImage({
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    int? limit,
    bool requestFullMetadata = true,
  }) {
    expect(requestFullMetadata, isFalse);
    return selected.future;
  }
}

const _testComputer = Pairing(
  deviceId: 'test',
  name: '旧别名',
  hostname: 'WORKSTATION',
  platform: 'desktop',
  relayHttp: '',
  relayUrl: '',
  token: '',
);

SessionSummary _recent(
  String id,
  int days, {
  bool archived = false,
  String origin = 'user',
}) {
  final date = DateTime.now();
  return SessionSummary(
    id: id,
    title: id,
    cwd: '/workspace',
    running: false,
    pinned: false,
    archived: archived,
    origin: origin,
    updatedAt: DateTime(
      date.year,
      date.month,
      date.day - days,
      9,
    ).millisecondsSinceEpoch,
  );
}

void main() {
  testWidgets('最近会话按本地日期分组，折叠保留其他组，隐藏归档和子任务', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 760);
    addTearDown(tester.view.reset);
    final gateway = _QuietGateway();
    final c = AppController(gateway: gateway)
      ..active = _testComputer
      ..sessions = [
        _recent('前天记录', 2),
        _recent('本日记录', 0),
        _recent('前日记录', 1),
        _recent('归档内容', 0, archived: true),
        _recent('子任务内容', 0, origin: 'subagent'),
      ];
    addTearDown(() async {
      c.dispose();
      await gateway.closeFake();
    });
    await tester.pumpWidget(MaterialApp(home: HomePage(c)));
    await tester.pumpAndSettle();
    expect(find.text('WORKSTATION'), findsOneWidget);
    expect(find.text('旧别名'), findsNothing);
    expect(find.text('归档内容'), findsNothing);
    expect(find.text('子任务内容'), findsNothing);
    expect(find.text('昨天'), findsOneWidget);
    expect(find.text('过去 7 天'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('本日记录')).dy,
      lessThan(tester.getTopLeft(find.text('前天记录')).dy),
    );
    await tester.tap(find.text('今天'));
    await tester.pumpAndSettle();
    expect(find.text('本日记录'), findsNothing);
    expect(find.text('前日记录'), findsOneWidget);
    await tester.tap(find.text('今天'));
    await tester.pumpAndSettle();
    expect(find.text('本日记录'), findsOneWidget);
    await tester.tap(find.text('WORKSTATION'));
    await tester.pumpAndSettle();
    expect(
      tester.state<ScaffoldState>(find.byType(Scaffold).first).isDrawerOpen,
      isTrue,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('浮动输入框聚焦时连续展开，失焦保留草稿和光标，清空后收回', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.reset);
    final gateway = _QuietGateway();
    final c = AppController(gateway: gateway)
      ..active = _testComputer
      ..current = _recent('示例', 0);
    addTearDown(() async {
      c.dispose();
      await gateway.closeFake();
    });
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ChatView(c))));
    final panel = find.byKey(const ValueKey('composer-surface'));
    final input = find.byType(TextField);
    double height() => tester.getSize(panel).height;
    final collapsed = height();
    final field = tester.widget<TextField>(input);
    expect(collapsed, lessThan(60));
    expect(field.decoration?.hintText, '在 WORKSTATION 上工作');
    await tester.tap(input);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 65));
    final middle = height();
    await tester.pumpAndSettle();
    expect(middle, greaterThan(collapsed));
    expect(middle, lessThan(height()));
    final expanded = height();
    expect(expanded, greaterThan(85));
    expect(
      identical(field.focusNode, tester.widget<TextField>(input).focusNode),
      isTrue,
    );
    await tester.enterText(input, '草稿');
    field.focusNode!.unfocus();
    await tester.pumpAndSettle();
    expect(height(), expanded);
    expect(field.controller!.text, '草稿');
    field.controller!.clear();
    await tester.pumpAndSettle();
    expect(height(), collapsed);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('多选照片延迟返回时只进入原会话，窄屏键盘上方可预览、单独移除', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.reset);
    final gateway = _QuietGateway();
    final c = AppController(gateway: gateway)
      ..active = _testComputer
      ..current = _recent('会话甲', 0);
    addTearDown(() async {
      c.dispose();
      await gateway.closeFake();
    });
    final picker = _PhotoPicker();
    Future<void> render() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatView(c, imagePicker: picker)),
        ),
      );
      await tester.pumpAndSettle();
    }

    await render();
    await tester.enterText(find.byType(TextField), '甲的文字');
    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('附件与命令'));
    await tester.pumpAndSettle();
    final card = tester.getRect(find.byKey(const ValueKey('composer-actions')));
    final composer = tester.getRect(
      find.byKey(const ValueKey('composer-surface')),
    );
    expect(card.left, closeTo(composer.left, .1));
    expect(card.right, lessThanOrEqualTo(composer.right + .1));
    expect(tester.getBottomLeft(find.text('照片')).dy, lessThan(360));
    await tester.tap(find.text('照片'));
    await tester.pumpAndSettle();
    c.current = _recent('会话乙', 0);
    await render();
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
    );
    picker.selected.complete([
      for (final name in ['a.png', 'b.png'])
        XFile.fromData(
          png,
          path: name,
          mimeType: 'image/png',
          length: png.length,
        ),
    ]);
    await tester.pumpAndSettle();
    expect(find.byTooltip('移除 a.png'), findsNothing);
    expect(find.text('甲的文字'), findsNothing);
    c.current = _recent('会话甲', 0);
    await render();
    expect(find.text('甲的文字'), findsOneWidget);
    expect(find.byType(Image), findsNWidgets(2));
    await tester.tap(find.byTooltip('移除 a.png'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('移除 b.png'), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
    await tester.tap(find.byTooltip('移除 b.png'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('竖屏新建选中当前工作区，搜索空工作区，仅向 DSH 传 ID，索引延迟时仍保留归属', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 720);
    addTearDown(tester.view.reset);
    final gateway = _WorkspaceGateway();
    final c = AppController(gateway: gateway);
    await c.refreshSessions();
    c.current = c.sessions.first;
    c.sessionFilter = '旧归档';
    await tester.pumpWidget(MaterialApp(home: HomePage(c)));
    await tester.tap(find.byTooltip('新建会话').first);
    await tester.pumpAndSettle();
    expect(find.text('选择工作区'), findsOneWidget);
    expect(find.text('目录不可用'), findsOneWidget);
    expect(
      tester.widget<ListTile>(find.widgetWithText(ListTile, '离线目录')).enabled,
      isFalse,
    );
    expect(
      tester.widget<ListTile>(find.widgetWithText(ListTile, '主工程')).selected,
      isTrue,
    );
    await tester.enterText(find.widgetWithText(TextField, '搜索工作区'), '空工');
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '创建'))
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('空工作区'));
    await tester.pumpAndSettle();
    expect(gateway.creates, isEmpty);
    await tester.tap(find.widgetWithText(FilledButton, '创建'));
    await tester.pumpAndSettle();
    expect(gateway.creates, [
      {'workspaceId': 'b', 'desktop': true},
    ]);
    expect(c.current?.workspaceId, 'b');
    expect(c.current?.cwd, '/second/demo');
    expect(c.sessionFilter, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    await gateway.closeFake();
  });

  testWidgets('侧栏按整行展开，悬停才显示数量和新建，空工作区触摸后也能新建', (tester) async {
    final gateway = _WorkspaceGateway();
    final c = AppController(gateway: gateway);
    await c.refreshSessions();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: c,
            builder: (_, _) => SessionDrawer(controller: c, embedded: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('主工程'), findsOneWidget);
    expect(find.text('空工作区'), findsOneWidget);
    expect(find.byTooltip('在「离线目录」中新建会话'), findsNothing);
    expect(find.textContaining('归档'), findsNothing);
    expect(find.byIcon(Icons.archive_outlined), findsNothing);
    expect(find.text('未分配工作区'), findsNothing);
    expect(find.byIcon(Icons.chevron_right_rounded), findsNothing);
    expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
    expect(find.text('1'), findsNothing);
    expect(find.byIcon(Icons.edit_square), findsNothing);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(find.text('主工程')));
    await tester.pumpAndSettle();
    expect(find.text('1'), findsOneWidget);
    expect(find.byTooltip('在「主工程」中新建会话'), findsOneWidget);
    expect(find.byIcon(Icons.edit_square), findsOneWidget);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    expect(find.text('1'), findsNothing);
    expect(find.byIcon(Icons.edit_square), findsNothing);
    await mouse.removePointer();
    final row = find.byKey(const ValueKey('workspace-a'));
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.text('原会话'), findsOneWidget);
    expect(find.text('1'), findsOneWidget);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.text('原会话'), findsNothing);
    expect(find.text('1'), findsNothing);
    expect(gateway.creates, isEmpty);
    await tester.tap(find.text('空工作区'));
    await tester.pumpAndSettle();
    expect(find.text('0'), findsOneWidget);
    await tester.tap(find.byTooltip('在「空工作区」中新建会话'));
    await tester.pumpAndSettle();
    expect(gateway.creates, [
      {'workspaceId': 'b', 'desktop': true},
    ]);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    await gateway.closeFake();
  });

  testWidgets('从设置管理已归档会话，筛选与侧栏、键盘切换互不影响', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 800);
    addTearDown(tester.view.reset);
    final gateway = _WorkspaceGateway();
    final c = AppController(gateway: gateway);
    await c.refreshSessions();
    c.setSessionFilter('原会话');
    await tester.pumpWidget(MaterialApp(home: HomePage(c)));
    await tester.tap(find.byTooltip('会话与工作区'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('已归档会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('已归档会话'));
    await tester.pumpAndSettle();
    expect(find.text('未分配工作区'), findsOneWidget);
    expect(find.text('旧归档'), findsOneWidget);
    expect(find.text('原会话'), findsNothing);
    await tester.enterText(find.widgetWithText(TextField, '搜索已归档会话'), '不存在');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的会话'), findsOneWidget);
    expect(c.sessionFilter, '原会话');
    expect(c.visibleSessions.single.title, '原会话');
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('会话操作'));
    await tester.pumpAndSettle();
    expect(find.text('移出归档'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    await gateway.closeFake();
  });

  test('重复点击、已移除工作区和空注册表都不会误建到默认目录', () async {
    final gateway = _WorkspaceGateway();
    final c = AppController(gateway: gateway);
    await c.refreshSessions();
    final dest = c.workspaces['b']!;
    await c.createSession(workspace: c.workspaces['offline']);
    expect(gateway.creates, isEmpty);
    await Future.wait([
      c.createSession(workspace: dest),
      c.createSession(workspace: dest),
    ]);
    gateway.catalog.clear();
    await c.refreshSessions();
    await c.createSession(workspace: dest);
    await c.createSession();
    expect(gateway.creates, [
      {'workspaceId': 'b', 'desktop': true},
    ]);
    c.dispose();
    await gateway.closeFake();
  });

  testWidgets('运行图标从折叠组移入会话行，任务结束后停止动画', (tester) async {
    final gateway = _WorkspaceGateway();
    final c = AppController(gateway: gateway);
    await c.refreshSessions();
    final item = c.sessions.first;
    c.sessions = [item.copyWith(running: true)];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: c,
            builder: (_, _) => SessionDrawer(controller: c, embedded: true),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(find.byTooltip('1 运行中'), findsOneWidget);
    expect(find.textContaining('运行中'), findsNothing);
    expect(find.byIcon(Icons.chat_bubble_outline_rounded), findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.tap(find.text('主工程'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byTooltip('1 运行中'), findsNothing);
    expect(find.byTooltip('运行中'), findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isTrue);
    c.sessions = [item];
    c.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byTooltip('运行中'), findsNothing);
    expect(tester.binding.hasScheduledFrame, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    await gateway.closeFake();
  });

  testWidgets('工作区按完整路径分组，折叠提示待处理，实时状态随会话切换', (tester) async {
    tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
        FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(
      tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue,
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 900);
    addTearDown(tester.view.reset);
    final gateway = _QuietGateway();
    SessionSummary row(String id, String cwd, {bool running = false}) =>
        SessionSummary(
          id: id,
          title: '会话 $id',
          cwd: cwd,
          running: running,
          pinned: false,
          archived: false,
        );
    final c = AppController(gateway: gateway)
      ..sessions = [
        row('0', r'D:\Demo\sample', running: true),
        for (int i = 1; i <= 8; i++) row('$i', 'd:/demo/SAMPLE/'),
        row('9', '/other/demo'),
      ]
      ..activities = [
        {'sessionId': '0', 'status': 'running'},
        {'sessionId': '1', 'status': 'waiting_approval'},
        {'sessionId': '2', 'status': 'waiting_approval', 'pendingQuestions': 1},
        {'sessionId': '8', 'status': 'queued'},
      ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: c,
            builder: (_, _) => SessionDrawer(controller: c, embedded: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('sample'), findsOneWidget);
    expect(find.text('demo'), findsOneWidget);
    expect(find.byIcon(Icons.chat_bubble_outline), findsNothing);
    expect(find.text('会话 6'), findsNothing);
    expect(find.text('会话 8'), findsOneWidget);
    expect(find.text('运行中'), findsNothing);
    expect(find.byTooltip('运行中'), findsOneWidget);
    expect(find.byTooltip('等待审批'), findsOneWidget);
    expect(find.byTooltip('等待回答'), findsOneWidget);
    expect(find.byTooltip('已排队'), findsOneWidget);
    await tester.tap(find.text('再显示 3 个会话'));
    await tester.pumpAndSettle();
    expect(find.text('会话 6'), findsOneWidget);
    await tester.tap(find.text('sample'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('2 待处理'), findsOneWidget);
    expect(find.text('会话 0'), findsNothing);
    await tester.enterText(find.widgetWithText(TextField, '搜索会话'), '6');
    await tester.pumpAndSettle();
    expect(find.text('会话 6'), findsOneWidget);
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('sample'));
    await tester.pumpAndSettle();
    c.current = c.sessions.last;
    c.turnRunning = true;
    c.notifyListeners();
    await tester.pump();
    expect(find.byTooltip('运行中'), findsNWidgets(2));
    gateway._events.add({
      'type': 'sessions.running',
      'items': [
        {'id': '0', 'running': false},
      ],
    });
    await tester.pumpAndSettle();
    expect(find.byTooltip('运行中'), findsOneWidget);
    expect(c.sessions.first.running, isFalse);
    c.interactions['question'] = const PendingInteraction(
      eventId: 'question',
      event: 'elicitation/request',
      request: {},
    );
    c.notifyListeners();
    await tester.pump();
    expect(find.byTooltip('等待回答'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    c.dispose();
    await gateway.closeFake();
  });

  testWidgets('关闭会话抽屉后清除筛选，重开时搜索框和会话总数一致', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 720);
    addTearDown(tester.view.reset);
    final gateway = _QuietGateway();
    final controller = AppController(gateway: gateway)
      ..sessions = List.generate(
        103,
        (i) => SessionSummary(
          id: 's$i',
          title: i < 2 ? '匹配项目 $i' : '普通会话 $i',
          cwd: 'work',
          running: false,
          pinned: false,
          archived: false,
        ),
      );
    await tester.pumpWidget(
      MaterialApp(
        home: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => HomePage(controller),
        ),
      ),
    );
    Future<void> open() async {
      tester.state<ScaffoldState>(find.byType(Scaffold).first).openDrawer();
      await tester.pumpAndSettle();
    }

    await open();
    final field = find.widgetWithText(TextField, '搜索会话');
    await tester.enterText(field, '匹配项目');
    await tester.pumpAndSettle();
    expect(find.text('2 / 103 个会话'), findsOneWidget);
    expect(find.text('普通会话 2'), findsNothing);
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pumpAndSettle();
    expect(find.text('普通会话 2'), findsOneWidget);
    await tester.enterText(field, '匹配项目');
    await tester.pumpAndSettle();
    await tester.tap(find.text('匹配项目 0'));
    await tester.pumpAndSettle();
    await open();
    expect(controller.sessionFilter, isEmpty);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(find.text('103 个会话'), findsNothing);
    expect(find.byTooltip('103 个会话'), findsOneWidget);
    expect(find.text('普通会话 2'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.closeFake();
  });

  testWidgets('竖屏工作区菜单主操作一屏可见，零计数隐藏，大字可滚动', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.reset);
    final gateway = _QuietGateway();
    final controller = AppController(gateway: gateway)
      ..current = const SessionSummary(
        id: 'a',
        title: '会话',
        cwd: 'work',
        running: false,
        pinned: false,
        archived: false,
      )
      ..nativeGoals = true
      ..goal = {
        'status': 'active',
        'activation': 'disarmed',
        'objective': '检查界面',
      }
      ..bridgeInfo = BridgeInfo.fromJson({
        'capabilities': {'fork': true, 'desktop': true},
      });
    await tester.pumpWidget(MaterialApp(home: HomePage(controller)));
    await tester.tap(find.byTooltip('会话与工作区'));
    await tester.pumpAndSettle();
    for (final name in [
      '对话',
      '文件',
      '变更',
      '任务',
      '分叉会话',
      '新建侧聊',
      '持续目标',
      '新建桌面会话',
      '隔离工作树',
      '刷新会话',
      '设置',
    ]) {
      expect(find.text(name).hitTestable(), findsOneWidget, reason: name);
    }
    expect(find.text('0'), findsNothing);
    expect(find.text('待继续'), findsOneWidget);
    expect(find.text('进行中'), findsNothing);
    await tester.tap(find.text('文件'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
    tester.view.physicalSize = const Size(320, 540);
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.tap(find.byTooltip('会话与工作区'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('设置').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.closeFake();
  });

  testWidgets('刷新状态复用历史回复，流式正文变化时更新对应行', (tester) async {
    final gateway = _QuietGateway();
    final controller = AppController(gateway: gateway)
      ..current = const SessionSummary(
        id: 'a',
        title: '会话',
        cwd: 'work',
        running: false,
        pinned: false,
        archived: false,
      )
      ..messages = const [
        ChatItem(id: 'a1', role: MessageRole.assistant, text: '历史回复'),
        ChatItem(id: 'a2', role: MessageRole.assistant, text: '当前回复'),
      ];
    Future<void> render() async {
      await tester.pumpWidget(MaterialApp(home: HomePage(controller)));
      await tester.pump();
    }

    await render();
    final before = tester
        .widgetList<SelectionArea>(find.byType(SelectionArea))
        .toList();
    expect(before, hasLength(2));
    controller.messages = [
      controller.messages.first,
      const ChatItem(id: 'a2', role: MessageRole.assistant, text: '当前回复更新'),
    ];
    await render();
    final after = tester
        .widgetList<SelectionArea>(find.byType(SelectionArea))
        .toList();
    expect(after.first, same(before.first));
    expect(after.last, isNot(same(before.last)));
    expect(find.text('当前回复更新', findRichText: true), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.closeFake();
  });

  testWidgets('窄屏聊天保持输入宽度、草稿隔离和历史阅读位置', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.reset);
    final gateway = _QuietGateway();
    final controller = AppController(gateway: gateway);
    SessionSummary session(String id) => SessionSummary(
      id: id,
      title: '很长的标题用来验证手机端不会挤掉操作按钮 $id',
      cwd: 'work',
      running: true,
      pinned: false,
      archived: false,
    );
    controller
      ..current = session('a')
      ..turnRunning = true
      ..sessionConfigOptions = [
        {'id': 'model', 'name': '模型', 'currentValue': 'DeepSeek'},
        {'id': 'speed', 'name': '速度', 'currentValue': '快速'},
      ]
      ..messages = List.generate(
        40,
        (n) =>
            ChatItem(id: 'm$n', role: MessageRole.assistant, text: '历史消息 $n'),
      );
    Future<void> render() async {
      await tester.pumpWidget(MaterialApp(home: HomePage(controller)));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      expect(tester.takeException(), isNull);
    }

    await render();
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.text('跟进'), findsOneWidget);
    expect(find.byKey(const ValueKey('stop-square')), findsOneWidget);
    await tester.tap(find.byType(TextField));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(TextField)).width, greaterThan(260));
    expect(find.byTooltip('停止任务'), findsOneWidget);
    expect(find.byTooltip('会话与工作区'), findsOneWidget);
    final list = find.byType(ListView).first;
    final drag = await tester.startGesture(tester.getCenter(list));
    await drag.moveBy(const Offset(0, 22));
    await drag.moveBy(const Offset(0, 10));
    await tester.pump();
    expect(find.byTooltip('回到最新消息'), findsNothing);
    await drag.up();
    await tester.pumpAndSettle();
    await tester.drag(list, const Offset(0, 350));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byTooltip('回到最新消息'), findsOneWidget);
    final dots = find.byKey(const ValueKey('scroll-working-dots'));
    expect(dots, findsOneWidget);
    final target = tester.getCenter(dots);
    expect(target.dx, closeTo(160, .5));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(target);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(dots, findsNothing);
    expect(find.byIcon(Icons.arrow_downward_rounded), findsOneWidget);
    await mouse.removePointer();
    await tester.pump();
    expect(dots, findsOneWidget);
    controller.messages = [
      ...controller.messages,
      const ChatItem(id: 'tail', role: MessageRole.assistant, text: '新增回复'),
    ];
    await render();
    expect(find.byTooltip('回到最新消息'), findsOneWidget);
    await tester.tap(find.byTooltip('回到最新消息'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('回到最新消息'), findsNothing);
    await tester.enterText(find.byType(TextField), '会话 A 草稿');
    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    controller.current = session('b');
    await render();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );
    controller.current = session('a');
    await render();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '会话 A 草稿',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.closeFake();
  });

  testWidgets('只读运行会话显示 DSH 进度、重试行、用量详情和消息操作菜单', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(430, 900);
    addTearDown(tester.view.reset);
    final gateway = _QuietGateway();
    final controller = AppController(gateway: gateway);
    final now = DateTime.now();
    final at = DateTime(
      now.year,
      now.month,
      now.day,
      16,
      41,
    ).millisecondsSinceEpoch;
    controller
      ..current = const SessionSummary(
        id: 'session-active',
        title: '运行中的会话',
        cwd: r'D:\demo\sample',
        running: true,
        pinned: false,
        archived: false,
      )
      ..sessionReadOnly = true
      ..sessionReadOnlyReason = 'session-busy'
      ..turnRunning = true
      ..turnStartedAt = now.millisecondsSinceEpoch - 45000
      ..nativeState = {
        'running': true,
        'turnStartedAt': now.millisecondsSinceEpoch - 45000,
        'turns': 1,
        'steps': 2,
        'turnSteps': 2,
        'turnTokens': 56800000,
        'turnOutputTokens': 17600,
        'retries': 2,
        'usage': {
          'inputTokens': 1234,
          'outputTokens': 567,
          'totalTokens': 567890,
          'cacheReadTokens': 560000,
        },
        'provider': 'opencode',
        'model': 'deepseek-v4.1-flash',
        'contextWindow': 1000000,
        'cacheHitPercent': 98,
        'contextRemainingPercent': 43,
      }
      ..messages = [
        ChatItem(id: 'u1', role: MessageRole.user, text: '继续，把问题修完', at: at),
        ChatItem(
          id: 'a1',
          role: MessageRole.assistant,
          text: '我先检查一下当前状态。',
          at: now.millisecondsSinceEpoch - 40000,
        ),
        ChatItem(
          id: 'r1',
          role: MessageRole.retry,
          text: '',
          meta: const {'retry': 2, 'maxRetries': 5, 'delayMs': 600},
          at: now.millisecondsSinceEpoch - 30000,
        ),
        ChatItem(
          id: 's1',
          role: MessageRole.system,
          text: '先看日志再改代码。',
          at: now.millisecondsSinceEpoch - 20000,
        ),
        ChatItem(
          id: 't1',
          role: MessageRole.tool,
          text: 'pwsh\n状态：completed\nnpm test',
          meta: const {
            'name': 'pwsh',
            'kind': 'execute',
            'toolCallId': 'call-1',
          },
          at: now.millisecondsSinceEpoch - 10000,
        ),
      ];

    await tester.pumpWidget(
      MaterialApp(
        theme: buildDshTheme(Brightness.dark),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => ChatView(controller),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('只读 · 暂时无法获取写入权限'), findsOneWidget);
    controller.sessionReadOnlyReason = 'session-provider-missing';
    controller.notifyListeners();
    await tester.pump();
    expect(find.text('只读 · 未加载模型服务商'), findsOneWidget);
    expect(find.textContaining('桌面端仍占用'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    expect(find.byTooltip('停止任务'), findsNothing);
    expect(find.text('重试'), findsOneWidget);
    expect(find.textContaining('深度求索中，用时'), findsOneWidget);
    expect(find.text('已重试模型请求 (2/5) · 1s'), findsOneWidget);
    expect(find.text('16:41'), findsOneWidget);
    // DSH 的当前步骤默认平铺：组标题带「正在思考下一步」，并展开分析/工具行。
    expect(find.textContaining('正在思考下一步'), findsOneWidget);
    expect(find.text('执行了命令'), findsOneWidget);
    expect(find.text('已完成分析'), findsOneWidget);

    expect(find.text('1 轮 2 步'), findsNothing);
    expect(find.text('用量 56.8M tok'), findsNothing);
    expect(find.text('缓存命中 98%'), findsNothing);
    expect(find.text('上下文剩余 43%'), findsNothing);
    expect(find.byTooltip('分享…'), findsNothing);

    // 「更多」等价于桌面端右键操作：复制、分享、赞踩、Side chat 等。
    await tester.tap(find.byTooltip('更多操作').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('复制'), findsWidgets);
    expect(find.text('分享…'), findsWidgets);
    expect(find.text('好的回答'), findsWidgets);
    expect(find.text('有问题的回答'), findsWidgets);
    await tester.tap(find.text('好的回答').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('已标记为好的回答'), findsOneWidget);
    expect(find.byTooltip('取消好的回答标记'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Wait for the transient feedback snackbar to clear the action row.
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byTooltip('会话用量'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('会话用量'), findsOneWidget);
    expect(find.text('opencode / deepseek-v4.1-flash'), findsOneWidget);
    expect(find.text('56,800,000 tok'), findsOneWidget);
    expect(find.textContaining('窗口 1.0M tok · 剩余 43%'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await gateway.closeFake();
  });
}
