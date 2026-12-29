part of 'main.dart';

/// A closed transport. The demo never inherits the paired controller or a token.
class _DemoTransport implements RemoteGateway {
  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();
  @override
  bool get connected => false;
  @override
  bool get encrypted => false;
  @override
  Future<void> close() async {}
  @override
  Never noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('离线演示不连接电脑');
}

class _DemoController extends AppController {
  _DemoController() : super(gateway: _DemoTransport()) {
    workspaces = const {
      'field': DesktopWorkspace('field', '山野手记', '/Samples/FieldNotes'),
      'atlas': DesktopWorkspace('atlas', '路线地图', '/Samples/Atlas'),
      'studio': DesktopWorkspace('studio', '影像工作室', '/Samples/Studio'),
    };
    hasWorkspaceCatalog = hasSessionList = true;
    _seed(
      'field',
      '修复离线收藏重复',
      '没有信号时连点两次收藏，恢复网络后出现了两条一样的记录。帮我修一下。',
      '找到了。重连时，同一个地点会提交两次。\n\n我在 **收藏队列** 里用地点 ID 合并了重复请求，并补了一条断网重试测试。\n\n**本次变更**\n\n- `favorites.dart` 保存前检查地点 ID\n- `favorites_test.dart` 模拟连续点击\n\n可以先在「变更」里核对代码，再决定是否运行测试。',
    );
    _seed(
      'field',
      '整理六月的徒步记录',
      '把路线按难度分组。',
      '已按爬升和距离分为轻松、进阶和挑战三组。可以在文件里查看示例路线。',
    );
    _seed(
      'field',
      '优化照片列表加载速度',
      '首屏有点慢，先看一下原因。',
      '首屏同时加载了原图和缩略图。建议先载入缩略图，打开照片时再请求原图。',
    );
    _seed('atlas', '检查轨迹导入边界', '检查空轨迹。', '空文件会返回提示，原有路线保持不变。');
    _seed('atlas', '补全地图深色主题', '提高夜间路线的对比度。', '夜间地图使用深蓝底，路线改为亮青色。');
    _seed('studio', '导出相册封面', '导出一套横竖版封面。', '已准备两种比例的封面布局。');
    _seed('studio', '校对发布说明', '整理这次的更新。', '本次优化了离线收藏和照片预览。');
    _requests[sessions.first.id] = _request(sessions.first.id);
    _select(sessions.first);
  }

  final _history = <String, List<ChatItem>>{};
  final _requests = <String, PendingInteraction>{};
  final _pending = <String, Timer>{};
  int _sequence = 0;
  int tab = 0;
  @override
  String get deviceLabel => '演示电脑';
  @override
  String get deviceId => 'offline-sample';

  ChatItem _line(MessageRole role, String text) =>
      ChatItem(id: 'line-${_sequence++}', role: role, text: text);
  void _seed(String workspace, String title, String question, String answer) {
    final id = 'sample-${_sequence++}';
    _history[id] = [
      _line(MessageRole.user, question),
      _line(MessageRole.assistant, answer),
    ];
    sessions = [
      ...sessions,
      SessionSummary(
        id: id,
        title: title,
        cwd: workspaces[workspace]!.path,
        workspaceId: workspace,
        running: false,
        pinned: sessions.isEmpty,
        archived: false,
        updatedAt: DateTime.now()
            .subtract(Duration(hours: sessions.length * 10))
            .millisecondsSinceEpoch,
      ),
    ];
  }

  PendingInteraction _request(String id) => PendingInteraction(
    eventId: 'check-$id',
    event: 'approval/request',
    request: {
      'title': '允许运行收藏测试？',
      'reason': '仅模拟测试结果，不会在电脑上执行命令。',
      'subject': {
        'type': 'command',
        'command': 'dart test test/favorites_test.dart',
        'cwd': workspaces['field']!.path,
      },
      'options': [
        {'kind': 'allow_once', 'optionId': 'yes', 'name': '允许一次'},
        {'kind': 'reject_once', 'optionId': 'no', 'name': '拒绝'},
      ],
    },
  );

