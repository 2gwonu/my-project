//
//  ZeroKernels.metal
//  零锐化相机 —— Core Image 自定义 Metal 内核
//
//  编译要求：project.yml 中 MTL_COMPILER_FLAGS = MTLLINKER_FLAGS = -fcikernel。
//  所有计算都是 32 位 float；Core Image 的中间结果按 CIContext 的 workingFormat（RGBAh 半浮点）存储，
//  工作色彩空间为 extended linear Display P3。全程没有任何 8 位运算，也没有任何锐化 / 清晰度 / 结构增强。
//

#include <metal_stdlib>
using namespace metal;
#include <CoreImage/CoreImage.h>

namespace zs {

// ---------- 色彩常量 ----------

inline float3 lumaP3()  { return float3(0.2289746f, 0.6917385f, 0.0792869f); }
inline float3 luma709() { return float3(0.2126390f, 0.7151687f, 0.0721923f); }

// 线性 Display P3 → 线性 sRGB（D65，同白点，无需色适应）
inline float3 p3ToSRGB(float3 c) {
    return float3( 1.2249402f * c.r - 0.2249402f * c.g,
                  -0.0420570f * c.r + 1.0420570f * c.g,
                  -0.0196376f * c.r - 0.0786360f * c.g + 1.0982736f * c.b);
}

// 线性 sRGB → 线性 Display P3
inline float3 sRGBToP3(float3 c) {
    return float3(0.8224620f * c.r + 0.1775380f * c.g,
                  0.0331942f * c.r + 0.9668058f * c.g,
                  0.0170826f * c.r + 0.0723974f * c.g + 0.9105199f * c.b);
}

// ---------- 平滑压缩函数（C1 连续，没有折点） ----------

// x <= knee 时原样输出；x > knee 时用 tanh 平滑压向 1（渐近，不会硬切）。
inline float softCompress(float x, float knee) {
    if (x <= knee) return x;
    float r = 1.0f - knee;
    return knee + r * tanh((x - knee) / r);
}

// 色度向量 d（相对灰轴 Y）相对 [0,1]^3 色域边界的“距离”：1 表示正好碰到边界。
inline float relativeChroma(float Y, float3 d) {
    float x = 0.0f;
    for (int i = 0; i < 3; ++i) {
        float di = d[i];
        if (di > 1e-7f)       x = max(x,  di / max(1.0f - Y, 1e-6f));
        else if (di < -1e-7f) x = max(x, -di / max(Y, 1e-6f));
    }
    return x;
}

// 色域映射：保持亮度 Y 与色相方向不变，只沿色度方向平滑收缩，
// 高饱和区域会被自动、渐进地“收住”，不会溢色、硬切或出现荧光色块。
inline float3 compressChroma(float Y, float3 d, float knee) {
    float x = relativeChroma(Y, d);
    if (x <= knee) return float3(Y) + d;
    float xc = softCompress(x, knee);
    return float3(Y) + d * (xc / x);
}

inline float3 gamutCompress(float3 rgb, float3 w, float knee) {
    float Y = dot(rgb, w);
    if (Y <= 0.0f) return float3(0.0f);
    if (Y >= 1.0f) return float3(1.0f);
    return compressChroma(Y, rgb - Y, knee);
}

// ---------- 减淡颜色时保持“看起来的色相”（Oklab） ----------
//
// 上面的减淡（高光走向白、色域收缩、饱和度滑块）都是在线性 RGB 里沿“朝白点的直线”做的。
// 这条直线在色度图上是直的，但人眼看到的等色相线是弯的：往颜色里加白光，看起来的色相会变
// （Abney 效应；Hung & Berns 1995 的等色相实验数据）。所以亮蓝、亮橙在走向白色的最后一段会偏色。
// Oklab（Ottosson 2020）的色相按 IPT（Ebner & Fairchild 1998，用 Hung & Berns 数据拟合）对齐，
// 在 Oklab 里“只改彩度、不改色相角”就是沿人眼的等色相线走。
// ACES 2.0 的输出变换（2024）也是同一原则：色调映射和色域映射时在色貌模型里保持色相不变。
// 做法：减淡后的结果保留它的 Oklab 明度和彩度，色相角换回减淡前的；超出 [0,1] 时只在 Oklab 里收彩度。
// 没做任何减淡的像素（中间调、饱和度不变）原样返回：等比例缩放的颜色 Oklab 色相本来就不变。

inline float cbrtSigned(float x) { return x < 0.0f ? -pow(-x, 1.0f / 3.0f) : pow(x, 1.0f / 3.0f); }

// 线性 Display P3 → Oklab（矩阵 = Ottosson 的 M1 × P3→sRGB）
inline float3 oklabFromP3(float3 c) {
    float l = cbrtSigned(dot(float3(0.4813798f, 0.4621184f, 0.0565018f), c));
    float m = cbrtSigned(dot(float3(0.2288319f, 0.6532168f, 0.1179512f), c));
    float s = cbrtSigned(dot(float3(0.0839457f, 0.2241653f, 0.6918890f), c));
    return float3(0.2104542553f * l + 0.7936177850f * m - 0.0040720468f * s,
                  1.9779984951f * l - 2.4285922050f * m + 0.4505937099f * s,
                  0.0259040371f * l + 0.7827717662f * m - 0.8086757660f * s);
}

inline float3 p3FromOklab(float3 o) {
    float l = o.x + 0.3963377774f * o.y + 0.2158037573f * o.z;
    float m = o.x - 0.1055613458f * o.y - 0.0638541728f * o.z;
    float s = o.x - 0.0894841775f * o.y - 1.2914855480f * o.z;
    float3 lms = float3(l * l * l, m * m * m, s * s * s);
    return float3(dot(float3( 3.1277692f, -2.2571360f,  0.1293668f), lms),
                  dot(float3(-1.0910090f,  2.4133318f, -0.3223227f), lms),
                  dot(float3(-0.0260109f, -0.5080413f,  1.5340521f), lms));
}

// 线性 sRGB ↔ Oklab（Ottosson 原式）
inline float3 oklabFromSRGB(float3 c) {
    float l = cbrtSigned(dot(float3(0.4122214708f, 0.5363325363f, 0.0514459929f), c));
    float m = cbrtSigned(dot(float3(0.2119034982f, 0.6806995451f, 0.1073969566f), c));
    float s = cbrtSigned(dot(float3(0.0883024619f, 0.2817188376f, 0.6299787005f), c));
    return float3(0.2104542553f * l + 0.7936177850f * m - 0.0040720468f * s,
                  1.9779984951f * l - 2.4285922050f * m + 0.4505937099f * s,
                  0.0259040371f * l + 0.7827717662f * m - 0.8086757660f * s);
}

inline float3 sRGBFromOklab(float3 o) {
    float l = o.x + 0.3963377774f * o.y + 0.2158037573f * o.z;
    float m = o.x - 0.1055613458f * o.y - 0.0638541728f * o.z;
    float s = o.x - 0.0894841775f * o.y - 1.2914855480f * o.z;
    float3 lms = float3(l * l * l, m * m * m, s * s * s);
    return float3(dot(float3( 4.0767416621f, -3.3077115913f,  0.2309699292f), lms),
                  dot(float3(-1.2684380046f,  2.6097574011f, -0.3413193965f), lms),
                  dot(float3(-0.0041960863f, -0.7034186147f,  1.7076147010f), lms));
}

inline bool inUnitCube(float3 c) {
    return all(c >= float3(-1e-4f)) && all(c <= float3(1.0f + 1e-4f));
}

// src：减淡前的颜色（定色相）；out：减淡后的颜色（定明度、彩度）。srgb = true 时两者都是线性 sRGB，否则线性 P3。
// strength：0 = 不改（out 原样），1 = 色相完全换回 src 的；中间按色相角插值。
inline float3 keepOklabHue(float3 src, float3 out, bool srgb, float strength) {
    if (strength <= 0.0f) return out;
    float3 a = srgb ? oklabFromSRGB(src) : oklabFromP3(src);
    float3 b = srgb ? oklabFromSRGB(out) : oklabFromP3(out);
    float ca = length(a.yz), cb = length(b.yz);
    if (ca < 1e-5f || cb < 1e-6f || b.x <= 0.0f || b.x >= 1.0f) return out;
    float ha = atan2(a.z, a.y), hb = atan2(b.z, b.y);
    float dh = ha - hb;
    dh -= 6.2831853f * floor((dh + 3.1415927f) / 6.2831853f);   // 折到 [-π, π)
    float h = hb + min(strength, 1.0f) * dh;
    float2 u = float2(cos(h), sin(h));
    float3 r = srgb ? sRGBFromOklab(float3(b.x, u * cb)) : p3FromOklab(float3(b.x, u * cb));
    if (inUnitCube(r)) return r;
    // 转回原色相后碰到色域边界：同一明度、同一色相，二分找能放下的最大彩度
    float lo = 0.0f, hi = 1.0f;
    for (int i = 0; i < 12; ++i) {
        float mid = 0.5f * (lo + hi);
        float3 t = srgb ? sRGBFromOklab(float3(b.x, u * (cb * mid))) : p3FromOklab(float3(b.x, u * (cb * mid)));
        if (inUnitCube(t)) lo = mid; else hi = mid;
    }
    r = srgb ? sRGBFromOklab(float3(b.x, u * (cb * lo))) : p3FromOklab(float3(b.x, u * (cb * lo)));
    return clamp(r, 0.0f, 1.0f);
}

// ---------- 肤色去黄（东亚偏好，可在设置里关） ----------
//
// 依据（都是 CIELAB 色相角，D65）：
// - Peng、Luo 等 2020（IS&T CIC28，手机屏幕，90 位观察者，其中 30 位中国人）：中国观察者偏好的肤色中心约 45.7°；
// - 中国观察者偏好偏红、不偏黄的肤色：偏好最高在 40° 附近、最低在 50° 附近（Frontiers in Psychology 2022, 10.3389/fpsyg.2022.1044505）；
// - Yano & Hashimoto 1997：日本观察者偏好的肤色比实际肤色略偏红、略艳。
// 本 App 原片把肤色还原得很准（合成色卡 D65 浅肤色约 49.8°），正好在中国观察者最不喜欢的一端。
// 做法：只把“比偏好中心更黄”的颜色往中心收（色相角差的 75%），50°–58° 平滑过渡到不改；明度、彩度都不动；
// 比中心更红的颜色（暖光下的肤色约 40°）不动；接近灰色（彩度低）和很鲜艳的颜色（橙色）不动。
// 这是按颜色的全局调整（同样颜色的木地板、沙滩也会略微去黄），不是找脸、不是局部处理。
inline float3 p3ToXYZ(float3 c) {
    return float3(dot(float3(0.4865709f, 0.2656677f, 0.1982173f), c),
                  dot(float3(0.2289746f, 0.6917385f, 0.0792869f), c),
                  dot(float3(0.0f,       0.0451134f, 1.0439444f), c));
}

inline float3 xyzToP3(float3 x) {
    return float3(dot(float3( 2.4934973f, -0.9313838f, -0.4027109f), x),
                  dot(float3(-0.8294893f,  1.7626642f,  0.0236248f), x),
                  dot(float3( 0.0358459f, -0.0761724f,  0.9568845f), x));
}

inline float labF(float t) { return t > 0.008856452f ? cbrtSigned(t) : 7.787037f * t + 16.0f / 116.0f; }
inline float labFInv(float u) { float c = u * u * u; return c > 0.008856452f ? c : (u - 16.0f / 116.0f) / 7.787037f; }

inline float3 skinDeYellow(float3 rgb, float amount) {
    if (amount <= 0.0f) return rgb;
    float Y = dot(rgb, lumaP3());
    if (Y <= 1e-7f) return rgb;
    // 先把亮度归一到 1 再算 CIELAB：等比例缩放的颜色 CIELAB 色相不变，曝光多少都一样
    float3 xyz = p3ToXYZ(rgb / Y) / float3(0.95047f, 1.0f, 1.08883f);
    float fx = labF(xyz.x), fy = labF(xyz.y), fz = labF(xyz.z);
    float a = 500.0f * (fx - fy), b = 200.0f * (fy - fz);
    float C = length(float2(a, b));
    float h = atan2(b, a) * 57.29578f;
    if (h < 0.0f) h += 360.0f;
    const float center = 45.7f;
    float d = h - center;
    if (d <= 0.0f || h >= 58.0f) return rgb;
    // 归一到亮度 1 时的彩度：肤色约 30–60，接近灰色 < 10，饱和的橙色 > 100
    float w = (1.0f - smoothstep(50.0f, 58.0f, h)) * smoothstep(10.0f, 24.0f, C) * (1.0f - smoothstep(70.0f, 100.0f, C));
    // 深阴影里的色相不可靠。中心附近用平滑起点，避免去黄强度在 45.7° 处突变。
    w *= smoothstep(0.004f, 0.032f, Y);
    if (w <= 0.0f) return rgb;
    float offset = d * d / (d + 0.45f);
    float rot = -amount * 0.75f * offset * w * 0.01745329f;
    float cr = cos(rot), sr = sin(rot);
    float a2 = a * cr - b * sr, b2 = a * sr + b * cr;
    float3 xyz2 = float3(labFInv(fy + a2 / 500.0f), labFInv(fy), labFInv(fy - b2 / 200.0f)) * float3(0.95047f, 1.0f, 1.08883f);
    return xyzToP3(xyz2) * Y;
}

// ---------- 色调曲线（对数空间 log-logistic S 曲线） ----------
//
// y = softCap( G · Y^c / (Y^c + S) )
// 在 log(Y) 坐标下这是一条标准 S 形（logistic）曲线：处处无穷阶光滑，没有任何折点。
// 高光渐近地滚降到白，暗部温和压低。c = 对比度，S/G 由 Swift 端解析求得（见 ToneCurve.swift）。

inline float softCap(float y, float knee) {
    if (y <= knee) return y;
    float r = 1.0f - knee;
    return knee + r * tanh((y - knee) / r);
}

inline float toneCurve(float Y, float c, float S, float G, float capKnee) {
    float yc = pow(max(Y, 0.0f), c);
    return softCap(G * yc / (yc + S), capKnee);
}

inline float toneCurveInverse(float y, float c, float S, float G) {
    float F = clamp(y / G, 0.0f, 0.9995f);
    return pow(S * F / (1.0f - F), 1.0f / c);
}

// ---------- 无重复图案的程序化噪声 ----------

inline uint hashU(uint x) {
    x ^= x >> 16; x *= 0x7feb352du;
    x ^= x >> 15; x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}

inline float rand2(int2 p, uint seed) {
    uint h = hashU(as_type<uint>(p.x) * 0x8da6b343u + hashU(as_type<uint>(p.y) * 0xd8163841u + seed));
    return float(h) * (1.0f / 4294967296.0f);
}

// 值噪声，五次平滑插值；输出约在 [-1,1]，标准差 ≈ 0.452
inline float valueNoise(float2 p, uint seed) {
    float2 i = floor(p);
    float2 f = p - i;
    float2 u = f * f * f * (f * (f * 6.0f - 15.0f) + 10.0f);
    int2 ii = int2(i);
    float a = rand2(ii,              seed);
    float b = rand2(ii + int2(1, 0), seed);
    float c = rand2(ii + int2(0, 1), seed);
    float d = rand2(ii + int2(1, 1), seed);
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y) * 2.0f - 1.0f;
}

