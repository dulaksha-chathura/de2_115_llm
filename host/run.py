#!/usr/bin/env python3
"""python run.py memtest
   python run.py gen --prompt "Once upon a time" [--mode cpu|accel|switch|compare] [--no-upload]"""
import argparse, atexit, os, random, socket, struct, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
MODEL, MB, CLK = 0x08000000, 0x0BF00000, 100e6   # PLL: 50 MHz x 2
MB_PROF, MB_PROMPT, MB_OUT = 16, 1024, 4096       # mailbox word offsets, as in llm.c
ERRORS = {0xBAD00000: "firmware found no model in SDRAM",
          0xBAD00001: "model plus KV cache does not fit in SDRAM",
          0xBAD00002: "model shape does not fit the accelerator or on-chip memory",
          0xBAD00003: "firmware and FPGA bitstream do not match: recompile and reprogram the FPGA"}

class JTAG:
    def __init__(self):
        exe = os.environ.get("QUARTUS_STP", "quartus_stp")
        self.p = subprocess.Popen([exe, "-t", os.path.join(HERE, "server.tcl")])
        atexit.register(self.close)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        for _ in range(50):
            try:
                self.sock.connect(("127.0.0.1", 25400))
                break
            except ConnectionRefusedError:
                time.sleep(0.1)
        else:
            sys.exit("Could not connect to quartus_stp TCP server")
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.f = self.sock.makefile("rw", buffering=1)
        self.chunk = 64 * 1024       # bytes per JTAG burst; halved automatically if refused
        self._reply()

    def close(self):
        try:
            self.f.write("quit\n")
            self.f.flush()
            self.sock.close()
        except Exception:
            pass
        if self.p.poll() is None:
            self.p.terminate()

    def _reply(self, fatal=True):
        line = self.f.readline()
        if not line:
            sys.exit("quartus_stp exited (board on? Programmer window closed?)")
        if line.startswith("@OK"):
            return line[3:].strip()
        if line.startswith("@ERR"):
            if not fatal:
                return None
            sys.exit("JTAG error: " + line[4:])
        sys.exit("Unexpected JTAG reply: " + line)

    def shift(self, ir, bits, value, fatal=True):
        text = value if isinstance(value, str) else f"{value:0{bits//4}X}"
        self.f.write(f"{ir} {bits} {text}\n")
        self.f.flush()
        return self._reply(fatal)

    def cpu(self, run):
        self.shift(0, 32, int(run))

    def write(self, addr, data, label=None):
        data = data + bytes(-len(data) % 4)
        total, done = len(data), 0
        t0 = time.time()
        while done < total:
            c = data[done:done + self.chunk]
            # the address is sent with every burst, so a failed burst can simply be repeated
            self.shift(1, 32, addr + done)
            # reversed bytes printed as hex = the little-endian integer, without big-number maths
            if self.shift(2, len(c) * 8, c[::-1].hex(), fatal=False) is None:
                if self.chunk <= 2048:
                    sys.exit("JTAG burst write failed")
                self.chunk //= 2
                print(f"\nJTAG refused the burst, retrying with {self.chunk // 1024} KB bursts")
                continue
            done += len(c)
            if label:
                pct = 100.0 * done / total
                kbps = (done / 1024.0) / max(1e-3, time.time() - t0)
                bar = "#" * int(pct // 4) + "-" * (25 - int(pct // 4))
                print(f"\r{label}: [{bar}] {pct:5.1f}% ({done//1024}/{total//1024} KB, {kbps:.1f} KB/s)", end="", flush=True)
        if label:
            print()

    def read(self, addr, n=1):
        self.shift(1, 32, addr)
        return [int(self.shift(3, 32, 0), 16) for _ in range(n)]

# same order as the P_ enum in llm.c
BUCKETS = ["other", "quantize/rescale", "matmul (CPU wait)", "RMSNorm", "RoPE + KV write",
           "attention Q.K", "attention softmax", "attention Att.V", "SiLU"]

def load_tok(path):
    d = open(path, "rb").read(); p = 4; vocab = []; scores = []
    while p < len(d):
        s, n = struct.unpack_from("<fi", d, p); p += 8
        t = d[p:p+n]; p += n
        if t.startswith(b"<0x") and len(t) == 6: t = bytes([int(t[3:5], 16)])
        vocab.append(t); scores.append(s)
    return vocab, scores

def encode(text, vocab, scores):
    idx = {t: i for i, t in enumerate(vocab) if i > 2}
    toks = [idx[c.encode()] for c in " " + text if c.encode() in idx]
    while True:
        best = None
        for i in range(len(toks) - 1):
            m = idx.get(vocab[toks[i]] + vocab[toks[i+1]])
            if m is not None and (best is None or scores[m] > scores[best[1]]): best = (i, m)
        if not best: return [1] + toks
        toks[best[0]:best[0]+2] = [best[1]]

def generate(j, a, vocab, scores, mode):
    prompt = encode(a.prompt, vocab, scores)
    j.cpu(False)
    mb = [0] * 16; mb[5], mb[6], mb[7] = len(prompt), a.steps, mode
    j.write(MB, struct.pack("<16I", *mb))
    j.write(MB + 4 * MB_PROMPT, struct.pack(f"<{len(prompt)}I", *prompt))
    j.cpu(True)
    print(a.prompt, end="", flush=True)
    shown = 0
    tokens = []
    while True:
        status, count = j.read(MB, 2)
        if count > a.steps:          # impossible value: a bad JTAG read, so read again
            time.sleep(0.1); continue
        if status in ERRORS: sys.exit("\n" + ERRORS[status])
        if count > shown:
            for t in j.read(MB + 4 * (MB_OUT + shown), count - shown):
                tokens.append(t)
                print(vocab[t].decode("utf8", "replace"), end="", flush=True)
            shown = count
        if status == 0xD0E and shown >= j.read(MB + 4)[0]: break   # all tokens shown
        time.sleep(0.5)
    r = j.read(MB, 15)
    total, mv = r[2] | r[3] << 32, r[8] | r[9] << 32
    positions = max(1, len(prompt) - 1 + shown)
    res = dict(mode="accelerator" if r[4] else "CPU only", cycles=total, mv=mv,
               tps=positions / (total / CLK), bus=r[10], acc_bus=r[11], hash=r[12], tokens=tokens)
    print(f"\n\n[{res['mode']}] {total} cycles ({mv} waiting on matmul), {res['tps']:.2f} tokens/s, "
          f"CPU SDRAM accesses {r[10]}, DMA words {r[11]}")
    print(f"SDRAM DMA traffic {r[11] * 4 / 1e6:.0f} MB, average {r[11] * 4 / (total / CLK) / 1e6:.0f} MB/s (burst peak 200 MB/s)")
    print(f"attention: {'hardware' if r[13] else 'software'}, context used {r[14]}, logits hash {r[12]:08X}")
    p = j.read(MB + 4 * MB_PROF, 2 * len(BUCKETS))
    for k, name in enumerate(BUCKETS):
        c = p[2*k] | p[2*k+1] << 32
        print(f"  {name:<22}{c:>13,}  {100 * c / total:5.1f}%")
    return res

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["memtest", "gen"])
    ap.add_argument("--prompt", default="Once upon a time")
    ap.add_argument("--steps", type=int, default=128)
    ap.add_argument("--mode", choices=["cpu", "accel", "switch", "compare"], default="switch")
    ap.add_argument("--model", default="model.bin")
    ap.add_argument("--tokenizer", default="tok512.bin")
    ap.add_argument("--firmware", default=os.path.join(HERE, "..", "fw", "firmware.bin"))
    ap.add_argument("--chunk-kb", type=int, default=64, help="JTAG upload burst size")
    ap.add_argument("--no-upload", action="store_true", help="skip uploading firmware/model already in SDRAM")
    a = ap.parse_args()
    j = JTAG(); j.cpu(False)
    j.chunk = max(2, a.chunk_kb) * 1024
    if a.cmd == "memtest":
        bad = 0
        for base in [0x08000000, 0x08000FE0, 0x08001000, 0x09FFF000, 0x0BFF0000, 0x0BFFF000]:
            d = os.urandom(64); j.write(base, d)
            got = struct.pack("<16I", *j.read(base, 16))
            print(f"{base:08X}: {'OK' if got == d else 'FAIL'}", flush=True); bad += got != d
        sys.exit(bad)
    if not a.no_upload:
        fw = open(a.firmware, "rb").read(); model = open(a.model, "rb").read()
        j.write(0, fw, label="Firmware")
        j.write(MODEL, model, label="Model   ")
        for addr, blob in [(0, fw), (MODEL, model)]:
            for off in [0] + random.sample(range(0, len(blob) // 4 * 4, 4), 4):
                if j.read(addr + off)[0] != int.from_bytes(blob[off:off+4], "little"):
                    sys.exit(f"verify failed at {addr+off:08X}")
    vocab, scores = load_tok(a.tokenizer)
    if a.mode != "compare":
        generate(j, a, vocab, scores, {"cpu": 0, "accel": 1, "switch": 2}[a.mode]); return
    c, h = generate(j, a, vocab, scores, 0), generate(j, a, vocab, scores, 1)
    print(f"\nTotal speedup {c['cycles']/h['cycles']:.2f}x, matmul wait reduced {c['mv']/h['mv']:.2f}x, "
          f"CPU SDRAM accesses reduced {100*(1-h['bus']/c['bus']):.1f}%")
    same = c["tokens"] == h["tokens"] and c["hash"] == h["hash"]
    print("Bit-exact check (tokens and all logits):", "PASS" if same else "FAIL")

if __name__ == "__main__":
    main()
