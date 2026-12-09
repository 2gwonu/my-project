import subprocess, exifread, os, sys, json, io
from concurrent.futures import ThreadPoolExecutor
B='https://data.csail.mit.edu/graphics/fivek/'; D=os.environ.get('FIVEK_DIR','./fivek_data')+'/'
def frac(v):
    v=v.values[0]; return float(v.num)/float(v.den) if hasattr(v,'num') else float(v)
def one(name):
    path=f'img/dng/{name}.dng'
    for rng in ['0-262143','0-2097151']:
        b=subprocess.run(['curl','-s','-m','60','-r',rng,B+path],capture_output=True).stdout
        try:
            t=exifread.process_file(io.BytesIO(b),details=False)
            iso=t.get('EXIF ISOSpeedRatings'); et=t.get('EXIF ExposureTime'); fn=t.get('EXIF FNumber')
            if iso and et and fn: return name,dict(iso=float(iso.values[0]),t=frac(et),N=frac(fn))
        except Exception: pass
    return name,None
names=[os.path.basename(f)[:-4] for f in os.listdir(D+'npy')]
out={}
with ThreadPoolExecutor(8) as ex:
    for n,v in ex.map(one,names): out[n]=v
json.dump(out,open(D+'exif.json','w'))
print(sum(v is not None for v in out.values()),'/',len(out))
