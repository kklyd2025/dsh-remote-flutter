part of 'main.dart';

/// 原样保留日志、命令输出和用户消息，不按 Markdown 重新排版。
class _FileReferenceText extends StatefulWidget {
  const _FileReferenceText(
    this.text, {
    required this.style,
    required this.onLink,
  });
  final String text;
  final TextStyle style;
  final void Function(String, String?, String) onLink;
  @override
  State<_FileReferenceText> createState() => _FileReferenceTextState();
}

class _FileReferenceTextState extends State<_FileReferenceText> {
  final taps = <TapGestureRecognizer>[];
  late List<Match> matches;

  void _clear() {
    for (final tap in taps) {
      tap.dispose();
    }
    taps.clear();
  }

  void _parse() {
    _clear();
    matches = WorkspaceFileSyntax.plainMatches(widget.text).take(200).toList();
    for (final match in matches) {
      final label = match[0]!;
      taps.add(
        TapGestureRecognizer()
          ..onTap = () =>
              widget.onLink(label, WorkspaceFileSyntax.target(label), ''),
      );
    }
  }

  @override
  void initState() {
    super.initState();
    _parse();
  }

  @override
  void didUpdateWidget(_FileReferenceText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.text != oldWidget.text) _parse();
  }

  @override
  void dispose() {
    _clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (matches.isEmpty) {
      return SelectableText(widget.text, style: widget.style);
    }
    final style = TextStyle(
      color: DshPalette.of(context).link,
      decoration: TextDecoration.underline,
    );
    final spans = <TextSpan>[];
    var start = 0;
    for (final (i, m) in matches.indexed) {
      if (start < m.start) {
        spans.add(TextSpan(text: widget.text.substring(start, m.start)));
      }
      spans.add(TextSpan(text: m[0], style: style, recognizer: taps[i]));
      start = m.end;
    }
    if (start < widget.text.length) {
      spans.add(TextSpan(text: widget.text.substring(start)));
    }
    return SelectionArea(
      child: Text.rich(TextSpan(children: spans), style: widget.style),
    );
  }
}

void _openDocumentLink(
  BuildContext context,
  AppController c,
  String? href, {
  String? from,
}) {
  if (href == null || c.current == null) return;
  final messenger = ScaffoldMessenger.of(context);
  if (RegExp(r'^https?://', caseSensitive: false).hasMatch(href)) {
    messenger.showSnackBar(
      SnackBar(
        content: Text(href, maxLines: 2, overflow: TextOverflow.ellipsis),
        action: SnackBarAction(
          label: '复制链接',
          onPressed: () => Clipboard.setData(ClipboardData(text: href)),
        ),
      ),
    );
    return;
  }
  try {
    final byName =
        from == null && href.startsWith(WorkspaceFileSyntax.namePrefix);
    final root = c.current!.cwd;
    final link = resolveDocumentLink(
      byName ? href.substring(WorkspaceFileSyntax.namePrefix.length) : href,
      root,
      from: from,
    );
    if (byName && link.path.contains('/')) throw const FormatException('文件名无效');
    final origin = (c.deviceId, c.current!.id, root);
    FocusScope.of(context).unfocus();
    Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => _DocumentPage(
          c,
          link.path,
          link.line,
          link.endLine,
          byName,
          origin,
        ),
      ),
    );
  } on FormatException catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
  } on ArgumentError {
    messenger.showSnackBar(const SnackBar(content: Text('无法识别文件路径')));
  }
}

Future<void> _shareDocument(BuildContext context, FilePreview file) async {
  final name = file.path.split(RegExp(r'[/\\]')).last;
  final box = context.findRenderObject() as RenderBox?;
  try {
    final data = file.data == null
        ? utf8.encode(file.text ?? '')
        : base64Decode(file.data!);
    await SharePlus.instance.share(
      ShareParams(
        title: name,
        files: [
          cross_file.XFile.fromData(
            data,
            name: name,
            mimeType: file.mediaType ?? 'text/plain',
          ),
        ],
        fileNameOverrides: [name],
        sharePositionOrigin: box == null
            ? null
            : box.localToGlobal(Offset.zero) & box.size,
      ),
    );
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('无法分享文件')));
    }
  }
}

class _DocumentPage extends StatefulWidget {
  const _DocumentPage(
    this.controller,
    this.path,
    this.line,
    this.endLine,
    this.byName,
    this.origin,
  );
  final AppController controller;
  final String path;
  final int line;
  final int? endLine;
  final bool byName;
  final (String, String, String) origin;
  @override
  State<_DocumentPage> createState() => _DocumentPageState();
}

