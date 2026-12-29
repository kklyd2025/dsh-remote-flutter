import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'app_controller.dart';

class ComposerSuggestions extends StatefulWidget {
  const ComposerSuggestions({
    super.key,
    required this.input,
    required this.controller,
    required this.commands,
  });
  final TextEditingController input;
  final AppController controller;
  final Set<String> commands;

  @override
  State<ComposerSuggestions> createState() => _ComposerSuggestionsState();
}

class _ComposerSuggestionsState extends State<ComposerSuggestions> {
  Timer? timer;
  int revision = 0;
  List<String> paths = const [];
  String? query;

  @override
  void initState() {
    super.initState();
    widget.input.addListener(_changed);
    _changed();
  }

  @override
  void dispose() {
    timer?.cancel();
    widget.input.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final value = widget.input.value;
    final cursor = value.selection;
    final prefix = cursor.isValid && cursor.isCollapsed
        ? value.text.substring(0, cursor.end)
        : '';
    final next = RegExp(
      r'(?:^|\s)@([^\s@]{1,100})$',
    ).firstMatch(prefix)?.group(1);
    if (next == query) return;
    timer?.cancel();
    final token = ++revision;
    query = next;
    paths = const [];
    if (next == null) return;
    timer = Timer(const Duration(milliseconds: 300), () async {
      final matches = await widget.controller.searchFiles(
        next,
        namesOnly: true,
      );
      if (!mounted || token != revision) return;
      setState(() {
        paths = matches
            .where((m) => m['match'] == 'name' && m['directory'] != true)
            .map((m) => m['path'])
            .whereType<String>()
            .where((p) => !p.contains(RegExp(r'[\r\n"]')))
            .take(12)
            .toList();
      });
    });
  }

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: widget.input,
        builder: (_, value, child) {
          if (!value.selection.isCollapsed ||
              !value.selection.isValid ||
              (value.composing.isValid && !value.composing.isCollapsed)) {
            return const SizedBox.shrink();
          }
          final slash =
              value.text.startsWith('/') &&
              value.selection.end == value.text.length;
          final items = slash
              ? widget.commands.where(
                  (s) => s != value.text && s.startsWith(value.text),
                )
              : paths;
          if (items.isEmpty) return const SizedBox.shrink();
          return SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final item in items)
                  TextButton.icon(
                    icon: Icon(
                      slash
                          ? Icons.keyboard_command_key
                          : Icons.insert_drive_file_outlined,
                      size: 16,
                    ),
                    label: Text(item),
                    onPressed: () {
                      if (widget.input.value != value) return;
                      final end = value.selection.end;
                      final start = slash ? 0 : end - query!.length - 1;
                      final insert = slash
                          ? '$item '
                          : item.contains(' ')
                          ? '@"$item" '
                          : '@$item ';
                      widget.input.value = TextEditingValue(
                        text: value.text.replaceRange(start, end, insert),
                        selection: TextSelection.collapsed(
                          offset: start + insert.length,
                        ),
                      );
                    },
                  ),
              ],
            ),
          );
        },
      );
}
