part of 'main.dart';

IconData _requestIcon(PendingInteraction item) {
  final field = asMap(item.properties.values.firstOrNull);
  return switch (asMap(field['intent'])['kind']) {
    'approval' => Icons.shield_outlined,
    'plan-review' => Icons.checklist_rounded,
    _ =>
      item.request['native'] == true
          ? Icons.chat_bubble_outline_rounded
          : Icons.tune_rounded,
  };
}

class _ElicitationCard extends StatelessWidget {
  const _ElicitationCard({required this.item, required this.controller});
  final PendingInteraction item;
  final AppController controller;

  Future<void> _open(BuildContext context) async {
    final result = await _showInteractionSheet<Map<String, dynamic>>(
      context,
      (_) => _AnswerSheet(item, controller),
    );
    if (result != null &&
        identical(controller.interactions[item.eventId], item)) {
      await controller.answerElicitation(
        item,
        action: 'accept',
        content: result,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final busy = controller.answeringInteractions.contains(item.eventId);
    final native = item.request['native'] == true;
    final continued = item.request['continued'] == true;
    Widget secondary(String label, String action) => TextButton(
      onPressed: busy
          ? null
          : () => controller.answerElicitation(item, action: action),
      style: TextButton.styleFrom(foregroundColor: p.textSecondary),
      child: Text(label),
    );
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _RequestHeader(item.title, _requestIcon(item)),
          if (item.description.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                item.description,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  color: p.textSecondary,
                  height: 1.45,
                ),
              ),
            ),
          const SizedBox(height: 14),
          _ActionPill(
            '回答',
            primary: true,
            icon: Icons.edit_outlined,
            busy: busy,
            onPressed: () => _open(context),
          ),
          if (!native)
            Wrap(
              alignment: WrapAlignment.spaceAround,
              children: [
                secondary('暂不回答', 'cancel'),
                secondary('明确拒绝', 'decline'),
              ],
            )
          else if (!continued)
            secondary('转到电脑处理', 'cancel'),
        ],
      ),
    );
  }
}

