#!/usr/bin/env python3
"""stories260K.bin (llama2.c float checkpoint) -> model.bin for the FPGA."""
import sys, struct
import numpy as np

def load(path):
    raw = open(path, "rb").read()
    dim, hid, nl, nh, nkv, vocab, seq = struct.unpack("<7i", raw[:28])
    tied = vocab > 0
    vocab = abs(vocab)
    f = np.frombuffer(raw, "<f4", offset=28)
    kvd = nkv * dim // nh
    shapes = [("emb", (vocab, dim)), ("ra", (nl, dim)), ("wq", (nl, dim, dim)),
              ("wk", (nl, kvd, dim)), ("wv", (nl, kvd, dim)), ("wo", (nl, dim, dim)),
              ("rf", (nl, dim)), ("w1", (nl, hid, dim)), ("w2", (nl, dim, hid)),
              ("w3", (nl, hid, dim)), ("rn", (dim,))]
    w, p = {}, 0
    for name, s in shapes:
        n = int(np.prod(s))
        w[name] = f[p:p+n].reshape(s); p += n
    n_out = 0 if tied else vocab * dim
    p += max(0, len(f) - p - n_out)     # older files store RoPE tables here
    w["out"] = w["emb"] if tied else f[p:p+n_out].reshape(vocab, dim)
    return (dim, hid, nl, nh, nkv, vocab, seq), w

def export(cfg, w, path, emb8=None):
    dim, hid, nl, nh, nkv, vocab, seq = cfg
    hs = dim // nh
    assert dim % 4 == 0 and hid % 4 == 0 and dim <= 2048 and hid <= 2048 and nl <= 16, "unsupported model shape"
    if emb8 is None:            # int32 embeddings of large models do not fit in 64 MB
        emb8 = vocab * dim * 4 > 8 << 20
    tied = w["out"] is w["emb"]
    assert tied or not emb8, "int8 embedding needs tied output weights"
    head = np.zeros(256, "<i4")
    head[:8] = [0x4C4C4D31, *cfg]
    blob = bytearray()
    def add(a):
        while len(blob) % 4: blob.append(0)
        off = 1024 + len(blob); blob.extend(a.tobytes()); return off
    q16 = lambda a: np.round(np.asarray(a, "f8") * 65536).astype("<i4")
    if not emb8: head[8] = add(q16(w["emb"]))
    ang = np.arange(seq)[:, None] / 10000.0 ** (np.arange(0, hs, 2) / hs)
    head[9] = add(q16(np.stack([np.cos(ang), np.sin(ang)], -1)))
    head[10], head[11], head[12] = add(q16(w["ra"])), add(q16(w["rf"])), add(q16(w["rn"]))
    head[13] = add(q16(2.0 ** (np.arange(65) / 64)))
    def mat(i, m):
        s = float(np.abs(m).max()) / 127 or 1.0
        head[14+2*i] = add(np.round(m / s).astype("i1"))
        head[15+2*i] = int(round(s * (1 << 24)))
    for l in range(nl):
        for j, name in enumerate(["wq", "wk", "wv", "wo", "w1", "w2", "w3"]):
            mat(l*7+j, w[name][l])
    mat(nl*7, w["out"])          # must stay last: the firmware finds the model end from it
    if emb8:
        head[8], head[251] = head[14+2*nl*7], 1
    assert 1024 + len(blob) < 62 << 20, "model too large for the 64 MB SDRAM"
    while len(blob) % 4: blob.append(0)
    open(path, "wb").write(head.tobytes() + bytes(blob))
    print(f"{path}: {1024+len(blob)} bytes, config {cfg}, embedding {'int8' if emb8 else 'int32'}")

if __name__ == "__main__":
    export(*load(sys.argv[1]), sys.argv[2] if len(sys.argv) > 2 else "model.bin")
