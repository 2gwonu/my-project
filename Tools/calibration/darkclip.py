# 暗场景里高光截断时的测光（AutoExposure.darkClipMix / darkClipRange 的依据）
# 高光已截断时，旧做法以中间调为准、不保护高光；'new' = 到顶的像素按到顶值算进去，用没截断时同一个公式。
# 用法：FIVEK_DIR=... python3 darkclip.py
import numpy as np, sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from opt2 import *
rows = table()
FINAL = dict(a=-0.5, b=0.14, lo=-2.4, hi=1.5, up=0.3, small=0.8, large=2.5, mix=0.8, ft=0.12, floor=0.4, cap=3.5)
def extra(r):
    s = r['s']
    if 'lum_all' in s: return
    # 用 sub（随机 6000 像素）近似不行，需要全部亮度：从 un + 到顶像素重建
    nclip = s['n'] - len(s['un'])
    s['lum_all'] = np.sort(np.concatenate([s['un'], np.full(nclip, 0.97)]))   # 到顶像素按到顶值（下限）
    l = s['lum_all']; p995 = l[int(round(0.995 * (len(l) - 1)))]
    s['evHi_all'] = 8.0
    for e in np.arange(-4, 8, 1 / 32):
        if TC(C, 2 ** e).d(p995 * 2 ** e) >= lin(0.90): s['evHi_all'] = e; break
def ae_v(r, variant, a, b, lo, hi, up, small, large, mix, ft, floor, cap):
    s = r['s']; extra(r)
    off = float(np.clip(a + b * r['Lmed'], lo, hi))
    evMid = np.log2(0.18 / s['med']) + off; g = 2 ** evMid
    sHi = sHi_ratio(evMid) / g
    if variant == 'new':
        l = s['lum_all']; frac = (len(l) - np.searchsorted(l, sHi)) / s['n']; lb = ss(0.03, 0.20, frac)
        evH = min(max(s['evHi_all'], evMid - (small + (large - small) * lb)), evMid + up)
    else:
        frac = (len(s['un']) - np.searchsorted(s['un'], sHi)) / s['n']; lb = ss(0.03, 0.20, frac)
        if s['isClip']: evH = min(max(s['evHi'], evMid - large * lb), evMid)
        else: evH = min(max(s['evHi'], evMid - (small + (large - small) * lb)), evMid + up)
    c = np.minimum(s['cy'], s['med'] * 2 ** cap); o = np.minimum(s['oy'], s['med'] * 2 ** cap)
    cw = 0.6 * c.mean() + 0.4 * o.mean() if len(c) and len(o) else s['med']
    evF = np.log2(ft / cw) + off; meter = evMid - mix * max(evMid - evF, 0)
    ev = max(min(meter, evH), min(evH, evMid) - floor)
    return float(np.clip(ev, -3, 6))
clipped = np.array([r['s']['isClip'] for r in rows])
for v in ['old', 'new']:
    e = np.array([np.log2(key_at(r['s'], ae_v(r, v, **FINAL)) / r['t']) for r in rows])
    print(f"{v}: 全部 {len(rows)} 张 平均误差 {np.mean(abs(e)):.3f} 偏差 {e.mean():+.3f} >1档 {np.mean(abs(e)>1)*100:.0f}%  |"
          f" 有截断的 {clipped.sum()} 张 误差 {np.mean(abs(e[clipped])):.3f} 偏差 {e[clipped].mean():+.3f}")
L = np.array([r['Lmed'] for r in rows])
cf = np.array([1 - len(r['s']['un']) / r['s']['n'] for r in rows])
eo = np.array([np.log2(key_at(r['s'], ae_v(r, 'old', **FINAL)) / r['t']) for r in rows])
en = np.array([np.log2(key_at(r['s'], ae_v(r, 'new', **FINAL)) / r['t']) for r in rows])
for lo_, hi_ in [(-99, 2), (2, 5), (5, 8), (8, 11), (11, 99)]:
    m = clipped & (L >= lo_) & (L < hi_)
    if m.sum(): print(f'绝对亮度 {lo_}~{hi_} 有截断 {m.sum():3d} 张: 旧 误差 {np.mean(abs(eo[m])):.2f} 偏差 {eo[m].mean():+.2f} | 新 误差 {np.mean(abs(en[m])):.2f} 偏差 {en[m].mean():+.2f}')
m = clipped & (L < 5)
for i in np.nonzero(m)[0]:
    print(f"  {rows[i]['name'][:30]:30s} Lmed {L[i]:+.1f} 截断 {cf[i]*100:.1f}% 旧 {eo[i]:+.2f} 新 {en[i]:+.2f}")
print('---- 按场景亮度混合（暗场景里截断时也保护高光）')
for L1, L2 in [(0, 3), (1, 4), (2, 5), (3, 6), (4, 8)]:
    for w0 in [0.5, 0.75, 1.0]:
        w = w0 * (1 - ss(L1, L2, L)) * clipped
        e = (1 - w) * eo + w * en          # 曝光在 log 域线性混合，误差近似线性
        ee = np.array([np.log2(key_at(r['s'], (1 - wi) * ae_v(r, 'old', **FINAL) + wi * ae_v(r, 'new', **FINAL)) / r['t'])
                       for r, wi in zip(rows, w)])
        d = clipped & (L < 2)
        print(f'L {L1}~{L2} w0 {w0}: 全部 误差 {np.mean(abs(ee)):.4f} 偏差 {ee.mean():+.3f} >1档 {np.mean(abs(ee)>1)*100:.1f}% | 暗场景有截断 误差 {np.mean(abs(ee[d])):.3f} 偏差 {ee[d].mean():+.2f}')
print('---- 5 折交叉验证（候选参数在训练的 4 折里选，在没见过的 1 折上算误差）')
cands = [(0, 0, 0.0)] + [(L1, L2, w0) for L1, L2 in [(0, 3), (1, 4), (2, 5), (3, 6), (4, 8)] for w0 in [0.5, 0.75, 1.0]]
EA = []
evo = np.array([ae_v(r, 'old', **FINAL) for r in rows]); evn = np.array([ae_v(r, 'new', **FINAL) for r in rows])
for L1, L2, w0 in cands:
    w = w0 * (1 - ss(L1, L2, L)) * clipped if w0 > 0 else np.zeros(len(rows))
    EA.append(np.array([np.log2(key_at(r['s'], (1 - wi) * a + wi * b) / r['t']) for r, wi, a, b in zip(rows, w, evo, evn)]))
rs = np.random.default_rng(7); idx = rs.permutation(len(rows)); folds = np.array_split(idx, 5); cv = []; cv0 = []
for k in range(5):
    te = folds[k]; tr = np.setdiff1d(idx, te)
    best = min(range(len(cands)), key=lambda i: np.mean(abs(EA[i][tr])))
    cv.append(np.mean(abs(EA[best][te]))); cv0.append(np.mean(abs(EA[0][te])))
    print(f'  第 {k+1} 折 选 {cands[best]}  没见过的照片误差 {cv[-1]:.3f}（不改 {cv0[-1]:.3f}）')
print(f'交叉验证平均误差 {np.mean(cv):.4f}，不改 {np.mean(cv0):.4f}')
