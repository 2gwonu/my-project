import numpy as np, sys, os, json
sys.path.insert(0,os.path.dirname(__file__))
from opt2 import *
rows=table(); N=len(rows)
rng=np.random.default_rng(7); idx=rng.permutation(N); folds=np.array_split(idx,5)
def mae(p,sel=None):
    e=err(rows if sel is None else [rows[i] for i in sel],p); return np.mean(abs(e))
def refine(p,sel,steps=3):
    p=dict(p)
    for _ in range(steps):
        for k,(lo,hi) in SP.items():
            best=mae(p,sel); span=(hi-lo)*0.15
            for v in [p[k]-span,p[k]+span,p[k]-span/3,p[k]+span/3]:
                v=float(np.clip(v,lo,hi)); q=dict(p); q[k]=v; m=mae(q,sel)
                if m<best: best=m; p=q
    return p
start=json.load(open(os.path.dirname(__file__)+'/top2.json'))[0]
cv=[]
for k in range(5):
    tr=np.setdiff1d(idx,folds[k]); p=refine(start,tr,2); cv.append(mae(p,folds[k]))
print('细调后交叉验证误差',round(np.mean(cv),3),[round(c,3) for c in cv],flush=True)
p=refine(start,None,3); e=err(rows,p)
print('全部数据细调结果',round(np.mean(abs(e)),3),'偏差',round(e.mean(),3),'>1档',round(np.mean(abs(e)>1)*100),'%')
print({k:round(v,3) for k,v in p.items()})
json.dump(p,open(os.path.dirname(__file__)+'/best.json','w'))
