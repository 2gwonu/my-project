import numpy as np, glob, os, sys
sys.path.insert(0,os.path.dirname(__file__))
from models import *
from PIL import Image
D=os.environ.get('FIVEK_DIR','./fivek_data')+'/'
P3toS=np.array([[1.2249,-0.2247,0],[-0.0420,1.0419,0],[-0.0197,-0.0786,1.0979]])
def mccamy(x,y):
    n=(x-0.3320)/(0.1858-y); return 449*n**3+3525*n**2+6823.3*n+5520.33
def awb_est(px,strength=0.7,kelvin=None,mode='current',wl=1.0):
    y=px@LP3; m=(px.min(1)>0)&(px.max(1)<0.95*wl)&(y>0.004*wl); p=px[m]; w=np.sqrt(y[m]/wl); T=w.sum()
    if len(p)<64: return 0.0,0.0
    e=np.ones(3)
    for sg in [0.22,0.15,0.10]:
        q=p/e; rg=np.log(q[:,0]/q[:,1]); bg=np.log(q[:,2]/q[:,1]); ww=w*np.exp(-(rg**2+bg**2)/(2*sg*sg))
        if ww.sum()<=0: return 0.0,0.0
        es=(ww[:,None]*(p/p[:,1:2])).sum(0)/ww.sum(); e=es/es[1]; cov=ww.sum()/T
    c=ss(0.02,0.10,cov); k=strength*c
    cr=-np.log2(e[0]); cb=-np.log2(e[2]); raw=(cr-cb)/2
    if mode=='old': lim=(0.6,0.6)
    else:
        if kelvin is None or not np.isfinite(kelvin): lim=(0.3,0.05)
        else: lim=(0.6*(1-ss(3800,5000,kelvin)), 0.15*ss(5500,7500,kelvin))
    temp=np.clip(raw,-lim[0],lim[1])*k
    return float(temp), float(raw)   # temp: log2(R/B)/2 的变化
def load():
    out=[]
    for f in sorted(glob.glob(D+'npy/*.npz')):
        name=os.path.basename(f)[:-4]; z=np.load(f); img=np.maximum(np.nan_to_num(z['p3']),0)
        xy=z['xy']; K=mccamy(*xy) if np.all(np.isfinite(xy)) else np.nan
        exps=[]
        for e in 'abcde':
            t=D+f'thumbs/{e}_{name}.jpg'
            if os.path.exists(t) and os.path.getsize(t)>500: exps.append(np.asarray(Image.open(t).convert('RGB')).astype(float)/255)
        if len(exps)<5: continue
        out.append((name,img,K,exps))
    return out
def expert_shift(img,exp_srgb):
    """修图师相对拍摄白平衡的色温变化（log2 R/B 的一半），只看两边都接近中性、亮度适中的像素"""
    H,W=exp_srgb.shape[:2]
    if (img.shape[0]>img.shape[1])!=(H>W): return None
    ev=ae(img); g=2**ev
    sc=np.stack([np.asarray(Image.fromarray(img[...,c].astype(np.float32)).resize((W,H))) for c in range(3)],-1)
    Y=np.maximum(sc@LP3,1e-6); Yd=TC(1.25,g).d(Y*g)
    ours=np.clip((sc*(Yd/Y)[...,None])@P3toS.T,1e-4,None)
    ex=np.clip(lin(exp_srgb),1e-4,None)
    lo=lambda a: (np.log2(a[...,0]/a[...,1]), np.log2(a[...,2]/a[...,1]))
    org,obg=lo(ours); erg,ebg=lo(ex)
    Yo=ours@np.array([0.2126,0.7152,0.0722]); Ye=ex@np.array([0.2126,0.7152,0.0722])
    m=(Yo>0.03)&(Yo<0.8)&(Ye>0.03)&(Ye<0.85)&(abs(org)<0.5)&(abs(obg)<0.6)
    if m.sum()<200: return None
    d=((erg-org)-(ebg-obg))/2
    return float(np.median(d[m]))
if __name__=='__main__':
    data=load(); rows=[]
    for name,img,K,exps in data:
        sh=[expert_shift(img,e) for e in exps]
        if any(s is None for s in sh): continue
        px=img.reshape(-1,3)
        old,_=awb_est(px,mode='old'); cur,raw=awb_est(px,kelvin=K)
        rows.append((name,K,np.array(sh),old,cur,raw))
    print('有效图像',len(rows))
    sh=np.array([r[2] for r in rows]); mean=sh.mean(1); K=np.array([r[1] for r in rows])
    inter=np.mean([abs(sh[:,i]-np.delete(sh,i,1).mean(1)).mean() for i in range(5)])
    print(f'修图师之间的分歧（色温方向）：平均 {inter:.3f}（单位：log2(R/B)/2；0.1≈R/B 变 15%）')
    for lab,pred in [('不做校正(只用相机白平衡)',np.zeros(len(rows))),('旧算法',np.array([r[3] for r in rows])),('当前算法(按色温限幅)',np.array([r[4] for r in rows]))]:
        e=pred-mean; print(f'{lab:22s} 平均绝对误差 {np.mean(abs(e)):.3f}  偏差 {e.mean():+.3f}  明显做反(误差>0.15) {np.mean(abs(e)>0.15)*100:.0f}%')
    # 修图师按色温段的平均调整
    for lo_,hi_ in [(0,3800),(3800,5000),(5000,6500),(6500,20000)]:
        m=(K>=lo_)&(K<hi_)
        if m.sum(): print(f'  拍摄色温 {lo_}-{hi_}K: {m.sum():3d} 张，修图师平均 {mean[m].mean():+.3f}（正=调暖，负=调冷）  当前算法 {np.array([r[4] for r in rows])[m].mean():+.3f}  旧算法 {np.array([r[3] for r in rows])[m].mean():+.3f}')
    np.save(D+'wbrows.npy',np.array([(r[1],r[3],r[4],r[5],*r[2]) for r in rows]))
