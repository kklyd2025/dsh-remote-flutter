import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:material_ui/material_ui.dart';

/// DSH 桌面端设计变量（来自 dsh-client-ui-theme 的 design-platform.css）。
/// 手机端沿用同一套深/浅色语义色，而不是另做一套看起来像 DSH 的配色。
class DshPalette extends ThemeExtension<DshPalette> {
  const DshPalette({
    required this.brightness,
    required this.bgBase,
    required this.bgLayer1,
    required this.bgLayer2,
    required this.sidebarFill,
    required this.inputFill,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.border,
    required this.borderStrong,
    required this.hover,
    required this.accent,
    required this.onAccent,
    required this.link,
    required this.userBubble,
    required this.userBubbleText,
    required this.codeBg,
    required this.codeInline,
    required this.success,
    required this.warning,
    required this.error,
    required this.violet,
    required this.errorSurface,
    required this.warningSurface,
    required this.infoSurface,
  });

  final Brightness brightness;
  final Color bgBase;
  final Color bgLayer1;
  final Color bgLayer2;
  final Color sidebarFill;
  final Color inputFill;
  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;
  final Color border;
  final Color borderStrong;
  final Color hover;
  final Color accent;
  final Color onAccent;
  final Color link;
  final Color userBubble;
  final Color userBubbleText;
  final Color codeBg;
  final Color codeInline;
  final Color success;
  final Color warning;
  final Color error;
  final Color violet;
  final Color errorSurface;
  final Color warningSurface;
  final Color infoSurface;

  static const dark = DshPalette(
    brightness: Brightness.dark,
    bgBase: Color(0xff151517),
    bgLayer1: Color(0xff232324),
    bgLayer2: Color(0xff2c2c2e),
    sidebarFill: Color(0xff1b1b1c),
    inputFill: Color(0xff2c2c2e),
    textPrimary: Color(0xfff9fafb),
    textSecondary: Color(0xffcfd3d6),
    textTertiary: Color(0xffadb2b8),
    border: Color(0x0fffffff),
    borderStrong: Color(0x1fffffff),
    hover: Color(0x14ffffff),
    accent: Color(0xff7aaaff),
    onAccent: Color(0xffffffff),
    link: Color(0xffb7c8fe),
    userBubble: Color(0xff2c2c2e),
    userBubbleText: Color(0xfff9fafb),
    codeBg: Color(0xff1b1b1c),
    codeInline: Color(0xff292929),
    success: Color(0xff22c55e),
    warning: Color(0xfff59e0b),
    error: Color(0xfff25a5a),
    violet: Color(0xffa78bfa),
    errorSurface: Color(0xff352024),
    warningSurface: Color(0xff2b2111),
    infoSurface: Color(0xff1d2638),
  );

  static const light = DshPalette(
    brightness: Brightness.light,
    bgBase: Color(0xffffffff),
    bgLayer1: Color(0xffffffff),
    bgLayer2: Color(0xfff1f3f5),
    sidebarFill: Color(0xfff9fafb),
    inputFill: Color(0xffffffff),
    textPrimary: Color(0xff0f1115),
    textSecondary: Color(0xff61666b),
    textTertiary: Color(0xff81858c),
    border: Color(0x0a000000),
    borderStrong: Color(0x1a000000),
    hover: Color(0x0f263148),
    accent: Color(0xff4176e6),
    onAccent: Color(0xffffffff),
    link: Color(0xff4868b2),
    userBubble: Color(0xffedf3ff),
    userBubbleText: Color(0xff234992),
    codeBg: Color(0xfff9fafb),
    codeInline: Color(0xfff5f5f5),
    success: Color(0xff22c55e),
    warning: Color(0xfff59e0b),
    error: Color(0xffec1313),
    violet: Color(0xff7c3aed),
    errorSurface: Color(0xfffef2f2),
    warningSurface: Color(0xfffef5e7),
    infoSurface: Color(0xffeff6ff),
  );

