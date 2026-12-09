import numpy as np
LP3=np.array([0.2289746,0.6917385,0.0792869])
def ss(a,b,x):
    t=np.clip((x-a)/(b-a),0,1); return t*t*(3-2*t)
def lin(e): e=np.asarray(e,float); return np.where(e<=0.04045,e/12.92,((e+0.055)/1.055)**2.4)
def enc(l): l=np.asarray(l,float); return np.where(l<=0.0031308,12.92*l,1.055*np.power(np.maximum(l,0),1/2.4)-0.055)
class TC:  # App 的 ToneCurve（与 native.py 相同）
    def __init__(s,c,w,mo=0.18):
        A=0.18**c; o=mo/1.08; minWc=1.6*A/o; Wc=max(w**c,minWc)
        s.S=A*Wc*(1-o)/(o*Wc-A); s.G=1.08*(Wc+s.S)/Wc; s.c=c
    def d(s,Y):
        yc=np.power(np.maximum(Y,0),s.c); y=s.G*yc/(yc+s.S)
        return np.where(y<=0.9,y,0.9+0.1*np.tanh((y-0.9)/0.1))
_xs=np.logspace(-6,2,3000)
def scene_for_display(c,white,target):
    t=TC(c,white); return float(np.interp(target,t.d(_xs),_xs))
def ae(img, c=1.25, mid=0.18, up=0.5, mix=0.0, ftarget=0.125, floor=1e9, cap=None, excl_clip=True, offset=0.0):
    """与 Swift AutoExposure 相同的逻辑；mix=0 即只用中间调测光。"""
    H,W,_=img.shape; px=img.reshape(-1,3); n=len(px)
    y=np.maximum(px@LP3,1e-6); clipm=px.max(1)>=0.97
    lum=np.sort(y); un=np.sort(y[~clipm])
    pct=lambda l,p: l[int(round(p*(len(l)-1)))] if len(l) else 1e-6
    med=pct(lum,.5); isClip=clipm.mean()>0.003
    dark=min(max((med*2**(-min(offset,0))/0.02)**0.25,0.6),1)
    evMid=np.log2(mid*dark/med)
    g=2**evMid; sHi=scene_for_display(c,g,lin(0.88))/g
    lb=ss(0.03,0.20,(un>=sHi).sum()/n)
    p995=pct(un if isClip else lum,.995); evHi=8.0
    for e in np.arange(-4,8,1/32):
        if TC(c,2**e).d(p995*2**e)>=lin(0.90): evHi=e;break
    if isClip: evH=min(max(evHi,evMid-1.5*lb),evMid)
    else: evH=min(max(evHi,evMid-(1/3+(1.5-1/3)*lb)),evMid+up)
    if mix>0:
        yy,xx=np.mgrid[0:H,0:W]; px_=((xx+0.5)/W*2-1); py_=((yy+0.5)/H*2-1)
        cen=(px_**2+py_**2<=0.36).ravel()
        keep=~clipm if excl_clip else np.ones(n,bool)
        v=np.minimum(y,med*2**cap) if cap is not None else np.minimum(y,1.0)
        cs=v[keep&cen]; os_=v[keep&~cen]
        cw=0.6*cs.mean()+0.4*os_.mean() if len(cs) and len(os_) else v[keep].mean()
        evF=np.log2(ftarget*dark/cw)
        meter=evMid-mix*max(evMid-evF,0)
        ev=min(meter,evH); ev=max(ev,min(evH,evMid)-floor)
    else:
        ev=evH
    return float(np.clip(ev,-3,5))
def render_Y(img,ev,c=1.25):
    g=2**ev; t=TC(c,g); return t.d(np.maximum(img.reshape(-1,3)@LP3,0)*g)
VARIANTS={
 '最早版(中灰19%,最多+1档)':dict(mid=0.19,up=1.0),
 '上上版(18%,+0.5)':dict(mid=0.18,up=0.5),
 '上一版(胶片测光.5/地板.35/不排除灯)':dict(mix=0.5,floor=0.35,cap=None,excl_clip=False),
 '当前版(胶片测光.5/地板.25/排除灯/封顶2档)':dict(mix=0.5,floor=0.25,cap=2.0),
}
