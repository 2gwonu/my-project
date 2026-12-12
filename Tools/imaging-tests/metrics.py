"""成像测试的客观指标：从 App 冲洗出的 PNG 算出一组数字，写成 metrics.json，供 compare.py 和上一版比较。

用法：python3 metrics.py DNG文件夹 输出文件夹
（DNG 文件夹里有 truth.json；输出文件夹里有 outputs.json 和测试冲洗出的 PNG）

每个指标都是“越小越好”（direction = lower），带一个允许的波动（tol）：
比上一版差超过 tol 就算退步。tol 按每项测量本身的重复误差定（同一版代码重跑，数值的起伏）。

指标一览（括号里是依据）：
 1. 色卡色差：ColorChecker 24 色，按亮度对齐后的 CIEDE2000 平均 / 最大（CIE 15:2004；Sharma 2005）
 2. 中性灰轴偏色：6 个灰块和答案的 a*b* 差（最大）；灰阶渐变里的最大偏色
 3. 等色相渐变：同一物体颜色从暗到过曝，Oklab 色相最大漂移（°），以及过曝前后的假色
 4. 肤色：浅肤色 / 深肤色色块的 C*ab、hab，与已发表的偏好肤色中心的距离（只记录，不算退步——原片追求准确，风格是设计）
 5. 色带：天空和灰色大面积平滑渐变，8 位输出的“局部平均”偏离平滑曲线的程度（8 位码值）
 6. 噪点形态：ISO 6400 灰块亮度噪点的功率谱，低频（长边 1/16 周期以下）占比——成团的斑块是低频；彩色噪点
 7. 颗粒：带颗粒成片的颗粒强度、低频占比、颗粒带颜色的程度
 8. 到顶 / 到底：每个场景成片里任一通道 ≥ 255 的像素比例、三个通道都 ≤ 0 的像素比例（%）
"""
import json, os, sys
import numpy as np
from PIL import Image

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from colorlib import lin, lab_from_lin, oklab_from_lin, hue_deg, hue_diff, de2000, M, SKIN_PREF_D65  # noqa: E402

DNG_DIR, OUT = sys.argv[1], sys.argv[2]
truth = {t['file'][:-4]: t for t in json.load(open(os.path.join(DNG_DIR, 'truth.json')))}
meta = json.load(open(os.path.join(OUT, 'outputs.json')))
outs = meta['outputs']

metrics = {}


def put(key, value, label, tol, direction='lower', gate=True):
    if value is None or not np.isfinite(value):
        return
    metrics[key] = dict(value=round(float(value), 4), label=label, tol=tol, direction=direction, gate=gate)


def load8(f):
    return np.asarray(Image.open(os.path.join(OUT, f)).convert('RGB')).astype(float)


def out_for(scene, style=None, original=False):
    for o in outs:
        if o['scene'] != scene:
            continue
        if original and o['styleID'].endswith('original'):
            return o
        if style is not None and o['style'] == style:
            return o
    return None


def is_orig(o):
    return o['styleID'].endswith('original')


def region(img, rect):
    x0, y0, x1, y1 = rect
    return img[y0:y1, x0:x1]


styles = sorted({o['style'] for o in outs if o['scene'] == 'chart_D65' and not is_orig(o) and not o['styleID'].endswith('.old')})
mono = {o['style'] for o in outs if o.get('monochrome')}

# ------------------------------------------------ 1. 色卡色差 + 2. 灰轴（原片）
def chart_de(scene, o):
    img = lin(load8(o['file']) / 255)
    des, dab, per = [], [], {}
    for r in truth[scene]['regions']:
        m = region(img, r['rect']).reshape(-1, 3).mean(0)
        ref = np.array(r['srgb_lin_d65'])
        refm = ref * ((m @ M[1]) / max(ref @ M[1], 1e-9))
        lm, lr = lab_from_lin(m), lab_from_lin(refm)
        des.append(float(de2000(lr, lm)))
        per[r.get('name', str(len(per)))] = dict(de=round(des[-1], 2), lab=[round(float(v), 1) for v in lm],
                                                 ref=[round(float(v), 1) for v in lr])
        if r.get('kind') == 'neutral':
            dab.append(float(np.abs(lm[1:] - lr[1:]).max()))
    return des, dab, per


