"""Write a local comparison gallery for simulator-rendered synthetic RAW outputs."""
import html
import json
import pathlib
import sys

directory = pathlib.Path(sys.argv[1])
mode = html.escape(sys.argv[2]) if len(sys.argv) > 2 else "iOS 模拟器"
metrics_file = directory / "measurements.json"
measurements = json.loads(metrics_file.read_text()) if metrics_file.exists() else {}
panels = []
for original in sorted(directory.glob("*-original.jpg")):
    scene = original.name.removesuffix("-original.jpg")
    styled = directory / (scene + "-early-iphone.jpg")
    if not styled.is_file():
        continue
    values = ", ".join(f"{x:.4f}" for x in measurements.get(scene, []))
    panels.append(f"""<section><h2>{html.escape(scene)}</h2><div class="grid">
    <figure><img src="{html.escape(original.name)}" alt=""><figcaption>原片</figcaption></figure>
    <figure><img src="{html.escape(styled.name)}" alt=""><figcaption>Early iPhone</figcaption></figure>
    </div><p>原片六点线性红通道读数 {html.escape(values)}</p></section>""")

document = """<!doctype html><html lang="zh-Hans"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>零锐化相机 · MODE 成像对照</title>
<style>
body{font:16px system-ui,sans-serif;background:#14171b;color:#ece8e1;margin:auto;max-width:1000px;padding:24px}
.grid{display:grid;grid-template-columns:1fr 1fr;gap:12px} section{border-top:1px solid #43403b;margin:24px 0}
img{width:100%;display:block}figure{margin:0}figcaption,p{color:#ccc5b8}figcaption{margin-top:6px}
</style><h1>零锐化相机 · MODE 成像对照</h1>
<p>输入为从已知 RGB 值合成的 RGGB DNG。结果不包含实拍的测光、白平衡及镜头特性。</p>"""
if panels:
    document += "".join(panels)
else:
    document += "<p>本次流程未生成可比较的照片。请查看 simulator.log。</p>"
films = sorted(directory.glob("film-*.jpg"))
if films:
    document += '<section><h2>逆光场景 · 内置滤镜</h2><a href="density.csv">灰阶测量 CSV</a><div class="grid">'
    for film in films:
        document += f'<figure><img src="{html.escape(film.name)}" alt=""><figcaption>{html.escape(film.stem[5:])}</figcaption></figure>'
    document += '</div></section>'
(directory / "index.html").write_text(document.replace("MODE", mode), encoding="utf-8")
