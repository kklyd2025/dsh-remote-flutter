part of 'main.dart';

/// 目标是跨轮次的。暂停目标和取消本轮请求走各自的控制接口。
class _GoalSurface extends StatefulWidget {
  const _GoalSurface(
    this.controller, {
    super.key,
    required this.availableHeight,
  });
  final AppController controller;
  final double availableHeight;
  @override
  State<_GoalSurface> createState() => _GoalSurfaceState();
}

class _GoalSurfaceState extends State<_GoalSurface> {
  bool folded = false;

  @override
  void didUpdateWidget(_GoalSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller.goal == null ||
        widget.controller.goal?['status'] == 'complete') {
      folded = false;
    }
  }

  Future<void> clearGoal() async {
    final c = widget.controller;
    final origin = (
      c.deviceId,
      c.current?.id,
      c.goal?['id'],
      c.goal?['revision'],
    );
    final clear = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清除目标？'),
        content: const Text('清除后将不再按此目标推进。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              '清除',
              style: TextStyle(color: DshPalette.of(ctx).error),
            ),
          ),
        ],
      ),
    );
    if (!mounted ||
        clear != true ||
        !c.connected ||
        !c.nativeGoals ||
        !identical(c, widget.controller) ||
        origin !=
            (c.deviceId, c.current?.id, c.goal?['id'], c.goal?['revision'])) {
      return;
    }
    await c.changeGoal('clear');
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final p = DshPalette.of(context);
    final media = MediaQuery.of(context);
    final space = widget.availableHeight;
    final goal = c.goal;
    final show = goal != null && goal['status'] != 'complete';
    final full = space >= 490 && View.of(context).viewInsets.bottom == 0;
    final running = c.turnRunning && c.connected;
    final native = show && c.nativeGoals;
    final active =
        native &&
        goal['status'] == 'active' &&
        goal['activation'] != 'disarmed';
    final advancing = running && active;
    final label = !show
        ? '深度求索中'
        : !native
        ? '随消息附加的目标'
        : advancing
        ? '正在推进目标'
        : '${_goalStatusLabel(goal)}的目标';
    final reason = asMap(goal?['blockedReason'])['message'];
    final rounds = goal?['maxGoalRounds'] != null
        ? '${goal?['roundsStarted'] ?? 0} / ${goal?['maxGoalRounds']} 轮'
        : '';
    final canEdit =
        !c.goalPending && c.connected && c.sessionReady && !c.sessionReadOnly;
    void details() {
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(label),
          content: SingleChildScrollView(
            child: SelectableText(
              [
                goal?['objective'],
                ?reason,
                if (rounds.isNotEmpty) '已启动 $rounds',
              ].join('\n'),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    }

    return _resizePanel(
      duration: _motion(context, full ? 240 : 0),
      reverseDuration: _motion(context, full ? 190 : 0),
      alignment: Alignment.bottomCenter,
      curve: Curves.easeOutCubic,
      clipBehavior: Clip.none,
      child: !show && !running || (space < 300 && !full)
          ? const SizedBox.shrink()
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _resizePanel(
                  duration: _motion(context, full ? 220 : 0),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.bottomCenter,
                  clipBehavior: Clip.hardEdge,
                  child: !show || folded || !full
                      ? const SizedBox(width: double.infinity)
                      : Padding(
                          padding: EdgeInsets.fromLTRB(
                            space < 600 ? 4 : 17,
                            10,
                            space < 600 ? 4 : 17,
                            6,
                          ),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 560),
                            child: _FloatingPanel(
                              radius: 19,
                              blur: 0,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  InkWell(
                                    onTap: details,
                                    child: Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        14,
                                        12,
                                        14,
                                        2,
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            '${goal['objective'] ?? ''}',
                                            style: TextStyle(
                                              fontSize: 13,
                                              height: 1.47,
                                              letterSpacing: 0,
                                              color: p.textSecondary,
                                            ),
                                            maxLines:
                                                ((space * .16) /
                                                        media.textScaler.scale(
                                                          19,
                                                        ))
                                                    .floor()
                                                    .clamp(1, 7),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          if (reason != null)
                                            Text(
                                              '$reason',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 12,
                                                color: p.warning,
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  Padding(
                                    padding: const EdgeInsets.only(
                                      left: 14,
                                      right: 2,
                                    ),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            rounds,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 12,
                                              color: p.textTertiary,
                                            ),
                                          ),
                                        ),
                                        _PressIcon(
                                          label: '编辑目标',
                                          icon: Icons.edit_outlined,
                                          size: 19,
                                          color: p.textSecondary,
                                          onTap: canEdit
                                              ? () => _editGoal(context, c)
                                              : null,
                                        ),
                                        if (native) ...[
                                          _PressIcon(
                                            label: active ? '暂停目标' : '恢复目标',
                                            icon: active
                                                ? Icons
                                                      .pause_circle_outline_rounded
                                                : Icons
                                                      .play_circle_outline_rounded,
                                            size: 21,
                                            color: p.textSecondary,
                                            onTap: canEdit
                                                ? () => c.changeGoal(
                                                    active ? 'pause' : 'resume',
                                                  )
                                                : null,
                                          ),
                                          _PressIcon(
                                            label: '清除目标',
                                            icon: Icons.delete_outline_rounded,
                                            size: 21,
                                            color: p.textSecondary,
                                            onTap: canEdit ? clearGoal : null,
                                          ),
                                        ] else
                                          TextButton(
                                            onPressed: canEdit
                                                ? c.completeGoal
                                                : null,
                                            child: const Text('完成'),
                                          ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 5, bottom: 9),
                  child: _RunPill(
                    label: label,
                    hasGoal: show,
                    working: show ? advancing : running,
                    icon: !show
                        ? Icons.auto_awesome_outlined
                        : goal['status'] == 'paused'
                        ? Icons.pause_circle_outline_rounded
                        : goal['status'] == 'blocked'
                        ? Icons.error_outline_rounded
                        : Icons.track_changes_rounded,
                    startedAt: running ? c.turnStartedAt : null,
                    pending: show && c.goalPending,
                    onTap: !show
                        ? null
                        : !full
                        ? details
                        : () => setState(() => folded = !folded),
                    tooltip: !show
                        ? null
                        : !full
                        ? '目标详情'
                        : folded
                        ? '展开目标'
                        : '收起目标',
                  ),
                ),
              ],
            ),
    );
  }
}

