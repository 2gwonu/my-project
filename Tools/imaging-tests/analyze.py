"""成像测试的分析：把 App 冲洗出的 PNG 逐块和正确答案比，写成 report.md + 拼图。

用法：python3 analyze.py DNG文件夹 输出文件夹
指标（都是摄影 / 显示行业常用的）：
- 色准：每个色块按亮度对齐后算 CIEDE2000 色差（只看颜色、不看明暗，明暗由色调曲线单独评价）。
  ΔE00 < 2 几乎看不出，2–4 仔细看能看出，> 6 明显不对。
- 灰平衡：中性灰块的 a*、b*（0 = 完全不偏色；|值| > 2 开始能看出偏色）。
- 噪点：灰块内亮度起伏（L* 标准差）、颜色起伏（a*、b* 标准差 = 彩色噪点）、颜色平均偏差（偏色）。
- 渐变：灰阶从暗到亮必须单调变亮、不偏色；彩色渐变色相不能乱跳。
- 场景：白墙应接近白（约 180–220/255），黑布应保持黑，暗房间保持暗且不偏色。
"""
import json, os, sys
import numpy as np
from PIL import Image

DNG_DIR, OUT = sys.argv[1], sys.argv[2]
truth = {t['file'][:-4]: t for t in json.load(open(os.path.join(DNG_DIR, 'truth.json')))}
meta = json.load(open(os.path.join(OUT, 'outputs.json')))
outs = meta['outputs']

M = np.array([[0.4124564, 0.3575761, 0.1804375], [0.2126729, 0.7151522, 0.0721750], [0.0193339, 0.1191920, 0.9503041]])
WP = np.array([0.95047, 1.0, 1.08883])


def lin(c):
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def lab_from_lin(rgb):
    xyz = rgb @ M.T / WP
    f = np.where(xyz > 216 / 24389, np.cbrt(xyz), (24389 / 27 * xyz + 16) / 116)
    return np.stack([116 * f[..., 1] - 16, 500 * (f[..., 0] - f[..., 1]), 200 * (f[..., 1] - f[..., 2])], -1)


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


def load(f):
    return np.asarray(Image.open(os.path.join(OUT, f)).convert('RGB')).astype(float) / 255


def region(img, rect):
    x0, y0, x1, y1 = rect
    return img[y0:y1, x0:x1].reshape(-1, 3)


def out_for(scene, style='原片'):
    for o in outs:
        if o['scene'] == scene and (o['style'] == style or (style == '原片' and o['styleID'].endswith('original'))):
            return o
    return None


report = []
flags = []   # (级别, 说明)
P = report.append


def flag(level, text):
    flags.append((level, text))


# ------------------------------------------------------------ 1. 色准（原片）
P('## 1. 色准（原片，24 色卡，按亮度对齐后的 CIEDE2000）\n')
for scene in ['chart_D65', 'chart_K3500', 'chart_A']:
    o = out_for(scene)
    if not o:
        continue
    img = load(o['file'])
    rows, des = [], []
    for r in truth[scene]['regions']:
        px = lin(region(img, r['rect']))
        m = px.mean(0)
        ref = np.array(r['srgb_lin_d65'])
        Ym, Yr = m @ M[1], ref @ M[1]
        refm = ref * (Ym / max(Yr, 1e-9))
        lm, lr = lab_from_lin(m), lab_from_lin(refm)
        de = float(de2000(lr, lm))
        des.append(de)
        rows.append((r['name'], lm, lr, de))
    des = np.array(des)
    P(f'### {scene}（{truth[scene]["purpose"]}）：平均 ΔE00 {des.mean():.2f}，最大 {des.max():.2f}\n')
    P('| 色块 | 成片 L a b | 答案（同亮度）L a b | ΔE00 |\n|---|---|---|---|')
    for n, lm, lr, de in rows:
        mark = ' ⚠️' if de > 4 else ''
        P(f'| {n} | {lm[0]:.0f} {lm[1]:+.1f} {lm[2]:+.1f} | {lr[0]:.0f} {lr[1]:+.1f} {lr[2]:+.1f} | {de:.2f}{mark} |')
    P('')
    if scene == 'chart_D65':
        if des.mean() > 3:
            flag('问题', f'日光色卡平均色差 {des.mean():.2f}（> 3）')
        bad = [n for n, _, _, d in rows if d > 5]
        if bad:
            flag('问题', f'日光色卡色差 > 5 的色块：{", ".join(bad)}')
    neutr = [(n, lm, lr) for n, lm, lr, _ in rows if n.startswith(('white', 'neutral', 'black'))]
    ab = np.array([lm[1:] for _, lm, _ in neutr])
    # 偏色按“和答案的差”算：色卡的白块本身就带一点黄（答案 b* ≈ +2.4），不能当成偏色
    dab = np.array([lm[1:] - lr[1:] for _, lm, lr in neutr])
    P(f'灰块平均 a* {ab[:,0].mean():+.2f}，b* {ab[:,1].mean():+.2f}；和答案相比最大差 {np.abs(dab).max():.2f}\n')
    if scene == 'chart_D65' and np.abs(dab).max() > 2:
        flag('问题', f'日光下灰块偏色：和答案相比最大 |Δa*|/|Δb*| = {np.abs(dab).max():.1f}')

