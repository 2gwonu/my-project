/// 可复现的伪随机数生成器（纯 Dart，不依赖 dart:math 的实现细节）。
///
/// 为了保证「同一局号在任何设备、任何 Dart 版本上发牌完全相同」，
/// 这里自己实现了 32 位的 mulberry32 算法，所有运算都截断到 32 位。
class SeededRandom {
  static const int _mask32 = 0xFFFFFFFF;
  int _state;

  SeededRandom(int seed) : _state = _scramble(seed);

  /// 把任意整数种子打散成 32 位初始状态（splitmix 风格）。
  static int _scramble(int seed) {
    int z = (seed & _mask32) ^ 0x9E3779B9;
    z = _imul(z ^ (z >> 16), 0x85EBCA6B);
    z = _imul(z ^ (z >> 13), 0xC2B2AE35);
    z = (z ^ (z >> 16)) & _mask32;
    return z;
  }

  /// 32 位整数乘法（只保留低 32 位）。
  static int _imul(int a, int b) {
    final int aLo = a & 0xFFFF;
    final int aHi = (a >> 16) & 0xFFFF;
    final int lo = aLo * (b & _mask32);
    final int hi = (aHi * (b & _mask32)) & 0xFFFF;
    return (lo + (hi << 16)) & _mask32;
  }

  /// 返回 [0, 2^32) 范围内的整数。
  int nextUint32() {
    _state = (_state + 0x6D2B79F5) & _mask32;
    int t = _state;
    t = _imul(t ^ (t >> 15), t | 1);
    t ^= (t + _imul(t ^ (t >> 7), t | 61)) & _mask32;
    return (t ^ (t >> 14)) & _mask32;
  }

  /// 返回 [0, max) 范围内的整数。
  int nextInt(int max) {
    assert(max > 0);
    return nextUint32() % max;
  }

  /// 返回 [0, 1) 范围内的小数。
  double nextDouble() => nextUint32() / 4294967296.0;

  /// 原地洗牌（Fisher–Yates）。
  void shuffle<T>(List<T> list) {
    for (int i = list.length - 1; i > 0; i--) {
      final int j = nextInt(i + 1);
      final T tmp = list[i];
      list[i] = list[j];
      list[j] = tmp;
    }
  }
}
