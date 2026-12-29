part of 'main.dart';

Future<String?> _showWorkspaceMenu(
  BuildContext anchor,
  AppController controller,
  int selectedTab,
) {
  final box = anchor.findRenderObject() as RenderBox;
  final top = box.localToGlobal(Offset(0, box.size.height)).dy;
  FocusScope.of(anchor).unfocus();
  return showGeneralDialog<String>(
    context: anchor,
    barrierDismissible: true,
    barrierLabel: '关闭菜单',
    barrierColor: const Color(0x18000000),
    transitionDuration: _motion(anchor, 230),
    transitionBuilder: (_, animation, _, child) =>
        _menuMotion(animation, Alignment.topRight, child),
    pageBuilder: (context, _, _) {
      final media = MediaQuery.of(context);
      return SafeArea(
        minimum: const EdgeInsets.all(10),
        child: Padding(
          padding: EdgeInsets.only(top: (top - media.padding.top).clamp(0, 56)),
          child: Align(
            alignment: Alignment.topRight,
            child: SizedBox(
              width: media.textScaler.scale(14) > 18 ? 304 : 252,
              child: _FloatingPanel(
                raised: true,
                child: _WorkspaceMenu(controller, selectedTab),
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _WorkspaceMenu extends StatefulWidget {
  const _WorkspaceMenu(this.controller, this.selectedTab);
  final AppController controller;
  final int selectedTab;

  @override
  State<_WorkspaceMenu> createState() => _WorkspaceMenuState();
}

class _WorkspaceMenuState extends State<_WorkspaceMenu> {
  bool devices = false;

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final p = DshPalette.of(context);
    final large = MediaQuery.textScalerOf(context).scale(14) > 18;
    final shape = BorderRadius.circular(10);
    final divider = Divider(
      height: 13,
      thickness: 1,
      indent: 9,
      endIndent: 9,
      color: p.borderStrong,
    );
    void choose(String action) => Navigator.pop(context, action);
    Widget row(
      IconData icon,
      String label,
      String action, {
      bool enabled = true,
      bool selected = false,
      bool center = false,
      Widget? trailing,
      VoidCallback? onTap,
      String? subtitle,
    }) {
      final color = enabled
          ? p.textPrimary
          : p.textTertiary.withValues(alpha: .6);
      return Semantics(
        button: true,
        selected: selected,
        enabled: enabled,
        child: InkWell(
          borderRadius: shape,
          onTap: enabled ? onTap ?? () => choose(action) : null,
          child: Container(
            constraints: const BoxConstraints(minHeight: 44),
            padding: EdgeInsets.symmetric(
              horizontal: center ? 4 : 11,
              vertical: 7,
            ),
            child: Row(
              mainAxisAlignment: center
                  ? MainAxisAlignment.center
                  : MainAxisAlignment.start,
              children: [
                Icon(icon, size: 19, color: enabled ? p.textSecondary : color),
                SizedBox(width: center ? 7 : 12),
                Flexible(
                  fit: center ? FlexFit.loose : FlexFit.tight,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: color,
                          fontSize: 14,
                          height: 1.35,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 3),
                        Text(
                          subtitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: p.textTertiary,
                            fontSize: 12,
                            height: 1.3,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (selected)
                  Icon(Icons.check_rounded, size: 18, color: p.textPrimary)
                else
                  ?trailing,
              ],
            ),
          ),
        ),
      );
    }

    Widget tab(
      int index,
      IconData icon,
      String title,
      String action, [
      int count = 0,
    ]) {
      final active = widget.selectedTab == index;
      final color = active ? p.textPrimary : p.textSecondary;
      if (large) {
        return row(
          icon,
          count > 0 ? '$title · $count' : title,
          action,
          selected: active,
        );
      }
      return Expanded(
        child: Semantics(
          selected: active,
          button: true,
          child: InkWell(
            borderRadius: shape,
            onTap: () => choose(action),
            child: Ink(
              padding: const EdgeInsets.symmetric(vertical: 9),
              decoration: BoxDecoration(
                color: active ? p.hover : null,
                borderRadius: shape,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Badge(
                    isLabelVisible: count > 0,
                    backgroundColor: p.accent,
                    textColor: p.bgBase,
                    label: Text(count > 99 ? '99+' : '$count'),
                    child: Icon(icon, size: 20, color: color),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    title,
                    style: TextStyle(
                      color: color,
                      fontSize: 12,
                      height: 1.3,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return PopScope<String>(
      canPop: !devices,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && devices) setState(() => devices = false);
      },
      child: ListenableBuilder(
        listenable: c,
        builder: (context, _) {
          final tabs = [
            tab(0, Icons.chat_bubble_outline_rounded, '对话', ':chat'),
            tab(1, Icons.folder_outlined, '文件', ':files'),
            tab(
              2,
              Icons.difference_outlined,
              '变更',
              ':changes',
              c.changes.length,
            ),
            tab(3, Icons.task_alt_rounded, '任务', ':tasks', c.activeTaskCount),
          ];
          return SingleChildScrollView(
            key: ValueKey(devices),
            padding: const EdgeInsets.all(8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (devices) ...[
                  row(
                    Icons.chevron_left_rounded,
                    '电脑管理',
                    '',
                    onTap: () => setState(() => devices = false),
                  ),
                  divider,
                  for (final device in c.devices)
                    row(
                      Icons.desktop_windows_outlined,
                      device.label,
                      device.deviceId,
                      selected: device.deviceId == c.deviceId,
                      subtitle:
                          '${device.connectionLabel} · ${Uri.tryParse(device.relayHttp)?.authority ?? device.deviceId}',
                    ),
                  if (c.devices.isNotEmpty) divider,
                  row(Icons.add_link_rounded, '配对新电脑', 'pair'),
                  if (c.active != null)
                    row(Icons.link_off_rounded, '取消配对', 'unpair'),
                ] else ...[
                  row(
                    Icons.desktop_windows_outlined,
                    c.active == null ? '电脑管理' : c.deviceLabel,
                    '',
                    subtitle: c.status,
                    trailing: Icon(
                      Icons.chevron_right_rounded,
                      size: 19,
                      color: p.textTertiary,
                    ),
                    onTap: () => setState(() => devices = true),
                  ),
                  if (c.current != null) ...[
                    divider,
                    if (large) ...tabs else Row(children: tabs),
                    divider,
                    if (c.bridgeInfo?.supportsFork == true)
                      row(
                        Icons.call_split_rounded,
                        c.forking ? '正在分叉…' : '分叉会话',
                        ':fork',
                        enabled: c.canFork,
                      ),
                    row(Icons.forum_outlined, '新建侧聊', ':side'),
                    row(
                      Icons.outlined_flag,
                      '持续目标',
                      ':goal',
                      trailing: c.nativeGoals && c.goal != null
                          ? Text(
                              _goalStatusLabel(c.goal!),
                              style: TextStyle(fontSize: 12, color: p.accent),
                            )
                          : null,
                    ),
                  ],
                  divider,
                  if (!c.hasWorkspaceCatalog &&
                      c.bridgeInfo?.supportsDesktop == true)
                    row(Icons.add_comment_outlined, '新建桌面会话', ':desktop'),
                  row(Icons.account_tree_outlined, '隔离工作树', ':worktree'),
                  divider,
                  if (large) ...[
                    row(Icons.refresh_rounded, '刷新会话', ':refresh'),
                    row(Icons.settings_outlined, '设置', ':settings'),
                  ] else
                    Row(
                      children: [
                        Expanded(
                          child: row(
                            Icons.refresh_rounded,
                            '刷新会话',
                            ':refresh',
                            center: true,
                          ),
                        ),
                        Container(width: 1, height: 16, color: p.borderStrong),
                        Expanded(
                          child: row(
                            Icons.settings_outlined,
                            '设置',
                            ':settings',
                            center: true,
                          ),
                        ),
                      ],
                    ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}