# ------------------------------------------------------------ 2. 噪点（原片，ISO 递增）
P('## 2. 高 ISO：噪点和偏色（原片，灰块）\n')
P('| 场景 | 灰块 | 亮度 L* | L* 起伏 | 彩色噪点 (a*,b* 起伏) | 平均偏色 a* b* |\n|---|---|---|---|---|---|')
for scene in ['chart_D65', 'chart_D65_iso800', 'chart_D65_iso3200', 'chart_D65_iso6400', 'chart_D65_iso12800', 'chart_D65_iso12800_under2']:
    o = out_for(scene)
    if not o:
        continue
    img = load(o['file'])
    for r in truth[scene]['regions']:
        if not r['name'].startswith(('neutral 6.5', 'neutral 5', 'neutral 3.5', 'black')):
            continue
        lab = lab_from_lin(lin(region(img, r['rect'])))
        sd = lab.std(0)
        mean = lab.mean(0)
        P(f'| {scene} | {r["name"]} | {mean[0]:.0f} | {sd[0]:.2f} | {sd[1]:.2f} , {sd[2]:.2f} | {mean[1]:+.2f} {mean[2]:+.2f} |')
        if max(abs(mean[1]), abs(mean[2])) > 2.5 and mean[0] > 8:
            flag('问题', f'{scene} {r["name"]} 偏色 a* {mean[1]:+.1f} b* {mean[2]:+.1f}')
        if max(sd[1], sd[2]) > 4 and mean[0] > 8:
            flag('注意', f'{scene} {r["name"]} 彩色噪点偏大（a/b 起伏 {sd[1]:.1f}/{sd[2]:.1f}）')
P('')

# ------------------------------------------------------------ 3. 渐变
P('## 3. 灰阶渐变（白点下 12 档 → 白点上 1 档）\n')


