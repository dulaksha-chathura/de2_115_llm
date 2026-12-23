#!/usr/bin/env python3
"""stories15M.bin / stories42M.bin (llama2.c float checkpoint) -> model.bin with INT8 embeddings."""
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

def export(cfg, w, path):
    dim, hid, nl, nh, nkv, vocab, seq = cfg
    hs = dim // nh
    head = np.zeros(256, "<i4")
    head[:8] = [0x4C4C4D31, *cfg]
    blob = bytearray()
    def add(a):
        while len(blob) % 4: blob.append(0)
        off = 1024 + len(blob); blob.extend(a.tobytes()); return off
    q16 = lambda a: np.round(np.asarray(a, "f8") * 65536).astype("<i4")

    # Quantize embedding table to INT8 (saves ~49 MB on stories42M)
    emb_s = float(np.abs(w["emb"]).max()) / 127 or 1.0
    head[8] = add(np.round(w["emb"] / emb_s).astype("i1"))
    head[255] = int(round(emb_s * 65536))  # Q16 embedding dequantization scale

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
    mat(nl*7, w["out"])
    while len(blob) % 4: blob.append(0)
    open(path, "wb").write(head.tobytes() + bytes(blob))
    print(f"{path}: {1024+len(blob)} bytes ({(1024+len(blob))/1048576:.2f} MB), config {cfg}")

if __name__ == "__main__":
    export(*load(sys.argv[1]), sys.argv[2] if len(sys.argv) > 2 else "model.bin")

