import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yunxian/domain/session.dart';
import 'package:yunxian/mobile/components.dart';
import 'package:yunxian/mobile/rules.dart';

Future<MobileRules> _open(WidgetTester tester, {bool dark = false}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(320, 640);
  addTearDown(tester.view.reset);
  final rules = MobileRules();
  addTearDown(rules.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: MobileColors(dark).theme(),
      home: Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 15),
          child: ListenableBuilder(
            listenable: rules,
            builder: (_, _) => RulesPage(rules: rules),
          ),
        ),
      ),
    ),
  );
  return rules;
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label).last;
  if (find.byType(SnackBar).evaluate().isNotEmpty) {
    // A save confirmation can briefly cover the last row on a short phone.
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  }
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

String? _value(WidgetTester tester, String title) =>
    tester.widget<MobileRow>(find.widgetWithText(MobileRow, title)).value;

void main() {
  test('没有服务器的直连会话不能切到默认或全局', () {
    var idle = false;
    final rules = MobileRules(canUseServer: () => idle);
    addTearDown(rules.dispose);
    expect(rules.setMode(RouteMode.direct), isTrue);
    expect(rules.setMode(RouteMode.global), isFalse);
    expect(rules.setMode(RouteMode.rule), isFalse);
    expect(rules.mode, RouteMode.direct);
    idle = true;
    expect(rules.setMode(RouteMode.rule), isTrue);
  });

  testWidgets('直连强制开启局域网直连，离开后恢复，非默认模式暂停自定义分流', (tester) async {
    final rules = await _open(tester);
    expect(rules.effectiveLan, isTrue);
    await _tap(tester, '局域网直连');
    expect(rules.effectiveLan, isFalse);
    await _tap(tester, '直连');
    expect(rules.effectiveLan, isTrue);
    expect(find.text('直连模式下始终开启'), findsOneWidget);
    await _tap(tester, '局域网直连');
    await _tap(tester, '全局');
    expect(rules.effectiveLan, isFalse);
    await _tap(tester, 'Chrome');
    await _tap(tester, '添加域名');
    expect(find.text('不接入 VPN'), findsNothing);
    expect(find.text('保存规则'), findsNothing);
    await _tap(tester, '默认');
    expect(_value(tester, 'YouTube'), '个人服务器');
    expect(_value(tester, 'home.arpa'), '直接连接');
  });

  testWidgets('从示例中选择应用，可排除接入、暂停和恢复，取消勾选后重置', (tester) async {
    await _open(tester);
    await _tap(tester, '选择应用');
    await _tap(tester, '哔哩哔哩');
    await _tap(tester, '高德地图');
    await _tap(tester, '完成');
    expect(_value(tester, '哔哩哔哩'), '跟随默认');
    expect(_value(tester, '高德地图'), '直接连接');
    await _tap(tester, '哔哩哔哩');
    await _tap(tester, '不接入 VPN');
    await _tap(tester, '全局');
    await _tap(tester, '默认');
    expect(_value(tester, '哔哩哔哩'), '不接入 VPN');
    await _tap(tester, '选择应用');
    await _tap(tester, '哔哩哔哩');
    await _tap(tester, '完成');
    expect(find.text('哔哩哔哩'), findsNothing);
    await _tap(tester, '选择应用');
    await _tap(tester, '哔哩哔哩');
    await _tap(tester, '完成');
    expect(_value(tester, '哔哩哔哩'), '跟随默认');
  });

  testWidgets('域名校验、去重、切换出口、键盘提交、编辑和删除', (tester) async {
    await _open(tester);
    await _tap(tester, '添加域名');
    final field = find.byType(TextFormField);
    for (final bad in ['a.-bad.test', '1.2.3.4', 'https://example.com']) {
      await tester.enterText(field, bad);
      await _tap(tester, '保存规则');
      expect(find.text('请输入有效域名，例如 example.com'), findsOneWidget);
    }
    await tester.enterText(field, ' Example.ORG ');
    await _tap(tester, '保存规则');
    expect(find.text('已存在相同域名'), findsOneWidget);
    await tester.enterText(field, ' Media.Example ');
    await _tap(tester, '直接连接');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(_value(tester, 'media.example'), '直接连接');
    await _tap(tester, 'media.example');
    await tester.enterText(field, 'video.example');
    await _tap(tester, '个人服务器');
    await _tap(tester, '保存规则');
    expect(find.text('media.example'), findsNothing);
    expect(_value(tester, 'video.example'), '个人服务器');
    await _tap(tester, 'video.example');
    await _tap(tester, '删除规则');
    expect(find.text('video.example'), findsNothing);
    expect(find.text('example.org'), findsOneWidget);
  });

  testWidgets('窄屏深色和大字下能滚动到键盘上方的操作，返回放弃修改', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _open(tester, dark: true);
    await _tap(tester, 'home.arpa');
    await tester.enterText(find.byType(TextFormField), 'changed.test');
    tester.view.viewInsets = const FakeViewPadding(bottom: 310);
    await tester.pumpAndSettle();
    await _tap(tester, '个人服务器');
    await tester.ensureVisible(find.text('删除规则'));
    await tester.pumpAndSettle();
    expect(find.text('删除规则').hitTestable(), findsOneWidget);
    expect(tester.getBottomLeft(find.text('删除规则')).dy, lessThan(330));
    tester.view.resetViewInsets();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('changed.test'), findsNothing);
    expect(_value(tester, 'home.arpa'), '直接连接');
  });
}
