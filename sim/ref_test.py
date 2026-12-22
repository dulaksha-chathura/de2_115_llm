# Compare the fixed-point C inference (compiled for the PC) with float numpy.
import sys, subprocess, ctypes as C, numpy as np
sys.path.insert(0, "../host"); import export
rng = np.random.default_rng(int(sys.argv[1]) if len(sys.argv) > 1 else 0)
cfg = (64, 172, 5, 8, 4, 512, 512)
dim, hid, nl, nh, nkv, V, seq = cfg; kvd = nkv*dim//nh; hs = dim//nh
r = lambda s, sd: (rng.standard_normal(s)*sd).astype("f4")
w = dict(emb=r((V,dim), .3), ra=1+r((nl,dim), .1), rf=1+r((nl,dim), .1), rn=1+r(dim, .1),
         wq=r((nl,dim,dim), .12), wk=r((nl,kvd,dim), .12), wv=r((nl,kvd,dim), .12),
         wo=r((nl,dim,dim), .1), w1=r((nl,hid,dim), .12), w2=r((nl,dim,hid), .07), w3=r((nl,hid,dim), .12))
w["out"] = w["emb"]
export.export(cfg, w, "ref_model.bin")
subprocess.run("gcc -O2 -shared -fPIC -DHOST ../fw/llm.c -o llm_host.so", shell=True, check=True)
lib = C.CDLL("./llm_host.so")
mem = (C.c_uint8 * (48 << 20))()
blob = open("ref_model.bin", "rb").read(); C.memmove(mem, blob, len(blob))
C.c_void_p.in_dll(lib, "host_mem").value = C.addressof(mem)
rms = lambda x, g: x/np.sqrt(np.mean(x*x)+1e-5)*g
def rot(v, pos):
    a = pos/10000.0**(np.arange(0,hs,2)/hs); v = v.reshape(-1, hs); o = v.copy()
    o[:,0::2] = v[:,0::2]*np.cos(a) - v[:,1::2]*np.sin(a)
    o[:,1::2] = v[:,0::2]*np.sin(a) + v[:,1::2]*np.cos(a)
    return o.ravel()
K, Vc = np.zeros((nl,32,kvd)), np.zeros((nl,32,kvd))
out = (C.c_int32 * V)(); worst, agree = 1, 0
for pos, tok in enumerate(rng.integers(3, V, 16)):
    x = w["emb"][tok].astype("f8")
    for l in range(nl):
        h = rms(x, w["ra"][l])
        q = rot(w["wq"][l] @ h, pos); K[l,pos] = rot(w["wk"][l] @ h, pos); Vc[l,pos] = w["wv"][l] @ h
        o = []
        for i in range(nh):
            off = i//(nh//nkv)*hs
            s = K[l,:pos+1,off:off+hs] @ q[i*hs:(i+1)*hs] / np.sqrt(hs)
            p = np.exp(s - s.max()); o.append((p/p.sum()) @ Vc[l,:pos+1,off:off+hs])
        x = x + w["wo"][l] @ np.concatenate(o)
        h = rms(x, w["rf"][l]); a = w["w1"][l] @ h
        x = x + w["w2"][l] @ (a/(1+np.exp(-a)) * (w["w3"][l] @ h))
    ref = w["out"] @ rms(x, w["rn"])
    lib.host_forward(int(tok), pos, out)
    got = np.array(out[:])/65536
    worst = min(worst, np.corrcoef(ref, got)[0,1]); agree += int(ref.argmax() in np.argsort(got)[-3:])
print(f"worst logit correlation {worst:.4f}; float top-1 inside fixed-point top-3: {agree}/16")