  static DshPalette of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<DshPalette>() ??
        (theme.brightness == Brightness.dark ? dark : light);
  }

  @override
  DshPalette copyWith({
    Brightness? brightness,
    Color? bgBase,
    Color? bgLayer1,
    Color? bgLayer2,
    Color? sidebarFill,
    Color? inputFill,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? border,
    Color? borderStrong,
    Color? hover,
    Color? accent,
    Color? onAccent,
    Color? link,
    Color? userBubble,
    Color? userBubbleText,
    Color? codeBg,
    Color? codeInline,
    Color? success,
    Color? warning,
    Color? error,
    Color? violet,
    Color? errorSurface,
    Color? warningSurface,
    Color? infoSurface,
  }) => DshPalette(
    brightness: brightness ?? this.brightness,
    bgBase: bgBase ?? this.bgBase,
    bgLayer1: bgLayer1 ?? this.bgLayer1,
    bgLayer2: bgLayer2 ?? this.bgLayer2,
    sidebarFill: sidebarFill ?? this.sidebarFill,
    inputFill: inputFill ?? this.inputFill,
    textPrimary: textPrimary ?? this.textPrimary,
    textSecondary: textSecondary ?? this.textSecondary,
    textTertiary: textTertiary ?? this.textTertiary,
    border: border ?? this.border,
    borderStrong: borderStrong ?? this.borderStrong,
    hover: hover ?? this.hover,
    accent: accent ?? this.accent,
    onAccent: onAccent ?? this.onAccent,
    link: link ?? this.link,
    userBubble: userBubble ?? this.userBubble,
    userBubbleText: userBubbleText ?? this.userBubbleText,
    codeBg: codeBg ?? this.codeBg,
    codeInline: codeInline ?? this.codeInline,
    success: success ?? this.success,
    warning: warning ?? this.warning,
    error: error ?? this.error,
    violet: violet ?? this.violet,
    errorSurface: errorSurface ?? this.errorSurface,
    warningSurface: warningSurface ?? this.warningSurface,
    infoSurface: infoSurface ?? this.infoSurface,
  );

  @override
  DshPalette lerp(covariant DshPalette? other, double t) {
    if (other == null) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t) ?? a;
    return DshPalette(
      brightness: t < 0.5 ? brightness : other.brightness,
      bgBase: mix(bgBase, other.bgBase),
      bgLayer1: mix(bgLayer1, other.bgLayer1),
      bgLayer2: mix(bgLayer2, other.bgLayer2),
      sidebarFill: mix(sidebarFill, other.sidebarFill),
      inputFill: mix(inputFill, other.inputFill),
      textPrimary: mix(textPrimary, other.textPrimary),
      textSecondary: mix(textSecondary, other.textSecondary),
      textTertiary: mix(textTertiary, other.textTertiary),
      border: mix(border, other.border),
      borderStrong: mix(borderStrong, other.borderStrong),
      hover: mix(hover, other.hover),
      accent: mix(accent, other.accent),
      onAccent: mix(onAccent, other.onAccent),
      link: mix(link, other.link),
      userBubble: mix(userBubble, other.userBubble),
      userBubbleText: mix(userBubbleText, other.userBubbleText),
      codeBg: mix(codeBg, other.codeBg),
      codeInline: mix(codeInline, other.codeInline),
      success: mix(success, other.success),
      warning: mix(warning, other.warning),
      error: mix(error, other.error),
      violet: mix(violet, other.violet),
      errorSurface: mix(errorSurface, other.errorSurface),
      warningSurface: mix(warningSurface, other.warningSurface),
      infoSurface: mix(infoSurface, other.infoSurface),
    );
  }
}

