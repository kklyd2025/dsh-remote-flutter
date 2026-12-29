import 'dart:convert';
import 'package:archive/archive.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:path/path.dart' as p;
import 'package:xml/xml_events.dart';

/// Markdown 和原样显示的工具输出共用识别规则。只在用户点按后查找文件。
class WorkspaceFileSyntax extends md.CodeSyntax {
  static const namePrefix = 'workspace-name:';
  static const _ext =
      r'(?:lua|luau|c|cc|cpp|cxx|h|hh|hpp|inl|cs|m|mm|swift|java|kt|kts|dart|[cm]?[jt]sx?|vue|svelte|py|go|rs|rb|php|sh|bash|bat|cmd|ps1|sql|html?|css|scss|json5?|jsonl|xml|toml|ya?ml|ini|cfg|conf|properties|plist|gradle|mdx?|txt|log|csv|tsv|xlsx?|xlsm|docx?|pptx?|pdf|png|jpe?g|webp|gif|svg|bmp|mp[34]|mov|wav|zip|7z|apk|ipa|proto|shader|prefab|unity|asset|meta|scene|atlas|fnt|csproj|sln|lock|patch|diff)';
  static const _special =
      r'(?:Dockerfile|Makefile|CMakeLists\.txt|\.gitignore|\.gitattributes|\.editorconfig|\.env(?:\.[\w-]+)?)';
  static const _suffix =
      r'(?::\d+(?::\d+)?(?:-\d+(?::\d+)?)?|#L\d+(?:C\d+)?(?:-L?\d+(?:C\d+)?)?|\(\d+(?:,\d+)?\))?';
  static const _root = r'(?:file://(?:localhost)?/)?(?:[a-z]:[\\/]|/)?';
  static const _word = r'[\w.\-+\u00c0-\u02af\u3040-\u30ff\u3400-\u9fff%]';
  static const _simple =
      '$_root(?:$_word+[\\\\/])*(?:$_word+\\.$_ext|$_special)$_suffix';
  static final _file = RegExp('^$_simple\$', caseSensitive: false);
  static final _command = RegExp(
    r'^(?:git|cd|cat|type|ls|dir|rm|cp|mv|del|echo|python\d*|node|dart|flutter|bash|sh|pwsh|powershell|code|open|start|npm|npx|rg|grep|less|more|tail|head|vim|nano|get-content|read|write|edit|run)\s',
    caseSensitive: false,
  );
  static bool _isFile(String label) {
    if (label.length > 2048 || _command.hasMatch(label)) return false;
    // 允许有明确边界的文件名包含空格、括号，保留编译器的 (行,列) 后缀。
    final pos = RegExp(r'\(\d+(?:,\d+)?\)$').firstMatch(label);
    final file = pos == null ? label : label.substring(0, pos.start);
    return _file.hasMatch(file.replaceAll(RegExp(r'[ ()]'), '_'));
  }

  static String target(String label) =>
      label.contains(RegExp(r'[/\\]')) ? label : '$namePrefix$label';
  static bool inLink(md.InlineParser parser, int start) =>
      parser.source.lastIndexOf('[', start) >
      parser.source.lastIndexOf(']', start);
  static void add(md.InlineParser parser, String label) {
    parser.addNode(
      md.Element.text('a', label)..attributes['href'] = target(label),
    );
  }

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final label = match[2]!.trim();
    if (!_isFile(label) || inLink(parser, match.start)) {
      return super.onMatch(parser, match);
    }
    add(parser, label);
    return true;
  }

  // 不从网址、邮箱、变量、路径的中部截取后缀。
  static const _left = r'''(?<![^\s"'(（【，。；：、>=*`])''';
  static const _right = r'''(?=$|[\s"'）)】,，。；;!！?？、*`<>]|[.:](?=\s|$))''';
  // 让引号中的整个路径优先匹配，避免只截到最后一个空格之后的文件名。
  static final _quoted = _simple.replaceAll(_word, '(?:$_word|[ ()])');
  static final plainPattern =
      r'''(?<=["'“])''' + _quoted + r'''(?=["'”])''' + '|$_left$_simple$_right';
  static final _plain = RegExp(
    plainPattern,
    caseSensitive: false,
    multiLine: true,
  );
  static Iterable<Match> plainMatches(String text) =>
      _plain.allMatches(text).where((m) => !_command.hasMatch(m[0]!));
}

