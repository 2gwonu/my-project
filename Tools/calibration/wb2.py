import numpy as np, sys, os
sys.path.insert(0,os.path.dirname(__file__))
from wb import *
def est_raw(px,wl=1.0):
    y=px@LP3; m=(px.min(1)>0)&(px.max(1)<0.95*wl)&(y>0.004*wl); p=px[m]; w=np.sqrt(y[m]/wl); T=w.sum()
    if len(p)<64: return 0.0,0.0
    e=np.ones(3)
    for sg in [0.22,0.15,0.10]:
        q=p/e; rg=np.log(q[:,0]/q[:,1]); bg=np.log(q[:,2]/q[:,1]); ww=w*np.exp(-(rg**2+bg**2)/(2*sg*sg))
        if ww.sum()<=0: return 0.0,0.0
        es=(ww[:,None]*(p/p[:,1:2])).sum(0)/ww.sum(); e=es/es[1]; cov=ww.sum()/T
    return (-np.log2(e[0])+np.log2(e[2]))/2, ss(0.02,0.10,cov)
data=load(); rows=[]
for name,img,K,exps in data:
    sh=[expert_shift(img,e) for e in exps]
    if any(s is None for s in sh) or not np.isfinite(K): continue
    raw,conf=est_raw(img.reshape(-1,3)); rows.append((K,raw,conf,np.array(sh)))
K=np.array([r[0] for r in rows]); RAW=np.array([r[1] for r in rows]); CONF=np.array([r[2] for r in rows]); SH=np.array([r[3] for r in rows]); M=SH.mean(1)
print('有效图像',len(rows),' 修图师之间分歧',round(np.mean([abs(SH[:,i]-np.delete(SH,i,1).mean(1)).mean() for i in range(5)]),3))
def pred(st,cool,warm):
    out=[]
    for k,r,c in zip(K,RAW,CONF):
        cl=0.6*(1-ss(cool[0],cool[1],k)); wl=0.15*ss(warm[0],warm[1],k) if warm else 0.0
        out.append(np.clip(r,-cl,wl)*st*c)
    return np.array(out)
print(f"{'方案':34s} 平均误差  偏差   做反>0.15")
e=-M; print(f"{'不做二次校正':34s} {np.mean(abs(e)):.3f}  {e.mean():+.3f}  {np.mean(abs(e)>0.15)*100:.0f}%")
for lab,st,cool,warm in [('旧算法(不分色温, 0.7)',0.7,(1e9,1e9+1),None),
                         ('当前(3800→5000K去黄, >5500K去蓝, 0.7)',0.7,(3800,5000),(5500,7500)),
                         ('3500→4300K去黄, 不去蓝, 0.7',0.7,(3500,4300),None),
                         ('3300→4000K去黄, 不去蓝, 0.7',0.7,(3300,4000),None),
                         ('3300→4000K去黄, 不去蓝, 1.0',1.0,(3300,4000),None),
                         ('3000→3600K去黄, 不去蓝, 1.0',1.0,(3000,3600),None)]:
    if cool[0]>1e8: p=np.array([np.clip(r,-.6,.6)*st*c for r,c in zip(RAW,CONF)])
    else: p=pred(st,cool,warm)
    e=p-M; print(f"{lab:34s} {np.mean(abs(e)):.3f}  {e.mean():+.3f}  {np.mean(abs(e)>0.15)*100:.0f}%")
for lo,hi in [(0,3300),(3300,3800),(3800,4500),(4500,5500),(5500,99999)]:
    m=(K>=lo)&(K<hi)
    if m.sum(): print(f'  拍摄色温 {lo}-{hi}K: {m.sum():3d} 张  修图师平均 {M[m].mean():+.3f}  算法“找灰”认为需要 {np.mean(RAW[m]*CONF[m]):+.3f}')
print('--- 加入“按拍摄色温的先验”（暖光下苹果/相机故意留的黄）')
for c,a,b,mixw,st in [(0.27,3200,3900,1.0,0.7),(0.25,3300,4000,0.5,0.7),(0.25,3300,4000,0.5,1.0),(0.2,3300,4000,0.5,1.0),(0.3,3300,4000,0.5,1.0)]:
    prior=-c*(1-ss(a,b,K))
    finder=np.array([np.clip(r,-0.6*(1-ss(3300,4000,k)),0)*st*cf for r,cf,k in zip(RAW,CONF,K)])
    p=mixw*prior+(1-mixw)*finder
    e=p-M; m=K<3800
    print(f'先验{c} {a}-{b}K 权重{mixw} 强度{st}: 平均误差 {np.mean(abs(e)):.3f} 偏差 {e.mean():+.3f}  暖光(<3800K)误差 {np.mean(abs(e[m])):.3f}（不校正时 {np.mean(abs(M[m])):.3f}）')
