import numpy as np, glob, os, sys, itertools
sys.path.insert(0,os.path.dirname(__file__))
from models import *
from PIL import Image
D=os.environ.get('FIVEK_DIR','./fivek_data')+'/'
L709=np.array([0.2126,0.7152,0.0722])
def key(Y):
    return float(np.exp(np.mean(np.log(np.maximum(Y,0.003)))))   # 对数平均亮度（摄影里的“key”）
def load_all():
    out=[]
    for f in sorted(glob.glob(D+'npy/*.npz')):
        name=os.path.basename(f)[:-4]; z=np.load(f); img=np.maximum(np.nan_to_num(z['p3']),0)
        ex=[]
        for e in 'abcde':
            t=D+f'thumbs/{e}_{name}.jpg'
            if os.path.exists(t) and os.path.getsize(t)>500:
                a=np.asarray(Image.open(t).convert('RGB')).astype(float)/255
                ex.append(key(lin(a).reshape(-1,3)@L709))
        if len(ex)<5: continue
        # 128px 测光（和 App 取景/草稿的小图分析一致的量级）
        h,w,_=img.shape; s=192/max(h,w)
        small=np.stack([np.asarray(Image.fromarray(img[...,c]).resize((max(1,int(w*s)),max(1,int(h*s))))) for c in range(3)],-1)
        out.append((name,small,np.array(ex)))
    return out
def evaluate(data,params):
    errs=[]
    for name,img,ex in data:
        ev=ae(img,**params); y=render_Y(img,ev)
        ours=key(y); target=np.exp(np.mean(np.log(ex)))
        errs.append(np.log2(ours/target))
    e=np.array(errs); return e
if __name__=='__main__':
    data=load_all(); print('图像数',len(data))
    # 修图师之间的分歧（每位修图师 vs 其他四位的平均）
    inter=[]
    for _,_,ex in data:
        for i in range(5):
            others=np.delete(ex,i); inter.append(np.log2(ex[i]/np.exp(np.mean(np.log(others)))))
    inter=np.array(inter); print(f'修图师之间的分歧：平均绝对差 {np.mean(abs(inter)):.2f} 档')
    for k,p in VARIANTS.items():
        e=evaluate(data,p)
        print(f'{k:40s} 平均偏差 {e.mean():+.2f} 档  平均绝对误差 {np.mean(abs(e)):.2f} 档  >0.5档的比例 {np.mean(abs(e)>0.5)*100:.0f}%  >1档 {np.mean(abs(e)>1)*100:.0f}%')
