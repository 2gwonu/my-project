"""做一组盲测图（给 docs/blindtest 网页用）。

用法：
  python3 make_set.py --id 2026-12-v2 --title "12 月：新版 vs 拍摄时版本 vs 系统相机" \
      --cand "新版 1f61000=out/compare/{scene}__original.jpg" \
      --cand "拍摄时的版本=compare-set/{scene}/app.jpg" \
      --cand "系统相机=compare-set/{scene}/system.*" \
      [--scenes 01_window_portrait,04_blue_sky_clouds] [--note "说明"] [--max 2048]

- 每个 --cand 是“显示名=路径模板”，模板里的 {scene} 换成场景文件夹名，可以用 * 通配。
- 不给 --scenes 时，用第一个候选能找到的所有场景；某个场景缺图的候选在这个场景里不参加比较。
- 图片缩到长边 --max 像素（默认 2048），JPEG 质量 92，**保留原来的色彩描述文件（ICC）**，不做任何调色。
  打不开的格式（例如 HEIC，Pillow 不支持）原样复制：iPhone 的 Safari 能直接显示 HEIC。
- 输出到 docs/blindtest/sets/<id>/，文件名是随机的（从网址看不出是哪个版本），
  并把这组加进 docs/blindtest/sets/index.json。
- 版本名写在 manifest.json 里：网页做完之前不显示，但直接打开这个文件能看到，测试时别去看。
"""
import argparse, glob, json, os, secrets, shutil, sys
from PIL import Image

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..'))
SETS = os.path.join(ROOT, 'docs', 'blindtest', 'sets')

ap = argparse.ArgumentParser()
ap.add_argument('--id', required=True)
ap.add_argument('--title', required=True)
ap.add_argument('--note', default='')
ap.add_argument('--cand', action='append', required=True, help='显示名=路径模板（含 {scene}）')
ap.add_argument('--scenes', default='')
ap.add_argument('--names', default='', help='场景显示名：id=名字,id=名字')
ap.add_argument('--max', type=int, default=2048)
a = ap.parse_args()

cands = []
for c in a.cand:
    label, _, tpl = c.partition('=')
    if not tpl:
        sys.exit(f'--cand 格式不对：{c}（要写成 显示名=路径模板）')
    cands.append((label.strip(), tpl.strip()))

def find(tpl, scene):
    hits = sorted(glob.glob(tpl.replace('{scene}', scene)))
    return hits[0] if hits else None

if a.scenes:
    scenes = [s for s in a.scenes.split(',') if s]
else:
    import re
    first = cands[0][1]
    rx = re.escape(first).replace(re.escape('{scene}'), '(?P<s>[^/]+)').replace(r'\*', '[^/]*')
    scenes = sorted({m.group('s') for p in glob.glob(first.replace('{scene}', '*'))
                     if (m := re.fullmatch(rx, p))})
names = dict(kv.split('=', 1) for kv in a.names.split(',') if '=' in kv)

out = os.path.join(SETS, a.id)
if os.path.exists(out):
    shutil.rmtree(out)
os.makedirs(out)
keys = [chr(ord('A') + i) for i in range(len(cands))]
manifest = {'title': a.title, 'note': a.note,
            'candidates': {k: {'label': l} for k, (l, _) in zip(keys, cands)}, 'scenes': []}

def put(src):
    name = secrets.token_hex(6)
    try:
        im = Image.open(src)
        icc = im.info.get('icc_profile')
        im = im.convert('RGB')
        s = a.max / max(im.size)
        if s < 1:
            im = im.resize((round(im.width * s), round(im.height * s)), Image.LANCZOS)
        dst = name + '.jpg'
        im.save(os.path.join(out, dst), quality=92, subsampling=0, icc_profile=icc)
    except Exception:
        dst = name + os.path.splitext(src)[1].lower()
        shutil.copyfile(src, os.path.join(out, dst))
    return dst

for sc in scenes:
    imgs = {}
    for k, (_, tpl) in zip(keys, cands):
        p = find(tpl, sc)
        if p:
            imgs[k] = put(p)
    if len(imgs) >= 2:
        manifest['scenes'].append({'id': sc, 'name': names.get(sc, sc), 'images': imgs})
    else:
        print(f'跳过 {sc}：能比较的图不到两张')

if not manifest['scenes']:
    shutil.rmtree(out)
    sys.exit('一个场景都没有，什么都没做')
json.dump(manifest, open(os.path.join(out, 'manifest.json'), 'w'), ensure_ascii=False, indent=1)

idx_path = os.path.join(SETS, 'index.json')
idx = json.load(open(idx_path)) if os.path.exists(idx_path) else {'sets': []}
idx['sets'] = [s for s in idx['sets'] if s['id'] != a.id]
idx['sets'].insert(0, {'id': a.id, 'title': a.title, 'note': a.note})
json.dump(idx, open(idx_path, 'w'), ensure_ascii=False, indent=1)
n = sum(len(s['images']) * (len(s['images']) - 1) // 2 for s in manifest['scenes'])
print(f'完成：{len(manifest["scenes"])} 个场景，{n} 题 → {out}')
