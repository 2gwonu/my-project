import rawpy, numpy as np, sys, os, subprocess, json
from PIL import Image
from concurrent.futures import ThreadPoolExecutor
B='https://data.csail.mit.edu/graphics/fivek/'
D=os.environ.get('FIVEK_DIR','./fivek_data')+'/'
# XYZ(D65) -> linear Display P3
XYZ2P3=np.linalg.inv(np.array([[0.4865709,0.2656677,0.1982173],[0.2289746,0.6917385,0.0792869],[0.0,0.0451134,1.0439444]]))
def one(path):
    name=os.path.basename(path)[:-4]
    out=D+'npy/'+name+'.npz'
    if os.path.exists(out): return name,'cached'
    for e in 'abcde':
        t=D+f'thumbs/{e}_{name}.jpg'
        if not os.path.exists(t):
            subprocess.run(['curl','-s','-m','60','-o',t,B+f'img/thmb_{e}/{name}.jpg'])
    dng=D+'dl/'+name+'.dng'
    r=subprocess.run(['curl','-s','-m','300','-o',dng,B+path])
    try:
        with rawpy.imread(dng) as raw:
            wb=np.array(raw.camera_whitebalance[:3],float)
            cam2xyz=None
            try:
                m=np.array(raw.rgb_xyz_matrix[:3,:3],float)   # xyz->cam
                cam2xyz=np.linalg.inv(m)
            except Exception: pass
            img=raw.postprocess(use_camera_wb=True,no_auto_bright=True,gamma=(1,1),output_bps=16,
                                output_color=rawpy.ColorSpace.XYZ,half_size=True,highlight_mode=rawpy.HighlightMode.Clip)
        xyz=img.astype(np.float32)/65535
        h,w,_=xyz.shape; s=384/max(h,w)
        small=np.stack([np.asarray(Image.fromarray(xyz[...,c]).resize((max(1,int(w*s)),max(1,int(h*s))),Image.BILINEAR)) for c in range(3)],-1)
        p3=small@XYZ2P3.T
        # 拍摄时白平衡对应的光源色度（相机中性 → XYZ）
        xy=None
        if cam2xyz is not None:
            n=cam2xyz@(1/wb); xy=(n[0]/n.sum(), n[1]/n.sum())
        np.savez_compressed(out,p3=p3.astype(np.float32),xy=np.array(xy if xy else (np.nan,np.nan)),wb=wb)
        return name,'ok'
    except Exception as ex:
        return name,'fail '+str(ex)[:80]
    finally:
        if os.path.exists(dng): os.remove(dng)
if __name__=='__main__':
    paths=[l.strip() for l in open(D+sys.argv[1])]
    with ThreadPoolExecutor(4) as ex:
        for name,st in ex.map(one,paths): print(name,st,flush=True)