// 三个尺度的颗粒叠加：每层旋转不同角度、加不同的非整数偏移，
// 晶格永远不会对齐；哈希周期 2^32，100% 放大也看不到重复图案。
// cell 是“颗粒尺寸”（像素）。尺寸小于 1 像素的层按面积平均效应衰减，
// 这样同一张图在不同分辨率下观感一致（相当于把高分辨率颗粒缩小后的样子）。
inline float grainNoise(float2 p, float cell, uint seed, float light, float2 film) {
    float s0 = cell, s1 = cell * 1.85f, s2 = cell * 3.6f;
    float a0 = min(s0, 1.0f), a1 = min(s1, 1.0f), a2 = min(s2, 1.0f);

    // 最细一层也旋转，避免 1 像素颗粒和输出像素网格锁定。
    float2 r0 = float2(0.96f * p.x + 0.28f * p.y, -0.28f * p.x + 0.96f * p.y);
    float2 q0 = r0 / max(s0, 1.0f) + float2(17.31f, 91.77f);
    float2 r1 = float2(0.80f * p.x - 0.60f * p.y, 0.60f * p.x + 0.80f * p.y);
    float2 q1 = r1 / max(s1, 1.0f) + float2(53.13f, 7.91f);
    float2 r2 = float2(0.28f * p.x - 0.96f * p.y, 0.96f * p.x + 0.28f * p.y);
    float2 q2 = r2 / max(s2, 1.0f) + float2(3.71f, 61.37f);

    // 负片暗部的有效感光颗粒少，团簇占比稍高。亮部更细密。
    // 只改各频段的权重，不对坐标作逐像素缩放，避免亮度边缘颗粒撕裂。
    float balance = smoothstep(0.12f, 0.84f, light);
    float3 weights = mix(float3(0.57f, 0.34f, 0.14f), float3(0.69f, 0.24f, 0.08f), balance);
    // 反转片偏细，黑白银盐和粗粒负片在中暗部保留更多团簇。归一化后保持强度。
    float coarse = film.y == 0.0f ? film.x : film.y;
    float shift = coarse * (1.0f - balance) * 0.037f;
    weights += float3(-shift, 0.65f * shift, 0.35f * shift);
    float3 layers = float3(a0 * valueNoise(q0, seed),
                           a1 * valueNoise(q1, seed + 7919u),
                           a2 * valueNoise(q2, seed + 104729u));
    return dot(weights, layers) / (0.452f * length(weights));
}

