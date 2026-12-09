import numpy as np, glob, os, sys, json
sys.path.insert(0,os.path.dirname(__file__))
from models import *
from expo import load_all, key
rng=np.random.default_rng(0)
C=1.25
def prep(img):
    H,W,_=img.shape; px=img.reshape(-1,3); y=np.maximum(px@LP3,1e-6); clipm=px.max(1)>=0.97
    yy,xx=np.mgrid[0:H,0:W]; cen=((((xx+0.5)/W*2-1)**2+(((yy+0.5)/H*2-1))**2)<=0.36).ravel()
    lum=np.sort(y); un=np.sort(y[~clipm]); n=len(y)
    pct=lambda l,p: l[int(round(p*(len(l)-1)))] if len(l) else 1e-6
    med=pct(lum,.5); isClip=clipm.mean()>0.003; p995=pct(un if isClip else lum,.995)
    evHi=8.0
    for e in np.arange(-4,8,1/32):
        if TC(C,2**e).d(p995*2**e)>=lin(0.90): evHi=e;break
    sub=y[rng.choice(n,min(n,6000),replace=False)]
    return dict(med=med,isClip=isClip,evHi=evHi,un=un,n=n,cy=y[(~clipm)&cen],oy=y[(~clipm)&~cen],sub=sub)
_tabs={}
def sHi_ratio(ev):
    # sHi*g 只取决于 g（白点 = g）：缓存
    k=round(ev*16)/16
    if k not in _tabs: _tabs[k]=scene_for_display(C,2**k,lin(0.88))
    return _tabs[k]
def ae_fast(s,mid=0.18,up=0.5,mix=0.0,ft=0.125,floor=0.25,cap=2.0,small=1/3,large=1.5):
    dark=min(max((s['med']/0.02)**0.25,0.6),1)
    evMid=np.log2(mid*dark/s['med']); g=2**evMid
    sHi=sHi_ratio(evMid)/g
    frac=(len(s['un'])-np.searchsorted(s['un'],sHi))/s['n']; lb=ss(0.03,0.20,frac)
    if s['isClip']: evH=min(max(s['evHi'],evMid-large*lb),evMid)
    else: evH=min(max(s['evHi'],evMid-(small+(large-small)*lb)),evMid+up)
    if mix>0:
        c=np.minimum(s['cy'],s['med']*2**cap); o=np.minimum(s['oy'],s['med']*2**cap)
        cw=0.6*c.mean()+0.4*o.mean() if len(c) and len(o) else s['med']
        evF=np.log2(ft*dark/cw); meter=evMid-mix*max(evMid-evF,0)
        ev=max(min(meter,evH),min(evH,evMid)-floor)
    else: ev=evH
    return float(np.clip(ev,-3,5))
def key_at(s,ev):
    g=2**ev; return key(TC(C,g).d(s['sub']*g))
def errors(S,T,p):
    return np.array([np.log2(key_at(s,ae_fast(s,**p))/t) for s,t in zip(S,T)])
SPACE=dict(mid=(0.12,0.22),up=(0.0,1.0),mix=(0.0,0.9),ft=(0.08,0.2),floor=(0.0,0.8),cap=(1.0,3.5),small=(0.0,0.7),large=(0.5,2.5))
def sample():
    return {k:float(rng.uniform(*v)) for k,v in SPACE.items()}
if __name__=='__main__':
    data=load_all(); print('图像',len(data),flush=True)
    S=[prep(img) for _,img,_ in data]; T=[float(np.exp(np.mean(np.log(ex)))) for _,_,ex in data]
    S=np.array(S,dtype=object); T=np.array(T)
    cur=dict(mid=0.18,up=0.5,mix=0.5,ft=0.125,floor=0.25,cap=2.0,small=1/3,large=1.5)
    base=dict(mid=0.18,up=0.5,mix=0.0)
    for lab,p in [('当前版',cur),('只用中间调测光',base)]:
        e=errors(S,T,p); print(f'{lab}: MAE {np.mean(abs(e)):.3f} 偏差 {e.mean():+.3f}',flush=True)
    # 5 折交叉验证的随机搜索
    idx=rng.permutation(len(S)); folds=np.array_split(idx,5)
    cands=[cur,base]+[sample() for _ in range(int(sys.argv[1]) if len(sys.argv)>1 else 300)]
    allerr=[errors(S,T,p) for p in cands]
    cv=[]
    for k in range(5):
        test=folds[k]; train=np.setdiff1d(idx,test)
        best=min(range(len(cands)),key=lambda i: np.mean(abs(allerr[i][train])))
        cv.append((best,np.mean(abs(allerr[best][test]))))
    print('交叉验证（每折选训练集最好的参数，在没见过的照片上的误差）:',[round(c[1],3) for c in cv],'平均',round(np.mean([c[1] for c in cv]),3))
    cur_cv=np.mean([np.mean(abs(allerr[0][f])) for f in folds]); print('当前版在同样分折上的误差',round(cur_cv,3))
    order=np.argsort([np.mean(abs(e)) for e in allerr])
    for i in order[:8]:
        e=allerr[i]; print(round(np.mean(abs(e)),3),round(e.mean(),3),{k:round(v,3) for k,v in cands[i].items()})
    json.dump([cands[i] for i in order[:30]],open(os.path.join(os.path.dirname(__file__),'top.json'),'w'))
