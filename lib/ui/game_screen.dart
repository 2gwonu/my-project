/// 游戏主界面：顶栏 + 牌桌 + 提示文字 + 胜利动画。
library;

import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import '../app/game_controller.dart';
import '../app/settings.dart';
import '../engine/difficulty.dart';
import 'board_view.dart';
import 'card_sprite.dart';
import 'help_page.dart';
import 'native_glass_bar.dart';
import 'new_game_dialog.dart';
import 'settings_page.dart';
import 'stats_page.dart';
import 'victory.dart';

/// 牌桌背景：绿色毛毡（中间亮四周暗）、深蓝、深色夜间。
BoxDecoration tableDecoration(TableBackground bg) {
  switch (bg) {
    case TableBackground.greenFelt:
      return const BoxDecoration(
        gradient: RadialGradient(
          radius: 1.1,
          colors: [Color(0xFF2E8A55), Color(0xFF1C6A3E), Color(0xFF0E4126)],
          stops: [0, 0.55, 1],
        ),
      );
    case TableBackground.deepBlue:
      return const BoxDecoration(
        gradient: RadialGradient(
          radius: 1.1,
          colors: [Color(0xFF24508F), Color(0xFF163563), Color(0xFF0A1A35)],
          stops: [0, 0.55, 1],
        ),
      );
    case TableBackground.night:
      return const BoxDecoration(
        gradient: RadialGradient(
          radius: 1.1,
          colors: [Color(0xFF2B2D31), Color(0xFF1C1D20), Color(0xFF101112)],
          stops: [0, 0.6, 1],
        ),
      );
  }
}

String formatTime(int ms) {
  final s = ms ~/ 1000;
  final h = s ~/ 3600;
  final m = (s % 3600) ~/ 60;
  final sec = s % 60;
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(sec)}' : '${two(m)}:${two(sec)}';
}

class GameScreen extends StatefulWidget {
  final GameController controller;
  const GameScreen({super.key, required this.controller});

  @override
  State<GameScreen> createState() => _GameScreenState();
}

class _GameScreenState extends State<GameScreen> with WidgetsBindingObserver {
  GameController get c => widget.controller;
  final AnimationHub hub = AnimationHub();
  bool _celebrating = false;
  bool _victoryDialogOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    c.addListener(_onControllerChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (c.isFirstLaunch) {
        c.markLaunched();
        _openNewGame(firstLaunch: true);
      }
      _onControllerChanged();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    c.removeListener(_onControllerChanged);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (!active) hub.cancelInteraction?.call();
    c.setAppActive(active);
  }

  bool _victoryPending = false;

