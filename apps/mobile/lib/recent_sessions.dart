part of 'main.dart';

/// 使用当前设备已同步的普通会话，不再请求历史正文。
class _RecentSessions extends StatefulWidget {
  const _RecentSessions(this.controller, {super.key, required this.topInset});
  final AppController controller;
  final double topInset;
  @override
  State<_RecentSessions> createState() => _RecentSessionsState();
}

class _RecentSessionsState extends State<_RecentSessions> {
  final hidden = <String>{};

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final p = DshPalette.of(context);
    final now = DateTime.now();
    final today = DateTime.utc(now.year, now.month, now.day);
    int stamp(SessionSummary s) => s.updatedAt > 0 ? s.updatedAt : s.createdAt;
    final sessions = c.filteredSessions('', archived: false)
      ..sort((a, b) => stamp(b).compareTo(stamp(a)));
    final groups = <String, List<SessionSummary>>{};
    for (final s in sessions) {
      final when = DateTime.fromMillisecondsSinceEpoch(stamp(s));
      final days = today
          .difference(DateTime.utc(when.year, when.month, when.day))
          .inDays;
      final name = stamp(s) <= 0
          ? '其他会话'
          : days <= 0
          ? '今天'
          : days == 1
          ? '昨天'
          : days < 7
          ? '过去 7 天'
          : days < 30
          ? '过去 30 天'
          : '更早';
      (groups[name] ??= []).add(s);
    }
    final rows = <Object>[
      for (final g in groups.entries) ...[
        g.key,
        if (!hidden.contains(g.key)) ...g.value,
      ],
    ];
    return RefreshIndicator(
      edgeOffset: widget.topInset,
      onRefresh: c.refreshSessions,
      child: ListView.builder(
        key: PageStorageKey(('recent', c.deviceId)),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(12, widget.topInset + 12, 12, 32),
        itemCount: rows.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            return Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                child: Material(
                  color: p.hover,
                  borderRadius: BorderRadius.circular(24),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(24),
                    onTap: Scaffold.of(context).openDrawer,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 15,
                        vertical: 11,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.circle,
                            size: 7,
                            color: c.connected ? p.success : p.textTertiary,
                            semanticLabel: c.connected ? '已连接' : '未连接',
                          ),
                          const SizedBox(width: 7),
                          const Icon(Icons.laptop_mac_rounded, size: 17),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              c.deviceLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w500,
                                fontSize: 14,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          }
          final row = rows[index - 1];
          if (row is String) {
            final folded = hidden.contains(row);
            return Semantics(
              expanded: !folded,
              button: true,
              child: InkWell(
                onTap: () => setState(() {
                  if (!hidden.remove(row)) hidden.add(row);
                }),
                borderRadius: BorderRadius.circular(14),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 17, 8, 10),
                  child: Row(
                    children: [
                      Text(
                        row,
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 16,
                        ),
                      ),
                      const SizedBox(width: 5),
                      AnimatedRotation(
                        turns: folded ? -.25 : 0,
                        duration: _motion(context, 180),
                        curve: Curves.easeOutCubic,
                        child: Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 17,
                          color: p.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          }
          final item = row as SessionSummary;
          return InkWell(
            key: ValueKey(('recent', item.id)),
            borderRadius: BorderRadius.circular(14),
            onTap: () => c.openSession(item),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 13),
              child: Row(
                children: [
                  if (item.pinned) ...[
                    Icon(
                      Icons.push_pin_outlined,
                      size: 15,
                      color: p.textTertiary,
                    ),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: p.textPrimary,
                        fontSize: 16,
                        height: 1.45,
                        letterSpacing: 0,
                      ),
                    ),
                  ),
                  if (item.running && c.connected) ...[
                    const SizedBox(width: 12),
                    const _DrawerStatus('running'),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