def ramp_check(img, label):
    top = img[: img.shape[0] // 2]
    col = lin(top).mean(0)                 # 每列平均（线性）
    Y = col @ M[1]
    lab = lab_from_lin(col)
    enc = top.mean(0)[:, 1] * 255
    # 单调：允许 0.6 个 8 位级的噪声
    drops = np.where(np.diff(np.maximum.accumulate(enc)) == 0)[0]
    rev = float(np.max(np.maximum.accumulate(enc) - enc))
    vis = lab[:, 0] > 5
    cast = float(np.abs(lab[vis, 1:]).max()) if vis.any() else 0
    clip_at = int(np.argmax(enc >= 254.5)) if (enc >= 254.5).any() else -1
    stops = np.linspace(-12, 1, len(enc))
    black_stop = float(stops[np.argmax(enc > 3)]) if (enc > 3).any() else 99
    return dict(rev=rev, cast=cast, clip=float(stops[clip_at]) if clip_at >= 0 else None, black=black_stop)


o = out_for('ramp')
if o:
    rc = ramp_check(load(o['file']), '原片')
    P(f'原片：亮度回落最大 {rc["rev"]:.2f} 级（应 < 1）；渐变中最大偏色 {rc["cast"]:.2f}（应 < 2）；'
      f'开始可见（> 3/255）在白点下 {-rc["black"]:.1f} 档；到纯白在 {rc["clip"]} 档\n')
    if rc['rev'] > 1:
        flag('问题', f'原片灰阶不单调（回落 {rc["rev"]:.1f} 级）')
    if rc['cast'] > 2:
        flag('问题', f'原片灰阶偏色 {rc["cast"]:.1f}')

# ------------------------------------------------------------ 4. 场景
P('## 4. 场景（原片）\n')
P('| 场景 | 区域 | 成片 sRGB | 亮度 L* | a* b* | 判断 |\n|---|---|---|---|---|---|')
expect = {
    ('room_lit', 'wall upper'): ('白墙应接近白', lambda v, l: 175 <= v <= 225),
    ('room_evening', 'wall upper'): ('白墙应接近白', lambda v, l: 165 <= v <= 225),
    ('room_dark', 'wall upper'): ('很暗的房间应保持暗', lambda v, l: v <= 120),
    ('room_lit', 'black fabric'): ('黑布应保持黑', lambda v, l: v <= 70),
    ('black_fabric', 'black fabric'): ('满画面黑布应保持深色', lambda v, l: v <= 90),
    ('snow', 'snow'): ('雪应是白的', lambda v, l: v >= 200),
    ('snow_sunny', 'snow'): ('晴天的雪应是白的', lambda v, l: v >= 200),
    ('night', 'street'): ('夜景应保持暗', lambda v, l: v <= 90),
}
for scene in ['room_lit', 'room_evening', 'room_dark', 'black_fabric', 'snow', 'snow_sunny', 'night']:
    o = out_for(scene)
    if not o:
        continue
    img = load(o['file'])
    for r in truth[scene]['regions']:
        px = region(img, r['rect'])
        m8 = px.mean(0) * 255
        lab = lab_from_lin(lin(px).mean(0))
        key = (scene, r['name'])
        verdict = ''
        if key in expect:
            text, ok = expect[key]
            good = ok(m8[1], lab[0])
            verdict = ('✅ ' if good else '❌ ') + text
            if not good:
                flag('问题', f'{scene}：{text}，实际 {m8[1]:.0f}/255')
        if r.get('kind') == 'neutral' and max(abs(lab[1]), abs(lab[2])) > 3:
            verdict += f' ❌ 灰色偏色'
            flag('问题', f'{scene} {r["name"]} 偏色 a* {lab[1]:+.1f} b* {lab[2]:+.1f}')
        P(f'| {scene} | {r["name"]} | {m8[0]:.0f} {m8[1]:.0f} {m8[2]:.0f} | {lab[0]:.0f} | {lab[1]:+.1f} {lab[2]:+.1f} | {verdict} |')
P('')

# ------------------------------------------------------------ 5. 全部风格
P('## 5. 全部风格（日光色卡 + 灰阶渐变）\n')
# 同场景统计，区分计时范围。模拟器和设备的耗时不能直接换算。
timed = [o for o in outs if o['scene'] == 'chart_D65' and 'renderMS' in o and
         not o['styleID'].endswith('original')]
if timed:
    P(f"日光色卡 {len(timed)} 种风格分段中位数（毫秒，不含颗粒、编码和保存）"
      f"　测光与白平衡 {np.median([o['statsMS'] for o in timed]):.0f}"
      f"　解码 {np.median([o['decodeMS'] for o in timed]):.0f}"
      f"　渲染 {np.median([o['renderMS'] for o in timed]):.0f}"
      f"　双解码 {sum(o['headroom'] for o in timed)}/{len(timed)} 张\n")
P('| 风格 | 中性灰 a* b*（风格色调） | 浅肤色 色相° 彩度 | 灰阶回落 | 渐变偏色 | 冲洗耗时 ms | 说明 |\n|---|---|---|---|---|---|---|')
style_names = sorted({o['style'] for o in outs if o['scene'] == 'chart_D65'})
for sn in style_names:
    o = out_for('chart_D65', sn)
    img = load(o['file'])
    regs = {r['name']: r for r in truth['chart_D65']['regions']}
    g = lab_from_lin(lin(region(img, regs['neutral 5 (.70 D)']['rect'])).mean(0))
    sk = lab_from_lin(lin(region(img, regs['light skin']['rect'])).mean(0))
    hue = np.degrees(np.arctan2(sk[2], sk[1])) % 360
    ch = np.hypot(sk[1], sk[2])
    greys = [lab_from_lin(lin(region(img, regs[n]['rect'])).mean(0))[0] for n in
             ['white 9.5 (.05 D)', 'neutral 8 (.23 D)', 'neutral 6.5 (.44 D)', 'neutral 5 (.70 D)', 'neutral 3.5 (1.05 D)', 'black 2 (1.5 D)']]
    note = []
    if np.any(np.diff(greys) >= 0):
        note.append('❌ 灰阶顺序错')
        flag('问题', f'风格 {sn}：灰块明暗顺序错')
    if not o.get('monochrome') and not (15 <= hue <= 85):
        note.append('⚠️ 肤色色相异常')
        flag('注意', f'风格 {sn}：浅肤色色相 {hue:.0f}°（正常约 30–70°）')
    if np.isnan(img).any() or img.std() < 0.02:
        note.append('❌ 画面异常')
        flag('问题', f'风格 {sn}：画面异常（全黑/全白/无内容）')
    ro = out_for('ramp', sn)
    rr = ramp_check(load(ro['file']), sn) if ro else dict(rev=0, cast=0)
    if rr['rev'] > 1.5:
        note.append('❌ 渐变不单调')
        flag('问题', f'风格 {sn}：灰阶渐变不单调（回落 {rr["rev"]:.1f} 级）')
    P(f'| {sn} | {g[1]:+.1f} {g[2]:+.1f} | {hue:.0f}° {ch:.0f} | {rr["rev"]:.2f} | {rr["cast"]:.1f} | {o.get("ms", 0):.0f} | {" ".join(note)} |')
P('')

# ------------------------------------------------------------ 6. 风格颜色细查
P('## 6. 风格颜色细查（和原片逐块比）\n')
P('说明：风格本来就会改变颜色（这是设计），这里只找“客观问题”：'
  '色相翻转（某个颜色被改成完全不同的颜色，> 45°）、鲜艳颜色被压成 0 或 255 失去层次、'
  '彩色渐变断层/跳变、高 ISO 时风格把噪点放大成彩色斑点。\n')
P('| 风格 | 色相变化最大的色块 | 色相变化° | 到顶/到底失去层次的色块 | 彩色渐变跳变 | ISO 6400 彩色噪点（原片 → 风格） | 说明 |\n|---|---|---|---|---|---|---|')
orig = load(out_for('chart_D65')['file'])
regs = {r['name']: r for r in truth['chart_D65']['regions']}
o_noise = out_for('chart_D65_iso6400')
noise_orig = None
def chroma_noise(img):
    vals = []
    for n in ['neutral 6.5 (.44 D)', 'neutral 5 (.70 D)', 'neutral 3.5 (1.05 D)']:
        lab = lab_from_lin(lin(region(img, truth['chart_D65_iso6400']['regions'][[r['name'] for r in truth['chart_D65_iso6400']['regions']].index(n)]['rect'])))
        vals.append(np.hypot(lab[:, 1].std(), lab[:, 2].std()))
    return float(np.mean(vals))
if o_noise:
    noise_orig = chroma_noise(load(o_noise['file']))
def strip_jumps(img):
    # 下半部分四条彩色渐变：相邻列之间颜色（Lab）跳变的最大值，只看中等亮度
    h = img.shape[0]
    worst = 0.0
    for i in range(4):
        y0 = h // 2 + i * (h // 8) + h // 32
        band = img[y0:y0 + h // 16]
        col = lab_from_lin(lin(band).mean(0))
        ok = (col[:, 0] > 15) & (col[:, 0] < 90)
        d = np.linalg.norm(np.diff(col, axis=0), axis=1)
        d = d[ok[1:] & ok[:-1]]
        if len(d):
            worst = max(worst, float(np.max(d)))
    return worst
for sn in style_names:
    if sn == '原片' or out_for('chart_D65', sn)['styleID'].endswith('original'):
        continue
    o = out_for('chart_D65', sn)
    img = load(o['file'])
    worst, wname = 0.0, ''
    lost = []
    for n, r in regs.items():
        if r.get('kind') != 'color':
            continue
        a = lab_from_lin(lin(region(orig, r['rect'])).mean(0))
        b = lab_from_lin(lin(region(img, r['rect'])).mean(0))
        if np.hypot(a[1], a[2]) > 15 and np.hypot(b[1], b[2]) > 15 and not o.get('monochrome'):
            dh = abs((np.degrees(np.arctan2(b[2], b[1])) - np.degrees(np.arctan2(a[2], a[1])) + 180) % 360 - 180)
            if dh > worst:
                worst, wname = dh, n
        px = region(img, r['rect']) * 255
        if ((px <= 0.5) | (px >= 254.5)).mean() > 0.5:
            lost.append(n)
    ro = out_for('ramp', sn)
    jump = strip_jumps(load(ro['file'])) if ro else 0
    jump_o = strip_jumps(load(out_for('ramp')['file']))
    no = out_for('chart_D65_iso6400', sn)
    nz = chroma_noise(load(no['file'])) if no else None
    note = []
    if worst > 45:
        note.append('⚠️ 色相翻转')
        flag('注意', f'风格 {sn}：{wname} 色相变了 {worst:.0f}°（检查是否设计如此）')
    if lost:
        note.append('⚠️ 颜色失去层次')
        flag('注意', f'风格 {sn}：{", ".join(lost)} 一半以上像素到顶/到底')
    if jump > max(6.0, 2.5 * jump_o):
        note.append('❌ 渐变跳变')
        flag('问题', f'风格 {sn}：彩色渐变有跳变（最大 {jump:.1f}，原片 {jump_o:.1f}）')
    if nz is not None and noise_orig and nz > 1.6 * noise_orig and nz > 3:
        note.append('⚠️ 放大彩色噪点')
        flag('注意', f'风格 {sn}：ISO 6400 彩色噪点 {nz:.1f}（原片 {noise_orig:.1f}）')
    nzs = f'{noise_orig:.1f} → {nz:.1f}' if nz is not None and noise_orig else '-'
    P(f'| {sn} | {wname} | {worst:.0f} | {", ".join(lost) or "无"} | {jump:.1f}（原片 {jump_o:.1f}） | {nzs} | {" ".join(note)} |')
P('')

# ------------------------------------------------------------ 7. 柔光 / 光晕
P('## 7. 柔光 / 光晕（同一风格：关掉 vs 默认）\n')
P('检查：离光源很远的平整区域应完全不变（能量守恒：不整体发灰、不整体偏红）；没有 NaN / 黑点；光源附近确实有光。\n')
P('| 场景 | 风格 | 远处平整区域变化（8 位） | 远处颜色变化 Δa* Δb* | 光源旁边变亮（8 位） | 说明 |\n|---|---|---|---|---|---|')
FAR = {'glow_night': [1350, 1050, 1520, 1140], 'glow_window': [20, 1050, 90, 1140]}
NEAR = {'glow_night': [790, 170, 830, 230], 'glow_window': [1310, 300, 1345, 400]}   # 中号路灯右侧 / 窗户右侧外面的墙
for scene in ['glow_night', 'glow_window']:
    for sn in style_names:
        on, off = out_for(scene, sn), out_for(scene + '_off', sn)
        if sn == '原片':
            on, off = out_for(scene + '_optics35', sn), out_for(scene, sn)
        if not on or not off:
            continue
        A, B = load(on['file']), load(off['file'])
        note = []
        if not np.isfinite(A).all() or A.std() < 1e-4:
            note.append('❌ 坏图')
            flag('问题', f'柔光：{scene} {sn} 输出异常')
        fa, fb = region(A, FAR[scene]), region(B, FAR[scene])
        dv = float(np.abs(fa.mean(0) - fb.mean(0)).max() * 255)
        la, lb = lab_from_lin(lin(fa).mean(0)), lab_from_lin(lin(fb).mean(0))
        dab = la[1:] - lb[1:]
        near = float((region(A, NEAR[scene]).mean() - region(B, NEAR[scene]).mean()) * 255)
        if dv > 3:
            note.append('❌ 远处也变了')
            flag('问题', f'柔光：{scene} {sn} 远离光源的区域变化 {dv:.1f}/255（应几乎不变）')
        if np.abs(dab).max() > 1.5:
            note.append('❌ 整体偏色')
            flag('问题', f'柔光：{scene} {sn} 远处偏色 Δa* {dab[0]:+.1f} Δb* {dab[1]:+.1f}')
        P(f'| {scene} | {sn} | {dv:.1f} | {dab[0]:+.1f} {dab[1]:+.1f} | {near:+.1f} | {" ".join(note)} |')
P('')

# ------------------------------------------------------------ 8. 真实相机文件
reals = [o for o in outs if o['scene'].startswith('real_')]
if reals:
    P('## 8. 真实相机文件（苹果解码器输出的高光数值）\n')
    P('传感器到顶的地方，三个通道应该都接近 1.0（白）。如果绿明显低于红和蓝，过曝处会发粉/发紫。\n')
    seen = set()
    for o in reals:
        if o['scene'] in seen:
            continue
        seen.add(o['scene'])
        st = o.get('decodedStats') or {}
        P(f"- {o['scene']}：解码后各通道最大值 {st.get('decodedMax')}；最亮 0.5% 像素的平均 RGB {st.get('top05Mean')}；"
          f"最大通道的第 99.5 百分位 {st.get('p99_5MaxChannel')}，中位 {st.get('p50MaxChannel')}；BaselineExposure {st.get('baselineExposure')}")
        top = st.get('top05Mean')
        if top and max(top) > 0 and (min(top[0], top[2]) - top[1]) / max(top) > 0.06:
            flag('问题', f"{o['scene']}：最亮处绿色比红、蓝低 {100 * (min(top[0], top[2]) - top[1]) / max(top):.0f}%（过曝发粉）")
        if top and max(top) < 0.93:
            flag('问题', f"{o['scene']}：传感器到顶处解码后只有 {max(top):.2f}（不到 1.0，App 会以为没过曝）")
    # 每张成片：有没有大块纯黑（渲染失败）、纯白（≥250）的面积和原片比
    P('\n| 文件 | 风格 | 纯黑块占比 | 纯白占比 | 平均亮度 |')
    P('|---|---|---|---|---|')
    white_of = {}
    for o in reals:
        a = np.asarray(Image.open(os.path.join(OUT, o['file'])).convert('RGB')).astype(np.int32)
        hh, ww = a.shape[0] // 16 * 16, a.shape[1] // 16 * 16
        blk = a[:hh, :ww].reshape(hh // 16, 16, ww // 16, 16, 3).max(axis=(1, 3, 4))
        black = float((blk == 0).mean())
        white = float((a.min(-1) >= 250).mean())
        white_of[(o['scene'], '原片' if o['styleID'].endswith('original') else o['style'])] = white
        P(f"| {o['scene']} | {o['style']} | {100 * black:.1f}% | {100 * white:.1f}% | {a.mean():.0f} |")
        if black > 0.005:
            flag('问题', f"{o['scene']} {o['style']}：出图有 {100 * black:.1f}% 是纯黑块（渲染失败）")
    for o in reals:
        if o['styleID'].endswith('original'):
            continue
        base = white_of.get((o['scene'], '原片'))
        w = white_of[(o['scene'], o['style'])]
        if base is not None and w - base > 0.08:
            flag('问题', f"{o['scene']} {o['style']}：纯白面积 {100 * w:.0f}%，原片只有 {100 * base:.0f}%（高光丢层次）")
    P('')

    P('同一份公开 RAW 的冲洗对照。normal 与 spot 为旧版路径，hardware 为本分支现场路径。三者共用原始曝光。')
    for scene in sorted(set(o['scene'] for o in reals)):
        for mode in ['normal', 'spot', 'hardware']:
            path = os.path.join(OUT, f'{scene}__live_{mode}.png')
            if os.path.isfile(path):
                im = np.asarray(Image.open(path).convert('RGB'))
                P(f"现场测光 {scene} {mode} 平均 RGB 码值 {im.mean():.1f}，纯黑像素 {(im.max(-1)==0).mean():.2%}，纯白像素 {(im.min(-1)>=250).mean():.2%}")

P('## 基准冲洗与现场曝光路径（相同合成 DNG）\n')
P('原始 ISO、快门和亮度数据相同。以下差异来自冲洗，现场 AE 和取景响应由真机验证。\n')
P('| 场景 | 中位亮度 ΔEV | 近白像素 基准 → 现场 | 近黑像素 基准 → 现场 |')
P('|---|---:|---:|---:|')
hardware_pairs = []
for scene in truth:
    standard = out_for(scene)
    hardware_name = f'{scene}__hardware_original.png'
    if standard is None or not os.path.isfile(os.path.join(OUT, hardware_name)):
        continue
    hardware_rgb = np.asarray(Image.open(os.path.join(OUT, hardware_name)).convert('RGB'), dtype=np.float32) / 255
    with Image.open(os.path.join(OUT, standard['file'])) as src:
        size = (hardware_rgb.shape[1], hardware_rgb.shape[0])
        standard_rgb = np.asarray(src.convert('RGB').resize(size, Image.Resampling.BOX), dtype=np.float32) / 255
    base_luma = lin(standard_rgb) @ M[1]
    live_luma = lin(hardware_rgb) @ M[1]
    base_mid, live_mid = np.median(base_luma), np.median(live_luma)
    delta_label = f'{np.log2(live_mid / base_mid):+.2f}' if min(base_mid, live_mid) > 0 else '—'
    base_white, live_white = [(a.min(axis=-1) >= 250 / 255).mean() for a in (standard_rgb, hardware_rgb)]
    base_black, live_black = [(a.max(axis=-1) <= 5 / 255).mean() for a in (standard_rgb, hardware_rgb)]
    P(f'| {scene} | {delta_label} | {base_white:.1%} → {live_white:.1%} | {base_black:.1%} → {live_black:.1%} |')
    hardware_pairs.append((scene, standard['file'], hardware_name))
P('')

# ------------------------------------------------------------ 拼图
def sheet(files, labels, path, cols=5, w=384):
    ims = [Image.open(os.path.join(OUT, f)).convert('RGB') for f in files]
    th = [im.resize((w, int(im.height * w / im.width))) for im in ims]
    h = max(t.height for t in th) + 22
    rows = (len(th) + cols - 1) // cols
    can = Image.new('RGB', (cols * w, rows * h), 'white')
    from PIL import ImageDraw, ImageFont
    font = None
    for fp in ['/System/Library/Fonts/PingFang.ttc', '/System/Library/Fonts/STHeiti Light.ttc',
               '/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc']:
        if os.path.exists(fp):
            font = ImageFont.truetype(fp, 16)
            break
    d = ImageDraw.Draw(can)
    for i, (t, lab) in enumerate(zip(th, labels)):
        x, y = (i % cols) * w, (i // cols) * h
        can.paste(t, (x, y + 22))
        d.text((x + 4, y + 2), lab, fill='black', font=font)
    can.save(os.path.join(OUT, path), quality=82)


sheet([out_for('chart_D65', s)['file'] for s in style_names], style_names, 'sheet_styles_chart.jpg')
sheet([out_for('ramp', s)['file'] for s in style_names if out_for('ramp', s)], style_names, 'sheet_styles_ramp.jpg')
sheet([out_for('room_lit', s)['file'] for s in style_names if out_for('room_lit', s)], style_names, 'sheet_styles_room.jpg')
sheet([out_for('chart_D65_iso6400', s)['file'] for s in style_names if out_for('chart_D65_iso6400', s)], style_names, 'sheet_styles_iso6400.jpg')
scs = [s for s in ['chart_D65', 'chart_D65_iso800', 'chart_D65_iso3200', 'chart_D65_iso6400', 'chart_D65_iso12800',
                   'chart_D65_iso12800_under2', 'chart_A', 'chart_K3500', 'room_lit', 'room_evening', 'room_dark',
                   'black_fabric', 'snow', 'snow_sunny', 'night', 'ramp'] if out_for(s)]
sheet([out_for(s)['file'] for s in scs], scs, 'sheet_scenes_original.jpg')
if hardware_pairs:
    files = [file for _, standard, hardware in hardware_pairs for file in (standard, hardware)]
    labels = [label for scene, _, _ in hardware_pairs for label in (f'{scene} reference', f'{scene} hardware')]
    sheet(files, labels, 'sheet_hardware_synthetic.jpg', cols=4, w=350)
if reals:
    for scene in sorted(set(o['scene'] for o in reals)):
        files = [scene + '__' + suffix + '.png' for suffix in ['original', 'live_normal', 'live_spot', 'live_hardware']]
        if all(os.path.isfile(os.path.join(OUT, f)) for f in files):
            sheet(files, ['Standard RAW', 'Legacy continuous AE', 'Legacy spot AE', 'Hardware exposure'], 'sheet_meter_' + scene + '.jpg', cols=2, w=440)
    sheet([o['file'] for o in reals], [o['scene'] + ' ' + o['style'] for o in reals], 'sheet_real.jpg', cols=3, w=520)
    # 局部放大（房子、红车和下半片天空），看颜色细节：按相对位置裁切，原尺寸和半尺寸的成片裁到同一块
    crops = []
    for o in reals:
        im = Image.open(os.path.join(OUT, o['file'])).convert('RGB')
        W, H = im.size
        c = im.crop((int(0.30 * W), int(0.20 * H), int(1.00 * W), int(0.66 * H)))
        name = 'crop_' + o['file']
        c.save(os.path.join(OUT, name))
        crops.append(name)
    sheet(crops, [o['style'] for o in reals], 'sheet_real_detail.jpg', cols=3, w=520)
for scene in ['glow_night', 'glow_window']:
    files, labels = [], []
    for sn in ['原片', 'Portra 400', 'Portra 800', 'Ektar 100', 'Pro 400H', 'Superia 400', 'Velvia 50', 'Kodachrome 64', 'Tri-X 400']:
        if sn == '原片':
            on, off = out_for(scene + '_optics35'), out_for(scene)
        else:
            on, off = out_for(scene, sn), out_for(scene + '_off', sn)
        if on and off:
            files += [off['file'], on['file']]
            labels += [f'{sn} 关', f'{sn} 开（原片演示 35%）' if sn == '原片' else f'{sn} 开（默认）']
    if files:
        sheet(files, labels, f'sheet_{scene}.jpg', cols=4, w=480)

head = ['# 成像测试报告\n', f'Metal 内核加载：{"正常" if meta.get("kernels") else "失败"}；RAW 解码器：{meta.get("decoder")}；'
        f'风格加载问题：{meta.get("styleProblems") or "无"}\n', '## 结论\n']
if flags:
    for lv, t in flags:
        head.append(f'- **{lv}**：{t}')
else:
    head.append('- 全部检查通过')
head.append('')
open(os.path.join(OUT, 'report.md'), 'w').write('\n'.join(head + report))
json.dump(flags, open(os.path.join(OUT, 'flags.json'), 'w'), ensure_ascii=False, indent=1)
print('\n'.join(head))
