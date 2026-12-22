# Full-system simulation: real RTL + real firmware + tiny random model.
import sys, subprocess, numpy as np
sys.path.insert(0, "../host"); import export
rng = np.random.default_rng(1)
dim, hid, nl, nh, nkv, V, seq = cfg = (16, 44, 1, 4, 2, 32, 32)
kvd = nkv*dim//nh
r = lambda *s: (rng.standard_normal(s)*.15).astype("f4")
w = dict(emb=r(V,dim)*2, ra=1+r(nl,dim), rf=1+r(nl,dim), rn=1+r(dim), wq=r(nl,dim,dim),
         wk=r(nl,kvd,dim), wv=r(nl,kvd,dim), wo=r(nl,dim,dim), w1=r(nl,hid,dim),
         w2=r(nl,dim,hid), w3=r(nl,hid,dim))
w["out"] = w["emb"]
export.export(cfg, w, "sim_model.bin")
def hexfile(src, dst, words):
    d = open(src, "rb").read(); d += bytes(words*4 - len(d))
    open(dst, "w").write("\n".join(f"{x:08x}" for x in np.frombuffer(d, "<u4")))
hexfile("../fw/firmware.bin", "fw.hex", 8192); hexfile("sim_model.bin", "model.hex", 65536)
subprocess.run("iverilog -g2012 -o tb.vvp stubs.sv tb.sv ../rtl/*.sv ../rtl/picorv32.v && vvp tb.vvp",
               shell=True, check=True)
