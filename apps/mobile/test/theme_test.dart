import 'package:dsh_remote/app_controller.dart';
import 'package:dsh_remote/dsh_theme.dart';
import 'package:dsh_remote/main.dart';
import 'package:dsh_remote/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Color? _firstTextColor(InlineSpan span) {
  if (span is TextSpan) {
    final color = span.style?.color;
    if (color != null) return color;
    for (final child in span.children ?? const <InlineSpan>[]) {
      final nested = _firstTextColor(child);
      if (nested != null) return nested;
    }
  }
  return null;
}

Future<void> _pumpChat(
  WidgetTester tester,
  AppController controller, {
  required Brightness brightness,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildDshTheme(Brightness.light),
      darkTheme: buildDshTheme(Brightness.dark),
      themeMode: brightness == Brightness.dark
          ? ThemeMode.dark
          : ThemeMode.light,
      home: Scaffold(body: ChatView(controller)),
    ),
  );
  await tester.pump();
  // MaterialApp 会对 ThemeData 做 200ms 的过渡动画，等颜色真正落到浅色/深色终态。
  await tester.pump(const Duration(milliseconds: 300));
}

Color? _colorForText(WidgetTester tester, String needle) {
  // flutter_markdown 仍基于旧 material 的 SelectableText；它与 material_ui 的同名类
  // 不是同一个 runtimeType，因此按 runtimeType 名称读取其 textSpan。
  for (final widget in tester.allWidgets) {
    if (widget.runtimeType.toString() != 'SelectableText') continue;
    if (widget is SelectableText && (widget.data?.contains(needle) ?? false)) {
      return widget.style?.color;
    }
    final dynamic selectable = widget;
    final InlineSpan? span = selectable.textSpan as InlineSpan?;
    if (span != null && span.toPlainText().contains(needle)) {
      return _firstTextColor(span);
    }
  }
  for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
    if (rich.text.toPlainText().contains(needle)) {
      return _firstTextColor(rich.text);
    }
  }
  return null;
}

void main() {
  testWidgets('DSH 深色与浅色主题使用桌面端同一套语义色', (tester) async {
    final dark = buildDshTheme(Brightness.dark);
    final light = buildDshTheme(Brightness.light);
    DshPalette? darkPalette;
    await tester.pumpWidget(
      MaterialApp(
        theme: dark,
        home: Builder(
          builder: (context) {
            darkPalette = DshPalette.of(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(darkPalette?.brightness, Brightness.dark);
    expect(darkPalette?.bgBase, DshPalette.dark.bgBase);
    expect(darkPalette?.accent, DshPalette.dark.accent);
    DshPalette? lightPalette;
    await tester.pumpWidget(
      MaterialApp(
        theme: light,
        home: Builder(
          builder: (context) {
            lightPalette = DshPalette.of(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(lightPalette?.brightness, Brightness.light);
    expect(lightPalette?.bgBase, DshPalette.light.bgBase);
    expect(lightPalette?.accent, DshPalette.light.accent);
    expect(dark.scaffoldBackgroundColor, const Color(0xff151517));
    expect(light.scaffoldBackgroundColor, const Color(0xffffffff));
    expect(light.colorScheme.onSurface, const Color(0xff0f1115));
    expect(dark.colorScheme.onSurface, const Color(0xfff9fafb));
    expect(dark.colorScheme.primary, const Color(0xff7aaaff));
    expect(dark.inputDecorationTheme.fillColor, const Color(0xff2c2c2e));
    expect(light.inputDecorationTheme.fillColor, const Color(0xffffffff));
    expect(light.colorScheme.primary, const Color(0xff4176e6));
    expect(dark.appBarTheme.backgroundColor, dark.scaffoldBackgroundColor);
    expect(light.appBarTheme.backgroundColor, light.scaffoldBackgroundColor);
    expect(dark.inputDecorationTheme.fillColor, DshPalette.dark.inputFill);
    expect(light.inputDecorationTheme.fillColor, DshPalette.light.inputFill);
  });

  testWidgets('深色与浅色主题下 assistant/user 正文都按主题颜色渲染，不能黑字落在深色背景上', (tester) async {
    final controller = AppController();
    addTearDown(controller.dispose);
    controller
      ..current = const SessionSummary(
        id: 'session-theme',
        title: '主题渲染测试',
        cwd: r'D:\demo\sample',
        running: false,
        pinned: false,
        archived: false,
      )
      ..messages = const [
        ChatItem(id: 'u1', role: MessageRole.user, text: '把主题做成两套'),
        ChatItem(
          id: 'a1',
          role: MessageRole.assistant,
          text: '这是回复正文，**必须可见**。',
        ),
      ];
    controller.notifyListeners();
    await tester.binding.setSurfaceSize(const Size(430, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await _pumpChat(tester, controller, brightness: Brightness.dark);
    expect(_colorForText(tester, '把主题做成两套'), isNotNull);
    final darkReply = _colorForText(tester, '这是回复正文');
    final darkUser = _colorForText(tester, '把主题做成两套');
    expect(darkReply, DshPalette.dark.textPrimary);
    expect(darkReply, isNot(const Color(0xff000000)));
    expect(darkUser, DshPalette.dark.userBubbleText);
    expect(tester.takeException(), isNull);

    await _pumpChat(tester, controller, brightness: Brightness.light);
    final lightReply = _colorForText(tester, '这是回复正文');
    final lightUser = _colorForText(tester, '把主题做成两套');
    expect(lightReply, DshPalette.light.textPrimary);
    expect(lightUser, DshPalette.light.userBubbleText);
    expect(
      (DshPalette.light.userBubble.computeLuminance() + .05) /
          (lightUser!.computeLuminance() + .05),
      greaterThan(4.5),
    );
    expect(lightReply, isNot(darkReply));
    expect(tester.takeException(), isNull);
  });
}
