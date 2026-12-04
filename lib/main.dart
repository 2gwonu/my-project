/// 蜘蛛纸牌 —— 程序入口。
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app/deal_pool.dart';
import 'app/feedback.dart';
import 'app/game_controller.dart';
import 'ui/game_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 隐藏状态栏，全屏显示。
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
  final prefs = await SharedPreferences.getInstance();
  String dealsJson;
  try {
    dealsJson = await rootBundle.loadString('assets/deals.json');
  } catch (_) {
    dealsJson = '{}';
  }
  final controller = GameController(
    prefs: prefs,
    feedback: FeedbackService(AssetSoundPlayer()),
    pool: DealPool.parse(dealsJson),
  );
  runApp(SpiderApp(controller: controller));
}

class SpiderApp extends StatelessWidget {
  final GameController controller;
  const SpiderApp({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '蜘蛛纸牌',
      debugShowCheckedModeBanner: false,
      locale: const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans', countryCode: 'CN'),
      supportedLocales: const [
        Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans', countryCode: 'CN'),
        Locale('zh'),
      ],
      // 简体中文界面（Material、Cupertino、Widgets 三套本地化）
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF1F7A4A), brightness: Brightness.dark),
        useMaterial3: true,
      ),
      home: GameScreen(controller: controller),
    );
  }
}