  void _onControllerChanged() {
    if (c.victory == null || c.victoryShown) return;
    if (_celebrating || _victoryDialogOpen || _victoryPending) return;
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduce) {
      _showVictoryDialog();
      return;
    }
    // 等收牌动画播完再开始庆祝（发牌时收牌最慢，约 1.5 秒）。
    _victoryPending = true;
    Future.delayed(const Duration(milliseconds: 1600), () {
      _victoryPending = false;
      if (mounted && c.victory != null && !c.victoryShown) {
        setState(() => _celebrating = true);
      }
    });
  }

  Future<void> _showVictoryDialog() async {
    if (_victoryDialogOpen || c.victory == null) return;
    _victoryDialogOpen = true;
    final info = c.victory!;
    c.markVictoryShown();
    final again = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => VictoryDialog(info: info),
    );
    _victoryDialogOpen = false;
    if (again == true && mounted) {
      hub.finishAll();
      c.newGame();
    }
  }

  // ───────────────────────── 操作 ─────────────────────────

  Future<bool> _confirmAbandon() async {
    if (!c.gameInProgress) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('开始新游戏？'),
        content: const Text('当前这局还没有完成，开新局会算作一局失败。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('继续本局'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('开新局'),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _openNewGame({bool firstLaunch = false}) async {
    final choice = await showDialog<NewGameChoice>(
      context: context,
      barrierDismissible: !firstLaunch,
      builder: (_) =>
          NewGameDialog(initialSuits: c.suitCount, initialLevel: c.level),
    );
    if (choice == null || !mounted) return;
    if (!firstLaunch && !await _confirmAbandon()) return;
    hub.finishAll();
    c.newGame(suits: choice.suits, newLevel: choice.level);
  }

  void _undo() {
    hub.finishAll();
    if (!c.canUndo && c.undosLeft == 0) {
      c.showToast('本局撤销次数已用完');
      c.feedback.error();
      return;
    }
    c.undo();
  }

  void _hint() {
    hub.finishAll();
    c.showHint();
  }

  void _deal() {
    hub.finishAll();
    c.deal();
  }

  Future<void> _openMenu() async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.tag),
              title: Text('局号：${c.game.seed}'),
              subtitle: Text('${c.modeText}（点按复制局号）'),
              onTap: () => Navigator.pop(ctx, 'copy'),
            ),
            ListTile(
              leading: const Icon(Icons.replay),
              title: const Text('重玩本局'),
              onTap: () => Navigator.pop(ctx, 'replay'),
            ),
            ListTile(
              leading: const Icon(Icons.dialpad),
              title: const Text('输入局号开局'),
              onTap: () => Navigator.pop(ctx, 'seed'),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.bar_chart),
              title: const Text('统计'),
              onTap: () => Navigator.pop(ctx, 'stats'),
            ),
            ListTile(
              leading: const Icon(Icons.settings),
              title: const Text('设置'),
              onTap: () => Navigator.pop(ctx, 'settings'),
            ),
            ListTile(
              leading: const Icon(Icons.help_outline),
              title: const Text('玩法说明'),
              onTap: () => Navigator.pop(ctx, 'help'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'copy':
        await Clipboard.setData(ClipboardData(text: '${c.game.seed}'));
        c.showToast('已复制局号 ${c.game.seed}');
      case 'replay':
        if (await _confirmAbandon()) {
          hub.finishAll();
          c.replay();
        }
      case 'seed':
        await _enterSeed();
      case 'stats':
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => StatsPage(controller: c)),
        );
      case 'settings':
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => SettingsPage(controller: c)),
        );
      case 'help':
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const HelpPage()),
        );
    }
  }

  Future<void> _enterSeed() async {
    final text = TextEditingController();
    final seed = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('输入局号开局'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: text,
              autofocus: true,
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(9),
              ],
              decoration: const InputDecoration(hintText: '例如 12345678'),
              onSubmitted: (v) => Navigator.pop(ctx, int.tryParse(v)),
            ),
            const SizedBox(height: 8),
            Text(
              '花色：${SuitMode.label(c.suitCount)}。局号在某个等级的池子里时按该等级开局，否则按经典随机。',
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, int.tryParse(text.text)),
            child: const Text('开局'),
          ),
        ],
      ),
    );
    if (seed == null || !mounted) return;
    if (!await _confirmAbandon()) return;
    hub.finishAll();
    final level = c.startWithSeed(seed);
    c.showToast('局号 $seed · ${modeLabel(c.suitCount, level)}');
  }

  // ───────────────────────── 构建 ─────────────────────────

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        return Scaffold(
          body: DecoratedBox(
            decoration: tableDecoration(c.settings.background),
            // 底部不留安全区：工具栏是悬浮在牌桌上的「液态玻璃」胶囊，
            // 自己在主屏幕指示条上方留出空间；牌桌给它让出位置。
            child: SafeArea(
              bottom: false,
              child: Stack(
                children: [
                  Column(
                    children: [
                      _TopBar(controller: c),
                      Expanded(
                        child: Padding(
                          padding: EdgeInsets.only(
                            bottom: bottomBarSpace(context),
                          ),
                          child: BoardView(controller: c, hub: hub),
                        ),
                      ),
                    ],
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: _BottomBar(
                      controller: c,
                      onUndo: _undo,
                      onHint: _hint,
                      onDeal: _deal,
                      onNewGame: () => _openNewGame(),
                      onMenu: _openMenu,
                      covered: _celebrating,
                    ),
                  ),
                  _Toast(controller: c),
                  if (_celebrating)
                    Positioned.fill(
                      child: Celebration(
                        foundationSets: c.game.foundations,
                        fourColor: c.settings.fourColor,
                        onDone: () {
                          setState(() => _celebrating = false);
                          _showVictoryDialog();
                        },
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 顶栏：模式、分数、步数、用时。
class _TopBar extends StatelessWidget {
  final GameController controller;
  const _TopBar({required this.controller});

  @override
  Widget build(BuildContext context) {
    final c = controller;
    const textStyle = TextStyle(
      color: Colors.white,
      fontSize: 13,
      fontWeight: FontWeight.w600,
      height: 1.2,
    );
    final info = Padding(
      padding: const EdgeInsets.only(left: 16, right: 8),
      child: Column(
        crossAxisAlignment: c.settings.leftHanded
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            c.modeText,
            style: textStyle.copyWith(fontSize: 14),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          ValueListenableBuilder<int>(
            valueListenable: c.elapsedMs,
            // 窄屏时整体缩小，保证分数、步数、用时都能完整显示。
            builder: (context, ms, _) => FittedBox(
              fit: BoxFit.scaleDown,
              alignment: c.settings.leftHanded
                  ? Alignment.centerRight
                  : Alignment.centerLeft,
              child: Text(
                '分数 ${c.game.score}  步数 ${c.game.moves}  用时 ${formatTime(ms)}',
                style: textStyle.copyWith(
                  color: Colors.white70,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
                maxLines: 1,
              ),
            ),
          ),
        ],
      ),
    );
    return SizedBox(height: 44, width: double.infinity, child: info);
  }
}

/// 底部工具栏：撤销、提示、发牌、新游戏、菜单。
/// 提示只在按下「提示」按钮时出现，不会自己弹出来。
class _BottomBar extends StatelessWidget {
  final GameController controller;
  final VoidCallback onUndo;
  final VoidCallback onHint;
  final VoidCallback onDeal;
  final VoidCallback onNewGame;
  final VoidCallback onMenu;

  /// 被庆祝动画等盖住时为 true（原生工具栏需要主动隐藏）。
  final bool covered;

  const _BottomBar({
    required this.controller,
    required this.onUndo,
    required this.onHint,
    required this.onDeal,
    required this.onNewGame,
    required this.onMenu,
    this.covered = false,
  });

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final undoLeft = c.undosLeft;
    final hintLeft = c.hintsLeft;
    // (按钮数据, Material 图标, 点击回调)
    final specs = <(GlassBarItem, IconData, VoidCallback)>[
      (
        GlassBarItem(
          id: 'undo',
          title: '撤销',
          symbol: 'arrow.uturn.backward',
          enabled: c.canUndo,
          badge: undoLeft == null ? null : '$undoLeft',
        ),
        Icons.undo,
        onUndo,
      ),
      if (c.hintAvailable)
        (
          GlassBarItem(
            id: 'hint',
            title: '提示',
            symbol: 'lightbulb',
            enabled: c.canHint || c.hint != null,
            badge: hintLeft == null ? null : '$hintLeft',
          ),
          Icons.lightbulb_outline,
          onHint,
        ),
      (
        GlassBarItem(
          id: 'deal',
          title: '发牌',
          symbol: 'rectangle.stack',
          enabled: c.game.dealsLeft > 0 && !c.game.isWon,
          badge: '${c.game.dealsLeft}',
        ),
        Icons.style_outlined,
        onDeal,
      ),
      (
        const GlassBarItem(id: 'new', title: '新游戏', symbol: 'plus.square'),
        Icons.add_box_outlined,
        onNewGame,
      ),
      (
        const GlassBarItem(
          id: 'menu',
          title: '菜单',
          symbol: 'line.3.horizontal',
        ),
        Icons.menu,
        onMenu,
      ),
    ];

    if (NativeGlassBar.supported) {
      // iOS 26+：苹果原生液态玻璃。这里只占位，并把位置和状态告诉原生工具栏。
      final callbacks = {for (final s in specs) s.$1.id: s.$3};
      NativeGlassBar.onTap = (id) => callbacks[id]?.call();
      // 弹出对话框、菜单、设置页时，原生工具栏要隐藏（否则会盖在它们上面）。
      final visible = !covered && (ModalRoute.of(context)?.isCurrent ?? true);
      return Padding(
        padding: EdgeInsets.fromLTRB(14, 0, 14, bottomBarGap(context)),
        child: _NativeBarSlot(
          items: [for (final s in specs) s.$1],
          visible: visible,
        ),
      );
    }

    final buttons = <Widget>[
      for (final (item, icon, onTap) in specs)
        _BarButton(
          icon: icon,
          label: item.title,
          badge: item.badge,
          enabled: item.enabled,
          onTap: onTap,
        ),
    ];
    // 「液态玻璃」风格（参考 iOS 26 的悬浮标签栏）：
    // 圆角胶囊悬浮在牌桌上，背后的内容被模糊并提高饱和度，
    // 表面一层由亮到暗的白色渐变，边缘一圈高光细线，外面一层柔和阴影。
    const radius = BorderRadius.all(Radius.circular(kBottomBarHeight / 2));
    return Padding(
      padding: EdgeInsets.fromLTRB(14, 0, 14, bottomBarGap(context)),
      child: DecoratedBox(
        decoration: const BoxDecoration(
          borderRadius: radius,
          boxShadow: [
            BoxShadow(
              color: Color(0x40000000),
              blurRadius: 24,
              offset: Offset(0, 8),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: radius,
          child: BackdropFilter(
            filter: ImageFilter.compose(
              outer: const ColorFilter.matrix(_saturate),
              inner: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: radius,
                gradient: const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0x38FFFFFF),
                    Color(0x14FFFFFF),
                    Color(0x1AFFFFFF),
                  ],
                  stops: [0, 0.55, 1],
                ),
                border: Border.all(color: const Color(0x4DFFFFFF), width: 0.8),
              ),
              child: SizedBox(
                height: kBottomBarHeight,
                child: Row(
                  children: [for (final b in buttons) Expanded(child: b)],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 原生工具栏的占位：布局完成后把自己在屏幕上的位置发给原生工具栏。
class _NativeBarSlot extends StatefulWidget {
  final List<GlassBarItem> items;
  final bool visible;
  const _NativeBarSlot({required this.items, required this.visible});

  @override
  State<_NativeBarSlot> createState() => _NativeBarSlotState();
}

class _NativeBarSlotState extends State<_NativeBarSlot> {
  @override
  void dispose() {
    NativeGlassBar.hide();
    super.dispose();
  }

  void _send() {
    if (!mounted) return;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final frame = box.localToGlobal(Offset.zero) & box.size;
    NativeGlassBar.update(
      visible: widget.visible,
      frame: frame,
      items: widget.items,
    );
  }

  @override
  Widget build(BuildContext context) {
    // 每次重建（状态变化、屏幕旋转）后都同步一次；内容没变时不会重复发送。
    WidgetsBinding.instance.addPostFrameCallback((_) => _send());
    return const SizedBox(height: kBottomBarHeight, width: double.infinity);
  }
}

/// 底部玻璃工具栏的高度。
const double kBottomBarHeight = 60;

/// 玻璃工具栏底边离屏幕底边的距离：在主屏幕指示条上方，
/// 和 iOS 26 的悬浮标签栏差不多；没有指示条的机型留 10pt。
double bottomBarGap(BuildContext context) {
  final inset = MediaQuery.paddingOf(context).bottom;
  return inset > 0 ? math.max(10, inset - 12) : 10;
}

/// 牌桌底部要给玻璃工具栏让出的高度（含上方 8pt 间距）。
double bottomBarSpace(BuildContext context) =>
    kBottomBarHeight + bottomBarGap(context) + 8;

/// 提高饱和度 1.5 倍的颜色矩阵（玻璃背后的颜色更鲜亮一些）。
const List<double> _saturate = [
  1.393, -0.357, -0.036, 0, 0, //
  -0.107, 1.143, -0.036, 0, 0, //
  -0.107, -0.357, 1.464, 0, 0, //
  0, 0, 0, 1, 0, //
];

class _BarButton extends StatefulWidget {
  final IconData icon;
  final String label;
  final String? badge;
  final bool enabled;
  final VoidCallback onTap;
  const _BarButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.badge,
    this.enabled = true,
  });

  @override
  State<_BarButton> createState() => _BarButtonState();
}

class _BarButtonState extends State<_BarButton> {
  bool _pressed = false;

  void _setPressed(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final icon = widget.icon;
    final label = widget.label;
    final badge = widget.badge;
    final enabled = widget.enabled;
    final onTap = widget.onTap;
    final color = enabled ? Colors.white : Colors.white38;
    return Semantics(
      button: true,
      enabled: enabled,
      label: badge == null ? label : '$label，剩余 $badge 次',
      excludeSemantics: true,
      // 按下时变淡（iOS 的按压反馈），不用水波纹。
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => _setPressed(true),
        onTapUp: (_) => _setPressed(false),
        onTapCancel: () => _setPressed(false),
        onTap: onTap,
        child: AnimatedOpacity(
          opacity: _pressed ? 0.35 : 1,
          duration: Duration(milliseconds: _pressed ? 0 : 150),
          child: SizedBox(
            height: kBottomBarHeight,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(icon, color: color, size: 25),
                    const SizedBox(height: 3),
                    Text(
                      label,
                      style: TextStyle(
                        color: color,
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        height: 1.0,
                      ),
                    ),
                  ],
                ),
                if (badge != null)
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 3,
                    child: Align(
                      alignment: const Alignment(0.42, 0),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: enabled
                              ? const Color(0xFFE0A526)
                              : Colors.grey,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          badge,
                          style: const TextStyle(
                            color: Colors.black,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 底部弹出的短提示文字，2 秒后消失。
class _Toast extends StatefulWidget {
  final GameController controller;
  const _Toast({required this.controller});

  @override
  State<_Toast> createState() => _ToastState();
}

class _ToastState extends State<_Toast> {
  String? _text;
  int _serial = 0;

  @override
  void initState() {
    super.initState();
    widget.controller.toast.addListener(_onToast);
  }

  @override
  void dispose() {
    widget.controller.toast.removeListener(_onToast);
    super.dispose();
  }

  void _onToast() {
    final t = widget.controller.toast.value;
    if (t == null) return;
    final s = ++_serial;
    setState(() => _text = t);
    SemanticsService.sendAnnouncement(View.of(context), t, TextDirection.ltr);
    Future.delayed(const Duration(milliseconds: 2200), () {
      if (mounted && s == _serial) setState(() => _text = null);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: 24,
      right: 24,
      // 在底部工具栏上方一点。
      bottom: bottomBarSpace(context) + 12,
      child: IgnorePointer(
        child: AnimatedOpacity(
          opacity: _text == null ? 0 : 1,
          duration: const Duration(milliseconds: 180),
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xE6202020),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text(
                _text ?? '',
                style: const TextStyle(color: Colors.white, fontSize: 14),
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
