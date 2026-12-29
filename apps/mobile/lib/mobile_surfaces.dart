part of 'main.dart';

Duration _motion(BuildContext context, int ms) =>
    MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : Duration(milliseconds: ms);

// 零时长的 AnimatedSize 会在布局期间同步触发下一次布局。
Widget _resizePanel({
  required Duration duration,
  Duration? reverseDuration,
  required Alignment alignment,
  required Curve curve,
  Clip clipBehavior = Clip.hardEdge,
  required Widget child,
}) => duration == Duration.zero
    ? child
    : AnimatedSize(
        duration: duration,
        reverseDuration: reverseDuration,
        alignment: alignment,
        curve: curve,
        clipBehavior: clipBehavior,
        child: child,
      );

/// 在弹出前记录输入面板。设置页里的普通选项没有输入面板，仍跟随按钮。
RenderBox? _composerPanelOf(BuildContext button) {
  RenderBox? panel;
  button.visitAncestorElements((element) {
    if (element.widget is _FloatingPanel &&
        element.widget.key == const ValueKey('composer-surface')) {
      panel = element.findRenderObject() as RenderBox?;
      return false;
    }
    return true;
  });
  return panel;
}

class _FollowPanel extends StatefulWidget {
  const _FollowPanel({required this.panel, required this.builder});
  final RenderBox? panel;
  final Widget Function(Rect? panel) builder;
  @override
  State<_FollowPanel> createState() => _FollowPanelState();
}

class _FollowPanelState extends State<_FollowPanel> {
  Rect? last;
  Rect? _measure() {
    final box = widget.panel;
    if (box == null || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  @override
  void initState() {
    super.initState();
    last = _measure();
    if (last != null) WidgetsBinding.instance.addPostFrameCallback(_follow);
  }

  void _follow(Duration _) {
    if (!mounted) return;
    final next = _measure();
    if (next == null) return;
    if (next != last) setState(() => last = next);
    // 只观察界面已有的帧，无动画时不会主动请求绘制。
    WidgetsBinding.instance.addPostFrameCallback(_follow);
  }

  @override
  Widget build(BuildContext context) => widget.builder(last);
}

/// 只在浮层边界内取样，滚动中的整页不做模糊处理。
class _FloatingPanel extends StatelessWidget {
  const _FloatingPanel({
    super.key,
    required this.child,
    this.radius = 24,
    this.blur = 14,
    this.raised = false,
  });
  final Widget child;
  final double radius;
  final double blur;
  final bool raised;

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final dark = p.brightness == Brightness.dark;
    final corners = BorderRadius.circular(radius);
    final panel = DecoratedBox(
      decoration: BoxDecoration(
        color: (dark ? p.inputFill : p.bgLayer1).withValues(
          alpha: blur == 0
              ? 1
              : dark
              ? .87
              : .84,
        ),
        borderRadius: corners,
        border: Border.all(
          color: Colors.white.withValues(alpha: dark ? .12 : .78),
          width: .8,
        ),
      ),
      child: Material(type: MaterialType.transparency, child: child),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: corners,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(
              alpha: dark
                  ? .28
                  : raised
                  ? .13
                  : .085,
            ),
            blurRadius: raised ? 36 : 24,
            offset: Offset(0, raised ? 9 : 5),
          ),
          BoxShadow(color: p.border, blurRadius: 3, offset: const Offset(0, 1)),
        ],
      ),
      child: ClipRRect(
        borderRadius: corners,
        child: blur == 0
            ? panel
            : BackdropFilter(
                filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
                child: panel,
              ),
      ),
    );
  }
}

Widget _menuMotion(
  Animation<double> animation,
  Alignment origin,
  Widget child,
) {
  final eased = animation.drive(CurveTween(curve: Curves.easeOutCubic));
  return FadeTransition(
    opacity: eased,
    child: ScaleTransition(
      alignment: origin,
      scale: Tween(begin: .80, end: 1.0).animate(eased),
      child: child,
    ),
  );
}

class _PhoneHeader extends StatelessWidget implements PreferredSizeWidget {
  const _PhoneHeader({
    required this.title,
    required this.inSession,
    required this.onNew,
    required this.onMenu,
  });
  final Widget title;
  final bool inSession;
  final VoidCallback onNew;
  final void Function(BuildContext) onMenu;

  static const height = 64.0;
  @override
  Size get preferredSize => const Size.fromHeight(height);

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final dark = p.brightness == Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRect(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 9, sigmaY: 9),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      p.bgBase.withValues(alpha: .98),
                      p.bgBase.withValues(alpha: .88),
                      p.bgBase.withValues(alpha: .62),
                    ],
                    stops: const [0, .55, 1],
                  ),
                ),
              ),
            ),
          ),
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                children: [
                  _FloatingPanel(
                    blur: 0,
                    child: _PressIcon(
                      label: MaterialLocalizations.of(
                        context,
                      ).openAppDrawerTooltip,
                      icon: inSession
                          ? Icons.chevron_left_rounded
                          : Icons.menu_rounded,
                      size: inSession ? 29 : 22,
                      onTap: Scaffold.of(context).openDrawer,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(child: title),
                  const SizedBox(width: 8),
                  _FloatingPanel(
                    blur: 0,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _PressIcon(
                          label: '新建会话',
                          icon: Icons.edit_square,
                          size: 20,
                          onTap: onNew,
                        ),
                        Builder(
                          builder: (anchor) => _PressIcon(
                            label: '会话与工作区',
                            icon: Icons.more_horiz_rounded,
                            onTap: () => onMenu(anchor),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

Widget _swapIcon(Widget child, Animation<double> animation) {
  final eased = animation.drive(CurveTween(curve: Curves.easeOutCubic));
  return FadeTransition(
    opacity: eased,
    child: ScaleTransition(
      scale: Tween(begin: .66, end: 1.0).animate(eased),
      child: child,
    ),
  );
}

class _PressIcon extends StatefulWidget {
  const _PressIcon({
    required this.icon,
    required this.label,
    required this.onTap,
    this.size = 24,
    this.color,
  });
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final Color? color;
  final double size;
  @override
  State<_PressIcon> createState() => _PressIconState();
}

class _PressIconState extends State<_PressIcon> {
  bool pressed = false;
  @override
  Widget build(BuildContext context) => Tooltip(
    message: widget.label,
    child: InkWell(
      customBorder: const CircleBorder(),
      onHighlightChanged: (value) => setState(() => pressed = value),
      onTap: widget.onTap,
      child: SizedBox.square(
        dimension: 44,
        child: AnimatedScale(
          duration: _motion(context, pressed ? 85 : 180),
          curve: Curves.easeOutCubic,
          scale: pressed ? .84 : 1,
          child: AnimatedSwitcher(
            duration: _motion(context, 195),
            transitionBuilder: _swapIcon,
            child: Icon(
              widget.icon,
              key: ValueKey(widget.icon),
              size: widget.size,
              color: widget.onTap == null
                  ? DshPalette.of(context).textTertiary.withValues(alpha: .5)
                  : widget.color ?? DshPalette.of(context).textPrimary,
            ),
          ),
        ),
      ),
    ),
  );
}
