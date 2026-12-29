part of 'main.dart';

IconData _configIcon(String category) => switch (category) {
  'permission' => Icons.shield_outlined,
  'mode' => Icons.account_tree_outlined,
  'model' => Icons.memory_outlined,
  'speed' => Icons.speed_outlined,
  'thought_level' || 'model_config' => Icons.psychology_outlined,
  'agent_team' => Icons.groups_outlined,
  _ => Icons.tune_outlined,
};

String _permissionText(String value, String fallback) => switch (value) {
  'read-only' => '仅可查看',
  'workspace-write' => '工作区内修改',
  'danger-full-access' || 'full-access' => '完全权限',
  'auto-review' => '自动审查',
  _ => fallback,
};
IconData _permissionGlyph(String value) => switch (value) {
  'read-only' => Icons.verified_user_outlined,
  'workspace-write' => Icons.edit_note_rounded,
  'danger-full-access' || 'full-access' => Icons.shield_outlined,
  _ => Icons.security_outlined,
};

String _configTitle(Map<String, dynamic> option) =>
    option['category'] == 'thought_level' && option['name'] == '思考'
    ? '推理等级'
    : '${option['name'] ?? option['id']}';

String _choiceLabel(Map<String, dynamic> opt, Map<String, dynamic> choice) {
  final value = '${choice['value'] ?? ''}';
  final name = '${choice['name'] ?? value}';
  return opt['category'] == 'permission' ? _permissionText(value, name) : name;
}

List<Map<String, dynamic>> _modelSettings(AppController controller) =>
    controller.sessionConfigOptions
        .where(
          (o) => const {
            'model',
            'thought_level',
            'model_config',
            'speed',
            'agent_team',
          }.contains(o['category']),
        )
        .toList();