// 峰值对焦用：取一个像素的近似感知亮度（开方）。暗处和亮处同样清晰的边缘得到差不多的响应。
inline float peakLuma(coreimage::sampler video, float2 p) {
    float3 c = max(video.sample(video.transform(p)).rgb, 0.0f);
    return sqrt(dot(c, luma709()));
}

// 传感器到顶的程度（0…1）：三个通道都接近白点才算真正过曝（灯、太阳、过曝的窗）。
// 只有一个通道到顶的鲜艳颜色（红色霓虹）不算：它的亮度还在记录范围内。
inline float clipAmount(float3 rgb, float clipLevel) {
    float mn = min(rgb.r, min(rgb.g, rgb.b));
    return smoothstep(0.80f * clipLevel, 0.98f * clipLevel, mn);
}

// 过曝像素的真实亮度传感器没记下来。散射的光和真实亮度成正比，所以散射时按估计把能量补回来：
// 大片过曝（窗外天空）估计还高约 2 档（×4）；孤立的小光源（路灯、灯泡，本来就比大片区域亮得多）估计高约 4 档（×16）。
// frac = 周围（长边 1.2% 范围）过曝面积的比例，由 zsClipMask 模糊得到。
inline float scatterBoost(float3 rgb, float frac, float clipLevel) {
    float t = clipAmount(max(rgb, float3(0.0f)), clipLevel);
    // 平直窗边的覆盖率约 1/2，按大片高光处理；小光源仍保留补偿。
    float over = 16.0f - 12.0f * smoothstep(0.0f, 0.5f, frac);
    return 1.0f + (over - 1.0f) * t;
}