class _DocumentPageState extends State<_DocumentPage> {
  double progress = 0;
  String? selected;
  List<String> choices = const [];
  bool get stale {
    if (!mounted) return true;
    final c = widget.controller;
    return widget.origin != (c.deviceId, c.current?.id, c.current?.cwd);
  }

  Future<FilePreview?> _load() async {
    progress = 0;
    if (stale) return null;
    if (widget.byName && selected == null) {
      final results = await widget.controller.searchFiles(
        widget.path,
        namesOnly: true,
        directory: '.',
      );
      if (stale) return null;
      final root = widget.origin.$3;
      final windows = RegExp(r'^[a-zA-Z]:[/\\]').hasMatch(root);
      String key(String s) => windows ? s.toLowerCase() : s;
      final paths = <String>{};
      for (final result in results) {
        final path = result['path'];
        if (path is! String || result['directory'] == true) continue;
        if (key(path.split(RegExp(r'[/\\]')).last) != key(widget.path)) {
          continue;
        }
        try {
          paths.add(resolveDocumentLink(Uri.encodeComponent(path), root).path);
        } on FormatException {
          continue;
        }
      }
      if (paths.isEmpty) {
        throw GatewayError('no-match', '未找到同名文件');
      }
      // 旧版 Bridge 最多返回 12 条，截断时也让用户确认路径。
      if (paths.length > 1 || results.length >= 12) {
        choices = paths.toList()..sort();
        return null;
      }
      selected = paths.single;
    }
    return widget.controller.readPreview(
      selected ?? widget.path,
      cancelled: () => stale,
      progress: (value) {
        if (mounted) setState(() => progress = value);
      },
    );
  }

  late Future<FilePreview?> request = _load();
  @override
  void initState() {
    super.initState();
    // 在打开时固定当前会话，重试不能将同名相对路径发到另一台电脑。
    widget.controller.addListener(_sessionChanged);
    if (stale) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _sessionChanged());
    }
  }

  void _sessionChanged() {
    if (mounted && stale) {
      final route = ModalRoute.of(context);
      if (route != null && route.isActive) {
        Navigator.of(context).removeRoute(route);
      }
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_sessionChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    return FutureBuilder<FilePreview?>(
      future: request,
      builder: (context, snapshot) {
        final file = snapshot.data;
        final parts = (selected ?? widget.path).split('/');
        final name = parts.removeLast();
        return Scaffold(
          appBar: AppBar(
            titleSpacing: 0,
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (parts.isNotEmpty)
                  Text(
                    parts.join('/'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: p.textTertiary),
                  ),
              ],
            ),
            actions: [
              if (file != null && (file.data != null || file.text != null))
                Builder(
                  builder: (anchor) => IconButton(
                    tooltip: '保存或分享文件',
                    icon: const Icon(Icons.ios_share_outlined, size: 21),
                    onPressed: () => _shareDocument(anchor, file),
                  ),
                ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                Divider(height: 1, color: p.borderStrong),
                Expanded(
                  child: snapshot.hasError
                      ? _readFailure(
                          snapshot.error,
                          () => setState(() => request = _load()),
                        )
                      : choices.isNotEmpty && selected == null
                      ? ListView(
                          children: [
                            const ListTile(title: Text('请选择要打开的文件')),
                            for (final path in choices)
                              ListTile(
                                leading: const Icon(
                                  Icons.insert_drive_file_outlined,
                                ),
                                title: Text(path),
                                onTap: () => setState(() {
                                  selected = path;
                                  request = _load();
                                }),
                              ),
                          ],
                        )
                      : file == null
                      ? _ReadingDocument(
                          progress == 0
                              ? '正在读取文件'
                              : '正在读取文件  ${(progress * 100).round()}%',
                        )
                      : _documentBody(
                          context,
                          widget.controller,
                          file,
                          widget.line,
                          endLine: widget.endLine,
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

Widget _readFailure(Object? error, VoidCallback retry) {
  final message = switch (error is GatewayError ? error.code : '') {
    'no-match' => '在当前工作区的搜索结果中未找到同名文件',
    'path-outside-workspace' => '文件不在当前工作区内',
    'file-too-large' => '文件超过 10 MiB，无法预览',
    'file-changed' => '文件已更新，请重新读取',
    'timeout' => '读取超时，请检查连接后重试',
    'not-a-file' => '这是一个目录，请在文件页查看',
    'ENOENT' => '文件已移动或不存在',
    'EACCES' || 'EPERM' => '电脑端没有读取权限',
    _ => error is GatewayError ? '读取失败（${error.code}）' : '读取失败，请检查连接和文件路径',
  };
  return Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.insert_drive_file_outlined, size: 32),
        const SizedBox(height: 12),
        Text(message),
        TextButton(onPressed: retry, child: const Text('重试')),
      ],
    ),
  );
}

class _ReadingDocument extends StatelessWidget {
  const _ReadingDocument(this.label);
  final String label;
  @override
  Widget build(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox.square(
          dimension: 22,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        const SizedBox(height: 12),
        Text(
          label,
          style: TextStyle(
            color: DshPalette.of(context).textSecondary,
            fontSize: 13,
          ),
        ),
      ],
    ),
  );
}

Widget _documentBody(
  BuildContext context,
  AppController c,
  FilePreview file,
  int line, {
  int? endLine,
}) {
  if (file.kind == 'image' && file.data != null) {
    return InteractiveViewer(
      maxScale: 6,
      child: Center(child: Image.memory(base64Decode(file.data!))),
    );
  }
  if (file.path.toLowerCase().endsWith('.xlsx') && file.data != null) {
    return _WorkbookView(file.data!, key: ObjectKey(file));
  }
  if (file.text == null) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Text(
          file.data != null
              ? '此类型暂不支持预览，可通过分享在其他应用中打开'
              : file.bytes > 8388608
              ? '二进制文件超过 8 MiB，无法传输'
              : '未收到文件内容，请更新电脑端 Bridge',
          textAlign: TextAlign.center,
        ),
      ),
    );
  }
  if (file.language == 'markdown' &&
      file.bytes < 200000 &&
      line == 1 &&
      endLine == null) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: MarkdownBody(
        data: file.text!,
        selectable: true,
        styleSheet: dshMarkdownStyle(context),
        onTapLink: (text, href, title) =>
            _openDocumentLink(context, c, href, from: file.path),
        sizedImageBuilder: (config) => Text(config.alt ?? config.title ?? '图片'),
      ),
    );
  }
  return _CodeLines(file.text!, line, endLine, key: ObjectKey(file));
}

