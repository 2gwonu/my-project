import numpy as np, sys, os, json
sys.path.insert(0,os.path.dirname(__file__))
from absl import *
rng=np.random.default_rng(1)
def ae_abs(r,a=-1.0,b=0.13,L0=0.0,lo=-1.5,hi=0.7,up=0.5,small=1/3,large=1.5,mix=0.0,ft=0.125,floor=0.25,cap=2.0,useabs=True,dark_old=False):
    s=r['s']
    if useabs:
        off=float(np.clip(a+b*(r['Lmed']-L0),lo,hi)); dark=1.0
    else:
        off=0.0; dark=min(max((s['med']/0.02)**0.25,0.6),1)
    evMid=np.log2(0.18*dark/s['med'])+off; g=2**evMid
    sHi=sHi_ratio(evMid)/g
    frac=(len(s['un'])-np.searchsorted(s['un'],sHi))/s['n']; lb=ss(0.03,0.20,frac)
    if s['isClip']: evH=min(max(s['evHi'],evMid-large*lb),evMid)
    else: evH=min(max(s['evHi'],evMid-(small+(large-small)*lb)),evMid+up)
    if mix>0:
        c=np.minimum(s['cy'],s['med']*2**cap); o=np.minimum(s['oy'],s['med']*2**cap)
        cw=0.6*c.mean()+0.4*o.mean() if len(c) and len(o) else s['med']
        evF=np.log2(ft*dark/cw)+off; meter=evMid-mix*max(evMid-evF,0)
        ev=max(min(meter,evH),min(evH,evMid)-floor)
    else: ev=evH
    return float(np.clip(ev,-3,6))
def err(rows,p): return np.array([np.log2(key_at(r['s'],ae_abs(r,**p))/r['t']) for r in rows])
SP=dict(a=(-2.0,0.5),b=(0.0,0.3),lo=(-2.5,-0.5),hi=(0.0,1.5),up=(0.0,1.5),small=(0.0,0.8),large=(0.5,2.5),mix=(0.0,0.8),ft=(0.1,0.2),floor=(0.0,0.8),cap=(1.0,3.5))
if __name__=='__main__':
    rows=table(); N=len(rows); print('图像',N,flush=True)
    inter=[]
    for r in rows:
        ex=r['ex']
        for i in range(5): inter.append(abs(np.log2(ex[i]/np.exp(np.mean(np.log(np.delete(ex,i)))))))
    print('修图师之间平均分歧',round(np.mean(inter),3))
    cur=dict(useabs=False,mix=0.5,floor=0.25,cap=2.0)
    cands=[cur,dict(useabs=False)]+[ {k:float(rng.uniform(*v)) for k,v in SP.items()} for _ in range(int(sys.argv[1]))]
    # 也加上只有绝对亮度、不用胶片测光的子空间
    cands+=[dict({k:float(rng.uniform(*v)) for k,v in SP.items()},mix=0.0) for _ in range(int(sys.argv[1])//2)]
    E=[err(rows,p) for p in cands]
    idx=rng.permutation(N); folds=np.array_split(idx,5); cv=[]; picks=[]
    for k in range(5):
        te=folds[k]; tr=np.setdiff1d(idx,te)
        best=min(range(len(cands)),key=lambda i: np.mean(abs(E[i][tr])))
        cv.append(np.mean(abs(E[best][te]))); picks.append(best)
    print('当前版 平均误差',round(np.mean(abs(E[0])),3),' 偏差',round(E[0].mean(),3), ' 误差>1档',round(np.mean(abs(E[0])>1)*100),'%')
    print('交叉验证（没见过的照片）平均误差',round(np.mean(cv),3),[round(c,3) for c in cv])
    order=np.argsort([np.mean(abs(e)) for e in E])
    for i in order[:6]:
        e=E[i]; print(round(np.mean(abs(e)),3),round(e.mean(),3),'误差>1档',round(np.mean(abs(e)>1)*100),'%',{k:(round(v,3) if isinstance(v,float) else v) for k,v in cands[i].items()})
    json.dump([cands[i] for i in order[:20]],open(os.path.dirname(__file__)+'/top2.json','w'))
