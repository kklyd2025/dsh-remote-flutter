import 'dart:async';
import 'dart:convert';
import 'package:archive/archive.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:dsh_remote/app_controller.dart';
import 'package:dsh_remote/main.dart';
import 'package:dsh_remote/models.dart';
import 'package:dsh_remote/remote_gateway.dart';
import 'package:dsh_remote/workspace_document.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';

class _Gateway extends RemoteGateway {
  final calls = <Map<String, dynamic>>[];
  final searches = <Map<String, dynamic>>[];
  Completer<void>? pending;
  List<String> matches = ['src/DocumentUtil.lua'];
  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();
  @override
  bool get connected => true;
  @override
  Future<dynamic> command(
    String action, [
    Map<String, dynamic> payload = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    if (action == 'file.search') {
      searches.add(payload);
      await pending?.future;
      return {
        'items': [
          for (final path in matches) {'path': path},
        ],
      };
    }
    if (action == 'file.read') {
      calls.add(payload);
      if (payload['path'] == 'src/DocumentUtil.lua') {
        return {
          'path': payload['path'],
          'kind': 'text',
          'bytes': 8000,
          'text': List.generate(850, (i) => 'line ${i + 1}').join('\n'),
        };
      }
      if (payload['path'] == 'part.xlsx') {
        final offset = payload['offset'] ?? 0;
        return {
          'path': 'part.xlsx',
          'bytes': 5,
          'kind': 'binary',
          'offset': offset,
          'revision': 'v1',
          'data': offset == 0 ? 'AQID' : 'BAU=',
          'partBytes': offset == 0 ? 3 : 2,
        };
      }
      return {
        'path': payload['path'],
        'bytes': 8,
        'kind': 'text',
        'text': 'return 1',
      };
    }
    return <String, dynamic>{};
  }
}

void main() {
  List<String> links(String text) {
    final doc = md.Document(
      inlineSyntaxes: workspaceFileSyntaxes,
      extensionSet: md.ExtensionSet.gitHubFlavored,
    );
    Iterable<String> collect(List<md.Node> nodes) sync* {
      for (final e in nodes.whereType<md.Element>()) {
        if (e.tag == 'a') yield e.attributes['href']!;
        if (e.children != null) yield* collect(e.children!);
      }
    }

    return collect(doc.parse(text)).toList();
  }

  test('普通段落、表格和行内代码里支持中英文文件和多种定位格式', () {
    for (final path in [
      r'client\Assets\Scripts\lua\config\t_samplegroup.lua',
      'src/DocumentReader.cpp:844-856',
      'src/core.hpp(21,5)',
      'src/app.ts:12:3-18:5',
      './src/ui.dart#L3C2-L5C8',
      'D:/demo/sample/策划/数值.xlsx',
      'file:///D:/demo/sample/配置%20表.xlsx',
      '/project/web/index.vue',
      'ios/Runner/Info.plist',
      'assets/test.prefab',
      'config/.gitignore',
      'ci/Dockerfile',
      'dist/demo.apk',
    ]) {
      expect(links('见：$path。'), [path], reason: path);
      expect(links('看 `$path`。'), [path], reason: path);
    }
    expect(links('`配置 表/等级 (修订版).xlsx`'), ['配置 表/等级 (修订版).xlsx']);
    expect(links('`t_samplelevels.lua` 和 `SampleLevelConfig.lua`'), [
      'workspace-name:t_samplelevels.lua',
      'workspace-name:SampleLevelConfig.lua',
    ]);
    expect(links('| 来源 |\n| --- |\n| `src/a.cc` |'), ['src/a.cc']);
    expect(resolveDocumentLink('a.cpp(345,12)', '/repo').line, 345);
    expect(resolveDocumentLink('a.cpp:45:3-48:4', '/repo').endLine, 48);
  });
  test('显式链接优先，命令、字段、URL、围栏代码不可冒充工作区引用', () {
    for (final item in [
      't_samplegroup[suit].Attr',
      'Attr',
      't_samplegroup',
      'git diff src/a.lua',
      'cat app.log',
      'https://example.org/src/a.lua',
      'a@host.js',
      'obj.lua.call()',
      'foo.cpp.bak',
      '127.0.0.1:8787',
    ]) {
      expect(links('`$item`'), isEmpty, reason: item);
    }
    expect(links('```lua\nsrc/hello.lua\n```'), isEmpty);
    expect(links('[`foo.lua`](src/real.lua)'), ['src/real.lua']);
    expect(links('[src/foo.lua](https://example.org/real.lua)'), [
      'https://example.org/real.lua',
    ]);
    expect(
      links(
        'https://example.org/path/foo.lua',
      ).where((h) => !h.startsWith('https://')),
      isEmpty,
    );
    expect(
      WorkspaceFileSyntax.plainMatches(
        'https://example.org/a.cpp foo.lua.bak t_samplegroup[suit].Attr',
      ),
      isEmpty,
    );
    expect(
      WorkspaceFileSyntax.plainMatches(
        r'打开 "D:\demo\sample\a b\文档 2.xlsx"',
      ).single[0],
      r'D:\demo\sample\a b\文档 2.xlsx',
    );
    expect(links('修改 “assets/数据 表.json”'), ['assets/数据 表.json']);
  });
  Future<_Gateway> chat(
    WidgetTester t,
    TargetPlatform os,
    String text, {
    MessageRole role = MessageRole.assistant,
    void Function(AppController)? onReady,
  }) async {
    debugDefaultTargetPlatformOverride = os;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.reset);
    final gateway = _Gateway();
    final c = AppController(gateway: gateway)
      ..current = const SessionSummary(
        id: 'sample',
        title: '示例',
        cwd: r'D:\demo\sample',
        running: false,
        pinned: false,
        archived: false,
      )
      ..messages = [ChatItem(id: 'reply', role: role, text: text)];
    onReady?.call(c);
    addTearDown(c.dispose);
    await t.pumpWidget(MaterialApp(home: Scaffold(body: ChatView(c))));
    await t.pumpAndSettle();
    return gateway;
  }

