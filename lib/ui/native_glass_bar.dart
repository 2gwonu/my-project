/// 原生「液态玻璃」底部工具栏的 Flutter 端。
///
/// iOS 26 及以上：工具栏由苹果原生的 UIGlassEffect 绘制（见 native/ios/AppDelegate.swift），
/// 叠在 Flutter 画面上；这里只负责告诉它位置、按钮和状态，并接收按钮点击。
/// 其他情况（旧系统、测试环境、原生部分没编译进去）：[supported] 为 false，
/// 由 Flutter 自己画模拟的玻璃工具栏。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 工具栏上的一个按钮。
@immutable
class GlassBarItem {
  final String id;
  final String title;

  /// SF Symbols 图标名（原生工具栏用）。
  final String symbol;
  final bool enabled;
  final String? badge;

  const GlassBarItem({
    required this.id,
    required this.title,
    required this.symbol,
    this.enabled = true,
    this.badge,
  });

  Map<String, Object?> toMap() => {
    'id': id,
    'title': title,
    'symbol': symbol,
    'enabled': enabled,
    'badge': badge,
  };
}

class NativeGlassBar {
  NativeGlassBar._();

  static const MethodChannel _channel = MethodChannel('spider/glass_bar');

  static bool _supported = false;

  /// 是否使用原生液态玻璃工具栏（启动时由 [init] 检测一次）。
  static bool get supported => _supported;

  /// 按钮被点击时的回调（参数是按钮 id）。
  static void Function(String id)? onTap;

  static String? _lastSent;

  /// 启动时调用：检测原生工具栏是否可用，并接收点击事件。
  static Future<void> init() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    try {
      _supported = await _channel.invokeMethod<bool>('isSupported') ?? false;
    } catch (_) {
      // 原生部分没有编译进去（例如编译时退回了默认模板）。
      _supported = false;
    }
    if (_supported) {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'tap' && call.arguments is String) {
          onTap?.call(call.arguments as String);
        }
      });
    }
  }

  /// 更新工具栏：[frame] 是相对整个 Flutter 画面的位置（逻辑像素）。
  /// 内容没变时不重复发送。
  static void update({
    required bool visible,
    required Rect frame,
    required List<GlassBarItem> items,
  }) {
    if (!_supported) return;
    final args = <String, Object?>{
      'visible': visible,
      'frame': [frame.left, frame.top, frame.width, frame.height],
      'items': [for (final i in items) i.toMap()],
    };
    final key = args.toString();
    if (key == _lastSent) return;
    _lastSent = key;
    _channel.invokeMethod<void>('update', args).catchError((Object _) {});
  }

  /// 测试用：恢复初始状态。
  @visibleForTesting
  static void debugReset() {
    _supported = false;
    _lastSent = null;
    onTap = null;
  }

  /// 隐藏工具栏（例如离开游戏页面时）。
  static void hide() {
    if (!_supported) return;
    _lastSent = null;
    _channel
        .invokeMethod<void>('update', {'visible': false})
        .catchError((Object _) {});
  }
}
