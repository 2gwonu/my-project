"""生成“已知正确答案”的测试 DNG（Bayer RAW，和 iPhone 单帧 RAW 同样的格式：12 位、黑电平 528、RGGB）。

为什么自己生成：真机照片不知道“正确颜色”是什么；这里每个像素的真实颜色都来自专业数据
（X-Rite 色卡实测光谱 + CIE 标准光源，见 make_materials.py），所以冲洗结果可以逐块对答案。

相机模型：
- 颜色：传感器 RGB = ColorMatrix(光源) × XYZ，用的是真实 iPhone XS 单帧 RAW 里的 ColorMatrix1（A 光）/ ColorMatrix2（D65），
  中间色温按 DNG 规范在倒数色温上插值。这样 DNG 解码器按标准流程就能还原出正确的 XYZ——
  测出来的色差全部来自本 App 的处理（曲线、白平衡、风格、色域映射），不是传感器本身的误差。
- 曝光：“正常曝光” = 18% 灰落在白点的 12.8%（ISO 12232 饱和法）。
- 噪声：满阱 12000 电子（ISO 100），ISO 越高满量程电子数按比例越少；光子散粒噪声（泊松）+ 读出噪声 2 电子，再量化成 12 位。
  ISO 12800 时中灰只有约 12 个电子，和真实手机暗光的噪声水平同一量级。

用法：python3 make_dngs.py 输出文件夹
输出：各场景 .dng + truth.json（每个测试区域的位置和正确答案）
"""
import json, os, struct, sys
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
MAT = json.load(open(os.path.join(HERE, 'materials.json')))
W, H = 1536, 1152
BLACK, WHITE = 528, 4095
FULLWELL_100 = 12000.0
READ_E = 2.0
# iPhone XS（iPhone11,2 back camera）单帧 RAW 的 ColorMatrix（XYZ → 相机）
CM_A = np.array([1167348096, -490515808, -157603776, -497026080, 1520494464, 302212000,
                 -27745206, 106794296, 783950912], float).reshape(3, 3) / 1073741824
CM_D65 = np.array([791168896, -233299488, -93687848, -494269664, 1315234432, 211967936,
                   -88141064, 146384752, 507894176], float).reshape(3, 3) / 1073741824
CCT = {'A': 2856.0, 'D65': 6504.0, 'K3500': 3500.0}
RNG = np.random.default_rng(20261210)


def cm_for(illum):
    t = CCT[illum]
    g = (1 / t - 1 / 6504.0) / (1 / 2856.0 - 1 / 6504.0)
    g = min(max(g, 0.0), 1.0)
    return g * CM_A + (1 - g) * CM_D65


def xyz(illum, name):
    return np.array(MAT['illuminants'][illum]['materials'][name]['XYZ'])