class _CodeLines extends StatefulWidget {
  const _CodeLines(this.text, this.line, this.endLine, {super.key});
  final String text;
  final int line;
  final int? endLine;
  @override
  State<_CodeLines> createState() => _CodeLinesState();
}

class _CodeLinesState extends State<_CodeLines> {
  late final lines = const LineSplitter().convert(widget.text);
  late final columns = lines.fold<int>(
    0,
    (n, line) => math.max(n, line.length),
  );
  final scroll = ScrollController();
  @override
  void initState() {
    super.initState();
    if (widget.line > 1) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !scroll.hasClients) return;
        scroll.jumpTo(
          ((widget.line - 3) * _height).clamp(
            0.0,
            scroll.position.maxScrollExtent,
          ),
        );
      });
    }
  }

  double get _height =>
      (MediaQuery.textScalerOf(context).scale(13) * 1.65).ceilToDouble();
  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (lines.isEmpty) return const Center(child: Text('空文件'));
    final p = DshPalette.of(context);
    final unit = MediaQuery.textScalerOf(context).scale(13);
    return LayoutBuilder(
      builder: (context, size) => Scrollbar(
        controller: scroll,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: math.max(size.maxWidth, unit * (columns + 10)),
            child: SelectionArea(
              child: ListView.builder(
                controller: scroll,
                itemExtent: _height,
                itemCount: lines.length,
                padding: const EdgeInsets.symmetric(vertical: 10),
                itemBuilder: (context, i) => ColoredBox(
                  color:
                      (widget.line > 1 || widget.endLine != null) &&
                          i + 1 >= widget.line &&
                          i + 1 <= (widget.endLine ?? widget.line)
                      ? p.accent.withValues(alpha: .13)
                      : Colors.transparent,
                  child: Row(
                    children: [
                      SizedBox(
                        width:
                            unit * (lines.length.toString().length * .65 + 1.1),
                        child: Text(
                          '${i + 1}',
                          textAlign: TextAlign.end,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: p.textTertiary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Text(
                          lines[i].replaceAll('\t', '  '),
                          softWrap: false,
                          maxLines: 1,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 13,
                            color: p.textPrimary,
                          ),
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
}

class _WorkbookView extends StatefulWidget {
  const _WorkbookView(this.encoded, {super.key});
  final String encoded;
  @override
  State<_WorkbookView> createState() => _WorkbookViewState();
}

class _WorkbookViewState extends State<_WorkbookView> {
  late Future<SheetPage> request = compute(readSheet, (widget.encoded, null));
  Future<void> _choose(SheetPage sheet) async {
    final next = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: sheet.names.length,
          itemBuilder: (context, i) => ListTile(
            leading: const Icon(Icons.grid_on_outlined, size: 18),
            title: Text(
              sheet.names[i],
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            selected: i == sheet.index,
            trailing: i == sheet.index ? const Icon(Icons.check_rounded) : null,
            onTap: () => Navigator.pop(context, i),
          ),
        ),
      ),
    );
    if (mounted && next != null && next != sheet.index) {
      setState(() => request = compute(readSheet, (widget.encoded, next)));
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<SheetPage>(
    future: request,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const _ReadingDocument('正在读取工作表');
      }
      if (snapshot.hasError) {
        return const Center(child: Text('无法预览该工作表，可分享原文件到其他应用'));
      }
      final sheet = snapshot.requireData;
      final p = DshPalette.of(context);
      return Column(
        children: [
          InkWell(
            onTap: () => _choose(sheet),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
              child: Row(
                children: [
                  Icon(Icons.grid_on_rounded, size: 18, color: p.success),
                  const SizedBox(width: 9),
                  Flexible(
                    child: Text(
                      sheet.names[sheet.index],
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                  ),
                  const Icon(Icons.expand_more_rounded, size: 18),
                  const SizedBox(width: 12),
                  Text(
                    '${sheet.index + 1} / ${sheet.names.length}',
                    style: TextStyle(fontSize: 12, color: p.textTertiary),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: sheet.rows == 0
                ? const Center(child: Text('空工作表'))
                : _SheetGrid(sheet, key: ValueKey(sheet.index)),
          ),
        ],
      );
    },
  );
}

class _SheetGrid extends StatefulWidget {
  const _SheetGrid(this.sheet, {super.key});
  final SheetPage sheet;
  @override
  State<_SheetGrid> createState() => _SheetGridState();
}

class _SheetGridState extends State<_SheetGrid> {
  final horizontal = ScrollController();
  static const width = 118.0;
  int first = 0;
  @override
  void initState() {
    super.initState();
    horizontal.addListener(() {
      final next = math.max(0, (horizontal.offset / width).floor() - 1);
      if (first != next) setState(() => first = next);
    });
  }

  @override
  void dispose() {
    horizontal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final sheet = widget.sheet;
    final height = math.max(
      34.0,
      MediaQuery.textScalerOf(context).scale(13) * 2,
    );
    return LayoutBuilder(
      builder: (context, box) {
        final end = math.min(
          sheet.columns,
          first + (box.maxWidth / width).ceil() + 3,
        );
        Widget cell(int r, int c) {
          final title = c < 0 || r < 0;
          final value = c < 0
              ? (r < 0 ? '' : '${r + 1}')
              : r < 0
              ? columnName(c)
              : sheet.cells[r]?[c] ?? '';
          return GestureDetector(
            onTap: title || value.isEmpty
                ? null
                : () => showModalBottomSheet<void>(
                    context: context,
                    showDragHandle: true,
                    builder: (context) => SafeArea(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${columnName(c)}${r + 1}',
                              style: TextStyle(color: p.textTertiary),
                            ),
                            const SizedBox(height: 10),
                            SelectableText(value),
                          ],
                        ),
                      ),
                    ),
                  ),
            child: Container(
              width: c < 0 ? 48 : width,
              height: height,
              alignment: title ? Alignment.center : Alignment.centerLeft,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              decoration: BoxDecoration(
                color: title ? p.bgLayer2 : p.bgBase,
                border: Border(
                  right: BorderSide(color: p.borderStrong, width: .5),
                  bottom: BorderSide(color: p.borderStrong, width: .5),
                ),
              ),
              child: Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: title ? 11 : 13,
                  color: title ? p.textSecondary : p.textPrimary,
                ),
              ),
            ),
          );
        }

        Widget row(int r) => Row(
          children: [
            cell(r, -1),
            SizedBox(width: first * width),
            for (var i = first; i < end; i++) cell(r, i),
          ],
        );
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          controller: horizontal,
          child: SizedBox(
            width: 48 + sheet.columns * width,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                row(-1),
                Expanded(
                  child: ListView.builder(
                    itemExtent: height,
                    itemCount: sheet.rows,
                    itemBuilder: (_, i) => row(i),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
