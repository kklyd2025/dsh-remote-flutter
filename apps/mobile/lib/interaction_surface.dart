part of 'main.dart';

// The closed composer has a 12 px inset inside the chat's 12 px gutter.
// Keep the same edges as a request expands into a sheet.
class _InteractionPanel extends StatelessWidget {
  const _InteractionPanel({required this.child, this.sheet = false});
  final Widget child;
  final bool sheet;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final inset = media.size.width >= 600 || media.textScaler.scale(16) > 21
        ? 12.0
        : 24.0;
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(inset, 8, inset, 8),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: _FloatingPanel(
            key: ValueKey(sheet ? 'request-sheet' : 'request-card'),
            radius: 26,
            raised: true,
            blur: sheet ? 22 : 0,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

class _InteractionDock extends StatelessWidget {
  const _InteractionDock({
    super.key,
    required this.availableHeight,
    required this.child,
  });
  final double availableHeight;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final panel = _InteractionPanel(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: availableHeight * .55),
        child: child,
      ),
    );
    if (MediaQuery.disableAnimationsOf(context)) return panel;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 255),
      curve: Curves.easeOutCubic,
      child: panel,
      builder: (_, t, child) => Transform.translate(
        offset: Offset(0, 18 * (1 - t)),
        child: Transform.scale(
          alignment: Alignment.bottomCenter,
          scale: .97 + .03 * t,
          child: Opacity(opacity: t, child: child),
        ),
      ),
    );
  }
}

Future<T?> _showInteractionSheet<T>(
  BuildContext context,
  WidgetBuilder builder,
) => showModalBottomSheet<T>(
  context: context,
  useSafeArea: true,
  showDragHandle: false,
  backgroundColor: Colors.transparent,
  barrierColor: Colors.black.withValues(alpha: .28),
  elevation: 0,
  isScrollControlled: true,
  constraints: const BoxConstraints(maxWidth: 608),
  sheetAnimationStyle: AnimationStyle(
    duration: _motion(context, 285),
    reverseDuration: _motion(context, 205),
  ),
  builder: (ctx) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
    child: ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(ctx).height * .86,
      ),
      child: _InteractionPanel(sheet: true, child: builder(ctx)),
    ),
  ),
);

class _RequestHeader extends StatelessWidget {
  const _RequestHeader(
    this.title,
    this.icon, {
    this.warning = false,
    this.onDetails,
    this.close = false,
  });
  final String title;
  final IconData icon;
  final bool warning;
  final VoidCallback? onDetails;
  final bool close;

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final tint = warning ? _warningInk(p) : p.textPrimary;
    return Row(
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: tint.withValues(alpha: warning ? .13 : .065),
            shape: BoxShape.circle,
          ),
          child: SizedBox.square(
            dimension: 34,
            child: Icon(icon, size: 19, color: tint),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Semantics(
            header: true,
            child: Text(
              title,
              style: TextStyle(
                color: p.textPrimary,
                fontSize: 17,
                height: 1.32,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        if (onDetails != null || close)
          _PressIcon(
            icon: close ? Icons.close_rounded : Icons.info_outline_rounded,
            label: close ? '返回' : '审批详情',
            color: p.textSecondary,
            size: 20,
            onTap: close ? () => Navigator.pop(context) : onDetails,
          ),
      ],
    );
  }
}

Color _warningInk(DshPalette p) => p.brightness == Brightness.light
    ? const Color(0xff905300)
    : const Color(0xffffbd62);

// On short screens scroll the entire sheet, including the actions. Otherwise
// the footer stays within reach when the keyboard appears.
class _RequestSheetBody extends StatelessWidget {
  const _RequestSheetBody({
    required this.title,
    required this.icon,
    required this.child,
    this.footer,
  });
  final String title;
  final IconData icon;
  final Widget child;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final heading = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          height: 4,
          width: 34,
          margin: const EdgeInsets.only(bottom: 4),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(4),
            color: DshPalette.of(context).textTertiary.withValues(alpha: .5),
          ),
        ),
        _RequestHeader(title, icon, close: true),
        const SizedBox(height: 10),
      ],
    );
    return LayoutBuilder(
      builder: (ctx, bounds) {
        final compact =
            bounds.maxHeight < 245 ||
            MediaQuery.textScalerOf(ctx).scale(16) > 24 ||
            title.length > 22;
        Widget content(Widget body) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            heading,
            body,
            if (footer != null) ...[const SizedBox(height: 12), footer!],
          ],
        );
        if (compact) return SingleChildScrollView(child: content(child));
        return content(Flexible(child: SingleChildScrollView(child: child)));
      },
    );
  }
}