  Future<void> hit(WidgetTester t, String label) async {
    // 换行以后整个文本框的中心可能落在末行右侧空白处，点首字。
    final target = find.text(label, findRichText: true).first;
    await t.tapAt(t.getTopLeft(target) + const Offset(6, 10));
    await t.pumpAndSettle();
  }

  for (final os in [TargetPlatform.iOS, TargetPlatform.android]) {
    testWidgets('对照 显式链接 $os', (t) async {
      final g = await chat(t, os, '[打开](D:/demo/sample/src/test.lua)');
      await hit(t, '打开');
      expect(g.calls.single['path'], 'src/test.lua');
    });
    testWidgets('对照 灰底路径 $os', (t) async {
      const path = r'server\bin\data\config\SampleGroupConfig.lua';
      final g = await chat(t, os, '`$path`');
      await hit(t, path);
      expect(g.calls.map((p) => p['path']), [
        'server/bin/data/config/SampleGroupConfig.lua',
      ]);
      expect(g.searches, isEmpty);
    });
    testWidgets('对照 文件名与行号 $os', (t) async {
      final g = await chat(t, os, '`DocumentUtil.lua:743-749`');
      expect(links('`DocumentUtil.lua:743-749`'), [
        'workspace-name:DocumentUtil.lua:743-749',
      ]);
      await hit(t, 'DocumentUtil.lua:743-749');
      expect(find.byType(SnackBar), findsNothing);
      expect(g.searches.map((p) => p['query']), ['DocumentUtil.lua']);
      expect(g.searches.single['namesOnly'], true);
      expect(g.calls.single['path'], 'src/DocumentUtil.lua');
      expect(find.text('line 743').hitTestable(), findsOneWidget);
      expect(find.text('line 749').hitTestable(), findsOneWidget);
      Color lineColor(int n) => t
          .widget<ColoredBox>(
            find
                .ancestor(
                  of: find.text('line $n'),
                  matching: find.byType(ColoredBox),
                )
                .first,
          )
          .color;
      expect(lineColor(743), isNot(Colors.transparent));
      expect(lineColor(749), lineColor(743));
      expect(lineColor(750), Colors.transparent);
    });
  }
  testWidgets('iOS 裸路径可点击', (t) async {
    final g = await chat(t, TargetPlatform.iOS, 'src/示例.lua:32');
    await hit(t, 'src/示例.lua:32');
    expect(g.calls.single['path'], 'src/示例.lua');
  });
  testWidgets('路径越界只提示，不让电脑读取其他目录', (t) async {
    final g = await chat(t, TargetPlatform.iOS, '`../private/key.lua`');
    await hit(t, '../private/key.lua');
    expect(g.calls, isEmpty);
    expect(g.searches, isEmpty);
    expect(find.text('文件不在当前工作区内'), findsOneWidget);
  });
  testWidgets('含空格路径可直接读取', (t) async {
    final g = await chat(t, TargetPlatform.iOS, '`配置 表/等级 (修订版).xlsx`');
    await hit(t, '配置 表/等级 (修订版).xlsx');
    expect(g.calls.single['path'], '配置 表/等级 (修订版).xlsx');
  });
  testWidgets('同名文件让用户按目录选，忽略模糊命中和越界路径', (t) async {
    final g = await chat(t, TargetPlatform.iOS, '`DocumentUtil.lua`');
    g.matches = [
      'a/DocumentUtil.lua',
      'b/DocumentUtil.lua',
      'assets/DocumentUtil.lua.bak',
      '../DocumentUtil.lua',
    ];
    await hit(t, 'DocumentUtil.lua');
    expect(g.calls, isEmpty);
    expect(find.text('a/DocumentUtil.lua'), findsOneWidget);
    expect(find.text('../DocumentUtil.lua'), findsNothing);
    expect(find.text('assets/DocumentUtil.lua.bak'), findsNothing);
    await hit(t, 'b/DocumentUtil.lua');
    expect(g.calls.single['path'], 'b/DocumentUtil.lua');
  });
  testWidgets('工作区切换时迟到的搜索不能在新会话打开文件', (t) async {
    late AppController controller;
    final g = await chat(
      t,
      TargetPlatform.iOS,
      '`DocumentUtil.lua`',
      onReady: (c) => controller = c,
    );
    g.pending = Completer<void>();
    await t.tap(find.text('DocumentUtil.lua', findRichText: true).first);
    await t.pump();
    await t.pump(const Duration(milliseconds: 450));
    expect(g.searches.single['sessionId'], 'sample');
    controller.current = const SessionSummary(
      id: 'other',
      title: '其他',
      cwd: r'D:\work\other',
      running: false,
      pinned: false,
      archived: false,
    );
    g.pending!.complete();
    await t.pump(const Duration(milliseconds: 100));
    expect(g.calls, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('普通消息里的文件不依赖 Markdown', (t) async {
    final g = await chat(
      t,
      TargetPlatform.android,
      r'src\app.dart:37',
      role: MessageRole.user,
    );
    await hit(t, r'src\app.dart:37');
    expect(g.calls.single['path'], 'src/app.dart');
  });
  testWidgets('无匹配的文件不能触发读取', (t) async {
    final g = await chat(
      t,
      TargetPlatform.android,
      '`DocumentReader.cpp:844-856`',
    );
    g.matches = ['DocumentReader.cpp.bak'];
    await hit(t, 'DocumentReader.cpp:844-856');
    expect(g.calls, isEmpty);
    expect(find.textContaining('未找到同名文件'), findsOneWidget);
  });
  test('分段传输保持版本、拼接末段，并支持退出后停止继续请求', () async {
    final gateway = _Gateway();
    final controller = AppController(gateway: gateway)
      ..current = const SessionSummary(
        id: 'demo',
        title: '测试',
        cwd: '/work',
        running: false,
        pinned: false,
        archived: false,
      );
    final progress = <double>[];
    final file = await controller.readPreview(
      'part.xlsx',
      progress: progress.add,
    );
    expect(progress, [.6, 1]);
    expect(base64Decode(file.data!), [1, 2, 3, 4, 5]);
    expect(gateway.calls.last['revision'], 'v1');
    expect(gateway.calls.last['offset'], 3);
    var cancelled = false;
    await expectLater(
      controller.readPreview(
        'part.xlsx',
        progress: (_) => cancelled = true,
        cancelled: () => cancelled,
      ),
      throwsStateError,
    );
    expect(gateway.calls.length, 3);
    controller.dispose();
  });
  test('Windows 路径、文件 URI、编码和行号只指向本工作区', () {
    const root = r'E:\Demo\sample';
    expect(
      resolveDocumentLink('E:/Demo/sample/xls/report.xlsx', root).path,
      'xls/report.xlsx',
    );
    expect(resolveDocumentLink('file:///e:/Demo/sample/配置%20文档.lua#L28', root), (
      path: '配置 文档.lua',
      line: 28,
      endLine: null,
    ));
    expect(
      resolveDocumentLink('../src/demo.lua:14:1', root, from: 'docs/hello.md'),
      (path: 'src/demo.lua', line: 14, endLine: null),
    );
    expect(resolveDocumentLink('src/demo.lua#L743-L749', root), (
      path: 'src/demo.lua',
      line: 743,
      endLine: 749,
    ));
    expect(
      resolveDocumentLink('配置%20表/中文%20%E6%B5%8B%E8%AF%95.lua:17', root).path,
      '配置 表/中文 测试.lua',
    );
    expect(resolveDocumentLink('资料/完成100%.xlsx', root).path, '资料/完成100%.xlsx');
    expect(resolveDocumentLink('DocumentReader.cpp:844-856', root), (
      path: 'DocumentReader.cpp',
      line: 844,
      endLine: 856,
    ));
    for (final link in [
      'e:/Demo/sample-old/demo.lua',
      '../bad',
      '%2e%2e/bad',
      '目录/%2e%2e%2f%2e%2e%5Cbad.lua',
      'D:/x',
      'file://other/a',
      'javascript:alert(1)',
    ]) {
      expect(() => resolveDocumentLink(link, root), throwsFormatException);
    }
  });
  test('工作表按关系 ID 打开，支持稀疏列、内联字符串和公式缓存值', () {
    final zip = Archive();
    void add(String path, String value) {
      final bytes = utf8.encode(value);
      zip.addFile(ArchiveFile('xl/$path', bytes.length, bytes));
    }

    add(
      'workbook.xml',
      '<workbook><workbookView activeTab="1"/><sheet name="一" r:id="rId1"/><sheet name="二" r:id="rId2"/></workbook>',
    );
    add(
      '_rels/workbook.xml.rels',
      '<Relationships><Relationship Id="rId1" Target="worksheets/sheet2.xml"/><Relationship Id="rId2" Target="/xl/worksheets/sheet1.xml"/></Relationships>',
    );
    add(
      'sharedStrings.xml',
      '<sst><si><r><t>名</t></r><r><t>称</t></r></si></sst>',
    );
    add(
      'worksheets/sheet1.xml',
      '<sheetData><row r="3"><c r="A3" t="s"><v>0</v></c><c r="C3" t="inlineStr"><is><t>你好</t></is></c><c r="AA3"><f>2+3</f><v>5</v></c></row></sheetData>',
    );
    add(
      'worksheets/sheet2.xml',
      '<sheetData><row r="1"><c r="B1"><v>2026</v></c></row></sheetData>',
    );
    final data = base64Encode(ZipEncoder().encode(zip)!);
    final sheet = readSheet((data, null));
    expect(sheet.index, 1);
    expect(sheet.cells[2], {0: '名称', 2: '你好', 26: '5'});
    expect(columnName(26), 'AA');
    expect(readSheet((data, 0)).cells[0]?[1], '2026');
  });

  testWidgets('工具仅显示最后三条，可展开和收回，点会话文件后可返回原位置', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 900);
    addTearDown(tester.view.reset);
    final gateway = _Gateway();
    final controller = AppController(gateway: gateway)
      ..current = const SessionSummary(
        id: 'mf1',
        title: '标题',
        cwd: r'E:\Demo\sample',
        running: false,
        pinned: false,
        archived: false,
      )
      ..messages = [
        for (var i = 0; i < 9; i++)
          ChatItem(
            id: 't$i',
            role: MessageRole.tool,
            text: 'src/call$i.lua:14',
            meta: {
              'name': 'pwsh',
              'kind': 'execute',
              'status': i == 0 ? 'failed' : 'completed',
            },
          ),
        const ChatItem(
          id: 'answer',
          role: MessageRole.assistant,
          text: '[打开脚本](E:/Demo/sample/server/a.lua)',
        ),
      ];
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: ChatView(controller))),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('9 次工具调用 · 1 次失败'));
    await tester.pumpAndSettle();
    expect(find.byType(ExpansionTile), findsNWidgets(3));
    expect(find.text('执行了命令'), findsNWidgets(3));
    await tester.tap(find.text('执行了命令').first);
    await tester.pumpAndSettle();
    final source = find.textContaining('src/call', findRichText: true).first;
    await tester.tapAt(tester.getTopLeft(source) + const Offset(6, 10));
    await tester.pumpAndSettle();
    expect(gateway.calls.single['path'], startsWith('src/call'));
    gateway.calls.clear();
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('执行了命令').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('显示全部 9 条'));
    await tester.pumpAndSettle();
    expect(find.byType(ExpansionTile), findsNWidgets(9));
    await tester.tap(find.text('收起'));
    await tester.pumpAndSettle();
    expect(find.byType(ExpansionTile), findsNWidgets(3));
    await tester.tap(find.text('打开脚本', findRichText: true));
    await tester.pumpAndSettle();
    expect(gateway.calls.single['path'], 'server/a.lua');
    expect(gateway.calls.single['sessionId'], 'mf1');
    expect(find.text('return 1'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('显示全部 9 条'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });
}
