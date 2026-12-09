import numpy as np, sys, os, json
sys.path.insert(0,os.path.dirname(__file__))
from opt import *
D=os.environ.get('FIVEK_DIR','./fivek_data')+'/'
EX=json.load(open(D+'exif.json'))
def solve_ev(s,t):
    lo,hi=-6,10
    for _ in range(40):
        m=(lo+hi)/2
        if key_at(s,m)<t: lo=m
        else: hi=m
    return (lo+hi)/2
def table():
    data=load_all(); rows=[]
    for name,img,ex in data:
        e=EX.get(name)
        if not e: continue
        s=prep(img); t=float(np.exp(np.mean(np.log(ex))))
        ev100=np.log2(e['N']**2/e['t'])-np.log2(e['iso']/100)
        evStar=solve_ev(s,t)
        dark=min(max((s['med']/0.02)**0.25,0.6),1); evMid=np.log2(0.18/s['med'])   # 纯中灰（不带暗场景修正）
        # 每位修图师各自
        per=[solve_ev(s,x) for x in ex]
        rows.append(dict(name=name,ev100=ev100,Lmed=np.log2(s['med'])+ev100,evMid=evMid,evStar=evStar,per=per,s=s,t=t,ex=ex))
    return rows
if __name__=='__main__':
    rows=table(); print('图像',len(rows))
    L=np.array([r['Lmed'] for r in rows]); d=np.array([r['evStar']-r['evMid'] for r in rows]); E=np.array([r['ev100'] for r in rows])
    A=np.vstack([np.ones_like(L),L]).T; coef=np.linalg.lstsq(A,d,rcond=None)[0]
    print('修图师相对“中位数=18%灰”的曝光偏移  vs  中位数的绝对亮度(档)')
    print(f'  线性拟合: 偏移 = {coef[0]:+.2f} + {coef[1]:.3f} × 绝对亮度   相关系数 {np.corrcoef(L,d)[0,1]:.2f}')
    for lo,hi in [(-99,2),(2,5),(5,8),(8,11),(11,99)]:
        m=(L>=lo)&(L<hi)
        if m.sum(): print(f'  绝对亮度 {lo}~{hi}: {m.sum():3d} 张  修图师平均偏移 {d[m].mean():+.2f} 档 (中位 {np.median(d[m]):+.2f})')
    print('EV100 范围',E.min().round(1),E.max().round(1))