# ---------------------------------------------------------------- 最小 DNG 写入器
def write_dng(path, cfa16, cm1, cm2, neutral, iso, t, fnum, model='SynthCam'):
    entries = []  # (tag, type, count, bytes)

    def add(tag, typ, vals):
        fmt = {1: 'B', 2: 's', 3: 'H', 4: 'I', 5: 'II', 7: 'B', 10: 'ii', 12: 'd'}[typ]
        if typ == 2:
            b = vals.encode('ascii') + b'\0'
            entries.append((tag, typ, len(b), b))
            return
        if typ in (5, 10):
            b = b''.join(struct.pack('<' + fmt, *v) for v in vals)
            entries.append((tag, typ, len(vals), b))
            return
        b = struct.pack('<%d%s' % (len(vals), fmt), *vals)
        entries.append((tag, typ, len(vals), b))

    def srat(m):
        return [(int(round(v * 10000)), 10000) for v in np.asarray(m).ravel()]

    raw = cfa16.astype('<u2').tobytes()
    # EXIF 子目录
    exif = []
    def eadd(tag, typ, vals):
        nonlocal exif
        exif.append((tag, typ, vals))
    # 布局：头(8) | 主 IFD | EXIF IFD | 数据区 | 图像
    add(254, 4, [0])
    add(256, 4, [W]); add(257, 4, [H])
    add(258, 3, [16]); add(259, 3, [1]); add(262, 3, [32803])
    add(271, 2, 'ZeroSharpTest'); add(272, 2, model)
    add(273, 4, [0])            # 占位，后面填
    add(274, 3, [1])
    add(277, 3, [1]); add(278, 4, [H]); add(279, 4, [len(raw)])
    add(284, 3, [1])
    add(305, 2, 'make_dngs.py')
    add(33421, 3, [2, 2]); add(33422, 1, [0, 1, 1, 2])
    add(34665, 4, [0])          # 占位
    add(50706, 1, [1, 4, 0, 0]); add(50707, 1, [1, 3, 0, 0])
    add(50708, 2, 'ZeroSharpTest SynthCam')
    add(50710, 1, [0, 1, 2]); add(50711, 3, [1])
    add(50714, 4, [BLACK]); add(50717, 4, [WHITE])
    add(50721, 10, srat(cm1)); add(50722, 10, srat(cm2))
    add(50728, 5, [(int(round(v * 1000000)), 1000000) for v in neutral])
    add(50730, 10, [(0, 1)])
    add(50778, 3, [17]); add(50779, 3, [21])
    entries.sort(key=lambda e: e[0])

    def ifd_size(n):
        return 2 + 12 * n + 4
    main_off = 8
    exif_entries = []
    def ex(tag, typ, vals):
        fmt = {3: 'H', 5: 'II', 7: 'B'}[typ]
        if typ == 5:
            b = b''.join(struct.pack('<II', *v) for v in vals); cnt = len(vals)
        else:
            b = struct.pack('<%d%s' % (len(vals), fmt), *vals); cnt = len(vals)
        exif_entries.append((tag, typ, cnt, b))
    def rat(x):
        from fractions import Fraction
        f = Fraction(x).limit_denominator(100000)
        return (f.numerator, f.denominator)
    ex(33434, 5, [rat(t)]); ex(33437, 5, [rat(fnum)])
    ex(34855, 3, [int(min(iso, 65535))])
    ex(36864, 7, list(b'0231'))
    exif_entries.sort(key=lambda e: e[0])
    exif_off = main_off + ifd_size(len(entries))
    data_off = exif_off + ifd_size(len(exif_entries))
    # 分配数据区
    blobs = b''
    def place(entry_list, base_data):
        nonlocal blobs
        out = []
        for tag, typ, cnt, b in entry_list:
            if len(b) <= 4:
                out.append((tag, typ, cnt, b.ljust(4, b'\0'), None))
            else:
                off = data_off + len(blobs)
                blobs += b + (b'\0' if len(b) % 2 else b'')
                out.append((tag, typ, cnt, struct.pack('<I', off), off))
        return out
    main = place(entries, data_off)
    exf = place(exif_entries, data_off)
    img_off = data_off + len(blobs)
    img_off += img_off % 2
    def fix(lst, tag, val):
        return [(t_, ty, c, struct.pack('<I', val) if t_ == tag else v, o) for t_, ty, c, v, o in lst]
    main = fix(main, 273, img_off)
    main = fix(main, 34665, exif_off)
    with open(path, 'wb') as f:
        f.write(b'II*\0' + struct.pack('<I', main_off))
        def wifd(lst, nxt=0):
            f.write(struct.pack('<H', len(lst)))
            for t_, ty, c, v, _ in lst:
                f.write(struct.pack('<HHI', t_, ty, c) + v)
            f.write(struct.pack('<I', nxt))
        wifd(main)
        wifd(exf)
        f.write(blobs)
        pad = img_off - f.tell()
        f.write(b'\0' * pad)
        f.write(raw)


