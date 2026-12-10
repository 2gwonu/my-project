"""成像测试共用的色彩计算（sRGB / CIELAB / Oklab / CIEDE2000）。只依赖 numpy。

- CIELAB：D65 白点（成片是 sRGB / D65 显示参考，按显示白点算，不做色适应）。
- Oklab（Björn Ottosson 2020）：色相比 CIELAB 更均匀，尤其蓝色——CIELAB 里“同一色相”的蓝色渐变看起来会偏紫，
  Oklab 按 Ebner & Fairchild 的等色相数据修正过。所以“色相有没有漂”用 Oklab 判断，CIELAB 作参考。
- CIEDE2000：CIE 15:2004 / Sharma 等（2005）的公式。
"""
import numpy as np

M = np.array([[0.4124564, 0.3575761, 0.1804375], [0.2126729, 0.7151522, 0.0721750], [0.0193339, 0.1191920, 0.9503041]])
WP = np.array([0.95047, 1.0, 1.08883])


def lin(c):
    """sRGB 编码值（0–1）→ 线性"""
    c = np.asarray(c, float)
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def lab_from_lin(rgb):
    xyz = np.asarray(rgb, float) @ M.T / WP
    f = np.where(xyz > 216 / 24389, np.cbrt(xyz), (24389 / 27 * xyz + 16) / 116)
    return np.stack([116 * f[..., 1] - 16, 500 * (f[..., 0] - f[..., 1]), 200 * (f[..., 1] - f[..., 2])], -1)


def oklab_from_lin(rgb):
    c = np.asarray(rgb, float)
    l = 0.4122214708 * c[..., 0] + 0.5363325363 * c[..., 1] + 0.0514459929 * c[..., 2]
    m = 0.2119034982 * c[..., 0] + 0.6806995451 * c[..., 1] + 0.1073969566 * c[..., 2]
    s = 0.0883024619 * c[..., 0] + 0.2817188376 * c[..., 1] + 0.6299787005 * c[..., 2]
    l, m, s = np.cbrt(np.maximum(l, 0)), np.cbrt(np.maximum(m, 0)), np.cbrt(np.maximum(s, 0))
    return np.stack([0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                     1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                     0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s], -1)


def hue_deg(a, b):
    return np.degrees(np.arctan2(b, a)) % 360


def hue_diff(h1, h2):
    return (np.asarray(h1) - np.asarray(h2) + 180) % 360 - 180


def de2000(l1, l2):
    L1, a1, b1 = l1[..., 0], l1[..., 1], l1[..., 2]
    L2, a2, b2 = l2[..., 0], l2[..., 1], l2[..., 2]
    C1, C2 = np.hypot(a1, b1), np.hypot(a2, b2)
    Cm = (C1 + C2) / 2
    G = 0.5 * (1 - np.sqrt(Cm ** 7 / (Cm ** 7 + 25 ** 7)))
    a1p, a2p = (1 + G) * a1, (1 + G) * a2
    C1p, C2p = np.hypot(a1p, b1), np.hypot(a2p, b2)
    h1p = np.degrees(np.arctan2(b1, a1p)) % 360
    h2p = np.degrees(np.arctan2(b2, a2p)) % 360
    dLp, dCp = L2 - L1, C2p - C1p
    dh = h2p - h1p
    dh = np.where(np.abs(dh) > 180, dh - 360 * np.sign(dh), dh)
    dh = np.where(C1p * C2p == 0, 0, dh)
    dHp = 2 * np.sqrt(C1p * C2p) * np.sin(np.radians(dh / 2))
    Lm, Cmp = (L1 + L2) / 2, (C1p + C2p) / 2
    hs = h1p + h2p
    hm = np.where(np.abs(h1p - h2p) > 180, (hs + 360) / 2, hs / 2)
    hm = np.where(C1p * C2p == 0, hs, hm)
    T = 1 - 0.17 * np.cos(np.radians(hm - 30)) + 0.24 * np.cos(np.radians(2 * hm)) \
        + 0.32 * np.cos(np.radians(3 * hm + 6)) - 0.20 * np.cos(np.radians(4 * hm - 63))
    dth = 30 * np.exp(-((hm - 275) / 25) ** 2)
    Rc = 2 * np.sqrt(Cmp ** 7 / (Cmp ** 7 + 25 ** 7))
    Sl = 1 + 0.015 * (Lm - 50) ** 2 / np.sqrt(20 + (Lm - 50) ** 2)
    Sc, Sh = 1 + 0.045 * Cmp, 1 + 0.015 * Cmp * T
    Rt = -np.sin(np.radians(2 * dth)) * Rc
    return np.sqrt((dLp / Sl) ** 2 + (dCp / Sc) ** 2 + (dHp / Sh) ** 2 + Rt * (dCp / Sc) * (dHp / Sh))


# 偏好肤色中心（已发表的心理物理实验，CIELAB）：
# - Peng, Luo, Cao, Zhu, Liu, Liu (2020) "Preferred skin reproduction centres for different skin groups", IS&T CIC28,
#   手机屏幕、90 位观察者，换算到 D65（CAT02）：混合人群对各肤色图像的偏好中心约 C*ab 25、hab 46°；
#   东亚肤色图像 (25.3, 46.5°)；偏好明度 L*：白人 67、东亚 65、南亚 58、非洲 40。
# - Zeng & Luo (2011) "Preferred Skin Colours of Africans, Caucasians, and Orientals", IS&T CIC19, Table 1（D50）：
#   东亚 a* 19.9 b* 22.8（C* 30.3, h 48.9°）；白人 21.2/24.8（32.6, 49.5°）；非洲 21.4/24.1（32.2, 48.4°）；
#   色相容差明显小于彩度容差。
SKIN_PREF_D65 = dict(C=25.0, h=46.5)
