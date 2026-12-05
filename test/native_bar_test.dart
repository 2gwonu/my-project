// 原生液态玻璃工具栏的 Flutter 端测试（模拟 iOS 原生一侧）：
// 位置与按钮状态会发给原生；打开菜单时隐藏；原生点击能触发对应操作。
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:spider_solitaire/ui/native_glass_bar.dart';

import 'widget_test.dart' as w;

void main() {
  testWidgets('iOS 26+：原生工具栏收到位置和按钮；菜单打开时隐藏；点击能撤销', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    const channel = MethodChannel('spider/glass_bar');
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'isSupported') return true;
      return null;
    });
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      NativeGlassBar.debugReset();
      debugDefaultTargetPlatformOverride = null;
    });

    await NativeGlassBar.init();
    expect(NativeGlassBar.supported, isTrue);

    final c = await w.pumpGame(tester);
    Map<dynamic, dynamic> last() => calls.lastWhere((m) => m.method == 'update').arguments as Map;

    // 位置：在屏幕底部、宽度接近屏幕宽度；按钮齐全，撤销不可用。
    var args = last();
    expect(args['visible'], isTrue);
    final frame = (args['frame'] as List).cast<double>();
    expect(frame[1] + frame[3], greaterThan(780));
    expect(frame[2], greaterThan(300));
    final items = (args['items'] as List).cast<Map>();
    expect(items.map((i) => i['id']), ['undo', 'hint', 'deal', 'new', 'menu']);
    expect(items.first['enabled'], isFalse);

    // 走一步之后：撤销变成可用。
    await tester.tapAt(w.cardPoint(tester, 1, 1));
    await w.settle(tester);
    expect(c.game.moves, 1);
    args = last();
    expect((args['items'] as List).cast<Map>().first['enabled'], isTrue);

    // 原生一侧点了「撤销」。
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'spider/glass_bar',
      const StandardMethodCodec().encodeMethodCall(const MethodCall('tap', 'undo')),
      (_) {},
    );
    await w.settle(tester);
    expect(c.game.history, isEmpty);

    // 原生一侧点了「菜单」：菜单弹出，工具栏隐藏；关掉菜单后重新显示。
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'spider/glass_bar',
      const StandardMethodCodec().encodeMethodCall(const MethodCall('tap', 'menu')),
      (_) {},
    );
    await w.settle(tester);
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(last()['visible'], isFalse);
    Navigator.of(tester.element(find.byType(BottomSheet))).pop();
    await w.settle(tester);
    expect(last()['visible'], isTrue);

    await w.finish(tester, c);
  });
}
