import numpy as np, sys
from PIL import Image
M1=np.array([[0.4122214708,0.5363325363,0.0514459929],[0.2119034982,0.6806995451,0.1073969566],[0.0883024619,0.2817188376,0.6299787005]])
M2=np.array([[0.2104542553,0.7936177850,-0.0040720468],[1.9779984951,-2.4285922050,0.4505937099],[0.0259040371,0.7827717662,-0.8086757660]])
M1i=np.linalg.inv(M1); M2i=np.linalg.inv(M2)
def ok2lin(o): l=np.asarray(o)@M2i.T; return (l**3)@M1i.T
def enc(x): x=np.clip(x,0,1); return np.where(x<=0.0031308,12.92*x,1.055*x**(1/2.4)-0.055)
def col(L,C,h): return ok2lin([L,C*np.cos(np.radians(h)),C*np.sin(np.radians(h))])
def maxC(L,h):
    lo,hi=0,0.4
    for _ in range(40):
        m=(lo+hi)/2; c=col(L,m,h)
        if (c>=0.002).all() and (c<=0.985).all(): lo=m
        else: hi=m
    return lo
pats=[]
for h in range(0,360,20):
    for L,f in ((0.55,0.3),(0.55,0.85),(0.75,0.3),(0.75,0.6),(0.75,0.9)):
        pats.append(col(L,maxC(L,h)*f,h))
for L in (0.3,0.45,0.6,0.7,0.8,0.9): pats.append(col(L,0,0))
for L,C,h in ((0.62,0.06,55),(0.7,0.07,60),(0.78,0.05,65),(0.66,0.09,50),(0.82,0.04,70),(0.58,0.05,45)): pats.append(col(L,C,h))
for h in (0,60,120,180,240,300): pats.append(col(0.4,maxC(0.4,h)*0.7,h))
pats=np.array([enc(p) for p in pats])
assert len(pats)==108
order=np.random.default_rng(7).permutation(108)
W,H,cols,rows=int(sys.argv[1]),int(sys.argv[2]),12,9
gut=max(1,W//240)  # thin grey gutter
img=np.full((H,W,3),enc(col(0.5,0,0)))
pw,ph=W/cols,H/rows
for k,i in enumerate(order):
    r,c=divmod(k,cols)
    img[int(r*ph)+gut:int((r+1)*ph)-gut, int(c*pw)+gut:int((c+1)*pw)-gut]=pats[i]
out=np.round(img*255).astype(np.uint8)
Image.fromarray(out).save(sys.argv[3])
print('in-gamut', pats.min(), pats.max())