  void _sync() {
    final id = current!.id;
    messages = List.of(_history[id]!);
    turnRunning = _pending.containsKey(id);
    interactions.clear();
    final request = _requests[id];
    if (request != null) interactions[request.eventId] = request;
    activities = [
      for (final s in sessions)
        if (!s.archived)
          {
            'sessionId': s.id,
            'title': s.title,
            'status': _requests.containsKey(s.id)
                ? 'waiting_approval'
                : _pending.containsKey(s.id)
                ? 'running'
                : 'complete',
            'pendingApprovals': _requests.containsKey(s.id) ? 1 : 0,
          },
    ];
    notifyListeners();
  }

  void _select(SessionSummary s) {
    current = s;
    tab = 0;
    preview = null;
    diffPath = '';
    diffText = '';
    _list('.');
    changes = [
      for (final path in _diffs.keys) ChangedFile(status: 'M', path: path),
    ];
    _sync();
  }

  @override
  Future<void> openSession(SessionSummary session) async => _select(session);
  @override
  Future<void> refreshSessions({String? expectedDeviceId}) async => _sync();
  @override
  Future<void> loadActivities({
    String? expectedDeviceId,
    bool silent = false,
  }) async => _sync();
  @override
  Future<void> createSession({
    bool desktop = false,
    DesktopWorkspace? workspace,
  }) async {
    _seed(
      workspace?.id ?? current!.workspaceId,
      '新会话',
      '从哪里开始？',
      '输入一条指令试试。演示仅使用本地预设回复。',
    );
    _select(sessions.last);
  }

  @override
  Future<void> updateSessionMeta(
    SessionSummary session, {
    bool? pinned,
    bool? archived,
    String? title,
  }) async {
    final next = session.copyWith(
      title: title,
      pinned: pinned,
      archived: archived,
    );
    sessions = [for (final s in sessions) s.id == session.id ? next : s];
    if (current!.id == session.id) current = next;
    _sync();
  }

  @override
  Future<void> closeSession(SessionSummary session) async {
    _pending.remove(session.id)?.cancel();
    _requests.remove(session.id);
    _sync();
  }

  void _respond(String id, String result) {
    _pending.remove(id)?.cancel();
    _pending[id] = Timer(const Duration(milliseconds: 1500), () {
      _pending.remove(id);
      _history[id]!.add(_line(MessageRole.assistant, result));
      _sync();
    });
    _sync();
  }

  @override
  Future<void> answer(
    PendingInteraction item,
    bool allow, {
    String? optionId,
  }) async {
    final id = current!.id;
    if (!identical(_requests[id], item)) return;
    _requests.remove(id);
    _history[id]!.add(_line(MessageRole.user, allow ? '允许一次' : '拒绝'));
    if (allow) {
      _respond(id, '**模拟测试完成 · 3 项通过**\n\n离线连点、重连同步、重复请求三项检查都通过了。相同地点只保留一条收藏。');
    } else {
      _history[id]!.add(
        _line(MessageRole.assistant, '已拒绝这次操作。你仍可查看代码变更，或点输入框左侧的盾牌重新体验审批。'),
      );
      _sync();
    }
  }

  void requestAgain() {
    final first = sessions.first;
    _requests[first.id] = _request(first.id);
    _select(first);
  }

  @override
  Future<void> sendPrompt(
    String text, {
    String mode = 'queue',
    List<Map<String, dynamic>> attachments = const [],
    VoidCallback? onRejected,
  }) async {
    if (text.trim().isEmpty) return;
    final id = current!.id;
    _history[id]!.add(_line(MessageRole.user, text.trim()));
    tab = 0;
    if (_requests.containsKey(id)) {
      _history[id]!.add(_line(MessageRole.assistant, '已收到示例消息。请先处理下方的测试审批。'));
      _sync();
    } else {
      _respond(
        id,
        text.contains('测试')
            ? '**演示回复**\n\n点输入框左边的盾牌，就能体验一次测试审批。'
            : '**演示回复**\n\n消息仅保存在这次演示中。你可以查看示例文件、审阅代码变更，或打开任务列表切换会话。',
      );
    }
  }

  @override
  void dispose() {
    for (final timer in _pending.values) {
      timer.cancel();
    }
    super.dispose();
  }