/// 只刷新状态胶囊。计时来自 DSH 当前轮次，不用目标创建时间推算累计用时。
class _RunPill extends StatefulWidget {
  const _RunPill({
    required this.label,
    required this.icon,
    required this.hasGoal,
    required this.working,
    required this.startedAt,
    required this.pending,
    this.onTap,
    this.tooltip,
  });
  final String label;
  final IconData icon;
  final bool hasGoal;
  final bool working;
  final int? startedAt;
  final bool pending;
  final VoidCallback? onTap;
  final String? tooltip;
  @override
  State<_RunPill> createState() => _RunPillState();
}

class _RunPillState extends State<_RunPill> {
  Timer? timer;
  int step = 0;
  void syncTimer() {
    final enabled = widget.working || widget.startedAt != null;
    if (!enabled) {
      timer?.cancel();
      timer = null;
    } else {
      timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() => step++);
      });
    }
  }

  @override
  void initState() {
    super.initState();
    syncTimer();
  }

  @override
  void didUpdateWidget(_RunPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    syncTimer();
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final ink = p.bgBase;
    final age = widget.startedAt == null || widget.startedAt! <= 0
        ? null
        : DateTime.now().millisecondsSinceEpoch - widget.startedAt!;
    final elapsed = age == null || age < 0 ? '' : formatRunDurationMs(age);
    final text = !widget.hasGoal && elapsed.isNotEmpty
        ? '${widget.label}，用时 $elapsed'
        : widget.label;
    final panel = Material(
      color: p.textPrimary,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: widget.onTap,
        customBorder: const StadiumBorder(),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
          child: DefaultTextStyle.merge(
            style: TextStyle(
              color: ink,
              fontWeight: FontWeight.w500,
              fontSize: 12.5,
              height: 1.3,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox.square(
                  dimension: 17,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      if (widget.working)
                        AnimatedRotation(
                          turns: step * .25,
                          curve: Curves.easeInOut,
                          duration: _motion(context, 740),
                          child: SizedBox.square(
                            dimension: 17,
                            child: CircularProgressIndicator(
                              value: .66,
                              color: ink,
                              strokeCap: StrokeCap.round,
                              strokeWidth: 1.4,
                            ),
                          ),
                        ),
                      AnimatedSwitcher(
                        duration: _motion(context, 195),
                        transitionBuilder: _swapIcon,
                        child: widget.pending
                            ? SizedBox.square(
                                dimension: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.5,
                                  color: ink,
                                ),
                              )
                            : Icon(
                                widget.icon,
                                size: widget.working ? 12 : 17,
                                color: ink,
                                key: ValueKey(widget.icon),
                              ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: AnimatedSwitcher(
                    duration: _motion(context, 190),
                    child: Text(
                      text,
                      key: ValueKey(widget.label),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                if (widget.hasGoal && elapsed.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: AnimatedSwitcher(
                      duration: _motion(context, 205),
                      transitionBuilder: (child, animation) => ClipRect(
                        child: FadeTransition(
                          opacity: animation,
                          child: SlideTransition(
                            position: Tween(
                              begin: const Offset(0, .32),
                              end: Offset.zero,
                            ).animate(animation),
                            child: child,
                          ),
                        ),
                      ),
                      child: Text(
                        '本轮 $elapsed',
                        key: ValueKey(elapsed),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: ink.withValues(alpha: .89)),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    return RepaintBoundary(
      child: widget.tooltip == null
          ? panel
          : Tooltip(message: widget.tooltip!, child: panel),
    );
  }
}