class _PlainFileSyntax extends md.InlineSyntax {
  _PlainFileSyntax()
    : super(WorkspaceFileSyntax.plainPattern, caseSensitive: false);
  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    final start = startMatchPos ?? parser.pos;
    final match = pattern.matchAsPrefix(parser.source, start);
    if (match == null ||
        WorkspaceFileSyntax._command.hasMatch(match[0]!) ||
        WorkspaceFileSyntax.inLink(parser, start)) {
      return false;
    }
    parser.writeText();
    if (onMatch(parser, match)) parser.consume(match[0]!.length);
    return true;
  }

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    WorkspaceFileSyntax.add(parser, match[0]!);
    return true;
  }
}

final workspaceFileSyntaxes = <md.InlineSyntax>[
  WorkspaceFileSyntax(),
  _PlainFileSyntax(),
];

/// 手机系统与电脑系统可能不同。只把工作区相对路径交给 Bridge，电脑端再次检查真实路径。
({String path, int line, int? endLine}) resolveDocumentLink(
  String raw,
  String root, {
  String? from,
}) {
  var link = raw.trim().replaceAll('\\', '/');
  final anchor = RegExp(
    r'#L(\d+)(?:C\d+)?(?:-L?(\d+)(?:C\d+)?)?$',
    caseSensitive: false,
  ).firstMatch(link);
  var line = int.tryParse(anchor?.group(1) ?? '') ?? 1;
  var endLine = int.tryParse(anchor?.group(2) ?? '');
  link = link.split('#').first.split('?').first;
  final position =
      RegExp(r':(\d+)(?::\d+)?(?:-(\d+)(?::\d+)?)?$').firstMatch(link) ??
      RegExp(r'\((\d+)(?:,\d+)?\)$').firstMatch(link);
  if (position != null) {
    line = int.tryParse(position.group(1)!) ?? line;
    endLine = position.groupCount > 1
        ? int.tryParse(position.group(2) ?? '')
        : null;
    link = link.substring(0, position.start);
  }
  if (link.toLowerCase().startsWith('file:')) {
    final uri = Uri.parse(link);
    if (uri.host.isNotEmpty && uri.host != 'localhost') {
      throw const FormatException('无法打开网络共享路径');
    }
    link = uri.path;
  }
  // 原始中文不一定经过 URI 编码，不能把整条路径交给 decodeComponent。
  link = link
      .replaceAllMapped(
        RegExp(r'(?:%[\da-fA-F]{2})+'),
        (m) => Uri.decodeComponent(m[0]!),
      )
      .replaceAll('\\', '/');
  if (RegExp(r'^/[a-zA-Z]:/').hasMatch(link)) link = link.substring(1);
  final drive = RegExp(r'^[a-zA-Z]:/');
  if (link.isEmpty ||
      link.contains('\x00') ||
      link.startsWith('//') ||
      (!drive.hasMatch(link) && RegExp(r'^[a-zA-Z][\w+.-]*:').hasMatch(link))) {
    throw const FormatException('此链接不是工作区文件');
  }
  final cwd = root.replaceAll('\\', '/');
  final windows = drive.hasMatch(cwd);
  final paths = windows ? p.windows : p.posix;
  if ((drive.hasMatch(link) && !windows) ||
      (windows && link.startsWith('/')) ||
      !paths.isAbsolute(cwd) ||
      (windows && link.substring(drive.hasMatch(link) ? 2 : 0).contains(':'))) {
    throw const FormatException('文件不在当前工作区内');
  }
  final base = from == null ? cwd : paths.join(cwd, paths.dirname(from));
  final target = paths.normalize(
    paths.isAbsolute(link) ? link : paths.join(base, link),
  );
  if (!paths.isWithin(cwd, target)) throw const FormatException('文件不在当前工作区内');
  return (
    path: paths.relative(target, from: cwd).replaceAll('\\', '/'),
    line: line < 1 ? 1 : line,
    endLine: endLine != null && endLine >= line && line > 0 ? endLine : null,
  );
}

String columnName(int column) {
  var value = column + 1;
  var result = '';
  while (value > 0) {
    value--;
    result = String.fromCharCode(65 + value % 26) + result;
    value = value ~/ 26;
  }
  return result;
}

class SheetPage {
  SheetPage(this.names, this.index, this.rows, this.columns, this.cells);
  final List<String> names;
  final int index, rows, columns;
  final Map<int, Map<int, String>> cells;
}

String? _attribute(XmlStartElementEvent e, String name) {
  for (final a in e.attributes) {
    if (a.name == name || a.name.endsWith(':$name')) return a.value;
  }
  return null;
}