chart_detail = {}
for scene, tag in [('chart_D65', 'D65'), ('chart_A', 'A'), ('chart_K3500', 'K3500')]:
    o = out_for(scene, original=True)
    if not o:
        continue
    des, dab, per = chart_de(scene, o)
    chart_detail[tag] = per
    old = next((x for x in outs if x['scene'] == scene and x['styleID'].endswith('original.old')), None)
    if old:                                               # 对照（改之前的高光处理），只记明细
        chart_detail[tag + ' 改之前'] = chart_de(scene, old)[2]
    put(f'de00_mean_{tag}', np.mean(des), f'色卡平均色差 ΔE00（{tag} 光）', 0.10)
    put(f'de00_max_{tag}', np.max(des), f'色卡最大色差 ΔE00（{tag} 光）', 0.30)
    put(f'grey_cast_{tag}', max(dab), f'灰块偏色（和答案的 a*b* 差，{tag} 光）', 0.30)


# ------------------------------------------------ 灰阶渐变（原片 + 各风格）
def ramp_stats(img8):
    top = img8[: img8.shape[0] // 2] / 255
    col = lin(top).mean(0)
    lab = lab_from_lin(col)
    enc = top.mean(0)[:, 1] * 255
    rev = float(np.max(np.maximum.accumulate(enc) - enc))
    vis = lab[:, 0] > 5
    cast = float(np.abs(lab[vis, 1:]).max()) if vis.any() else 0.0
    return rev, cast


for o in [x for x in outs if x['scene'] == 'ramp']:
    rev, cast = ramp_stats(load8(o['file']))
    name = '原片' if is_orig(o) else o['style']
    put(f'ramp_reversal[{name}]', rev, f'灰阶渐变亮度回落（8 位级）·{name}', 0.30)
    if is_orig(o):
        put('ramp_grey_cast', cast, '灰阶渐变最大偏色（a*b*）·原片', 0.30)


# ------------------------------------------------ 3. 等色相渐变
def hue_ramp_stats(img8, regions, original):
    """返回（Oklab 色相最大漂移°，CIELAB 色相最大漂移°，近白处假色），以及每条的明细"""
    worst_ok, worst_lab, worst_false = 0.0, 0.0, 0.0
    detail = {}
    for r in regions:
        band = lin(region(img8 / 255, r['rect']))
        col = band.mean(0)                                 # 每列平均（线性）
        lab = lab_from_lin(col)
        ok = oklab_from_lin(col)
        C = np.hypot(lab[:, 1], lab[:, 2])
        Cok = np.hypot(ok[:, 1], ok[:, 2])
        h_lab = hue_deg(lab[:, 1], lab[:, 2])
        h_ok = hue_deg(ok[:, 1], ok[:, 2])
        if original:
            ref = np.array(r['srgb_lin_d65'])
            rl, ro = lab_from_lin(ref), oklab_from_lin(ref)
            href_lab, href_ok = hue_deg(rl[1], rl[2]), hue_deg(ro[1], ro[2])
            cref = float(np.hypot(rl[1], rl[2]))
        else:
            mid = int(np.argmin(np.abs(lab[:, 0] - 50)))   # 风格本来就会改颜色：以它自己在中间亮度的色相为准
            href_lab, href_ok, cref = h_lab[mid], h_ok[mid], float(C[mid])
        # 看得出颜色的部分：L* 15–98、彩度至少是本色的 1/4（也至少 6），近白处颜色本来就该淡掉
        sel = (lab[:, 0] > 15) & (lab[:, 0] < 98) & (C > max(6.0, 0.25 * cref))
        d_ok = float(np.abs(hue_diff(h_ok[sel], href_ok)).max()) if sel.any() else 0.0
        d_lab = float(np.abs(hue_diff(h_lab[sel], href_lab)).max()) if sel.any() else 0.0
        # 近白处假色：L* > 85 且还有明显颜色（C* > 6）的地方，色相偏离本色 > 25° 的最大彩度
        near = (lab[:, 0] > 85) & (C > 6) & (np.abs(hue_diff(h_lab, href_lab)) > 25)
        false_c = float(C[near].max()) if near.any() else 0.0
        # 每隔约 1/2 档取一个点（曝光档位、L*、C*、Oklab 色相偏差），查问题出在哪一段用
        st = r.get('stops', [-10, 2])
        stops = np.linspace(st[0], st[1], len(col))      # 渐变从左到右按档位线性排列
        pick = [int(np.argmin(np.abs(stops - t))) for t in np.arange(st[0], st[1] + 0.01, 0.5)]
        curve = [[round(float(stops[i]), 2), round(float(lab[i, 0]), 1),
                  round(float(C[i]), 1), round(float(hue_diff(h_ok[i], href_ok)), 1)] for i in pick]
        detail[r['name']] = dict(oklab_hue_drift=round(d_ok, 1), lab_hue_drift=round(d_lab, 1),
                                 false_chroma=round(false_c, 1), ref_hue_lab=round(float(href_lab), 1),
                                 curve_stop_L_C_dh=curve)
        worst_ok, worst_lab, worst_false = max(worst_ok, d_ok), max(worst_lab, d_lab), max(worst_false, false_c)
    return worst_ok, worst_lab, worst_false, detail


hue_detail = {}
if 'hue_ramps' in truth:
    regs = truth['hue_ramps']['regions']
    for o in [x for x in outs if x['scene'] == 'hue_ramps']:
        if o.get('monochrome'):
            continue
        ctrl = o['styleID'].endswith('original.old')       # 改之前（对照）：同样按真值比较，只记录不判定
        name = '原片' if is_orig(o) else o['style']
        d_ok, d_lab, fc, detail = hue_ramp_stats(load8(o['file']), regs, is_orig(o) or ctrl)
        hue_detail[name] = detail
        put(f'hue_drift_oklab[{name}]', d_ok, f'等色相渐变 Oklab 色相最大漂移（°）·{name}', 2.0, gate=not ctrl)
        put(f'hue_drift_lab[{name}]', d_lab, f'等色相渐变 CIELAB 色相最大漂移（°，参考）·{name}', 2.0, gate=False)
        put(f'false_color_near_white[{name}]', fc, f'过曝附近假色（彩度）·{name}', 1.0, gate=not ctrl)

# ------------------------------------------------ 4. 肤色（只记录）
skin = {}
for o in [x for x in outs if x['scene'] == 'chart_D65' and not x.get('monochrome')]:
    img = lin(load8(o['file']) / 255)
    name = '原片' if is_orig(o) else o['style']
    row = {}
    for r in truth['chart_D65']['regions']:
        if r['name'] in ('light skin', 'dark skin'):
            lab = lab_from_lin(region(img, r['rect']).reshape(-1, 3).mean(0))
            C, h = float(np.hypot(lab[1], lab[2])), float(hue_deg(lab[1], lab[2]))
            row[r['name']] = dict(L=round(float(lab[0]), 1), C=round(C, 1), h=round(h, 1))
    if 'light skin' in row:
        s = row['light skin']
        dh = float(hue_diff(s['h'], SKIN_PREF_D65['h']))
        row['pref_dist'] = round(float(np.hypot(s['C'] - SKIN_PREF_D65['C'], np.radians(dh) * SKIN_PREF_D65['C'])), 2)
        put(f'skin_hue_offset[{name}]', abs(dh), f'浅肤色色相离偏好中心（46.5°）多少度·{name}', 2.0, gate=False)
    skin[name] = row


# ------------------------------------------------ 5. 色带
def banding(img8, rect, axis):
    reg = region(img8, rect)
    prof = reg.mean(axis=1 if axis == 'y' else 0)          # 沿渐变方向的“局部平均”（8 位码值，三个通道）
    t = np.linspace(-1, 1, prof.shape[0])
    worst = 0.0
    for c in range(3):
        coef = np.polynomial.chebyshev.chebfit(t, prof[:, c], 8)
        res = prof[:, c] - np.polynomial.chebyshev.chebval(t, coef)
        worst = max(worst, float(np.sqrt(np.mean(res ** 2))))
    return worst


if 'sky_gradient' in truth:
    regs = {r['name']: r for r in truth['sky_gradient']['regions']}
    for o in [x for x in outs if x['scene'] == 'sky_gradient']:
        name = '原片' if is_orig(o) else o['style']
        img8 = load8(o['file'])
        b = max(banding(img8, regs['sky']['rect'], 'y'), banding(img8, regs['grey']['rect'], 'x'))
        put(f'banding[{name}]', b, f'渐变色带（局部平均偏离平滑曲线，8 位码值 RMS）·{name}', 0.10,
            gate=not o['styleID'].endswith('original.old'))


# ------------------------------------------------ 6. 噪点形态 + 7. 颗粒
def noise_shape(img8, rect, n=96):
    x0, y0, x1, y1 = rect
    cx, cy = (x0 + x1) // 2, (y0 + y1) // 2
    patch = lin(img8[cy - n // 2: cy + n // 2, cx - n // 2: cx + n // 2] / 255)
    lab = lab_from_lin(patch)
    L = lab[..., 0] - lab[..., 0].mean()
    P = np.abs(np.fft.fft2(L)) ** 2
    fy, fx = np.meshgrid(np.fft.fftfreq(n), np.fft.fftfreq(n), indexing='ij')
    f = np.hypot(fx, fy)
    nz = f > 0
    low = float(P[nz & (f < 1 / 16)].sum() / max(P[nz].sum(), 1e-12))
    return dict(L_sd=float(L.std()), low_share=low,
                chroma_sd=float(np.hypot(lab[..., 1].std(), lab[..., 2].std())))


grey_names = ['neutral 6.5 (.44 D)', 'neutral 5 (.70 D)']
for scene in ['chart_D65_iso3200', 'chart_D65_iso6400', 'chart_D65_iso12800']:
    o = out_for(scene, original=True)
    if not o:
        continue
    img8 = load8(o['file'])
    regs = {r['name']: r for r in truth[scene]['regions']}
    ns = [noise_shape(img8, regs[g]['rect']) for g in grey_names]
    iso = scene.split('iso')[1]
    put(f'noise_lowfreq_iso{iso}', np.mean([x['low_share'] for x in ns]), f'亮度噪点低频占比（成团斑块）ISO {iso}', 0.03)
    put(f'chroma_noise_iso{iso}', np.mean([x['chroma_sd'] for x in ns]), f'彩色噪点（a*b* 起伏）ISO {iso}', 0.30)
    put(f'luma_noise_iso{iso}', np.mean([x['L_sd'] for x in ns]), f'亮度噪点（L* 起伏，参考）ISO {iso}', 0.30, gate=False)

grain = {}
regs = {r['name']: r for r in truth['chart_D65']['regions']}
for o in [x for x in outs if x['scene'] == 'chart_D65_grain']:
    base = out_for('chart_D65', o['style'])
    if not base:
        continue
    g = noise_shape(load8(o['file']), regs['neutral 5 (.70 D)']['rect'])
    b = noise_shape(load8(base['file']), regs['neutral 5 (.70 D)']['rect'])
    rms = float(np.sqrt(max(g['L_sd'] ** 2 - b['L_sd'] ** 2, 0)))
    grain[o['style']] = dict(grain_rms_L=round(rms, 2), low_share=round(g['low_share'], 3),
                             chroma_sd=round(g['chroma_sd'], 2), base_chroma_sd=round(b['chroma_sd'], 2))
    put(f'grain_chroma[{o["style"]}]', g['chroma_sd'] - b['chroma_sd'], f'颗粒带出的彩色起伏（应≈0）·{o["style"]}', 0.30)
    put(f'grain_lowfreq[{o["style"]}]', g['low_share'], f'颗粒低频占比（成团）·{o["style"]}', 0.05)

# ------------------------------------------------ 8. 到顶 / 到底
clip = {}
for o in outs:
    if not is_orig(o) and not o['scene'].startswith('real_'):
        continue
    if o['scene'] in ('ramp', 'hue_ramps') or o['scene'].startswith('chart'):
        continue                                          # 渐变、色卡本来就设计成会过曝/很暗
    a = load8(o['file'])
    hi = float((a.max(-1) >= 254.5).mean() * 100)
    lo = float((a.max(-1) <= 0.5).mean() * 100)
    name = o['scene'] + ('' if is_orig(o) else '·' + o['style'])
    clip[name] = dict(clipped_pct=round(hi, 3), crushed_pct=round(lo, 3))
    ref = '对照' in name   # 试验用的对照图只列出、不参与判定（以后删掉也不算缺失）
    if o['scene'].startswith('real_'):
        # 单通道到顶和大片接近白色是不同现象，后者与 analyze.py 的阈值一致。
        near_white = float((a.min(-1) >= 250).mean() * 100)
        clip[name]['near_white_pct'] = round(near_white, 3)
        put(f'near_white_pct[{name}]', near_white, f'三通道均 ≥250 的面积 %·{name}', 0.30, gate=not ref)
    put(f'clip_pct[{name}]', hi, f'到顶像素 %·{name}', 0.30, gate=not ref)
    put(f'crush_pct[{name}]', lo, f'到底像素 %·{name}', 0.30, gate=not ref)

# ------------------------------------------------ 9. 同一场景、不同拍摄曝光：冲出来的亮度要稳定（暗室拍屏幕）
pair = [out_for('screen_dark', original=True), out_for('screen_dark_over', original=True)]
if all(pair) and 'screen_dark' in truth:
    regs = {r['name']: r for r in truth['screen_dark']['regions']}
    Ls = {}
    for o in pair:
        img = lin(load8(o['file']) / 255)
        Ls[o['scene']] = {k: float(lab_from_lin(region(img, regs[k]['rect']).reshape(-1, 3).mean(0))[0])
                          for k in ('screen black', 'game grey')}
    for k in ('screen black', 'game grey'):
        d = abs(Ls['screen_dark'][k] - Ls['screen_dark_over'][k])
        put(f'exposure_jump[{k}]', d, f'同一场景两种拍摄曝光的亮度差 L*（暗室拍屏幕·{k}）', 3.0)
    olds = [next((x for x in outs if x['scene'] == sc and x['styleID'].endswith('original.old')), None)
            for sc in ('screen_dark', 'screen_dark_over')]
    if all(olds):                                         # 对照：改之前的自动亮度
        Lo = []
        for o in olds:
            img = lin(load8(o['file']) / 255)
            Lo.append({k: float(lab_from_lin(region(img, regs[k]['rect']).reshape(-1, 3).mean(0))[0])
                       for k in ('screen black', 'game grey')})
        for k in ('screen black', 'game grey'):
            put(f'exposure_jump_old[{k}]', abs(Lo[0][k] - Lo[1][k]),
                f'同一场景两种拍摄曝光的亮度差 L*（暗室拍屏幕·{k}·改之前（对照））', 3.0, gate=False)
        Ls['改之前'] = Lo
    clip['screen_dark_pair'] = Ls

decoded = {}
for suf in ['', '_m1', '_m2']:                             # 苹果解码器的原始输出（诊断用，不算指标）：解码少曝 0 / 1 / 2 档
    dp = os.path.join(OUT, f'decoded_hue_ramps{suf}.json')
    if os.path.exists(dp):
        decoded['ev' + (suf.replace('_m', '-') or '0')] = json.load(open(dp))
real_decoded = {o['scene']: o['decodedStats'] for o in outs
                if o['scene'].startswith('real_') and o.get('decodedStats')}   # 真实样片解码器原始输出的统计（诊断用）
json.dump(dict(metrics=metrics, details=dict(hue_ramps=hue_detail, skin=skin, grain=grain, clip=clip,
                                             decoded_hue_ramps=decoded, real_decoded=real_decoded,
                                             chart=chart_detail)),
          open(os.path.join(OUT, 'metrics.json'), 'w'), ensure_ascii=False, indent=1, sort_keys=True)
print(f'metrics.json：{len(metrics)} 项指标')
