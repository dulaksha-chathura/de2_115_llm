#!/usr/bin/env python3
"""python run.py memtest
   python run.py gen --prompt "Once upon a time" [--mode cpu|accel|switch|compare] [--no-upload]"""
import argparse, atexit, os, random, socket, struct, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
MODEL, MB, CLK = 0x08000000, 0x0B880000, 50e6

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
        self.f = self.sock.makefile("rw", buffering=1)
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

    def _reply(self):
        line = self.f.readline()
        if not line:
            sys.exit("quartus_stp exited (board on? Programmer window closed?)")
        if line.startswith("@OK"):
            return line[3:].strip()
        if line.startswith("@ERR"):
            sys.exit("JTAG error: " + line[4:])
        sys.exit("Unexpected JTAG reply: " + line)

    def command(self, text):
        self.f.write(text + "\n")
        self.f.flush()
        return self._reply()

    def cpu(self, run):
        self.command(f"c {int(run)}")

    def write(self, addr, data, label=None):
        data = data + bytes(-len(data) % 4)
        total, t0 = len(data), time.time()
        for i in range(0, total, 16384):          # one retryable transaction per 16 KB
            block = data[i:i+16384]
            chunks = [block[k:k+2048] for k in range(0, len(block), 2048)]
            hexes = " ".join(f"{int.from_bytes(c, 'little'):0{2*len(c)}X}" for c in chunks)
            self.command(f"w {addr+i:08X} {hexes}")
            if label:
                done = i + len(block)
                kbps = done / 1024 / max(1e-3, time.time() - t0)
                print(f"\r{label}: {100*done/total:5.1f}% ({done//1024}/{total//1024} KB, {kbps:.1f} KB/s)", end="", flush=True)
        if label:
            print()

    def read(self, addr, n=1):
        return [int(x, 16) for x in self.command(f"r {addr:08X} {n}").split()]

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
    j.write(MB + 0x1000, struct.pack(f"<{len(prompt)}I", *prompt))
    j.cpu(True)
    print(a.prompt, end="", flush=True)
    shown, done, last, text = 0, 0, 0, ""
    t0 = beat = time.time()
    alive = False
    print()
    while True:
        status, count, low = j.read(MB, 3)
        now = time.time()
        if status == 0xBAD00000: sys.exit("firmware found no model in SDRAM")
        if not alive and status in (0xCAFEBABE, 0xD0E):
            alive = True
            print(f"[{now-t0:6.0f} s] firmware is running", flush=True)
        if not alive and now - t0 > 30:
            sys.exit("Firmware never reported in. Rebuild firmware.bin from the current llm.c; check LEDR2/LEDR3.")
        if shown < count <= a.steps:
            for t in j.read(MB + 0x100 + 4 * shown, count - shown):
                if 0 <= t < len(vocab):
                    text += vocab[t].decode("utf8", "replace")
            shown = count
        if status == 0xD0E and shown >= j.read(MB + 4)[0]: break
        if low != last:                        # firmware updates this after every position
            last, done, beat = low, done + 1, now
            print(f"[{now-t0:6.0f} s] position {done} done: {a.prompt}{text}", flush=True)
        elif now - beat >= 30:
            beat = now
            acc_n, cpu_n = j.read(0x2000000C)[0], j.read(0x20000008)[0]   # SDRAM access counters
            busy = j.read(0x10000000)[0] & 1                              # accelerator busy flag
            print(f"[{now-t0:6.0f} s] still computing position {done+1}: accelerator accesses "
                  f"{acc_n:,}, CPU accesses {cpu_n:,}, accelerator busy={busy}", flush=True)
        time.sleep(0.5)
    print(f"\n{a.prompt}{text}")
    r = j.read(MB, 12)
    total, mv = r[2] | r[3] << 32, r[8] | r[9] << 32
    positions = max(1, len(prompt) - 1 + shown)
    res = dict(mode="accelerator" if r[4] else "CPU only", cycles=total, mv=mv,
               tps=positions / (total / CLK), bus=r[10], acc_bus=r[11])
    print(f"\n\n[{res['mode']}] {total} cycles ({mv} in matmul), {res['tps']:.2f} tokens/s, "
          f"CPU SDRAM accesses {r[10]}, accelerator {r[11]}")
    return res

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["memtest", "gen"])
    ap.add_argument("--prompt", default="Once upon a time")
    ap.add_argument("--steps", type=int, default=128)
    ap.add_argument("--mode", choices=["cpu", "accel", "switch", "compare"], default="switch")
    ap.add_argument("--model", default="model.bin")
    ap.add_argument("--tokenizer", default="tokenizer.bin")
    ap.add_argument("--firmware", default=os.path.join(HERE, "..", "fw", "firmware.bin"))
    ap.add_argument("--no-upload", action="store_true", help="skip uploading firmware/model already in SDRAM")
    a = ap.parse_args()
    j = JTAG(); j.cpu(False)
    if a.cmd == "memtest":
        bad = 0
        for base in [0x08000000, 0x08001000, 0x09FFF000, 0x0BFF0000, 0x0BFFF000]:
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
    print(f"\nTotal speedup {c['cycles']/h['cycles']:.2f}x, matmul speedup {c['mv']/h['mv']:.2f}x, "
          f"CPU SDRAM accesses reduced {100*(1-h['bus']/c['bus']):.1f}%")

if __name__ == "__main__":
    main()