# ---------------------------------------------------------------- 场景
class Scene:
    def __init__(self, name, illum, iso, t, fnum, purpose):
        self.name, self.illum, self.iso, self.t, self.fnum, self.purpose = name, illum, iso, t, fnum, purpose
        self.Y = np.zeros((H, W, 3))       # 场景 XYZ（白 Y = 1 的反射率刻度 × 照度）
        self.regions = []

    def fill(self, x0, y0, x1, y1, material, light=1.0, region=None, kind=None):
        X = xyz(self.illum, material) * light
        self.Y[y0:y1, x0:x1] = X
        if region:
            m = MAT['illuminants'][self.illum]['materials'][material]
            # 测量区域缩进，避开边缘
            ix, iy = (x1 - x0) // 5, (y1 - y0) // 5
            self.regions.append(dict(name=region, kind=kind or 'patch', material=material,
                                     rect=[x0 + ix, y0 + iy, x1 - ix, y1 - iy], light=light,
                                     srgb_lin_d65=[v * light for v in m['srgb_lin_d65']]))

    def render(self, out_dir, exposure_stops=0.0, meter='grey'):
        cm = cm_for(self.illum)
        cam = np.einsum('ij,hwj->hwi', cm, self.Y)
        white_cam = cm @ np.array(MAT['illuminants'][self.illum]['white_XYZ'])
        neutral = white_cam / white_cam[1]
        # 正常曝光：18% 灰（相机绿通道）落在白点的 12.8%；meter='average' 时按画面平均亮度测光（反射式测光）
        g18 = (cm @ xyz(self.illum, 'grey 18'))[1]
        if meter == 'average':
            ref = float(np.mean(cam[..., 1])) / 0.18 * g18
        else:
            ref = g18
        scale = 0.128 / ref * 2 ** exposure_stops
        v = cam * scale                                   # 0..1 = 满量程
        # Bayer RGGB 采样
        cfa = np.empty((H, W))
        cfa[0::2, 0::2] = v[0::2, 0::2, 0]
        cfa[0::2, 1::2] = v[0::2, 1::2, 1]
        cfa[1::2, 0::2] = v[1::2, 0::2, 1]
        cfa[1::2, 1::2] = v[1::2, 1::2, 2]
        full_e = FULLWELL_100 * 100.0 / self.iso
        e = RNG.poisson(np.clip(cfa, 0, 4) * full_e).astype(float) + RNG.normal(0, READ_E, cfa.shape)
        dn = np.clip(np.round(BLACK + e / full_e * (WHITE - BLACK)), 0, WHITE).astype(np.uint16)
        path = os.path.join(out_dir, self.name + '.dng')
        write_dng(path, dn, CM_A, CM_D65, neutral, self.iso, self.t, self.fnum)
        return dict(file=self.name + '.dng', illuminant=self.illum, iso=self.iso, shutter=self.t, fnumber=self.fnum,
                    purpose=self.purpose, exposure_stops=exposure_stops, regions=self.regions, size=[W, H])


CC = ['dark skin', 'light skin', 'blue sky', 'foliage', 'blue flower', 'bluish green',
      'orange', 'purplish blue', 'moderate red', 'purple', 'yellow green', 'orange yellow',
      'blue', 'green', 'red', 'yellow', 'magenta', 'cyan',
      'white 9.5 (.05 D)', 'neutral 8 (.23 D)', 'neutral 6.5 (.44 D)', 'neutral 5 (.70 D)',
      'neutral 3.5 (1.05 D)', 'black 2 (1.5 D)']


def chart(name, illum, iso=100, t=1 / 100, purpose='色卡'):
    s = Scene(name, illum, iso, t, 1.78, purpose)
    s.fill(0, 0, W, H, 'grey 18')
    pw, ph, gap = 190, 190, 30
    x0 = (W - (6 * pw + 5 * gap)) // 2
    y0 = (H - (4 * ph + 3 * gap)) // 2
    for i, n in enumerate(CC):
        r, c = divmod(i, 6)
        x, y = x0 + c * (pw + gap), y0 + r * (ph + gap)
        s.fill(x, y, x + pw, y + ph, n, region=n, kind='neutral' if i >= 18 else 'color')
    return s