class _AnswerChoice extends StatelessWidget {
  const _AnswerChoice({
    required this.label,
    required this.description,
    required this.checked,
    required this.multi,
    required this.onTap,
  });
  final String label;
  final String description;
  final bool checked;
  final bool multi;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    final duration = _motion(context, 180);
    final radius = BorderRadius.circular(16);
    return Semantics(
      checked: checked,
      inMutuallyExclusiveGroup: !multi,
      child: AnimatedContainer(
        duration: duration,
        curve: Curves.easeOutCubic,
        decoration: BoxDecoration(
          color: checked
              ? p.infoSurface
              : p.textPrimary.withValues(alpha: .055),
          border: Border.all(color: checked ? p.accent : Colors.transparent),
          borderRadius: radius,
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            borderRadius: radius,
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 13,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    AnimatedContainer(
                      duration: duration,
                      curve: Curves.easeOutCubic,
                      width: 20,
                      height: 20,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(multi ? 6 : 10),
                        color: checked ? p.accent : Colors.transparent,
                        border: Border.all(
                          width: 1.5,
                          color: checked ? p.accent : p.textTertiary,
                        ),
                      ),
                      child: AnimatedSwitcher(
                        duration: duration,
                        transitionBuilder: _swapIcon,
                        child: checked
                            ? Icon(
                                Icons.check_rounded,
                                size: 16,
                                color: p.brightness == Brightness.dark
                                    ? p.bgBase
                                    : p.onAccent,
                              )
                            : null,
                      ),
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          AnimatedSwitcher(
                            duration: duration,
                            layoutBuilder: (child, old) => Stack(
                              alignment: Alignment.centerLeft,
                              children: [...old, ?child],
                            ),
                            child: Text(
                              label,
                              key: ValueKey(label),
                              style: TextStyle(
                                fontSize: 15,
                                height: 1.4,
                                color: p.textPrimary,
                              ),
                            ),
                          ),
                          if (description.isNotEmpty)
                            Text(
                              description,
                              style: TextStyle(
                                fontSize: 13,
                                height: 1.45,
                                color: p.textSecondary,
                              ),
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
      ),
    );
  }
}

InputDecoration _answerInput(
  DshPalette p, {
  String? label,
  String? hint,
  String? helper,
}) {
  final border = OutlineInputBorder(
    borderRadius: BorderRadius.circular(16),
    borderSide: BorderSide(color: p.borderStrong),
  );
  return InputDecoration(
    labelText: label,
    hintText: hint,
    helperText: helper,
    helperMaxLines: 6,
    filled: true,
    fillColor: p.textPrimary.withValues(alpha: .035),
    contentPadding: const EdgeInsets.all(14),
    border: border,
    enabledBorder: border,
    focusedBorder: border.copyWith(
      borderSide: BorderSide(color: p.accent, width: 1.4),
    ),
  );
}

class _AnswerSheet extends StatefulWidget {
  const _AnswerSheet(this.item, this.controller);
  final PendingInteraction item;
  final AppController controller;
  @override
  State<_AnswerSheet> createState() => _AnswerSheetState();
}

// Keep unfinished answers only for the lifetime of this request. Never
// restore an approval or a "remember my decision" choice.
class _AnswerDraft {
  final answers =
      <String, ({List<dynamic> selected, String custom, bool skipped})>{};
}

final _answerDrafts = Expando<_AnswerDraft>();

class _AnswerSheetState extends State<_AnswerSheet> {
  final form = GlobalKey<FormState>();
  final values = <String, dynamic>{};
  final text = <String, TextEditingController>{};
  final skipped = <String>{};
  final remembered = <String>{};
  PendingInteraction get item => widget.item;
  @override
  void initState() {
    super.initState();
    for (final e in item.properties.entries) {
      final prop = asMap(e.value);
      final type = prop['type'];
      if (type == 'question' || type == 'array') {
        values[e.key] = [...asList(prop['default'])];
      } else if (prop.containsKey('default')) {
        values[e.key] = prop['default'];
      } else if (type == 'boolean') {
        values[e.key] = false;
      }
      final draft = _answerDrafts[item]?.answers[e.key];
      if (draft != null) {
        values[e.key] = [...draft.selected];
        if (draft.skipped) skipped.add(e.key);
      }
      text[e.key] = TextEditingController(
        text:
            draft?.custom ??
            (type == 'question' ? '' : '${prop['default'] ?? ''}'),
      );
    }
    widget.controller.addListener(_check);
  }

