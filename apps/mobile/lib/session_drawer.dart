part of 'main.dart';

/// 旧版 Bridge 没有工作区 ID 时，才按目录分组。
String _folderPath(String raw) {
  final path = raw.trim().replaceAll('\\', '/');
  if (path == '/' || RegExp(r'^[A-Za-z]:/$').hasMatch(path)) return path;
  return path.replaceFirst(RegExp(r'/+$'), '');
}

String _folderKey(String path) =>
    path.startsWith('//') || RegExp(r'^[A-Za-z]:/').hasMatch(path)
    ? path.toLowerCase()
    : path;

String _folderName(String path) {
  if (path.isEmpty) return '未指定工作区';
  if (path.endsWith('/')) return path;
  return path.split('/').last;
}

String _sessionTime(int stamp) {
  if (stamp <= 0) return '';
  final time = DateTime.fromMillisecondsSinceEpoch(stamp);
  final now = DateTime.now();
  if (DateUtils.isSameDay(time, now)) {
    return '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
  }
  if (DateUtils.isSameDay(time, DateTime(now.year, now.month, now.day - 1))) {
    return '昨天';
  }
  return '${time.month}/${time.day}';
}

class SessionDrawer extends StatefulWidget {
  const SessionDrawer({
    required this.controller,
    required this.embedded,
    this.archived = false,
    super.key,
  });
  final AppController controller;
  final bool embedded;
  final bool archived;
  @override
  State<SessionDrawer> createState() => _SessionDrawerState();
}