class _ActionPill extends StatefulWidget {
  const _ActionPill(
    this.label, {
    this.icon,
    this.primary = false,
    this.busy = false,
    required this.onPressed,
  });
  final String label;
  final IconData? icon;
  final bool primary;
  final bool busy;
  final VoidCallback? onPressed;
  @override
  State<_ActionPill> createState() => _ActionPillState();
}

class _ActionPillState extends State<_ActionPill> {
  bool down = false;
  void release(PointerEvent _) {
    if (mounted && down) setState(() => down = false);
  }

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final primary = widget.primary;
    final busy = widget.busy;
    final fg = primary ? p.bgBase : p.textPrimary;
    final bg = primary ? p.textPrimary : p.textPrimary.withValues(alpha: .075);
    final style = FilledButton.styleFrom(
      minimumSize: const Size(0, 44),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      shape: const StadiumBorder(),
      foregroundColor: fg,
      disabledForegroundColor: busy ? fg : p.textTertiary,
      backgroundColor: bg,
      disabledBackgroundColor: busy ? bg : p.textPrimary.withValues(alpha: .04),
      side: BorderSide.none,
      tapTargetSize: MaterialTapTargetSize.padded,
      textStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
        fontWeight: FontWeight.w600,
        fontSize: 15,
        height: 1.35,
      ),
      animationDuration: _motion(context, 170),
    );
    final content = AnimatedSwitcher(
      duration: _motion(context, 165),
      transitionBuilder: _swapIcon,
      child: Row(
        key: ValueKey((widget.label, busy)),
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (busy) ...[
            SizedBox.square(
              dimension: 16,
              child: MediaQuery.disableAnimationsOf(context)
                  ? const Icon(Icons.hourglass_top_rounded, size: 16)
                  : CircularProgressIndicator(
                      strokeWidth: 2,
                      color: fg,
                      strokeCap: StrokeCap.round,
                    ),
            ),
            const SizedBox(width: 8),
          ] else if (widget.icon != null) ...[
            Icon(widget.icon, size: 18),
            const SizedBox(width: 6),
          ],
          Flexible(
            child: Text(
              busy ? '提交中…' : widget.label,
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ),
    );
    final press = busy ? null : widget.onPressed;
    return Semantics(
      liveRegion: busy,
      child: Listener(
        onPointerDown: press == null
            ? null
            : (_) => setState(() => down = true),
        onPointerUp: release,
        onPointerCancel: release,
        child: AnimatedScale(
          scale: down ? .955 : 1,
          duration: _motion(context, down ? 80 : 195),
          curve: Curves.easeOutCubic,
          child: primary
              ? FilledButton(style: style, onPressed: press, child: content)
              : OutlinedButton(style: style, onPressed: press, child: content),
        ),
      ),
    );
  }
}

class _RememberChoice extends StatelessWidget {
  const _RememberChoice({required this.value, required this.onChanged});
  final bool value;
  final ValueChanged<bool>? onChanged;
  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onChanged == null ? null : () => onChanged!(!value),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '记住我的选择',
              style: TextStyle(
                fontSize: 14,
                color: DshPalette.of(context).textSecondary,
              ),
            ),
          ),
          Switch.adaptive(
            value: value,
            onChanged: onChanged,
            activeTrackColor: DshPalette.of(context).accent,
            inactiveThumbColor: DshPalette.of(context).textTertiary,
          ),
        ],
      ),
    ),
  );
}