// 接近过曝时“该不该往白走”的权重（0…1）：颜色的亮度和它最大通道的比 Y/max。
// 肤色、橙、黄、绿、青、浅色（比值 ≥ 0.7）照常走向白；深红、深蓝、品红（比值 0.08–0.3）保持本色——
// 把它们拉到“最大通道那么亮的白”会在最后一档里突然提亮 2–2.5 档（红花、蓝灯变白块，黑白片里尤其明显），
// 真实胶片里这类颜色只有在其他感光层也曝光满时才变白。
// 传感器通道里离到顶最近的那一路（0…1 = 到顶）。a0/a1/a2 = 场景线性 P3 → 传感器通道矩阵的三行；
// 单位矩阵时就是以前的“白平衡后的最大通道”。见 SensorHeadroom.swift。
inline float sensorMax(float3 rgb, float3 a0, float3 a1, float3 a2) {
    return max(dot(a0, rgb), max(dot(a1, rgb), dot(a2, rgb)));
}

inline float whitePathWeight(float3 rgb) {
    float m = max(rgb.r, max(rgb.g, rgb.b));
    if (m <= 1e-9f) return 1.0f;
    return smoothstep(0.2f, 0.7f, dot(rgb, lumaP3()) / m);
}

} // namespace zs

extern "C" {
namespace coreimage {

// 取景框专用：把系统视频流（已被 ISP 渲染过的 sRGB）按参考曲线反推回近似的场景线性数据，
// 之后就能和 RAW 成片走完全同一条处理链。逐通道在线性 sRGB 中求逆。
// 取景视频 → 近似场景线性数据。
// 很暗的地方（视频亮度只有几个 8 位档位）先去掉颜色：视频是 8 位 4:2:0 YCbCr，接近全黑时色度只剩噪声和
// 量化偏差，换算成 RGB 会出现负值（截成 0 以后整片变绿），再被自动亮度放大几十倍就是满屏绿色斑块。
// 这里按亮度平滑淡出色度（亮度不变），这些地方在 RAW 里本来也没有可靠的颜色。
float4 zsUnrender(sample_t s, float c, float S, float G) {
    float3 lin = zs::p3ToSRGB(s.rgb);
    float Y = max(dot(lin, zs::luma709()), 0.0f);
    float e = pow(Y, 1.0f / 2.2f);
    float w = smoothstep(0.02f, 0.08f, e);
    lin = Y + (lin - Y) * w;
    float3 o = float3(zs::toneCurveInverse(max(lin.r, 0.0f), c, S, G),
                      zs::toneCurveInverse(max(lin.g, 0.0f), c, S, G),
                      zs::toneCurveInverse(max(lin.b, 0.0f), c, S, G));
    return float4(zs::sRGBToP3(o), s.a);
}

// 暗光去彩色噪点：亮度 Y 一点不动，只换颜色。全部在线性光里算（不能在 Oklab 这类开立方的空间里平均：
// 噪声大时，三个通道噪声大小不同，开立方后再平均会系统地偏色——模拟里中性灰的暗部会变成黄绿色，实测照片也是）。
//  · useBlur > 0.5：颜色 = 模糊后的 RGB × (这个像素的 Y / 模糊后的 Y)，即用附近的平均颜色（色度）、自己的亮度；
//  · fade：很暗的地方颜色平滑淡出成同亮度的灰（那里的颜色几乎全是噪声）。按模糊后的亮度判断（有模糊时）：
//    逐像素的亮度本身带噪声，用它判断会让亮的噪点留色、暗的噪点去色，反而造出彩点。yLo 以下完全无色、yHi 以上不动。
float4 zsChromaMerge(sample_t s, sample_t blurred, float useBlur, float fade, float yLo, float yHi) {
    float3 l = zs::lumaP3();
    float Y = dot(s.rgb, l);
    float3 rgb = s.rgb;
    float Yf = Y;
    if (useBlur > 0.5f) {
        float bY = dot(blurred.rgb, l);
        // 在灯牌等强反差边缘，明亮一侧会主导高斯均值。仅在信号足够时
        // 保留部分本地色度；很暗的一侧仍按邻域去噪，不把单个噪点当作边缘。
        float localY = max(Y, 0.0f);
        float meanY = max(bY, 0.0f);
        float contrast = abs(localY - meanY) / (localY + meanY + yHi);
        float edge = smoothstep(0.32f, 0.75f, contrast);
        float reliable = smoothstep(yHi, 4.0f * yHi, localY);
        float3 chroma = (blurred.rgb - bY) * (Y / max(bY, 1e-5f));
        float3 average = float3(Y) + chroma * smoothstep(0.0f, yLo, meanY);
        rgb = mix(average, s.rgb, 0.65f * edge * reliable);
        Yf = mix(meanY, min(meanY, localY), edge);
    }
    float w = mix(1.0f, smoothstep(yLo, yHi, Yf), clamp(fade, 0.0f, 1.0f));
    return float4(float3(Y) + (rgb - float3(Y)) * w, s.a);
}

// 场景线性阶段：传感器到顶封顶 → 色温增益 × 全局曝光增益 × 光学暗角。
// 封顶：解码数据换算回传感器通道（a0/a1/a2，见 SensorHeadroom.swift），最高的那一路超过传感器到顶值 white 时，
// 三个通道按同一比例缩到 white（颜色比例不变）。超过到顶的部分是解码器按没满的通道猜出来的，不可信；
// 以前解码器自己把每个通道截在 1.0，这里换成“只截传感器真的满了的地方”，红、橙这类传感器没满的颜色保留真实数值。
// 暗角是 cos⁴ 型的平滑衰减：1/(1 + k²r²)²，没有任何圆形边界。
float4 zsSceneGrade(sampler src, float3 gains, float exposureGain, float2 center,
                    float invHalfDiag, float vignetteAmount, float white, float3 a0, float3 a1, float3 a2,
                    float3 lens, destination dest) {
    float4 px = src.sample(src.coord());
    // 离轴点扩散：越靠近边角，弧矢与切向的扩散半径差异越大。
    // 对称采样保持重心不偏移，中心与均匀区域不动。这里不推测景深。
    if (lens.x > 0.0f) {
        float2 p = dest.coord();
        float2 r = (p - center) * invHalfDiag;
        float rr = clamp(dot(r, r), 0.0f, 1.0f);
        // 中心用短半径对称采样，边缘过渡到径向扩散。共用原来四个采样。
        float2 axis = rr > 1e-6f ? r * rsqrt(rr) : float2(1.0f, 0.0f);
        float2 radial = lens.y * axis * sqrt(0.25f + 0.75f * rr);
        float2 tangent = float2(-radial.y, radial.x) * 0.62f;
        float3 sides = src.sample(src.transform(p + radial)).rgb
                     + src.sample(src.transform(p - radial)).rgb;
        float3 crossPair = src.sample(src.transform(p + tangent)).rgb
                         + src.sample(src.transform(p - tangent)).rgb;
        float3 local = 0.30f * sides + 0.20f * crossPair;
        float y = max(dot(px.rgb, zs::lumaP3()), 0.0f);
        float nearby = max(dot(local, zs::lumaP3()), 0.0f);
        // 微反差只调亮度，避免肤色边缘串色。灯芯、轮廓和深黑不额外扩散。
        float contrast = abs(nearby - y) / (nearby + y + 0.001f);
        float protect = 1.0f - smoothstep(0.055f, 0.24f, contrast);
        float amount = lens.z * protect * smoothstep(0.002f, 0.03f, y);
        px.rgb *= 1.0f + amount * (nearby - y) / max(y, 0.002f);
        px.rgb = mix(px.rgb, local, 0.36f * lens.x * smoothstep(0.05f, 1.0f, rr));
    }
    float3 raw = max(px.rgb, float3(0.0f));
    float m = zs::sensorMax(raw, a0, a1, a2);
    if (m > white) px.rgb = raw * (white / m);
    float3 rgb = px.rgb * gains * exposureGain;
    float2 d = (dest.coord() - center) * invHalfDiag;
    float t = 1.0f / (1.0f + 0.58f * dot(d, d));
    float v = mix(1.0f, t * t, clamp(vignetteAmount, 0.0f, 1.0f));
    return float4(rgb * v, px.a);
}

// ---- 胶片光学：柔光（漫射）+ 光晕（片基反射），见 ImagePipeline.applyFilmOptics ----
// 第一步：过曝程度，写进 r 通道（之后模糊成“周围过曝面积比例”）
float4 zsClipMask(sample_t s, float clipLevel) {
    float t = zs::clipAmount(max(s.rgb, float3(0.0f)), clipLevel);
    return float4(t, t, t, 1.0f);
}

// 第二步：散射源 = 场景线性颜色 × 补回的能量（只用来做散射，图像本身不改）
float4 zsScatterSource(sample_t s, sample_t frac, float clipLevel) {
    float3 rgb = max(s.rgb, float3(0.0f));
    return float4(rgb * zs::scatterBoost(rgb, frac.r, clipLevel), 1.0f);
}

// 第三步：按散射源的多级模糊合成。全部在场景线性光里、套胶片曲线 / LUT 之前做（和真实胶片一样：先散射、后显影）。
// · 柔光：一小部分光被散射到大范围（长边 1%、3%、8% 三级）。能量守恒：均匀区域完全不变，
//   亮处分出去的光落到周围——灯和窗边有柔和的光晕、暗部靠近亮处稍微发亮，没有亮度门槛，所以没有硬边。
//   过曝像素按“真实亮度”扣掉散射出去的部分再折回记录值，所以光源中心不会被扣暗。
// · 光晕：穿过乳剂的光被片基背面反射回来，从背后再曝光最底层的感红层（少量到感绿层），范围更小（0.3%–3%）。
//   只在“周围比自己亮”的地方加（真实胶片里亮处那一层本来就曝光满了），所以亮处中心不会变粉、不会整体偏红；
//   分通道：红多、绿少、蓝没有，自然是红橙色，而且蓝色的光源几乎没有红晕（和真实胶片一样）。
float4 zsFilmScatter(sample_t base, sample_t frac, sample_t bl, sample_t h,
                     float clipLevel, float bloom, float3 halation) {
    float3 rgb = base.rgb;
    float boost = zs::scatterBoost(max(rgb, float3(0.0f)), frac.r, clipLevel);
    float3 S = max(rgb, float3(0.0f)) * boost;
    // 已经剪白的灯芯有剩余光量，不能因为散射反而变成暗点。
    float3 scattered = bl.rgb / boost - max(rgb, float3(0.0f));
    float clipped = zs::clipAmount(max(rgb, float3(0.0f)), clipLevel);
    float3 o = rgb + bloom * (scattered - clipped * min(scattered, float3(0.0f)));
    // 只有周围的光比该处更亮才有可见的二次曝光。用亮度差约束逐通道差，
    // 避免等亮红绿交界处、白墙细纹和暗处噪声也被描上红边。
    float3 luma = zs::lumaP3();
    float incident = dot(h.rgb, luma);
    float excess = incident - dot(S, luma);
    float visibility = smoothstep(0.0f, 0.40f * incident + 0.002f, excess);
    o += halation * max(h.rgb - S, float3(0.0f)) * (visibility / boost);
    return float4(o, base.a);
}

// 散射层的三级权重由 ImagePipeline 传入。
// 在缩小的图上做，再放大回原尺寸（这些都是很柔的大范围光，缩小不损失细节）。
// RAW 成片：正常解码（lo，苹果解码器把每个通道截在 1.0）和少曝解码（hi × scale，不截）合并。
// 正常解码的最大通道在 a…b 之间平滑换成少曝解码；以下完全是正常解码，以上完全是少曝解码。见 RAWDeveloper.headroomEV。
float4 zsHeadroomMerge(sample_t lo, sample_t hi, float scale, float a, float b) {
    float m = max(lo.r, max(lo.g, lo.b));
    float w = smoothstep(a, b, m);
    return float4(mix(lo.rgb, hi.rgb * scale, w), lo.a);
}
float4 zsMix3(sample_t a, sample_t b, sample_t c, float3 w) {
    return float4(w.x * a.rgb + w.y * b.rgb + w.z * c.rgb, 1.0f);
}

// 全局色调：亮度走 log 空间 S 曲线，色度按比例保持（色相不变），
// 饱和度调整带“自适应收敛”（越饱和的颜色加得越少），高光渐进走向白色，最后做平滑色域映射。
// keepHue > 0.5：减淡时保持 Oklab 色相。但传感器快到顶时（最后 1 档，和原生胶片算法同一个起点 fadeStart），
// 有一个通道已经被截住，解码出来的颜色本身就偏了（合成测试：蓝色离到顶 1 档时解码器输出已偏 −5°，0.5 档时偏 −28°），
// 这时把色相“换回”只会把错的色相保住，所以按离到顶的距离逐渐不换，回到原来的减淡方式。
// skinAmount：肤色去黄的强度（0 = 关，1 = 默认，见 zs::skinDeYellow），最先做，后面的处理都以去黄后的颜色为准。
float4 zsTone(sample_t s, float c, float S, float G, float capKnee,
              float saturation, float gamutKnee, float pathToWhite, float keepHue,
              float clipLevel, float fadeStart, float3 a0, float3 a1, float3 a2, float skinAmount) {
    float3 rgb = zs::skinDeYellow(s.rgb, skinAmount);
    float Y = dot(rgb, zs::lumaP3());
    if (Y <= 1e-7f) return float4(0.0f, 0.0f, 0.0f, s.a);
    float Yo = zs::toneCurve(Y, c, S, G, capKnee);
    float3 d0 = rgb * (Yo / Y) - Yo;
    float x = zs::relativeChroma(Yo, d0);
    float satEff = saturation;
    if (saturation > 1.0f) {
        satEff = 1.0f + (saturation - 1.0f) * (1.0f - smoothstep(0.0f, 1.0f, x));
    }
    float3 d = d0 * satEff;
    d *= 1.0f - pathToWhite * smoothstep(0.55f, 1.0f, Yo);
    float3 o = zs::compressChroma(Yo, d, gamutKnee);
    // 只有真的减淡 / 改了饱和度的像素才校正色相（见 zs::keepOklabHue）
    if (keepHue > 0.5f && distance(o, Yo + d0) > 1e-6f) {
        float m = zs::sensorMax(max(rgb, float3(0.0f)), a0, a1, a2);
        float trust = 1.0f - smoothstep(fadeStart * clipLevel, clipLevel, m);
        o = zs::keepOklabHue(rgb, o, false, trust);
    }
    return float4(o, s.a);
}

// 原生版胶片风格的输入：场景线性（Display P3）→ 按“相对中灰的档数”对数编码到 0…1，交给原生版 LUT。
// - contrastK：对比度滑块，在亮度的档数上围绕中灰缩放（颜色比例不变）；
// - saturation：在线性空间缩放色度，加饱和时限制在不出现负值的范围内；
// - clipLevel：传感器白点（场景单位）。任一通道接近它时颜色已不可信（另外两个通道还在涨，会出现
//   天空发青、肤色发黄这类假色），这里在最后 1 档内平滑地往中性（最大通道）靠；变白由 zsClipFade 在输出端完成。
//   深红、深蓝这类“亮度远低于最大通道”的颜色不这样做（见 zs::whitePathWeight），保持本色。
float4 zsLogEncode(sample_t s, float lo, float span, float contrastK, float saturation, float clipLevel, float fadeStart,
                   float3 a0, float3 a1, float3 a2, float2 film) {
    float3 rgb = max(s.rgb, float3(0.0f));
    float m = zs::sensorMax(rgb, a0, a1, a2);
    float w = smoothstep(fadeStart * clipLevel, clipLevel, m) * zs::whitePathWeight(rgb);

    float Y = dot(rgb, zs::lumaP3());
    if (Y > 1e-9f) {
        if (contrastK != 1.0f) {
            rgb *= pow(Y / 0.18f, contrastK - 1.0f);
            Y = dot(rgb, zs::lumaP3());
        }
        if (saturation != 1.0f) {
            float3 d = rgb - Y;
            float k = saturation;
            float dmin = min(d.r, min(d.g, d.b));
            if (k > 1.0f && dmin < 0.0f) k = min(k, max(1.0f, Y / -dmin));
            rgb = max(Y + d * k, float3(0.0f));
        }
    }

    // 用中灰相对曝光调节感色层之间的响应。中性轴和亮度保持不变。
    // 彩负片暗部收色、亮部红层滚降较慢；反转片中间调颜色更浓。
    if (abs(film.y) > 0.0f && Y > 1e-7f) {
        float ev = log2(Y / 0.18f);
        float toe = 1.0f - smoothstep(-5.0f, -1.0f, ev);
        float shoulder = smoothstep(0.35f, 3.8f, ev);
        float3 slope = film.y > 0.0f
            ? 1.0f - toe * float3(0.17f, 0.12f, 0.08f) - shoulder * float3(0.04f, 0.10f, 0.16f)
            : 1.0f + (1.0f - toe - shoulder) * float3(0.04f, 0.025f, 0.05f)
              - 0.06f * toe - 0.04f * shoulder;
        float3 color = (rgb - Y) * slope;
        color -= dot(color, zs::lumaP3());
        float low = min(color.r, min(color.g, color.b));
        color *= min(1.0f, Y / max(-low, 1e-8f));
        rgb = mix(rgb, Y + color, abs(film.y));
    }
    float m2 = max(rgb.r, max(rgb.g, rgb.b));
    // 剪切前保留未饱和通道的明暗差，降低直接取最大通道引起的亮度平台。
    float achromatic = mix(m2, dot(rgb, zs::lumaP3()), 0.60f * film.x);
    rgb = mix(rgb, float3(achromatic), w);
    float3 v = (log2(max(rgb, float3(1e-9f)) / 0.18f) - lo) / span;
    v = clamp(v, 0.0f, 1.0f);
    return float4(v, s.a);
}

// 原生版 LUT 之后：传感器快到顶的地方（同 zsLogEncode 的权重）在近似感知均匀的 γ2.2 空间里平滑淡到白，
// 这样到顶处是干净的白，过渡约 1 档，不会出现一圈灰色平台或突然跳白。
float4 zsClipFade(sample_t o, sample_t scene, sample_t source, float white, float clipLevel, float fadeStart, float3 a0, float3 a1, float3 a2, float emulsion) {
    float3 rgb = max(scene.rgb, float3(0.0f));
    float m = zs::sensorMax(rgb, a0, a1, a2);
    float w = smoothstep(fadeStart * clipLevel, clipLevel, m) * zs::whitePathWeight(rgb);
    // 强红光容易被 LUT 推到近白的粉色，即使传感器还没到顶。
    // 只在输入红色占优且输出已进入高光时，沿等亮度方向轻收彩度。
    float3 graded = o.rgb;
    float y = dot(graded, zs::lumaP3());
    if (y > 0.42f && rgb.r > 1e-6f) {
        float redShare = (rgb.r - max(rgb.g, rgb.b)) / rgb.r;
        float rolloff = smoothstep(0.28f, 0.65f, redShare) * smoothstep(0.42f, 0.68f, y);
        graded = mix(graded, float3(y), 0.20f * emulsion * rolloff);
    }
    float3 result = graded;
    if (w > 0.0f) {
        // 低彩度的云层延缓提白。高彩度时单通道先饱和，继续保色反而会放大
        // 解码偏色（尤其是青色），所以平滑转向更快的消色。固定色度时 k > -1，
        // 曲线单调、端点不变，关闭质感时恢复原始权重。
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        float chroma = (peak - min(rgb.r, min(rgb.g, rgb.b))) / max(peak, 1e-7f);
        float k = mix(1.25f, -0.45f, smoothstep(0.16f, 0.44f, chroma));
        w /= 1.0f + k * emulsion * (1.0f - w);
        float3 g = pow(max(graded, float3(0.0f)), float3(1.0f / 2.2f));
        g = mix(g, float3(1.0f), w);
        result = pow(g, float3(2.2f));
    }
    // 用未加暗角、柔光或曝光增益的线性原图判断余量，防止剪白的天空在边角重新变灰。
    // 近白时保留最暗通道里尚存的纹理，三通道等比例调整；饱和彩色光源沿用原来的消色路径。
    float neutral = min(result.r, min(result.g, result.b));
    const float knee = 0.67f;
    if (emulsion > 0.0f && neutral > knee) {
        float3 raw = max(source.rgb, float3(0.0f));
        float low = min(raw.r, min(raw.g, raw.b));
        float high = max(raw.r, max(raw.g, raw.b));
        float confidence = smoothstep(0.35f, 0.65f, low / max(high, 1e-7f));
        float headroom = 1.0f - smoothstep(0.883f, 1.0f, low / white);
        float shoulder = smoothstep(knee, 1.0f, neutral);
        result *= 1.0f - 0.20f * emulsion * confidence * shoulder * headroom;
    }
    return float4(result, o.a);
}

// 平滑色域映射到 sRGB（toSRGB > 0.5）或 Display P3 的 [0,1] 范围内。
// 输入输出都是线性 Display P3（工作空间）。
// keepHue > 0.5：收色域时保持 Oklab 色相（见 zs::keepOklabHue）；只有真的被收了的像素才校正。
float4 zsGamutCompress(sample_t s, float toSRGB, float knee, float keepHue) {
    if (toSRGB > 0.5f) {
        float3 l = zs::p3ToSRGB(s.rgb);
        float3 o = zs::gamutCompress(l, zs::luma709(), knee);
        if (keepHue > 0.5f && distance(o, l) > 1e-6f) o = zs::keepOklabHue(l, o, true, 1.0f);
        return float4(zs::sRGBToP3(o), s.a);
    }
    float3 o = zs::gamutCompress(s.rgb, zs::lumaP3(), knee);
    if (keepHue > 0.5f && distance(o, s.rgb) > 1e-6f) o = zs::keepOklabHue(s.rgb, o, false, 1.0f);
    return float4(o, s.a);
}

// 在显示线性光中轻抬中间调。统一缩放 RGB，防止任何输出色域通道被推过白点。
float4 zsLiftMidtones(sample_t s, float toSRGB) {
    float y = dot(s.rgb, zs::lumaP3());
    float weight = smoothstep(0.012f, 0.085f, y) * (1.0f - smoothstep(0.22f, 0.72f, y));
    float3 outputRGB = toSRGB > 0.5f ? zs::p3ToSRGB(s.rgb) : s.rgb;
    float peak = max(outputRGB.r, max(outputRGB.g, outputRGB.b));
    float headroom = max(1.0f / max(peak, 0.0001f), 1.0f);
    return float4(s.rgb * min(1.0f + 0.25f * weight, headroom), s.a);
}

// 胶片颗粒：共享的银粒结构和微弱的彩色染料云。黑白片仅保留共享亮度。
// 强度随亮度变化：中间调最强，深暗部和高光弱。
float4 zsGrain(sampler src, float amount, float cell, float seed, float2 origin, float2 film, destination dest) {
    float4 px = src.sample(src.coord());
    float Y = max(dot(px.rgb, zs::lumaP3()), 0.0f);
    float L = clamp(pow(Y, 1.0f / 2.2f), 0.0f, 1.0f);
    float w = pow(clamp(4.0f * L * (1.0f - L), 0.0f, 1.0f), 0.8f);
    float n = zs::grainNoise(dest.coord() - origin, cell, uint(seed), L, film);
    // 正负颗粒等幅，避免指数增益抬高中灰；限制极端峰值，减少高光亮点。
    float f = 1.0f + 0.5f * tanh(n * amount * 0.305f * w);
    float3 outRGB = px.rgb * f;
    if (film.x > 0.0f) {
        // 独立的颗粒团簇场改变局部方差，避免整片天空纹理过于均匀。
        float2 q = (dest.coord() - origin) / max(cell * 1.65f, 1.0f);
        float cluster = zs::valueNoise(q * 0.26f, uint(seed) + 4243u);
        outRGB += px.rgb * ((f - 1.0f) * cluster * (0.38f - 0.18f * L) * film.x);
        if (abs(film.y) > 0.0f) {
            float2 rotated = float2(0.6f*q.x - 0.8f*q.y, 0.8f*q.x + 0.6f*q.y);
            float3 cloud = float3(zs::valueNoise(q, uint(seed) + 17681u), 0.0f,
                                  zs::valueNoise(rotated, uint(seed) + 35731u));
            cloud -= dot(cloud, zs::lumaP3());
            float density = max(0.0f, min(px.r, min(px.g, px.b)));
            outRGB += cloud * (density * w * amount * abs(film.y) * 0.016f * min(cell, 1.0f));
        }
    }
    return float4(outRGB, px.a);
}

// 量化前的三角分布（TPDF）抖动，幅度 ±1 LSB，在输出编码空间中施加，用来消除天空和渐变的色带。
float4 zsDither(sampler src, float amplitude, float seed, destination dest) {
    float4 px = src.sample(src.coord());
    int2 p = int2(floor(dest.coord()));
    uint sd = uint(seed);
    float3 a = float3(zs::rand2(p, sd),         zs::rand2(p, sd + 1013u), zs::rand2(p, sd + 2027u));
    float3 b = float3(zs::rand2(p, sd + 3041u), zs::rand2(p, sd + 4057u), zs::rand2(p, sd + 5077u));
    return float4(px.rgb + (a + b - 1.0f) * amplitude, px.a);
}

// 取景框过曝警告（斑马纹）：相机视频流里到顶的地方画斜纹。只用于显示，不进入照片。
float4 zsZebra(sampler img, sampler video, float threshold, float phase, destination dest) {
    float4 o = img.sample(img.coord());
    float4 v = video.sample(video.coord());
    float m = max(v.r, max(v.g, v.b));
    if (m < threshold) return o;
    float2 d = dest.coord();
    float t = fract((d.x + d.y) / 16.0f + phase);
    float3 stripe = t < 0.5f ? float3(1.0f) : float3(0.0f);
    return float4(mix(o.rgb, stripe, 0.6f), o.a);
}

// 峰值对焦：相机视频流里清晰的边缘（3×3 Sobel，感知亮度）描上颜色。只用于手动对焦时显示，不进入照片。
float4 zsPeaking(sampler img, sampler video, float threshold, float4 color, destination dest) {
    float4 o = img.sample(img.coord());
    float2 d = dest.coord();
    float a = zs::peakLuma(video, d + float2(-1, -1)), b = zs::peakLuma(video, d + float2(0, -1)), c = zs::peakLuma(video, d + float2(1, -1));
    float l = zs::peakLuma(video, d + float2(-1, 0)),                                          r = zs::peakLuma(video, d + float2(1, 0));
    float e = zs::peakLuma(video, d + float2(-1, 1)),  f = zs::peakLuma(video, d + float2(0, 1)),  g = zs::peakLuma(video, d + float2(1, 1));
    float gx = (c + 2.0f * r + g) - (a + 2.0f * l + e);
    float gy = (e + 2.0f * f + g) - (a + 2.0f * b + c);
    float mag = 0.25f * sqrt(gx * gx + gy * gy);     // 1/4：一条对比度为 C 的清晰边缘约得到 C
    float w = smoothstep(threshold, threshold * 1.6f, mag);
    return float4(mix(o.rgb, color.rgb, 0.85f * w), o.a);
}

} // namespace coreimage
} // extern "C"
