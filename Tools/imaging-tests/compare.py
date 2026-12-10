"""把这次的 metrics.json 和仓库里的基准（上一个确认过的版本）比较，写出对比表；有退步时以失败退出。

用法：python3 compare.py 基准.json 这次的metrics.json [输出.md]

规则：
- 每项指标越小越好；比基准差超过该项允许的波动（tol）= 退步。
- 只有 gate = true 的指标参与“能不能合并”的判断；其他只列出来参考。
- 基准里有、这次没有的指标也算问题（测试没跑完或场景丢了，不能当成没退步）。
- 基准文件不存在时：只列出这次的数值，不判断（第一次建立基准）。

更新基准：确认这次的变化是想要的（客观指标的取舍写进 README，并经过盲测）以后，
把 CI 日志里打印的 metrics.json 存成 Tools/imaging-tests/baseline.json 提交。
"""
import json, os, sys

base_path, cur_path = sys.argv[1], sys.argv[2]
out_md = sys.argv[3] if len(sys.argv) > 3 else None
cur = json.load(open(cur_path))['metrics']
lines = ['## 客观指标：和基准版本对比\n']

if not os.path.exists(base_path):
    lines.append('还没有基准（Tools/imaging-tests/baseline.json），这次只列出数值。\n')
    lines.append('| 指标 | 数值 |\n|---|---|')
    for k in sorted(cur):
        lines.append(f"| {cur[k]['label']} | {cur[k]['value']} |")
    text = '\n'.join(lines)
    print(text)
    if out_md:
        open(out_md, 'w').write(text)
    sys.exit(0)

base = json.load(open(base_path))
base = base.get('metrics', base)
worse, better, missing = [], [], []
rows = []
for k in sorted(set(base) | set(cur)):
    b, c = base.get(k), cur.get(k)
    if c is None:
        if b.get('gate', True):
            missing.append(k)
        rows.append((b['label'], b['value'], '缺失', '❌ 这次没有这项' if b.get('gate', True) else '这次没有（参考项，不判定）'))
        continue
    if b is None:
        rows.append((c['label'], '-', c['value'], '新指标'))
        continue
    d = c['value'] - b['value']
    tol = b.get('tol', c.get('tol', 0))
    if d > tol:
        mark = '❌ 退步' if c.get('gate', True) else '⚠️ 变差（参考项）'
        if c.get('gate', True):
            worse.append(k)
    elif d < -tol:
        mark = '✅ 改善'
        better.append(k)
    else:
        mark = '持平'
    rows.append((c['label'], b['value'], c['value'], mark))

lines.append(f'退步 {len(worse)} 项，缺失 {len(missing)} 项，改善 {len(better)} 项（共 {len(cur)} 项；越小越好）\n')
lines.append('| 指标 | 基准 | 这次 | 判断 |\n|---|---|---|---|')
# 退步和改善排在前面
order = {'❌': 0, '⚠': 1, '✅': 2}
rows.sort(key=lambda r: order.get(str(r[3])[:1], 3))
for r in rows:
    lines.append(f'| {r[0]} | {r[1]} | {r[2]} | {r[3]} |')
text = '\n'.join(lines)
print(text)
if out_md:
    open(out_md, 'w').write(text)
sys.exit(1 if (worse or missing) else 0)