  void _check() {
    if (!identical(widget.controller.interactions[item.eventId], item)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ModalRoute.of(context)?.isCurrent == true) {
          Navigator.pop(context);
        }
      });
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_check);
    if (identical(widget.controller.interactions[item.eventId], item)) {
      final draft = _AnswerDraft();
      for (final entry in item.properties.entries) {
        final prop = asMap(entry.value);
        if (prop['type'] != 'question' || asMap(prop['intent']).isNotEmpty) {
          continue;
        }
        final name = entry.key;
        draft.answers[name] = (
          selected: [...asList(values[name])],
          custom: text[name]!.text,
          skipped: skipped.contains(name),
        );
      }
      _answerDrafts[item] = draft;
    }
    for (final c in text.values) {
      c.dispose();
    }
    super.dispose();
  }

  Widget _field(String name, Map<String, dynamic> prop) {
    final palette = DshPalette.of(context);
    final type = prop['type'];
    final required = item.requiredFields.contains(name);
    final title = '${prop['title'] ?? name}';
    final description = '${prop['description'] ?? ''}';
    final native = type == 'question';
    final multi = type == 'array' || prop['multiple'] == true;
    final intent = asMap(prop['intent']);
    final approval = intent['kind'] == 'approval';
    final remember = asMap(intent['remember']);
    final choices = asList(prop['choices']).map(asMap).toList();
    final label = required && !native ? '$title *' : title;
    final value = values[name];
    final selected = native || multi ? asList(value) : [?value];
    final input = text[name]!;
    if (type == 'boolean' && choices.isEmpty) {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(label),
        subtitle: description.isEmpty ? null : Text(description),
        value: value == true,
        onChanged: (v) => setState(() => values[name] = v),
      );
    }
    if (!native && !multi && choices.isEmpty) {
      final number = type == 'number' || type == 'integer';
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextFormField(
            controller: input,
            minLines: 1,
            maxLines: number ? 1 : 4,
            keyboardType: number
                ? TextInputType.numberWithOptions(
                    signed: true,
                    decimal: type == 'number',
                  )
                : TextInputType.text,
            decoration: _answerInput(
              palette,
              label: label,
              helper: description.isEmpty ? null : description,
            ),
            validator: (raw) {
              final s = raw ?? '';
              if (s.trim().isEmpty) return required ? '请填写$title' : null;
              if (number) {
                final n = type == 'integer'
                    ? int.tryParse(s.trim())
                    : double.tryParse(s.trim());
                if (n == null || !n.isFinite) {
                  return type == 'integer' ? '请输入整数' : '请输入数字';
                }
                if (prop['minimum'] != null && n < prop['minimum']) {
                  return '最小值为 ${prop['minimum']}';
                }
                if (prop['maximum'] != null && n > prop['maximum']) {
                  return '最大值为 ${prop['maximum']}';
                }
              }
              if (prop['minLength'] != null && s.length < prop['minLength']) {
                return '至少输入 ${prop['minLength']} 个字符';
              }
              if (prop['maxLength'] != null && s.length > prop['maxLength']) {
                return '最多输入 ${prop['maxLength']} 个字符';
              }
              return null;
            },
            onSaved: (raw) {
              if (raw == null || raw.trim().isEmpty) {
                values.remove(name);
                return;
              }
              values[name] = switch (type) {
                'integer' => int.parse(raw.trim()),
                'number' => double.parse(raw.trim()),
                _ => raw,
              };
            },
          ),
        ],
      );
    }
    return FormField<bool>(
      key: ValueKey(name),
      validator: (_) {
        if (skipped.contains(name)) return null;
        final count = native || multi
            ? asList(values[name]).length
            : values[name] == null
            ? 0
            : 1;
        if (native && count == 0 && input.text.trim().isEmpty) {
          return approval ? '请选择授权方式' : '请选择或填写回答';
        }
        if (!native && !multi && required && count == 0) return '请选择$title';
        if (type == 'array') {
          final min = prop['minItems'] ?? 0;
          if ((required || count > 0) && count < min) return '请至少选择 $min 项';
          if (count > (prop['maxItems'] ?? choices.length)) {
            return '最多选择 ${prop['maxItems']} 项';
          }
        }
        return null;
      },
      builder: (state) {
        void change(VoidCallback fn) {
          setState(fn);
          state.didChange(true);
          if (state.hasError) state.validate();
        }

        final buttons = approval
            ? [
                for (final action in ['approve', 'reject'])
                  choices.firstWhere(
                    (o) =>
                        o['value'] ==
                        (remembered.contains(name) ? remember : intent)[action],
                  ),
              ]
            : choices;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (native &&
                '${prop['header'] ?? ''}'.isNotEmpty &&
                prop['header'] != item.title)
              Text(
                '${prop['header']}',
                style: TextStyle(color: palette.textTertiary, fontSize: 13),
              ),
            Text(
              label,
              style: TextStyle(
                fontSize: 16,
                height: 1.4,
                fontWeight: FontWeight.w600,
                color: palette.textPrimary,
              ),
            ),
            if (description.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 7),
                child: MarkdownBody(
                  data: description,
                  selectable: true,
                  styleSheet: dshMarkdownStyle(context),
                ),
              ),
            if (multi)
              Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Text(
                  type == 'array'
                      ? '可多选，最多 ${prop['maxItems'] ?? choices.length} 项'
                      : '可多选，也可以补充说明',
                  style: TextStyle(color: palette.textTertiary, fontSize: 13),
                ),
              ),
            const SizedBox(height: 8),
            for (final c in buttons)
              Builder(
                builder: (context) {
                  final key = c['value'];
                  final checked = selected.contains(key);
                  void choose() => change(() {
                    skipped.remove(name);
                    if (multi) {
                      final next = [...asList(values[name])];
                      if (!next.remove(key)) next.add(key);
                      values[name] = next;
                    } else if (native) {
                      values[name] = [key];
                      input.clear();
                    } else {
                      values[name] = !required && checked ? null : key;
                    }
                  });
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _AnswerChoice(
                      label: '${c['title'] ?? key}',
                      description: '${c['description'] ?? ''}',
                      checked: checked,
                      multi: multi,
                      onTap: choose,
                    ),
                  );
                },
              ),
            if (approval && remember.isNotEmpty)
              _RememberChoice(
                value: remembered.contains(name),
                onChanged: (v) => change(() {
                  if (v == true) {
                    remembered.add(name);
                  } else {
                    remembered.remove(name);
                  }
                  values[name] = [];
                }),
              ),
            if (native && !approval)
              TextFormField(
                controller: input,
                minLines: 1,
                maxLines: 4,
                decoration: _answerInput(
                  palette,
                  hint: choices.isEmpty
                      ? '输入回答…'
                      : multi
                      ? '补充说明…'
                      : '其他回答…',
                ),
                onChanged: (_) => change(() {
                  skipped.remove(name);
                  if (!multi) values[name] = [];
                }),
              ),
            if (native && intent.isEmpty)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => change(() {
                    if (!skipped.remove(name)) {
                      skipped.add(name);
                      values[name] = [];
                      input.clear();
                    }
                  }),
                  child: AnimatedSwitcher(
                    duration: _motion(context, 165),
                    child: Text(
                      skipped.contains(name) ? '撤销跳过' : '跳过此题',
                      key: ValueKey(skipped.contains(name)),
                    ),
                  ),
                ),
              ),
            AnimatedSwitcher(
              duration: _motion(context, 160),
              child: state.hasError
                  ? Semantics(
                      liveRegion: true,
                      child: Text(
                        state.errorText!,
                        style: TextStyle(color: palette.error),
                      ),
                    )
                  : null,
            ),
          ],
        );
      },
    );
  }

  void submit() {
    if (!form.currentState!.validate()) {
      final bad = form.currentState!.validateGranularly();
      if (bad.isNotEmpty) Scrollable.ensureVisible(bad.first.context);
      return;
    }
    form.currentState!.save();
    final result = <String, dynamic>{};
    for (final e in item.properties.entries) {
      final k = e.key;
      final value = values[k];
      if (asMap(e.value)['type'] == 'question') {
        result[k] = {
          'selected': value,
          if (text[k]!.text.trim().isNotEmpty) 'custom': text[k]!.text.trim(),
          if (skipped.contains(k)) 'skipped': true,
        };
      } else if (value != null &&
          !(value is List &&
              value.isEmpty &&
              !item.requiredFields.contains(k))) {
        result[k] = value;
      }
    }
    Navigator.pop(context, result);
  }

  @override
  Widget build(BuildContext context) {
    final p = DshPalette.of(context);
    return _RequestSheetBody(
      title: item.title,
      icon: _requestIcon(item),
      footer: _ActionPill(
        '提交回答',
        primary: true,
        icon: Icons.arrow_upward_rounded,
        onPressed: submit,
      ),
      child: Form(
        key: form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (item.request['native'] != true && item.description.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  item.description,
                  style: TextStyle(color: p.textSecondary, height: 1.4),
                ),
              ),
            for (final e in item.properties.entries)
              Padding(
                padding: const EdgeInsets.only(bottom: 6, top: 6),
                child: _field(e.key, asMap(e.value)),
              ),
          ],
        ),
      ),
    );
  }
}