  static const _samples = <String, String>{
    'lib/favorites.dart':
        'final pending = <String>{};\n\nvoid save(String placeId) {\n  if (!pending.add(placeId)) return;\n  enqueue(placeId);\n}\n',
    'test/favorites_test.dart':
        "test('重复收藏只提交一次', () {\n  save('ridge');\n  save('ridge');\n  expect(pending.length, 1);\n});",
    'routes.md': '# 周末路线\n\n- 林间步道 · 4.2 km\n- 湖岸环线 · 8.5 km\n- 云顶山脊 · 13 km',
    'README.md':
        '# 山野手记\n\n这是一份离线示例项目。\n\n在「变更」中查看收藏队列修复，在「对话」中选择是否批准测试。所有记录将在退出演示后清除。',
  };
  static const _diffs = {
    'lib/favorites.dart': '''@@ -1,3 +1,6 @@
+final pending = <String>{};
+
 void save(String placeId) {
-  queue.add(placeId);
+  if (!pending.add(placeId)) return;
+  enqueue(placeId);
 }''',
    'test/favorites_test.dart': '''@@ -1,2 +1,5 @@
 test('重复收藏只提交一次', () {
+  save('ridge');
+  save('ridge');
+  expect(pending.length, 1);
 });''',
  };
  void _list(String path) {
    currentDirectory = path;
    final prefix = path == '.' ? '' : '$path/';
    files = [
      if (path == '.')
        for (final name in ['lib', 'test'])
          WorkspaceEntry(name: name, path: name, directory: true, bytes: 0),
      for (final e in _samples.entries)
        if (e.key.startsWith(prefix) &&
            !e.key.substring(prefix.length).contains('/'))
          WorkspaceEntry(
            name: e.key.substring(prefix.length),
            path: e.key,
            directory: false,
            bytes: utf8.encode(e.value).length,
          ),
    ];
  }

  @override
  Future<void> loadDirectory([String path = '.']) async {
    _list(path);
    notifyListeners();
  }

  @override
  Future<List<Map<String, dynamic>>> searchFiles(
    String query, {
    bool namesOnly = false,
    String? directory,
  }) async => [
    for (final e in _samples.entries)
      if ((directory == null ||
              directory == '.' ||
              e.key.startsWith('$directory/')) &&
          (e.key.toLowerCase().contains(query.toLowerCase()) ||
              !namesOnly &&
                  e.value.toLowerCase().contains(query.toLowerCase())))
        {'path': e.key},
  ];
  @override
  Future<FilePreview> readPreview(
    String path, {
    ValueChanged<double>? progress,
    bool Function()? cancelled,
  }) async {
    final text = _samples[path]!;
    return FilePreview(
      path: path,
      kind: 'text',
      bytes: utf8.encode(text).length,
      text: text,
      language: path.endsWith('.md') ? 'markdown' : 'dart',
    );
  }

  @override
  Future<void> loadChanges() async => notifyListeners();
  @override
  Future<void> loadDiff([String? path]) async {
    diffPath = path ?? '';
    diffText = path == null
        ? _diffs.entries
              .map((e) => 'diff --git a/${e.key} b/${e.key}\n${e.value}')
              .join('\n')
        : _diffs[path] ?? '';
    notifyListeners();
  }
}

class _OfflineDemo extends StatefulWidget {
  const _OfflineDemo();
  @override
  State<_OfflineDemo> createState() => _OfflineDemoState();
}

class _OfflineDemoState extends State<_OfflineDemo> {
  final c = _DemoController();