/// 生成与 DSH 桌面端同一套语义色的 Material 主题。
ThemeData buildDshTheme(Brightness brightness) {
  final p = brightness == Brightness.dark ? DshPalette.dark : DshPalette.light;
  final scheme =
      ColorScheme.fromSeed(
        seedColor: p.accent,
        brightness: brightness,
      ).copyWith(
        primary: p.accent,
        onPrimary: p.onAccent,
        secondary: p.accent,
        onSecondary: p.onAccent,
        surface: p.bgBase,
        onSurface: p.textPrimary,
        onSurfaceVariant: p.textSecondary,
        outline: p.borderStrong,
        outlineVariant: p.border,
        error: p.error,
        onError: Colors.white,
        surfaceContainerLowest: p.bgBase,
        surfaceContainerLow: p.bgLayer1,
        surfaceContainer: p.bgLayer1,
        surfaceContainerHigh: p.bgLayer1,
        surfaceContainerHighest: p.bgLayer2,
      );
  final textTheme = TextTheme(
    bodyLarge: TextStyle(color: p.textPrimary, fontSize: 16, height: 1.55),
    bodyMedium: TextStyle(color: p.textPrimary, fontSize: 15, height: 1.55),
    bodySmall: TextStyle(color: p.textSecondary, fontSize: 12, height: 1.4),
    titleLarge: TextStyle(
      color: p.textPrimary,
      fontSize: 22,
      fontWeight: FontWeight.w600,
    ),
    titleMedium: TextStyle(
      color: p.textPrimary,
      fontSize: 16,
      fontWeight: FontWeight.w600,
    ),
    titleSmall: TextStyle(
      color: p.textPrimary,
      fontSize: 14,
      fontWeight: FontWeight.w600,
    ),
    labelLarge: TextStyle(
      color: p.textPrimary,
      fontSize: 14,
      fontWeight: FontWeight.w500,
    ),
    labelMedium: TextStyle(color: p.textSecondary, fontSize: 12),
    labelSmall: TextStyle(color: p.textSecondary, fontSize: 11),
  );
  final inputBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(10),
    borderSide: BorderSide(color: p.border),
  );
  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: p.bgBase,
    canvasColor: p.bgBase,
    dividerColor: p.border,
    dividerTheme: DividerThemeData(color: p.border, thickness: 1, space: 1),
    textTheme: textTheme,
    iconTheme: IconThemeData(color: p.textSecondary),
    primaryIconTheme: IconThemeData(color: p.textPrimary),
    appBarTheme: AppBarTheme(
      backgroundColor: p.bgBase,
      foregroundColor: p.textPrimary,
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
      titleTextStyle: TextStyle(
        color: p.textPrimary,
        fontSize: 16,
        fontWeight: FontWeight.w600,
      ),
      iconTheme: IconThemeData(color: p.textSecondary),
    ),
    drawerTheme: DrawerThemeData(
      backgroundColor: p.sidebarFill,
      surfaceTintColor: Colors.transparent,
      width: 300,
    ),
    cardTheme: CardThemeData(
      color: p.bgLayer1,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: p.border),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: p.bgLayer1,
      surfaceTintColor: Colors.transparent,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: p.bgLayer1,
      modalBackgroundColor: p.bgLayer1,
      surfaceTintColor: Colors.transparent,
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: p.bgLayer1,
      surfaceTintColor: Colors.transparent,
      textStyle: TextStyle(color: p.textPrimary),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: p.inputFill,
      hintStyle: TextStyle(color: p.textTertiary, fontSize: 15),
      labelStyle: TextStyle(color: p.textSecondary),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: inputBorder,
      enabledBorder: inputBorder,
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: p.accent, width: 1),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: p.accent,
        foregroundColor: p.onAccent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: p.textPrimary,
        side: BorderSide(color: p.borderStrong),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(foregroundColor: p.accent),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: p.bgLayer2,
      contentTextStyle: TextStyle(color: p.textPrimary),
      behavior: SnackBarBehavior.floating,
    ),
    listTileTheme: ListTileThemeData(
      textColor: p.textPrimary,
      iconColor: p.textSecondary,
      subtitleTextStyle: TextStyle(color: p.textSecondary, fontSize: 12),
      titleTextStyle: TextStyle(color: p.textPrimary, fontSize: 15),
    ),
    extensions: [p],
  );
}