/// 工作簿只在隔离线程中读取当前工作表。忽略外部引用，公式只取文件内保存的结果。
SheetPage readSheet((String, int?) input) {
  final archive = ZipDecoder().decodeBytes(base64Decode(input.$1));
  Iterable<XmlEvent> events(String name, {bool optional = false}) {
    final file = archive.findFile(name);
    if (file == null && optional) return const [];
    if (file == null ||
        !file.isFile ||
        file.isSymbolicLink ||
        !name.startsWith('xl/')) {
      throw const FormatException('工作表内容缺失');
    }
    if (file.size > 32 * 1024 * 1024) {
      throw const FormatException('工作表过大，请用其他应用打开');
    }
    return parseEvents(utf8.decode(file.content as List<int>));
  }

  final targets = <String, String>{};
  for (final e in events(
    'xl/_rels/workbook.xml.rels',
  ).whereType<XmlStartElementEvent>()) {
    final id = _attribute(e, 'Id'), target = _attribute(e, 'Target');
    if (id != null &&
        target != null &&
        _attribute(e, 'TargetMode') != 'External') {
      targets[id] = p.posix.normalize(
        target.startsWith('/') ? target.substring(1) : 'xl/$target',
      );
    }
  }
  final names = <String>[], paths = <String>[];
  var active = 0;
  for (final e in events('xl/workbook.xml').whereType<XmlStartElementEvent>()) {
    final tag = e.name.split(':').last;
    if (tag == 'workbookView') {
      active = int.tryParse(_attribute(e, 'activeTab') ?? '') ?? 0;
    }
    if (tag == 'sheet') {
      names.add(_attribute(e, 'name') ?? 'Sheet ${names.length + 1}');
      paths.add(targets[_attribute(e, 'id')] ?? '');
    }
  }
  if (names.isEmpty) throw const FormatException('没有可预览的工作表');
  final index = (input.$2 ?? active).clamp(0, names.length - 1);
  final shared = <String>[];
  var text = StringBuffer();
  var reading = false;
  for (final e in events('xl/sharedStrings.xml', optional: true)) {
    if (e is XmlStartElementEvent) {
      final tag = e.name.split(':').last;
      if (tag == 'si') {
        text = StringBuffer();
        if (e.isSelfClosing) shared.add('');
      }
      if (tag == 't') reading = !e.isSelfClosing;
    } else if (e is XmlEndElementEvent) {
      final tag = e.name.split(':').last;
      if (tag == 't') reading = false;
      if (tag == 'si') shared.add(text.toString());
    } else if (e is XmlTextEvent && reading) {
      text.write(e.value);
    }
  }
  final cells = <int, Map<int, String>>{};
  var row = -1, col = -1, rowCount = 0, colCount = 0;
  String? kind;
  var inCell = false;
  reading = false;
  for (final e in events(paths[index])) {
    if (e is XmlStartElementEvent) {
      final tag = e.name.split(':').last;
      if (tag == 'row') {
        row = (int.tryParse(_attribute(e, 'r') ?? '') ?? row + 2) - 1;
        col = -1;
      } else if (tag == 'c') {
        final ref = _attribute(e, 'r');
        if (ref != null) {
          var value = 0;
          for (final ch in ref.codeUnits) {
            if (ch < 65 || ch > 90) break;
            value = value * 26 + ch - 64;
          }
          col = value - 1;
        } else {
          col++;
        }
        inCell = !e.isSelfClosing;
        reading = false;
        if (!inCell) continue;
        kind = _attribute(e, 't');
        text = StringBuffer();
      } else if (inCell && (tag == 'v' || tag == 't')) {
        reading = !e.isSelfClosing;
      }
    } else if (e is XmlTextEvent && reading) {
      text.write(e.value);
    } else if (e is XmlEndElementEvent) {
      final tag = e.name.split(':').last;
      if (tag == 'sheetData') break;
      if (tag == 't' || tag == 'v') reading = false;
      if (tag != 'c' || !inCell) continue;
      inCell = false;
      if (row < 0 ||
          row >= 1048576 ||
          col < 0 ||
          col >= 16384 ||
          text.isEmpty) {
        continue;
      }
      var value = text.toString();
      if (kind == 's') {
        final i = int.tryParse(value);
        if (i != null && i >= 0 && i < shared.length) value = shared[i];
      } else if (kind == 'b') {
        value = value == '1' ? 'TRUE' : 'FALSE';
      }
      (cells[row] ??= {})[col] = value;
      if (row >= rowCount) rowCount = row + 1;
      if (col >= colCount) colCount = col + 1;
    }
  }
  return SheetPage(names, index, rowCount, colCount, cells);
}
