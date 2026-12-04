/// 震动与音效。
library;

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';

/// 音效种类。
enum Sfx { deal, place, collect, win }

/// 音效播放接口（测试里用不发声的实现）。
abstract class SoundPlayer {
  void play(Sfx sfx);
}

class SilentSoundPlayer implements SoundPlayer {
  @override
  void play(Sfx sfx) {}
}

/// 使用 audioplayers 播放内置的短音效。
///
/// 音频会话设为 ambient（respectSilence），因此会跟随手机的静音开关，
/// 也不会打断用户正在播放的音乐。
class AssetSoundPlayer implements SoundPlayer {
  final Map<Sfx, List<AudioPlayer>> _players = {};
  final Map<Sfx, int> _next = {};
  bool _ready = false;
  bool _failed = false;

  Future<void> _init() async {
    if (_ready || _failed) return;
    try {
      await AudioPlayer.global.setAudioContext(
        AudioContextConfig(
          respectSilence: true,
          focus: AudioContextConfigFocus.mixWithOthers,
        ).build(),
      );
      for (final s in Sfx.values) {
        // 每种音效准备 3 个播放器，连续触发时可以重叠播放。
        final list = <AudioPlayer>[];
        for (int i = 0; i < 3; i++) {
          final p = AudioPlayer();
          await p.setReleaseMode(ReleaseMode.stop);
          await p.setSource(AssetSource('sounds/${s.name}.wav'));
          list.add(p);
        }
        _players[s] = list;
        _next[s] = 0;
      }
      _ready = true;
    } catch (_) {
      _failed = true; // 音效失败不影响游戏
    }
  }

  @override
  void play(Sfx sfx) async {
    await _init();
    if (!_ready) return;
    try {
      final list = _players[sfx]!;
      final i = _next[sfx]!;
      _next[sfx] = (i + 1) % list.length;
      final p = list[i];
      await p.stop();
      await p.seek(Duration.zero);
      await p.resume();
    } catch (_) {}
  }
}

/// 统一管理震动和音效，并遵守设置里的开关。
class FeedbackService {
  final SoundPlayer sound;
  bool soundOn = true;
  bool hapticsOn = true;

  FeedbackService(this.sound);

  void _haptic(Future<void> Function() f) {
    if (!hapticsOn) return;
    f().catchError((_) {});
  }

  void _sfx(Sfx s) {
    if (soundOn) sound.play(s);
  }

  /// 拿起牌：轻。
  void pickUp() => _haptic(HapticFeedback.lightImpact);

  /// 放下成功：轻 + 放牌声。
  void drop() {
    _haptic(HapticFeedback.lightImpact);
    _sfx(Sfx.place);
  }

  /// 单击自动移动成功：放牌声 + 轻。
  void moved() => drop();

  /// 操作出错：「错误」类型的提示震动。
  void error() => _haptic(HapticFeedback.errorNotification);

  /// 发牌。
  void deal() => _sfx(Sfx.deal);

  /// 收走一组：中等。
  void collect() {
    _haptic(HapticFeedback.mediumImpact);
    _sfx(Sfx.collect);
  }

  /// 胜利：「成功」类型的提示震动。
  void win() {
    _haptic(HapticFeedback.successNotification);
    _sfx(Sfx.win);
  }
}