class _SessionDrawerState extends State<SessionDrawer> {
  final _collapsed = <String, bool>{};
  final _expanded = <String>{};
  Timer? _poll;
  bool _fetching = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncActivity());
    // running 变化由 Bridge 推送。执行转为待审批时 running 仍为 true，
    // 只在列表可见且有任务时补拉详细状态。
    _poll = Timer.periodic(const Duration(seconds: 6), (_) {
      final c = widget.controller;
      if (c.activeTaskCount > 0 || c.sessions.any((s) => s.running)) {
        unawaited(_syncActivity());
      }
    });
  }

  Future<void> _syncActivity() async {
    if (!mounted ||
        _fetching ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        ModalRoute.of(context)?.isCurrent == false) {
      return;
    }
    final c = widget.controller;
    if (!c.connected || c.active == null) return;
    _fetching = true;
    try {
      await c.loadActivities(expectedDeviceId: c.deviceId, silent: true);
    } finally {
      _fetching = false;
    }
  }

  Future<void> _refresh() async {
    await widget.controller.refreshSessions();
    await _syncActivity();
  }

  late final filter = TextEditingController(
    text: widget.archived ? '' : widget.controller.sessionFilter,
  );
  void _search(String query) {
    if (widget.archived) {
      setState(() {});
    } else {
      widget.controller.setSessionFilter(query);
    }
  }

  @override
  void didUpdateWidget(SessionDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.archived) return;
    final query = widget.controller.sessionFilter;
    if (query != filter.text) filter.text = query;
  }

  @override
  void dispose() {
    _poll?.cancel();
    filter.dispose();
    super.dispose();
  }

  Future<void> _rename(SessionSummary session) async {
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
      await widget.controller.updateSessionMeta(session, title: title);
    }
  }

  String? _state(SessionSummary item, Map<String, dynamic>? activity) {
    final c = widget.controller;
    if (!c.connected) return null;
    if (item.id == c.current?.id && c.sessionReady) {
      if (c.interactions.values.any((v) => v.isApproval)) {
        return 'waiting_approval';
      }
      if (c.interactions.values.any((v) => v.isElicitation)) {
        return 'waiting_input';
      }
      if (c.sessionRuntime?['state'] == 'requires_action') {
        return 'waiting_approval';
      }
      if (c.turnRunning) return 'running';
      if (c.waitingCount > 0) return 'queued';
      if (c.sessionReadOnly) return 'readonly';
      return null;
    }
    if ((activity?['pendingApprovals'] as num? ?? 0) > 0) {
      return 'waiting_approval';
    }
    if ((activity?['pendingQuestions'] as num? ?? 0) > 0) {
      return 'waiting_input';
    }
    final status = activity?['status'];
    if (status == 'waiting_approval' || status == 'waiting_input') {
      return status;
    }
    if (item.running || status == 'running') return 'running';
    if (status == 'queued') return 'queued';
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final palette = DshPalette.of(context);
    final query = widget.archived ? filter.text : controller.sessionFilter;
    final items = controller.filteredSessions(query, archived: widget.archived);
    final total = widget.archived
        ? controller.archivedCount
        : controller.rootSessionCount;
    final activity = {
      for (final a in controller.activities) a['sessionId'] ?? a['id']: a,
    };
    final states = {
      for (final item in items) item.id: _state(item, activity[item.id]),
    };
    final catalog = controller.workspaces;
    final filtering = query.trim().isNotEmpty;
    final groups = <String, List<SessionSummary>>{
      for (final id in catalog.keys) id: [],
    };
    for (final item in items) {
      final key = !controller.hasWorkspaceCatalog
          ? _folderKey(_folderPath(item.cwd))
          : item.workspaceId;
      (groups[key] ??= []).add(item);
    }
    if (filtering || widget.archived) {
      groups.removeWhere((_, items) => items.isEmpty);
    }
    final workspaceCount = !controller.hasWorkspaceCatalog
        ? groups.length
        : groups.keys.where(catalog.containsKey).length;
    final names = <String, int>{};
    for (final key in groups.keys) {
      names.update(_folderName(key), (n) => n + 1, ifAbsent: () => 1);
    }
    final rows = <WidgetBuilder>[];
    for (final group in groups.entries) {
      final key = group.key;
      final workspace = catalog[key];
      final path =
          (workspace != null ? _folderPath(workspace.path) : null) ??
          (catalog.isEmpty ? _folderPath(group.value.first.cwd) : '');
      final name = workspace?.title.isNotEmpty == true
          ? workspace!.title
          : controller.hasWorkspaceCatalog && workspace == null
          ? '未分配工作区'
          : names[_folderName(key)] == 1 || workspace != null
          ? _folderName(path)
          : path;
      final foldKey = '${controller.deviceId}:$key';
      final initiallyFolded =
          !widget.archived &&
          catalog.length > 1 &&
          key != controller.current?.workspaceId;
      final folded = !filtering && (_collapsed[foldKey] ?? initiallyFolded);
      final all = _expanded.contains(foldKey);
      final alerts = group.value
          .where((s) => states[s.id]?.startsWith('waiting_') == true)
          .length;
      final busy = group.value.where((s) => states[s.id] == 'running').length;
      final queued = group.value.where((s) => states[s.id] == 'queued').length;
      rows.add(
        (_) => _folder(
          key,
          name,
          path,
          group.value.length,
          workspace,
          folded,
          !folded
              ? null
              : alerts > 0
              ? _DrawerStatus('waiting', count: alerts)
              : busy > 0
              ? _DrawerStatus('running', count: busy)
              : queued > 0
              ? _DrawerStatus('queued', count: queued)
              : null,
          filtering || group.value.isEmpty
              ? null
              : () => setState(() {
                  _collapsed[foldKey] = !folded;
                }),
        ),
      );
      if (folded) continue;
      var extra = 0;
      for (final (i, item) in group.value.indexed) {
        if (!filtering &&
            groups.length > 1 &&
            i >= 5 &&
            !item.pinned &&
            item.id != controller.current?.id &&
            states[item.id] == null) {
          extra++;
          if (!all) continue;
        }
        rows.add((_) => _sessionRow(item, states[item.id]));
      }
      if (extra > 0) {
        rows.add(
          (_) => InkWell(
            onTap: () => setState(() {
              if (!_expanded.remove(foldKey)) _expanded.add(foldKey);
            }),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(28, 11, 12, 11),
              child: Row(
                children: [
                  Text(
                    all ? '收起' : '再显示 $extra 个会话',
                    style: TextStyle(fontSize: 13, color: palette.textTertiary),
                  ),
                  Icon(
                    all ? Icons.expand_less : Icons.expand_more,
                    size: 16,
                    color: palette.textTertiary,
                  ),
                ],
              ),
            ),
          ),
        );
      }
    }
    return SafeArea(
      child: Column(
        children: [
          if (!widget.archived)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 6, 4),
              child: Row(
                children: [
                  Icon(
                    Icons.desktop_windows_outlined,
                    size: 19,
                    color: palette.textSecondary,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      controller.deviceLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: palette.textPrimary,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新',
                    onPressed: _refresh,
                    icon: const Icon(Icons.refresh_rounded, size: 20),
                  ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            child: Tooltip(
              message: filtering
                  ? ''
                  : '$total 个会话${workspaceCount > 1 ? ' · $workspaceCount 个工作区' : ''}',
              child: TextField(
                controller: filter,
                onChanged: _search,
                decoration: InputDecoration(
                  isDense: true,
                  prefixIcon: const Icon(Icons.search, size: 18),
                  hintText: widget.archived ? '搜索已归档会话' : '搜索会话',
                  suffixIcon: query.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清空搜索',
                          icon: const Icon(Icons.close_rounded, size: 18),
                          onPressed: () {
                            filter.clear();
                            _search('');
                          },
                        ),
                  border: const OutlineInputBorder(),
                ),
              ),
            ),
          ),
          if (filtering)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 9),
              child: Align(
                alignment: Alignment.centerLeft,
                child: DefaultTextStyle(
                  style: Theme.of(
                    context,
                  ).textTheme.labelSmall!.copyWith(color: palette.textTertiary),
                  child: Wrap(
                    children: [
                      Text('${items.length} / $total 个会话'),
                      if (workspaceCount > 1) Text(' · $workspaceCount 个工作区'),
                    ],
                  ),
                ),
              ),
            ),
          Divider(height: 1, color: palette.borderStrong),
          Expanded(
            child: RefreshIndicator(
              onRefresh: _refresh,
              child: ListView.builder(
                key: ValueKey((controller.deviceId, widget.archived, query)),
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 18),
                physics: const AlwaysScrollableScrollPhysics(),
                itemCount: rows.isEmpty ? 1 : rows.length,
                itemBuilder: (context, index) => rows.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(32),
                        child: Center(
                          child: Text(filtering ? '没有匹配的会话' : '暂无会话'),
                        ),
                      )
                    : rows[index](context),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _folder(
    String key,
    String name,
    String path,
    int count,
    DesktopWorkspace? workspace,
    bool folded,
    Widget? summary,
    VoidCallback? toggle,
  ) {
    return _WorkspaceHeader(
      key: ValueKey('workspace-$key'),
      name: name,
      path: path,
      count: count,
      folded: folded,
      status: summary,
      onToggle: toggle,
      unavailable:
          workspace != null && !workspace.canCreate && !widget.archived,
      onCreate: workspace == null || !workspace.canCreate || widget.archived
          ? null
          : () {
              setState(() {
                _collapsed['${widget.controller.deviceId}:${workspace.id}'] =
                    false;
              });
              unawaited(widget.controller.createSession(workspace: workspace));
              if (!widget.embedded) Navigator.pop(context);
            },
    );
  }

  Widget _sessionRow(SessionSummary item, String? state) {
    final controller = widget.controller;
    final palette = DshPalette.of(context);
    final selected = item.id == controller.current?.id;
    final status = state == null ? null : _DrawerStatus(state);
    final time = _sessionTime(
      item.updatedAt > 0 ? item.updatedAt : item.createdAt,
    );
    Widget action(IconData glyph, String label) => Row(
      children: [
        Icon(glyph, size: 17, color: palette.textSecondary),
        const SizedBox(width: 10),
        Text(label, style: const TextStyle(fontSize: 14)),
      ],
    );
    final info = Text(
      time,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 11.5,
        height: 1.4,
        color: palette.textTertiary,
      ),
    );
    final large = MediaQuery.textScalerOf(context).scale(14) > 17;
    final title = Text(
      item.title,
      maxLines: large ? 2 : 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 14,
        height: 1.38,
        fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        color: selected ? palette.textPrimary : palette.textSecondary,
      ),
    );
    return Semantics(
      key: ValueKey(item.id),
      selected: selected,
      child: Material(
        color: selected ? palette.hover : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () {
            unawaited(controller.openSession(item));
            if (!widget.embedded) Navigator.pop(context);
          },
          child: Padding(
            padding: const EdgeInsets.only(left: 13),
            child: Row(
              children: [
                const SizedBox(width: 12),
                if (item.pinned || item.sideChat) ...[
                  Icon(
                    item.pinned ? Icons.push_pin_rounded : Icons.forum_outlined,
                    size: 13,
                    color: palette.textTertiary,
                    semanticLabel: item.pinned ? '已置顶' : '侧聊',
                  ),
                  const SizedBox(width: 5),
                ],
                Expanded(
                  child: large && status == null
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 7),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [title, info],
                          ),
                        )
                      : title,
                ),
                if (status != null || !large) ...[
                  const SizedBox(width: 6),
                  status ?? info,
                ],
                PopupMenuButton<String>(
                  tooltip: '会话操作',
                  icon: Icon(
                    Icons.more_horiz,
                    color: palette.textTertiary,
                    size: 18,
                  ),
                  padding: EdgeInsets.zero,
                  iconSize: 18,
                  style: IconButton.styleFrom(
                    minimumSize: const Size(40, 44),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  color: palette.inputFill,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                    side: BorderSide(color: palette.borderStrong),
                  ),
                  onSelected: (value) {
                    if (value == 'pin') {
                      controller.updateSessionMeta(item, pinned: !item.pinned);
                    }
                    if (value == 'archive') {
                      controller.updateSessionMeta(
                        item,
                        archived: !item.archived,
                      );
                    }
                    if (value == 'rename') _rename(item);
                    if (value == 'close') {
                      controller.closeSession(item);
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'pin',
                      child: action(
                        Icons.push_pin_outlined,
                        item.pinned ? '取消置顶' : '置顶',
                      ),
                    ),
                    PopupMenuItem(
                      value: 'archive',
                      child: action(
                        item.archived
                            ? Icons.unarchive_outlined
                            : Icons.archive_outlined,
                        item.archived ? '移出归档' : '归档',
                      ),
                    ),
                    PopupMenuItem(
                      value: 'rename',
                      child: action(Icons.edit_outlined, '重命名'),
                    ),
                    PopupMenuItem(
                      value: 'close',
                      child: action(Icons.close_rounded, '关闭会话'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _WorkspaceHeader extends StatefulWidget {
  const _WorkspaceHeader({
    super.key,
    required this.name,
    required this.path,
    required this.count,
    required this.folded,
    required this.status,
    required this.unavailable,
    required this.onToggle,
    required this.onCreate,
  });

  final String name;
  final String path;
  final int count;
  final bool folded;
  final Widget? status;
  final bool unavailable;
  final VoidCallback? onToggle;
  final VoidCallback? onCreate;

  @override
  State<_WorkspaceHeader> createState() => _WorkspaceHeaderState();
}

class _WorkspaceHeaderState extends State<_WorkspaceHeader> {
  bool hovered = false;
  bool focused = false;
  bool touch = false;
  bool revealed = false;

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 150);
    final showActions = hovered || focused || revealed;
    final canFold = widget.onToggle != null;
    return Semantics(
      button: true,
      expanded: canFold ? !widget.folded : null,
      value: '${widget.count} 个会话',
      child: MouseRegion(
        onEnter: (_) => setState(() => hovered = true),
        onExit: (_) => setState(() => hovered = false),
        child: FocusableActionDetector(
          skipTraversal: true,
          onShowFocusHighlight: (v) => setState(() => focused = v),
          child: Tooltip(
            message: widget.path,
            waitDuration: const Duration(milliseconds: 1000),
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTapDown: (event) =>
                  touch = event.kind != PointerDeviceKind.mouse,
              onTap: () {
                // 触屏点开分组时显示操作。空工作区也能点出新建入口。
                setState(() {
                  revealed = touch && (canFold ? widget.folded : !revealed);
                });
                widget.onToggle?.call();
              },
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: Padding(
                  padding: const EdgeInsets.only(left: 7, right: 3),
                  child: Row(
                    children: [
                      AnimatedSwitcher(
                        duration: duration,
                        child: Icon(
                          canFold && !widget.folded
                              ? Icons.folder_open_outlined
                              : Icons.folder_outlined,
                          key: ValueKey(widget.folded),
                          size: 18,
                          color: p.textSecondary,
                        ),
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          widget.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: p.textPrimary,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      if (widget.status != null)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          child: widget.status,
                        ),
                      IgnorePointer(
                        ignoring: !showActions,
                        child: AnimatedSwitcher(
                          duration: duration,
                          switchInCurve: Curves.easeOut,
                          switchOutCurve: Curves.easeIn,
                          transitionBuilder: (child, animation) =>
                              SizeTransition(
                                axis: Axis.horizontal,
                                sizeFactor: animation,
                                child: FadeTransition(
                                  opacity: animation,
                                  child: child,
                                ),
                              ),
                          child: showActions
                              ? _actions(p)
                              : const SizedBox.shrink(),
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
    );
  }

  Widget _actions(DshPalette p) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: ExcludeSemantics(
          child: Text(
            '${widget.count}',
            style: TextStyle(fontSize: 12, color: p.textTertiary),
          ),
        ),
      ),
      if (widget.unavailable)
        Tooltip(
          message: '目录不可用，无法新建会话',
          child: SizedBox.square(
            dimension: 44,
            child: Icon(
              Icons.info_outline_rounded,
              size: 17,
              color: p.textTertiary,
            ),
          ),
        )
      else if (widget.onCreate != null)
        IconButton(
          tooltip: '在「${widget.name}」中新建会话',
          style: IconButton.styleFrom(
            minimumSize: const Size.square(44),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          icon: Icon(Icons.edit_square, size: 17, color: p.textSecondary),
          onPressed: widget.onCreate,
        ),
    ],
  );
}

class _DrawerStatus extends StatelessWidget {
  const _DrawerStatus(this.state, {this.count});
  final String state;
  final int? count;

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final (label, glyph, color) = switch (state) {
      'waiting' => ('待处理', Icons.notifications_none_rounded, p.warning),
      'readonly' => ('只读', Icons.visibility_outlined, p.textTertiary),
      _ => TaskStatusView._label(state, p),
    };
    return Tooltip(
      message: count == null ? label : '$count $label',
      child: state != 'running'
          ? Icon(glyph, size: 16, color: color)
          : RepaintBoundary(
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Icon(
                    Icons.chat_bubble_outline_rounded,
                    size: 18,
                    color: color,
                  ),
                  Positioned(
                    width: 10,
                    height: 5,
                    top: 5,
                    child: FittedBox(
                      child: _WorkingDots(
                        animate: !MediaQuery.disableAnimationsOf(context),
                        color: color,
                      ),
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}
