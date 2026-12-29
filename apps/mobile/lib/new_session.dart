part of 'main.dart';

Future<void> _chooseNewSession(
  BuildContext context,
  AppController controller, {
  bool desktop = false,
}) async {
  final device = controller.deviceId;
  if (!controller.hasWorkspaceCatalog) {
    await controller.refreshSessions(expectedDeviceId: device);
    if (!context.mounted ||
        device != controller.deviceId ||
        !controller.connected ||
        !controller.hasSessionList) {
      return;
    }
    if (!controller.hasWorkspaceCatalog) {
      return controller.createSession(desktop: desktop);
    }
  }
  FocusScope.of(context).unfocus();
  final target = await showModalBottomSheet<DesktopWorkspace>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: DshPalette.of(context).bgLayer1,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (_) => _NewSessionSheet(controller, device),
  );
  if (target == null || device != controller.deviceId || !context.mounted) {
    return;
  }
  await controller.createSession(workspace: target);
}

class _NewSessionSheet extends StatefulWidget {
  const _NewSessionSheet(this.controller, this.device);
  final AppController controller;
  final String device;
  @override
  State<_NewSessionSheet> createState() => _NewSessionSheetState();
}

class _NewSessionSheetState extends State<_NewSessionSheet> {
  late final current = widget.controller.current?.workspaceId;
  late String? selected = current;
  final search = TextEditingController();

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final media = MediaQuery.of(context);
    final c = widget.controller;
    return Padding(
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: SafeArea(
        top: false,
        child: ListenableBuilder(
          listenable: c,
          builder: (context, _) {
            final catalog = widget.device == c.deviceId
                ? c.workspaces
                : const <String, DesktopWorkspace>{};
            final query = search.text.trim().toLowerCase();
            String title(DesktopWorkspace w) =>
                w.title.isEmpty ? _folderName(_folderPath(w.path)) : w.title;
            final entries =
                [
                      ?catalog[current],
                      ...catalog.values.where((w) => w.id != current),
                    ]
                    .where(
                      (w) =>
                          title(w).toLowerCase().contains(query) ||
                          w.path.toLowerCase().contains(query),
                    )
                    .toList();
            final target = entries.where((w) => w.id == selected).firstOrNull;
            final canCreate = target != null && c.connected && target.canCreate;
            return ConstrainedBox(
              constraints: BoxConstraints(maxHeight: media.size.height * .73),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 8),
                  Container(
                    width: 34,
                    height: 4,
                    decoration: BoxDecoration(
                      color: p.borderStrong,
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 4, 14, 6),
                    child: Row(
                      children: [
                        IconButton(
                          tooltip: '取消',
                          onPressed: () => Navigator.pop(context),
                          icon: const Icon(Icons.close_rounded, size: 21),
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            '新建会话',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 17,
                              color: p.textPrimary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        FilledButton(
                          onPressed: canCreate
                              ? () => Navigator.pop(context, target)
                              : null,
                          style: FilledButton.styleFrom(
                            backgroundColor: p.accent,
                            foregroundColor: p.onAccent,
                            padding: const EdgeInsets.symmetric(horizontal: 18),
                          ),
                          child: const Text('创建'),
                        ),
                      ],
                    ),
                  ),
                  if (catalog.length > 6 || query.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: TextField(
                        controller: search,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          hintText: '搜索工作区',
                          isDense: true,
                          filled: true,
                          fillColor: p.bgLayer2,
                          prefixIcon: const Icon(
                            Icons.search_rounded,
                            size: 20,
                          ),
                          suffixIcon: query.isEmpty
                              ? null
                              : IconButton(
                                  tooltip: '清空搜索',
                                  icon: const Icon(Icons.cancel, size: 17),
                                  onPressed: () => setState(search.clear),
                                ),
                          border: OutlineInputBorder(
                            borderSide: BorderSide.none,
                            borderRadius: BorderRadius.circular(14),
                          ),
                        ),
                      ),
                    ),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 14),
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
                          child: Text(
                            '选择工作区',
                            style: TextStyle(
                              color: p.textTertiary,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        if (entries.isEmpty)
                          Padding(
                            padding: const EdgeInsets.all(20),
                            child: Center(
                              child: Text(
                                catalog.isEmpty ? 'DSH 暂无可用工作区' : '没有匹配的工作区',
                              ),
                            ),
                          ),
                        for (final w in entries)
                          Material(
                            key: ValueKey('new-session-${w.id}'),
                            color: w == target
                                ? p.accent.withValues(alpha: .11)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(12),
                            child: ListTile(
                              dense: true,
                              minTileHeight: 48,
                              titleTextStyle: Theme.of(
                                context,
                              ).textTheme.bodyMedium,
                              selected: w == target,
                              enabled: w.canCreate,
                              selectedColor: p.accent,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                              minLeadingWidth: 20,
                              horizontalTitleGap: 12,
                              leading: Icon(
                                w == target
                                    ? Icons.folder_open_outlined
                                    : Icons.folder_outlined,
                                size: 20,
                              ),
                              title: Text(
                                title(w),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                              subtitle:
                                  !w.canCreate ||
                                      catalog.values.any(
                                        (other) =>
                                            other != w &&
                                            title(other) == title(w),
                                      )
                                  ? Text(
                                      !w.canCreate ? '目录不可用' : w.path,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    )
                                  : null,
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (current == w.id)
                                    Text(
                                      '当前',
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: p.textSecondary,
                                      ),
                                    ),
                                  const SizedBox(width: 10),
                                  if (w == target)
                                    Icon(
                                      Icons.check_rounded,
                                      size: 20,
                                      color: p.accent,
                                    ),
                                ],
                              ),
                              onTap: () {
                                FocusScope.of(context).unfocus();
                                setState(() => selected = w.id);
                              },
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
