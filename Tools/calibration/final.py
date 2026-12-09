import numpy as np, sys, os, json
sys.path.insert(0,os.path.dirname(__file__))
from opt2 import *
rows=table()
FINAL=dict(a=-0.5,b=0.14,lo=-2.4,hi=1.5,up=0.3,small=0.8,large=2.5,mix=0.8,ft=0.12,floor=0.4,cap=3.5)
CUR=dict(useabs=False,mix=0.5,floor=0.25,cap=2.0)
OLD=dict(useabs=False,up=1.0)
L=np.array([r['Lmed'] for r in rows])
res={}
for lab,p in [('最早版',OLD),('当前版',CUR),('新版',FINAL)]:
    e=err(rows,p); res[lab]=e
    print(f'{lab}: 平均误差 {np.mean(abs(e)):.2f} 档  偏差 {e.mean():+.2f}  误差>1档 {np.mean(abs(e)>1)*100:.0f}%')
inter=[]
for r in rows:
    for i in range(5): inter.append(abs(np.log2(r['ex'][i]/np.exp(np.mean(np.log(np.delete(r['ex'],i)))))))
print(f'修图师之间: {np.mean(inter):.2f} 档')
for lo,hi,lab in [(-99,2,'夜景/很暗室内'),(2,8,'室内'),(8,11,'阴天/明亮室内'),(11,99,'晴天户外/雪')]:
    m=(L>=lo)&(L<hi)
    print(f'  {lab:10s} {m.sum():3d}张  '+'  '.join(f"{k} 偏差{v[m].mean():+.2f}/误差{np.mean(abs(v[m])):.2f}" for k,v in res.items()))