def ramp(name):
    """上半：灰阶，亮度按档均匀从白点下 12 档到白点上 1 档（看断层、单调、灰色有没有偏色、高光过渡）；
    下半：四条彩色渐变（红、绿、蓝、肤色），看颜色随亮度变化有没有跳变或色相漂移。"""
    s = Scene(name, 'D65', 100, 1 / 100, 1.78, '渐变')
    stops = np.linspace(-12, 1, W)
    k = (2.0 ** stops / 0.128)[None, :, None]           # 传感器值 = 2^档（相对满量程）
    grey = xyz('D65', 'grey 18')
    s.Y[: H // 2] = grey[None, None, :] * k
    for i, m in enumerate(['red', 'green', 'blue', 'light skin']):
        X = xyz('D65', m)
        y0 = H // 2 + i * (H // 8)
        s.Y[y0:y0 + H // 8] = X[None, None, :] * (0.18 / X[1]) * k
    s.regions.append(dict(name='ramp', kind='ramp', rect=[0, 0, W, H // 2], stops=[-12, 1]))
    return s


def room(name, illum, iso, t, light=1.0, purpose='白色房间'):
    """白色房间：白墙（85%，从上到下照度 1.0→0.6）、奶油色柜门、木地板、一块黑布、一盏灯（到顶）。"""
    s = Scene(name, illum, iso, t, 1.78, purpose)
    # 墙：竖向照度渐变
    wall = xyz(illum, 'white wall')
    grad = np.linspace(1.0, 0.6, H)[:, None, None]
    s.Y[:] = wall[None, None, :] * grad * light
    s.regions.append(dict(name='wall upper', kind='white_wall', material='white wall',
                          rect=[80, 120, 500, 360], light=light * 0.92,
                          srgb_lin_d65=[v * light * 0.92 for v in MAT['illuminants'][illum]['materials']['white wall']['srgb_lin_d65']]))
    s.fill(700, 260, 1400, 640, 'cream cabinet', light=light * 0.8, region='cream cabinet', kind='color')
    s.fill(0, 900, W, H, 'wood floor', light=light * 0.6, region='wood floor', kind='color')
    s.fill(120, 640, 460, 900, 'black fabric', light=light * 0.7, region='black fabric', kind='dark')
    s.fill(900, 700, 1100, 880, 'neutral 5 (.70 D)', light=light * 0.7, region='grey box', kind='neutral')
    s.fill(1200, 40, 1420, 90, 'white wall', light=light * 60.0)        # 灯管：远超白点
    return s


def fabric(name):
    """亮房间里黑布占满画面：黑的东西应该还是黑的（不能被提成灰或白）。"""
    s = Scene(name, 'K3500', 125, 1 / 60, 1.78, '黑布')
    s.fill(0, 0, W, H, 'white wall', light=0.8)
    s.fill(100, 80, W - 100, H - 80, 'black fabric', region='black fabric', kind='dark')
    return s


def snow(name, t=1 / 1000, purpose='雪地（阴天，约 EV 12.6）'):
    s = Scene(name, 'D65', 50, t, 1.78, purpose)
    s.fill(0, 0, W, H // 3, 'blue sky', light=1.6, region='sky', kind='color')
    s.fill(0, H // 3, W, H, 'snow')
    s.fill(300, 500, 420, 900, 'foliage', region='tree', kind='color')
    s.regions.insert(1, dict(name='snow', kind='white_wall', material='snow', rect=[600, 520, 1450, 1050], light=1.0,
                             srgb_lin_d65=MAT['illuminants']['D65']['materials']['snow']['srgb_lin_d65']))
    return s


def night(name):
    s = Scene(name, 'K3500', 6400, 1 / 15, 1.78, '夜景')
    s.fill(0, 0, W, H, 'neutral 3.5 (1.05 D)', light=0.6)
    s.fill(600, 300, 1000, 900, 'light skin', light=0.8, region='person', kind='color')
    s.fill(1300, 100, 1360, 160, 'white wall', light=200.0)              # 路灯
    # 街道的测量区域避开人和路灯（以前的区域盖住了整张图，把人的肤色也算进了“街道偏色”）
    m = MAT['illuminants']['K3500']['materials']['neutral 3.5 (1.05 D)']
    s.regions.insert(0, dict(name='street', kind='neutral', material='neutral 3.5 (1.05 D)', rect=[100, 960, 1450, 1100],
                             light=0.6, srgb_lin_d65=[v * 0.6 for v in m['srgb_lin_d65']]))
    return s


def glow_night(name):
    # 柔光 / 光晕：夜里的路灯（点、小、中三种大小，远远过曝）、暖色窗户（没过曝）、红色招牌、人
    s = Scene(name, 'K3500', 3200, 1 / 30, 1.78, '夜景光源（看柔光和光晕）')
    s.fill(0, 0, W, H, 'neutral 3.5 (1.05 D)', light=0.25)
    s.fill(0, 700, W, H, 'neutral 5 (.70 D)', light=0.3)
    for x, y, r in [(220, 220, 4), (460, 260, 8), (760, 200, 22)]:
        s.fill(x - r, y - r, x + r, y + r, 'white wall', light=400.0)
    s.fill(1000, 360, 1300, 620, 'cream cabinet', light=2.0)
    s.fill(1140, 360, 1156, 620, 'black fabric', light=0.3)
    for i in range(4):
        s.fill(160 + i * 90, 520, 176 + i * 90, 640, 'red', light=12.0)
    s.fill(160, 520, 446, 536, 'red', light=12.0)
    s.fill(700, 480, 820, 600, 'light skin', light=1.2)
    s.fill(660, 600, 860, 900, 'white 9.5 (.05 D)', light=0.5)
    return s


def glow_window(name):
    # 逆光窗户：大片过曝的窗、窗框、窗前的人、桌上的白纸（亮但没过曝）
    s = Scene(name, 'D65', 100, 1 / 250, 1.78, '逆光窗户（看柔光和光晕）')
    s.fill(0, 0, W, H, 'neutral 5 (.70 D)', light=0.5)
    s.fill(450, 150, 1300, 800, 'white wall', light=20.0)
    s.fill(865, 150, 885, 800, 'black fabric', light=0.5)
    s.fill(450, 465, 1300, 485, 'black fabric', light=0.5)
    s.fill(1020, 520, 1220, 720, 'dark skin', light=0.6)
    s.fill(960, 720, 1280, H, 'black fabric', light=0.8)
    s.fill(100, 850, 420, 1000, 'white 9.5 (.05 D)', light=1.0)
    return s


def screen_dark(name, t, purpose):
    """暗房间里拍发光的屏幕（游戏画面 + 白字）：同一个场景按两种拍摄曝光各拍一张（白字没到顶 / 到顶），
    冲出来的亮度应该差不多（以前白字一到顶，自动亮度就改按中间调测光，屏幕的黑被提成发紫的灰，亮一档）。"""
    s = Scene(name, 'D65', 800, t, 1.78, purpose)
    s.fill(0, 0, W, H, 'black fabric', light=0.05)                          # 暗房间
    s.fill(150, 80, 1386, 1100, 'black fabric', light=0.6)                  # 屏幕的黑
    s.fill(150, 300, 1386, 560, 'neutral 5 (.70 D)', light=0.35)            # 游戏画面（灰）
    for i, c in enumerate(['red', 'blue', 'foliage', 'orange']):
        s.fill(200 + i * 280, 320, 380 + i * 280, 400, c, light=0.6)
    s.fill(1250, 320, 1300, 370, 'white 9.5 (.05 D)', light=1.3)           # 月亮（没到顶）
    for k in range(12):                                                      # 白字（弹幕）
        s.fill(220, 620 + k * 38, 220 + 300 + (k * 97) % 600, 642 + k * 38, 'white 9.5 (.05 D)', light=1.0)
    for nm, mat, light, rect in [('screen black', 'black fabric', 0.6, [200, 110, 1330, 270]),
                                 ('game grey', 'neutral 5 (.70 D)', 0.35, [200, 430, 1330, 540])]:
        s.regions.append(dict(name=nm, kind='dark' if 'black' in nm else 'neutral', material=mat, rect=rect, light=light,
                              srgb_lin_d65=[v * light for v in MAT['illuminants']['D65']['materials'][mat]['srgb_lin_d65']]))
    return s


# 等色相渐变用的颜色（色卡实测光谱）：肤色两种、蓝天、绿植、橙、黄、红、蓝、青
HUE_RAMP = ['light skin', 'dark skin', 'blue sky', 'foliage', 'orange', 'yellow', 'red', 'blue', 'cyan']


def hue_ramps(name):
    """等色相渐变：每一条是同一个物体颜色（光谱不变），亮度从传感器满量程下 10 档一直到满量程上 2 档（过曝）。
    真实世界里光变强颜色不变，所以成片里色相应保持不变，过曝后平滑变白，中间不能出现别的颜色（假色）。
    看：蓝天会不会变紫/变青、亮肤色会不会变黄、黄橙会不会变绿、单个通道先到顶时有没有假色。"""
    s = Scene(name, 'D65', 50, 1 / 100, 1.78, '等色相渐变')
    stops = np.linspace(-10, 2, W)
    k = (2.0 ** stops / 0.128)[None, :, None]
    hh = H // len(HUE_RAMP)
    for i, m in enumerate(HUE_RAMP):
        X = xyz('D65', m)
        y0 = i * hh
        s.Y[y0:y0 + hh] = X[None, None, :] * (0.18 / X[1]) * k
        mm = MAT['illuminants']['D65']['materials'][m]
        s.regions.append(dict(name=m, kind='hue_ramp', material=m, rect=[0, y0 + hh // 5, W, y0 + hh - hh // 5],
                              stops=[-10, 2], srgb_lin_d65=mm['srgb_lin_d65']))
    return s


def sky_gradient(name):
    """大面积平滑渐变：上 2/3 是蓝天（从上到下亮度 0.55 → 1.25 倍，接近真实天空从天顶到地平线变亮），
    下 1/3 是灰色从左到右 0.25 → 1.1 倍。基础 ISO，噪声很小，看 8 位输出有没有色带（台阶）。"""
    s = Scene(name, 'D65', 50, 1 / 500, 1.78, '天空渐变（看色带）')
    top = (2 * H) // 3
    sky = xyz('D65', 'blue sky')
    s.Y[:top] = sky[None, None, :] * np.linspace(0.55, 1.25, top)[:, None, None]
    grey = xyz('D65', 'neutral 6.5 (.44 D)')
    s.Y[top:] = grey[None, None, :] * np.linspace(0.25, 1.1, W)[None, :, None]
    s.regions.append(dict(name='sky', kind='gradient', axis='y', rect=[200, 40, W - 200, top - 40]))
    s.regions.append(dict(name='grey', kind='gradient', axis='x', rect=[40, top + 60, W - 40, H - 60]))
    return s


if __name__ == '__main__':
    out = sys.argv[1] if len(sys.argv) > 1 else 'dngs'
    os.makedirs(out, exist_ok=True)
    jobs = []
    jobs.append((chart('chart_D65', 'D65'), 0.0, 'grey'))
    jobs.append((chart('chart_A', 'A', purpose='色卡（钨丝灯）'), 0.0, 'grey'))
    jobs.append((chart('chart_K3500', 'K3500', purpose='色卡（暖色室内灯）'), 0.0, 'grey'))
    for iso in [800, 3200, 6400, 12800]:
        # ISO 越高，场景越暗（快门固定 1/30），曝光正常
        jobs.append((chart(f'chart_D65_iso{iso}', 'D65', iso=iso, t=1 / 30, purpose=f'色卡 ISO {iso}'), 0.0, 'grey'))
    jobs.append((chart('chart_D65_iso12800_under2', 'D65', iso=12800, t=1 / 15, purpose='色卡 ISO 12800 欠曝 2 档'), -2.0, 'grey'))
    jobs.append((ramp('ramp'), 0.0, 'grey'))
    jobs.append((room('room_lit', 'K3500', 125, 1 / 60), 0.0, 'average'))
    jobs.append((room('room_evening', 'K3500', 1600, 1 / 30, purpose='傍晚室内'), 0.0, 'average'))
    jobs.append((room('room_dark', 'K3500', 10000, 1 / 15, purpose='很暗的房间'), -3.0, 'average'))
    jobs.append((fabric('black_fabric'), 0.0, 'average'))
    jobs.append((snow('snow'), 0.0, 'average'))
    jobs.append((snow('snow_sunny', t=1 / 4000, purpose='雪地（晴天，约 EV 14.6）'), 0.0, 'average'))
    jobs.append((night('night'), -1.0, 'average'))
    jobs.append((glow_night('glow_night'), -1.5, 'grey'))
    jobs.append((glow_window('glow_window'), 0.0, 'grey'))
    jobs.append((hue_ramps('hue_ramps'), 0.0, 'grey'))
    jobs.append((sky_gradient('sky_gradient'), 0.0, 'average'))
    # 同一个暗室屏幕场景：白字约 64% 满量程（没到顶），再多曝 1.3 档（快门同样变长，白字到顶）
    jobs.append((screen_dark('screen_dark', 1 / 60, '暗室拍屏幕（白字没到顶）'), 0.0, 'grey'))
    jobs.append((screen_dark('screen_dark_over', 1 / 60 * 2 ** 1.3, '暗室拍屏幕（多曝 1.3 档，白字到顶）'), 1.3, 'grey'))
    truth = []
    for s, ev, meter in jobs:
        truth.append(s.render(out, ev, meter))
        print('wrote', s.name)
    json.dump(truth, open(os.path.join(out, 'truth.json'), 'w'), ensure_ascii=False, indent=1)
