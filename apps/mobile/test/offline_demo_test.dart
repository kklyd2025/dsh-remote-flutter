import 'package:dsh_remote/app_controller.dart';
import 'package:dsh_remote/dsh_theme.dart';
import 'package:dsh_remote/main.dart';
import 'package:dsh_remote/remote_gateway.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Monitor implements RemoteGateway {
  final calls = <Symbol>[];
  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();
  @override
  Future<void> close() async {}
  @override
  Never noSuchMethod(Invocation invocation) {
    calls.add(invocation.memberName);
    throw StateError('Unexpected gateway call');
  }
}

void main() {
  Future<void> start(WidgetTester t, Size size) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = size;
    addTearDown(t.view.reset);
    final g = _Monitor();
    final controller = AppController(gateway: g);
    addTearDown(() {
      expect(g.calls, isEmpty);
      expect(controller.active, isNull);
      expect(controller.sessions, isEmpty);
      expect(controller.messages, isEmpty);
      controller.dispose();
    });
    await t.pumpWidget(
      MaterialApp(
        theme: buildDshTheme(
          Brightness.dark,
        ).copyWith(platform: TargetPlatform.iOS),
        home: PairPage(controller),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    final hit = find.text(label).hitTestable();
    await t.tap(hit.first);
    await t.pumpAndSettle();
  }

  for (final size in [
    const Size(320, 640),
    const Size(440, 956),
    const Size(1032, 1376),
  ]) {
    testWidgets('演示审批与退出隔离 $size', (t) async {
      await start(t, size);
      await tap(t, '体验离线演示');
      expect(find.text('允许运行收藏测试？'), findsOneWidget);
      await tap(t, '拒绝');
      expect(find.textContaining('已拒绝这次操作', findRichText: true), findsWidgets);
      await t.tap(find.byTooltip('重新体验审批'));
      await t.pumpAndSettle();
      await tap(t, '允许一次');
      expect(find.textContaining('模拟测试完成', findRichText: true), findsWidgets);
      await tap(t, '文件');
      await tap(t, 'lib');
      await tap(t, 'favorites.dart');
      expect(find.text('lib/favorites.dart'), findsWidgets);
      await tap(t, '变更');
      await tap(t, 'lib/favorites.dart');
      expect(find.text('favorites.dart'), findsWidgets);
      await tap(t, '任务');
      await tap(t, '检查轨迹导入边界');
      expect(find.textContaining('空文件', findRichText: true), findsWidgets);
      await tap(t, '退出');
      await tap(t, '体验离线演示');
      expect(find.text('允许运行收藏测试？'), findsOneWidget);
      await tap(t, '退出');
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('离线政策可用，取消授权不会发起配对', (t) async {
    await start(t, const Size(390, 844));
    for (final label in ['隐私政策', '用户协议']) {
      await tap(t, label);
      await t.runAsync(
        () async => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await t.pumpAndSettle();
      expect(find.textContaining('测试版', findRichText: true), findsWidgets);
      await t.pageBack();
      await t.pumpAndSettle();
    }
    await tap(t, '手动配对');
    await t.enterText(find.byType(TextField).first, 'code');
    await tap(t, '连接电脑');
    expect(find.text('确认连接你的电脑'), findsOneWidget);
    await tap(t, '暂不连接');
    expect(find.text('确认连接你的电脑'), findsNothing);
  });
}
