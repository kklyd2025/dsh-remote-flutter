part of 'main.dart';

enum _ComposeAction {
  camera,
  gallery,
  file,
  goal,
  settings,
  commands,
  usage,
  status,
  fork,
  desktop,
}

Future<_ComposeAction?> _pickComposeAction(
  BuildContext anchor,
  AppController c,
) {
  final box = anchor.findRenderObject()! as RenderBox;
  final rect = box.localToGlobal(Offset.zero) & box.size;
  final panel = _composerPanelOf(anchor);
  final actions = <(_ComposeAction, IconData, String)>[
    (_ComposeAction.camera, Icons.photo_camera_outlined, '相机'),
    (_ComposeAction.gallery, Icons.photo_outlined, '照片'),
    (_ComposeAction.file, Icons.attach_file_rounded, '文件'),
    if (c.sessionReady && !c.sessionReadOnly)
      (
        _ComposeAction.goal,
        Icons.track_changes_rounded,
        c.goal == null || c.goal?['status'] == 'complete' ? '持续目标' : '编辑目标',
      ),
    (_ComposeAction.commands, Icons.terminal_rounded, '命令'),
    if (c.sessionConfigOptions.isNotEmpty)
      (_ComposeAction.settings, Icons.tune_rounded, '全部会话设置'),
    (_ComposeAction.usage, Icons.bar_chart_rounded, '会话用量'),
    (_ComposeAction.status, Icons.info_outline_rounded, '会话状态'),
    if (c.bridgeInfo?.supportsFork == true)
      (_ComposeAction.fork, Icons.call_split_rounded, '分叉会话'),
    if (!c.hasWorkspaceCatalog &&
        !c.desktopSession &&
        c.bridgeInfo?.supportsDesktop == true)
      (_ComposeAction.desktop, Icons.desktop_windows_outlined, '新建桌面会话（权限与计划）'),
  ];
  return showGeneralDialog<_ComposeAction>(
    context: anchor,
    requestFocus: false,
    barrierLabel: '关闭附件菜单',
    barrierDismissible: true,
    barrierColor: const Color(0x13000000),
    transitionDuration: _motion(anchor, 245),
    transitionBuilder: (_, _, _, child) => child,
    pageBuilder: (ctx, animation, _) => _FollowPanel(
      panel: panel,
      builder: (bounds) {
        final p = DshPalette.of(ctx);
        final media = MediaQuery.of(ctx);
        final width = math.min(
          270.0,
          math.min(bounds?.width ?? double.infinity, media.size.width - 24),
        );
        final left = (bounds?.left ?? rect.left).clamp(
          12.0,
          media.size.width - width - 12,
        );
        final bottom =
            math.max(media.viewInsets.bottom, media.padding.bottom) + 8;
        final available = math.max(
          0.0,
          media.size.height - bottom - media.padding.top - 12,
        );
        final gap = (media.size.height - (bounds ?? rect).top - bottom + 8)
            .clamp(0.0, math.max(0.0, available - 216));
        return Stack(
          children: [
            Positioned(
              left: left,
              bottom: bottom + gap,
              width: width,
              child: _menuMotion(
                animation,
                Alignment.bottomLeft,
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: available - gap),
                  child: _FloatingPanel(
                    key: const ValueKey('composer-actions'),
                    radius: 30,
                    raised: true,
                    blur: 20,
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(9),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final (action, icon, label) in actions)
                            Builder(
                              builder: (_) {
                                final enabled =
                                    action != _ComposeAction.fork || c.canFork;
                                final color = enabled
                                    ? p.textPrimary
                                    : p.textTertiary;
                                return Semantics(
                                  button: true,
                                  enabled: enabled,
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(20),
                                    onTap: enabled
                                        ? () => Navigator.pop(ctx, action)
                                        : null,
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 6,
                                      ),
                                      child: Row(
                                        children: [
                                          CircleAvatar(
                                            radius: 19,
                                            backgroundColor: p.hover,
                                            child: Icon(
                                              icon,
                                              color: color,
                                              size: 20,
                                            ),
                                          ),
                                          const SizedBox(width: 14),
                                          Expanded(
                                            child: Text(
                                              label,
                                              style: TextStyle(
                                                color: color,
                                                fontSize: 16,
                                                height: 1.35,
                                                fontWeight: FontWeight.w500,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    ),
  );
}

class _ComposerSurface extends StatefulWidget {
  const _ComposerSurface({
    required this.controller,
    required this.availableHeight,
    required this.input,
    required this.attachments,
    required this.onRemove,
    required this.onMenu,
    required this.onSend,
    required this.controls,
    required this.suggestions,
    required this.runningControls,
    super.key,
  });
  final AppController controller;
  final double availableHeight;
  final TextEditingController input;
  final List<_PickedAttachment> attachments;
  final ValueChanged<_PickedAttachment> onRemove;
  final ValueChanged<BuildContext> onMenu;
  final VoidCallback onSend;
  final Widget controls;
  final Widget suggestions;
  final List<Widget> runningControls;
  @override
  State<_ComposerSurface> createState() => _ComposerSurfaceState();
}

class _ComposerSurfaceState extends State<_ComposerSurface> {
  final focus = FocusNode();

  @override
  void dispose() {
    focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final p = DshPalette.of(context);
    final media = MediaQuery.of(context);
    final short = widget.availableHeight < 460;
    final files = widget.attachments;
    return ListenableBuilder(
      listenable: focus,
      builder: (_, _) => ValueListenableBuilder<TextEditingValue>(
        valueListenable: widget.input,
        builder: (_, value, _) {
          final enabled =
              c.connected &&
              c.sessionReady &&
              (value.text.trim().isNotEmpty || files.isNotEmpty);
          final running = c.turnRunning;
          final followup = value.text.trim().isNotEmpty || files.isNotEmpty;
          final edit =
              media.size.width >= 600 ||
              focus.hasFocus ||
              value.text.isNotEmpty ||
              files.isNotEmpty ||
              media.textScaler.scale(16) > 21;
          final target = edit ? 1.0 : 0.0;
          final runTarget = running ? 1.0 : 0.0;
          return TweenAnimationBuilder<double>(
            tween: Tween(begin: runTarget, end: runTarget),
            duration: _motion(context, 210),
            curve: Curves.easeOutCubic,
            builder: (_, run, _) => TweenAnimationBuilder<double>(
              tween: Tween(begin: target, end: target),
              duration: _motion(context, edit ? 245 : 195),
              curve: Curves.easeOutCubic,
              builder: (_, t, _) => Padding(
                padding: EdgeInsets.symmetric(horizontal: (1 - t) * 12),
                child: _FloatingPanel(
                  key: const ValueKey('composer-surface'),
                  radius: 26 - 4 * t,
                  blur: 0,
                  raised: focus.hasFocus,
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: 4 + 2 * t,
                      vertical: 2 + 2 * t,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _resizePanel(
                          alignment: Alignment.bottomLeft,
                          curve: Curves.easeOutCubic,
                          duration: _motion(context, 225),
                          reverseDuration: _motion(context, 170),
                          child: files.isEmpty
                              ? const SizedBox(width: double.infinity)
                              : _AttachmentStrip(
                                  files: files,
                                  onRemove: widget.onRemove,
                                  compact: short,
                                ),
                        ),
                        widget.suggestions,
                        VoiceComposer(
                          controller: c,
                          input: widget.input,
                          builder: (mic) => Stack(
                            alignment: Alignment.bottomCenter,
                            children: [
                              Padding(
                                padding: EdgeInsets.only(
                                  bottom: 44 * t,
                                  left: 44 * (1 - t),
                                  right: 44 * (1 + run) * (1 - t),
                                ),
                                child: TextField(
                                  focusNode: focus,
                                  controller: widget.input,
                                  style: TextStyle(
                                    fontSize: 16,
                                    letterSpacing: 0,
                                    height: 1.45,
                                    color: p.textPrimary,
                                  ),
                                  minLines: 1,
                                  maxLines: short ? 2 : 5,
                                  textInputAction: TextInputAction.newline,
                                  decoration: InputDecoration(
                                    hintText: running
                                        ? '跟进'
                                        : c.active == null ||
                                              media.size.width >= 600
                                        ? '给 DSH 发消息…'
                                        : '在 ${c.deviceLabel} 上工作',
                                    hintMaxLines: 1,
                                    hintStyle: TextStyle(
                                      color: p.textTertiary,
                                      fontSize: 15,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    contentPadding: EdgeInsets.symmetric(
                                      horizontal: 4 + 8 * t,
                                      vertical: 11,
                                    ),
                                    isDense: true,
                                    filled: false,
                                    border: InputBorder.none,
                                    enabledBorder: InputBorder.none,
                                    focusedBorder: InputBorder.none,
                                  ),
                                ),
                              ),
                              Row(
                                children: [
                                  Builder(
                                    builder: (anchor) => _PressIcon(
                                      label: '附件与命令',
                                      icon: Icons.add_rounded,
                                      size: 26,
                                      onTap: () => widget.onMenu(anchor),
                                    ),
                                  ),
                                  Expanded(
                                    child: IgnorePointer(
                                      ignoring: t < .92,
                                      child: Offstage(
                                        offstage: t <= .5,
                                        child: Opacity(
                                          opacity: (2 * t - 1).clamp(0, 1),
                                          child: widget.controls,
                                        ),
                                      ),
                                    ),
                                  ),
                                  if (running && t > .5)
                                    Opacity(
                                      opacity: 2 * t - 1,
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: widget.runningControls,
                                      ),
                                    ),
                                  if (running && followup)
                                    _PressIcon(
                                      label: '停止任务',
                                      icon: Icons.stop_circle_outlined,
                                      color: p.textSecondary,
                                      onTap: c.cancel,
                                      size: 21,
                                    ),
                                  mic,
                                  ClipRect(
                                    child: Align(
                                      widthFactor: math.max(run, t),
                                      child: Opacity(
                                        opacity: math.max(run, t),
                                        child: _ActionOrb(
                                          stop: running && !followup,
                                          onStop: c.cancel,
                                          onSend: enabled
                                              ? widget.onSend
                                              : null,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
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
          );
        },
      ),
    );
  }
}

class _ActionOrb extends StatefulWidget {
  const _ActionOrb({
    required this.stop,
    required this.onStop,
    required this.onSend,
  });
  final bool stop;
  final Future<void> Function() onStop;
  final VoidCallback? onSend;
  @override
  State<_ActionOrb> createState() => _ActionOrbState();
}

class _ActionOrbState extends State<_ActionOrb> {
  bool pressed = false;
  bool stopping = false;
  Future<void> stop() async {
    if (stopping) return;
    setState(() => stopping = true);
    try {
      await widget.onStop();
    } finally {
      if (mounted) setState(() => stopping = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final active = widget.stop || widget.onSend != null;
    return Tooltip(
      message: widget.stop ? '停止任务' : '发送',
      child: InkWell(
        key: ValueKey(widget.stop),
        customBorder: const CircleBorder(),
        onHighlightChanged: (value) => setState(() => pressed = value),
        onTap: widget.stop ? (stopping ? null : stop) : widget.onSend,
        child: SizedBox.square(
          dimension: 44,
          child: Center(
            child: AnimatedScale(
              scale: pressed ? .86 : 1,
              curve: Curves.easeOutCubic,
              duration: _motion(context, pressed ? 85 : 170),
              child: AnimatedContainer(
                duration: _motion(context, 180),
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: active ? p.accent : p.hover,
                ),
                child: Center(
                  child: AnimatedSwitcher(
                    duration: _motion(context, 190),
                    transitionBuilder: _swapIcon,
                    child: widget.stop
                        ? stopping
                              ? SizedBox.square(
                                  dimension: 15,
                                  child: CircularProgressIndicator(
                                    color: p.onAccent,
                                    strokeWidth: 1.7,
                                  ),
                                )
                              : Container(
                                  key: const ValueKey('stop-square'),
                                  height: 11,
                                  width: 11,
                                  decoration: BoxDecoration(
                                    color: p.onAccent,
                                    borderRadius: BorderRadius.circular(2.5),
                                  ),
                                )
                        : Icon(
                            Icons.arrow_upward,
                            size: 21,
                            color: active ? p.onAccent : p.textTertiary,
                          ),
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

class _AttachmentStrip extends StatelessWidget {
  const _AttachmentStrip({
    required this.files,
    required this.onRemove,
    required this.compact,
  });
  final List<_PickedAttachment> files;
  final ValueChanged<_PickedAttachment> onRemove;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final size = compact ? 74.0 : 96.0;
    return SizedBox(
      height: size + 6,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(3, 4, 3, 2),
        itemCount: files.length,
        separatorBuilder: (_, _) => const SizedBox(width: 7),
        itemBuilder: (_, index) {
          final file = files[index];
          final photo = file.imageType != null;
          final fallback = ColoredBox(
            color: p.bgLayer2,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(9, 8, 9, 5),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  Icon(
                    photo
                        ? Icons.broken_image_outlined
                        : Icons.description_outlined,
                    size: 18,
                  ),
                  const SizedBox(height: 3),
                  Text(
                    file.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: p.textPrimary,
                      fontSize: 12,
                      height: 1.2,
                    ),
                  ),
                  if (!compact)
                    Text(
                      '${(file.size / 1024).ceil()} KB',
                      maxLines: 1,
                      style: TextStyle(color: p.textSecondary, fontSize: 11),
                    ),
                ],
              ),
            ),
          );
          return TweenAnimationBuilder<double>(
            key: ObjectKey(file),
            duration: _motion(context, 200),
            curve: Curves.easeOutCubic,
            tween: Tween(begin: 0.0, end: 1.0),
            builder: (_, v, child) => Opacity(
              opacity: v,
              child: Transform.scale(scale: .88 + .12 * v, child: child),
            ),
            child: SizedBox(
              width: photo ? size : math.max(132.0, size),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (photo)
                      Image.memory(
                        file.bytes,
                        fit: BoxFit.cover,
                        cacheWidth: 320,
                        semanticLabel: file.name,
                        errorBuilder: (_, _, _) => fallback,
                      )
                    else
                      fallback,
                    Positioned(
                      top: 0,
                      right: 0,
                      child: IconButton(
                        tooltip: '移除 ${file.name}',
                        onPressed: () => onRemove(file),
                        icon: const CircleAvatar(
                          backgroundColor: Color(0x99000000),
                          radius: 12,
                          child: Icon(
                            Icons.close_rounded,
                            size: 17,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