  @override
  void dispose() {
    c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: c,
    builder: (context, _) {
      final p = DshPalette.of(context);
      final wide = MediaQuery.sizeOf(context).width >= 850;
      final drawer = SessionDrawer(controller: c, embedded: wide);
      final current = c.current!;
      return Scaffold(
        drawer: wide ? null : Drawer(child: drawer),
        appBar: AppBar(
          leading: wide
              ? null
              : Builder(
                  builder: (ctx) => IconButton(
                    tooltip: '工作区',
                    onPressed: Scaffold.of(ctx).openDrawer,
                    icon: const Icon(Icons.menu_rounded),
                  ),
                ),
          automaticallyImplyLeading: false,
          centerTitle: false,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                current.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                '离线演示 · ${c.workspaces[current.workspaceId]?.title}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: p.accent, fontSize: 12),
              ),
            ],
          ),
          actions: [
            IconButton(
              tooltip: '新建演示会话',
              onPressed: () => c.createSession(),
              icon: const Icon(Icons.edit_square, size: 21),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('退出'),
            ),
          ],
        ),
        body: SafeArea(
          bottom: false,
          child: Row(
            children: [
              if (wide) ...[
                SizedBox(width: 286, child: drawer),
                const VerticalDivider(width: 1),
              ],
              Expanded(
                child: Column(
                  children: [
                    Expanded(
                      child: KeyedSubtree(
                        key: ValueKey(current.id),
                        child: IndexedStack(
                          index: c.tab,
                          children: [
                            _DemoChat(c),
                            FileBrowser(c),
                            ChangesView(c),
                            TaskStatusView(c),
                          ],
                        ),
                      ),
                    ),
                    if (MediaQuery.viewInsetsOf(context).bottom == 0)
                      NavigationBar(
                        height: 66,
                        selectedIndex: c.tab,
                        onDestinationSelected: (v) {
                          FocusScope.of(context).unfocus();
                          setState(() => c.tab = v);
                        },
                        destinations: [
                          const NavigationDestination(
                            icon: Icon(Icons.chat_bubble_outline_rounded),
                            label: '对话',
                          ),
                          const NavigationDestination(
                            icon: Icon(Icons.folder_outlined),
                            label: '文件',
                          ),
                          const NavigationDestination(
                            icon: Icon(Icons.difference_outlined),
                            label: '变更',
                          ),
                          NavigationDestination(
                            icon: Badge(
                              isLabelVisible: c._requests.isNotEmpty,
                              child: const Icon(Icons.task_alt),
                            ),
                            label: '任务',
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _DemoChat extends StatefulWidget {
  const _DemoChat(this.controller);
  final _DemoController controller;
  @override
  State<_DemoChat> createState() => _DemoChatState();
}

class _DemoChatState extends State<_DemoChat> {
  final draft = TextEditingController();
  final scroll = ScrollController();
  int count = 0;
  @override
  void dispose() {
    draft.dispose();
    scroll.dispose();
    super.dispose();
  }

  void send() {
    if (draft.text.trim().isEmpty) return;
    widget.controller.sendPrompt(draft.text);
    draft.clear();
    FocusScope.of(context).unfocus();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final p = DshPalette.of(context);
    final request = c.interactions.values.firstOrNull;
    if (count != c.messages.length) {
      if (count > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && scroll.hasClients) {
            scroll.animateTo(
              scroll.position.maxScrollExtent,
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOut,
            );
          }
        });
      }
      count = c.messages.length;
    }
    return LayoutBuilder(
      builder: (ctx, bounds) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            children: [
              Expanded(
                child: ListView(
                  controller: scroll,
                  padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
                  children: [
                    for (final item in c.messages)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 14),
                        child: _MessageBubble(
                          item,
                          onLink: (_, href, _) =>
                              _openDocumentLink(context, c, href),
                        ),
                      ),
                  ],
                ),
              ),
              if (request != null)
                _InteractionDock(
                  key: ObjectKey(request),
                  availableHeight: bounds.maxHeight,
                  child: _ApprovalCard(item: request, controller: c),
                )
              else if (c.turnRunning)
                const Padding(
                  padding: EdgeInsets.all(20),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      SizedBox(width: 10),
                      Text('正在模拟任务…'),
                    ],
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 14),
                  child: _FloatingPanel(
                    child: Row(
                      children: [
                        IconButton(
                          tooltip: '重新体验审批',
                          onPressed: () {
                            FocusScope.of(context).unfocus();
                            c.requestAgain();
                          },
                          icon: const Icon(Icons.shield_outlined),
                        ),
                        Expanded(
                          child: TextField(
                            controller: draft,
                            onSubmitted: (_) => send(),
                            textInputAction: TextInputAction.send,
                            maxLength: 1200,
                            enableIMEPersonalizedLearning: false,
                            decoration: const InputDecoration(
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              filled: false,
                              counterText: '',
                              hintText: '试发一条演示指令',
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '发送演示消息',
                          onPressed: send,
                          icon: Icon(
                            Icons.arrow_circle_up_rounded,
                            size: 34,
                            color: p.accent,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
