"""生成测试场景用的材料颜色表 materials.json（只需在开发机上跑一次，结果已提交）。

数据来源（专业、公开）：
- 色卡反射光谱：BabelColor 对 X-Rite ColorChecker 24 色实测的平均光谱（colour-science 内置）。
- 光源：CIE D65（日光）、CIE A（钨丝灯 2856 K）、3500 K 黑体（暖色室内灯）。
- 观察者：CIE 1931 2°。
每种材料在每种光源下的 XYZ（完美白 Y = 1），以及“正确答案”：
  完全白平衡到 D65 后的 sRGB 线性值（Bradford 色适应）。
"""
import json, numpy as np, colour

shape = colour.SpectralShape(380, 730, 10)
cmfs = colour.MSDS_CMFS['CIE 1931 2 Degree Standard Observer'].copy().align(shape)
ills = {
    'D65': colour.SDS_ILLUMINANTS['D65'].copy().align(shape),
    'A': colour.SDS_ILLUMINANTS['A'].copy().align(shape),
    'K3500': colour.sd_blackbody(3500, shape),
}
cc = colour.SDS_COLOURCHECKERS['BabelColor Average']
names = list(cc.keys())
refl = {n: cc[n].copy().align(shape).values for n in names}
wl = shape.wavelengths
flat = lambda r: np.full(len(wl), r)
# 额外材料
refl['white wall'] = flat(0.85)                       # 白色乳胶漆墙约 85%
refl['grey 18'] = flat(0.18)
refl['black fabric'] = flat(0.03)                     # 黑布约 3%
refl['snow'] = flat(0.90)
refl['cream cabinet'] = 0.82 * refl['white wall'] / 0.85 * 0.8 + 0.2 * refl['yellow']   # 奶油色柜门
refl['wood floor'] = 0.6 * refl['dark skin'] + 0.4 * refl['orange'] * 0.5
out = {'names': list(refl.keys()), 'illuminants': {}}
xyz_d65 = colour.CCS_ILLUMINANTS['CIE 1931 2 Degree Standard Observer']['D65']
for iname, sd in ills.items():
    E = sd.values
    k = 1.0 / np.sum(E * cmfs.values[:, 1])
    wXYZ = k * np.sum(E[:, None] * cmfs.values, 0)                  # 完美白，Y = 1
    mats = {}
    for n, r in refl.items():
        XYZ = k * np.sum((E * r)[:, None] * cmfs.values, 0)
        # 正确答案：Bradford 适应到 D65，再转线性 sRGB
        XYZa = colour.adaptation.chromatic_adaptation_VonKries(XYZ, wXYZ, colour.xy_to_XYZ(xyz_d65), transform='Bradford')
        srgb = colour.XYZ_to_RGB(XYZa, colour.RGB_COLOURSPACES['sRGB'], illuminant=xyz_d65, apply_cctf_encoding=False)
        mats[n] = {'XYZ': [float(v) for v in XYZ], 'srgb_lin_d65': [float(v) for v in srgb]}
    out['illuminants'][iname] = {'white_XYZ': [float(v) for v in wXYZ], 'materials': mats}
json.dump(out, open(__file__.replace('make_materials.py', 'materials.json'), 'w'), ensure_ascii=False, indent=1)
print('ok', len(refl), 'materials')