/// flutter_markdown 仍从旧 `flutter/material.dart` 读取 Theme；在 material_ui 应用里
/// Theme.of 会回退成默认浅色主题，黑色文字落在深色背景上就“消失”了。
/// 这里显式使用 DSH 的正文颜色与代码块/引用样式，两套主题都保证可读。
MarkdownStyleSheet dshMarkdownStyle(BuildContext context, {Color? color}) {
  final p = DshPalette.of(context);
  final base = TextStyle(
    color: color ?? p.textPrimary,
    fontSize: MediaQuery.sizeOf(context).width < 600 ? 16 : 15,
    height: 1.55,
    letterSpacing: 0,
    fontWeight: FontWeight.w400,
    locale: const Locale.fromSubtags(
      languageCode: 'zh',
      scriptCode: 'Hans',
      countryCode: 'CN',
    ),
  );
  return MarkdownStyleSheet(
    p: base,
    pPadding: EdgeInsets.zero,
    a: base.copyWith(
      color: p.link,
      decoration: TextDecoration.underline,
      decorationColor: p.link.withValues(alpha: .55),
    ),
    em: base.copyWith(fontStyle: FontStyle.italic),
    strong: base.copyWith(fontWeight: FontWeight.w600),
    del: base.copyWith(decoration: TextDecoration.lineThrough),
    code: TextStyle(
      color: color ?? p.textPrimary,
      backgroundColor: p.codeInline,
      fontFamily: 'monospace',
      fontSize: 13,
      height: 1.5,
    ),
    codeblockPadding: const EdgeInsets.all(12),
    codeblockDecoration: BoxDecoration(
      color: p.codeBg,
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: p.border),
    ),
    blockquote: base.copyWith(color: p.textSecondary),
    blockquotePadding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
    blockquoteDecoration: BoxDecoration(
      color: p.bgLayer1,
      borderRadius: BorderRadius.circular(6),
      border: Border(left: BorderSide(color: p.borderStrong, width: 3)),
    ),
    h1: base.copyWith(fontSize: 21, fontWeight: FontWeight.w700, height: 1.35),
    h2: base.copyWith(fontSize: 18, fontWeight: FontWeight.w700, height: 1.35),
    h3: base.copyWith(fontSize: 16, fontWeight: FontWeight.w600, height: 1.4),
    h4: base.copyWith(fontSize: 15, fontWeight: FontWeight.w600),
    h5: base.copyWith(fontSize: 15, fontWeight: FontWeight.w600),
    h6: base.copyWith(
      fontSize: 14,
      fontWeight: FontWeight.w600,
      color: p.textSecondary,
    ),
    h1Padding: EdgeInsets.zero,
    h2Padding: EdgeInsets.zero,
    h3Padding: EdgeInsets.zero,
    h4Padding: EdgeInsets.zero,
    h5Padding: EdgeInsets.zero,
    h6Padding: EdgeInsets.zero,
    listBullet: base.copyWith(color: p.textSecondary),
    listIndent: 20,
    listBulletPadding: const EdgeInsets.only(right: 6),
    blockSpacing: 12,
    tableHead: base.copyWith(fontWeight: FontWeight.w600, fontSize: 14),
    tableBody: base.copyWith(fontSize: 14, height: 1.45),
    tableBorder: TableBorder.all(color: p.border, width: 0.8),
    tableCellsPadding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
    tableColumnWidth: const FlexColumnWidth(),
    tableCellsDecoration: const BoxDecoration(),
    checkbox: base.copyWith(color: p.accent),
    img: base,
    horizontalRuleDecoration: BoxDecoration(
      border: Border(top: BorderSide(color: p.border)),
    ),
  );
}