Future<void> _openDshPicker(
  BuildContext anchor,
  AppController controller,
  List<Map<String, dynamic>> options, {
  bool overview = false,
}) async {
  final box = anchor.findRenderObject() as RenderBox;
  final rect = box.localToGlobal(Offset.zero) & box.size;
  final panel = _composerPanelOf(anchor);
  final session = controller.current?.id;
  final device = controller.active?.deviceId;
  bool valid() =>
      anchor.mounted &&
      controller.current?.id == session &&
      controller.active?.deviceId == device &&
      controller.sessionReady &&
      !controller.sessionReadOnly;
  if (options.isEmpty || !valid()) return;
  var current = overview ? null : options.first;
  var query = '';
  final result =
      await showGeneralDialog<(Map<String, dynamic>, Map<String, dynamic>)>(
        context: anchor,
        barrierDismissible: true,
        barrierLabel: '关闭菜单',
        barrierColor: Colors.transparent,
        transitionDuration: _motion(anchor, 210),
        transitionBuilder: (_, animation, _, child) =>
            _menuMotion(animation, Alignment.bottomCenter, child),
        pageBuilder: (context, _, _) => _FollowPanel(
          panel: panel,
          builder: (bounds) => ListenableBuilder(
            listenable: controller,
            builder: (context, _) => StatefulBuilder(
              builder: (context, update) {
                final p = DshPalette.of(context);
                final media = MediaQuery.of(context);
                final live = overview
                    ? _modelSettings(controller)
                    : controller.sessionConfigOptions
                          .where((item) => item['id'] == options.first['id'])
                          .toList();
                if (controller.current?.id != session ||
                    controller.active?.deviceId != device ||
                    live.isEmpty) {
                  final route = ModalRoute.of(context);
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (context.mounted && route != null && route.isActive) {
                      Navigator.of(context).removeRoute(route);
                    }
                  });
                  return const SizedBox.shrink();
                }
                final opt = current == null
                    ? null
                    : live
                          .where((item) => item['id'] == current?['id'])
                          .firstOrNull;
                final category = opt?['category'];
                final model = category == 'model';
                final permission = category == 'permission';
                final normalWidth =
                    (permission
                            ? 186.0
                            : model
                            ? 278.0
                            : opt == null
                            ? 282.0
                            : 216.0)
                        .clamp(0.0, media.size.width - 24);
                final width = bounds == null
                    ? normalWidth
                    : math.min(
                        bounds.width.clamp(0.0, media.size.width - 24),
                        bounds.width <= 480 ? bounds.width : 352.0,
                      );
                final minBottom =
                    math.max(media.viewInsets.bottom, media.padding.bottom) + 8;
                final bottom = (media.size.height - (bounds ?? rect).top + 8)
                    .clamp(
                      minBottom,
                      math.max(
                        minBottom,
                        media.size.height - media.padding.top - 160,
                      ),
                    )
                    .toDouble();
                final height =
                    (media.size.height - bottom - media.padding.top - 12).clamp(
                      0.0,
                      model ? 388.0 : 332.0,
                    );
                final left =
                    (permission
                            ? (bounds ?? rect).left
                            : (bounds ?? rect).right - width)
                        .clamp(12.0, media.size.width - width - 12);
                final base = TextStyle(
                  fontSize: 14,
                  height: 1.3,
                  color: p.textPrimary,
                  fontWeight: FontWeight.w500,
                );
                final sub = base.copyWith(
                  color: p.textTertiary,
                  fontSize: 13,
                  fontWeight: FontWeight.w400,
                );
                Widget row({
                  required String title,
                  String? value,
                  IconData? glyph,
                  bool selected = false,
                  required VoidCallback onTap,
                }) => Semantics(
                  selected: selected,
                  button: true,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(9),
                    onTap: onTap,
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 42),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(9),
                        color: selected ? p.hover : null,
                      ),
                      child: Row(
                        children: [
                          if (glyph != null) ...[
                            Icon(glyph, size: 17, color: p.textSecondary),
                            const SizedBox(width: 8),
                          ],
                          if (value != null)
                            ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: width * .46,
                              ),
                              child: Text(
                                title,
                                style: base,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            )
                          else
                            Expanded(
                              child: Text(title, style: base, softWrap: true),
                            ),
                          if (value != null) ...[
                            const SizedBox(width: 10),
                            Expanded(
                              flex: 2,
                              child: Text(
                                value,
                                style: sub,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.right,
                              ),
                            ),
                            Icon(
                              Icons.chevron_right_rounded,
                              color: p.textTertiary,
                              size: 17,
                            ),
                          ] else if (selected) ...[
                            const SizedBox(width: 6),
                            Icon(
                              Icons.check_rounded,
                              size: 18,
                              color: p.textPrimary,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                );
                final rows = <Widget>[];
                if (opt == null) {
                  for (final setting in live) {
                    final val = setting['currentValue'];
                    final chosen = asList(
                      setting['options'],
                    ).map(asMap).where((c) => c['value'] == val).firstOrNull;
                    rows.add(
                      row(
                        title: _configTitle(setting),
                        glyph: _configIcon('${setting['category']}'),
                        value: '${chosen?['name'] ?? val ?? ''}',
                        onTap: () => update(() {
                          current = setting;
                          query = '';
                        }),
                      ),
                    );
                  }
                } else {
                  final groups = <String, List<Map<String, dynamic>>>{};
                  for (final c in asList(opt['options']).map(asMap)) {
                    final group = model ? '${c['description'] ?? ''}' : '';
                    if (!'${_choiceLabel(opt, c)} $group'
                        .toLowerCase()
                        .contains(query)) {
                      continue;
                    }
                    groups.putIfAbsent(group, () => []).add(c);
                  }
                  for (final group in groups.entries) {
                    if (group.key.isNotEmpty) {
                      rows.add(
                        Container(
                          margin: const EdgeInsets.only(top: 4, bottom: 2),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: p.hover,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            group.key,
                            style: sub.copyWith(fontSize: 12),
                          ),
                        ),
                      );
                    }
                    for (final c in group.value) {
                      rows.add(
                        row(
                          title: _choiceLabel(opt, c),
                          selected: c['value'] == opt['currentValue'],
                          glyph: permission
                              ? _permissionGlyph('${c['value']}')
                              : null,
                          onTap: () => Navigator.pop(context, (opt, c)),
                        ),
                      );
                    }
                  }
                  if (rows.isEmpty) {
                    rows.add(
                      Padding(
                        padding: const EdgeInsets.all(18),
                        child: Text('没有匹配项', style: sub),
                      ),
                    );
                  }
                }
                return Stack(
                  children: [
                    Positioned(
                      left: left,
                      bottom: bottom,
                      width: width,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: height),
                        child: _FloatingPanel(
                          key: const ValueKey('composer-picker'),
                          radius: 22,
                          raised: true,
                          child: Padding(
                            padding: const EdgeInsets.all(6),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (overview && opt != null && height > 100)
                                  Row(
                                    children: [
                                      IconButton(
                                        tooltip: '返回模型设置',
                                        onPressed: () => update(() {
                                          current = null;
                                          query = '';
                                        }),
                                        icon: const Icon(
                                          Icons.chevron_left_rounded,
                                          size: 20,
                                        ),
                                      ),
                                      Expanded(
                                        child: model
                                            ? TextField(
                                                style: base,
                                                decoration:
                                                    const InputDecoration(
                                                      isDense: true,
                                                      border: InputBorder.none,
                                                      contentPadding:
                                                          EdgeInsets.symmetric(
                                                            vertical: 10,
                                                          ),
                                                      hintText: '搜索模型…',
                                                    ),
                                                onChanged: (s) => update(
                                                  () => query = s
                                                      .trim()
                                                      .toLowerCase(),
                                                ),
                                              )
                                            : Text(
                                                _configTitle(opt),
                                                style: base,
                                              ),
                                      ),
                                    ],
                                  ),
                                Flexible(
                                  child: Scrollbar(
                                    child: ListView(
                                      key: ValueKey((category, query)),
                                      primary: false,
                                      shrinkWrap: true,
                                      padding: EdgeInsets.zero,
                                      children: rows,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
  if (!anchor.mounted || result == null || !valid()) return;
  final (setting, choice) = result;
  if (choice['value'] == setting['currentValue']) return;
  if (setting['category'] == 'permission') {
    final yes = await showDialog<bool>(
      context: anchor,
      builder: (ctx) => AlertDialog(
        title: Text('切换权限为“${_choiceLabel(setting, choice)}”？'),
        content: Text('仅应用于当前桌面会话。\n${choice['description'] ?? ''}'.trim()),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('切换'),
          ),
        ],
      ),
    );
    if (yes != true || !valid()) return;
  }
  await controller.setSessionConfigOption('${setting['id']}', choice['value']);
}

class _ComposerAction extends StatelessWidget {
  const _ComposerAction(this.icon, this.label);
  final IconData icon;
  final String label;
  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(icon, size: 19, color: DshPalette.of(context).textSecondary),
      const SizedBox(width: 12),
      Flexible(child: Text(label, style: const TextStyle(fontSize: 14))),
    ],
  );
}
