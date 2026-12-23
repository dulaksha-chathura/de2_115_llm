// Fixed-point (Q16) llama inference for PicoRV32, supporting up to stories42M in 64 MB SDRAM.
#include <stdint.h>
#ifdef HOST
uint8_t *host_mem;
#define PTR(a) ((void *)(host_mem + ((a) - 0x08000000u)))
#else
#define PTR(a) ((void *)(uintptr_t)(a))
#endif
#define MODEL   0x08000000u
#define SCRATCH 0x0B800000u   // Working arrays (logits, x, h1, h3) -> ~155 KB
#define OBUF    0x0B840000u   // Accelerator INT32 output buffer (128 KB for 32K vocab)
#define XBUF    0x0B870000u   // Accelerator quantized INT8 input buffer (4 KB)
#define MAILBOX 0x0B880000u   // Mailbox (64 KB)
#define KVC     0x0B900000u   // KV cache (4 MB, ends at 0x0BD00000; 64 MB limit is 0x0C000000)
#define ACC     ((volatile uint32_t *)0x10000000u)
#define IO      ((volatile uint32_t *)0x20000000u)

#define MAXD 512
#define MAXH 1536
#define MAXV 32000
#define MAXS 128      // KV cache: 8 layers x 128 x 512 x 2 (K,V) x 4 bytes = 4 MB

static const int32_t *H;
static int dim, hid, nl, nh, nkv, vocab, seq, hs, kvdim, use_hw;
static int32_t inv_sqrt_hs, emb_scale;
static uint64_t mv_cycles;

static uint64_t cycles(void) {
#ifdef HOST
    return 0;
#else
    uint32_t h, l, h2;
    do {
        __asm__ volatile("rdcycleh %0" : "=r"(h));
        __asm__ volatile("rdcycle %0" : "=r"(l));
        __asm__ volatile("rdcycleh %0" : "=r"(h2));
    } while (h != h2);
    return ((uint64_t)h << 32) | l;
#endif
}
static const int32_t *sect(int i) { return (const int32_t *)PTR(MODEL + H[i]); }

static uint32_t isqrt64(uint64_t v) {
    uint64_t r = 0, b = 1ull << 62;
    while (b > v) b >>= 2;
    for (; b; b >>= 2) {
        if (v >= r + b) { v -= r + b; r = (r >> 1) + b; }
        else r >>= 1;
    }
    return (uint32_t)r;
}
static int32_t qexp(int32_t x) {
    int32_t y = (int32_t)(((int64_t)x * 94548) >> 16);
    int i = -(y >> 16);
    uint32_t f = y & 0xffff;
    const int32_t *t = sect(13);
    int32_t v = t[f >> 10] + (((t[(f >> 10) + 1] - t[f >> 10]) * (int32_t)(f & 1023)) >> 10);
    return i > 30 ? 0 : v >> i;
}
static void rmsnorm(int32_t *o, const int32_t *x, const int32_t *w) {
    uint64_t ss = 0;
    for (int i = 0; i < dim; i++) ss += (int64_t)x[i] * x[i];
    uint32_t rms = isqrt64(ss / dim);
    int64_t inv = (1ll << 32) / (rms < 16 ? 16 : rms);
    for (int i = 0; i < dim; i++) o[i] = (int32_t)(((((int64_t)x[i] * inv) >> 16) * w[i]) >> 16);
}
static void softmax(int32_t *p, int n) {
    int32_t m = p[0];
    int64_t s = 0;
    for (int i = 1; i < n; i++) if (p[i] > m) m = p[i];
    for (int i = 0; i < n; i++) { p[i] = qexp(p[i] - m); s += p[i]; }
    int64_t inv = (1ll << 32) / s;
    for (int i = 0; i < n; i++) p[i] = (int32_t)((p[i] * inv) >> 16);
}

static void matvec(int idx, const int32_t *x, int32_t *out, int N, int D) {
    uint32_t waddr = MODEL + H[14 + 2 * idx];
    int32_t scale = H[15 + 2 * idx];
    int32_t mx = 1;
    for (int i = 0; i < N; i++) { int32_t a = x[i] < 0 ? -x[i] : x[i]; if (a > mx) mx = a; }
    int64_t mul = (127ll << 24) / mx;
    int8_t *xq = (int8_t *)PTR(XBUF);
    uint32_t *xw = (uint32_t *)PTR(XBUF);
    for (int i = 0; i < N; i += 4) {
        uint32_t w = 0;
        for (int j = 0; j < 4; j++) w |= (uint32_t)(uint8_t)((x[i + j] * mul) >> 24) << (8 * j);
        xw[i / 4] = w;
    }
    int64_t k = (int64_t)mx * scale / 127;
    volatile int32_t *acc = (volatile int32_t *)PTR(OBUF);
    uint64_t t0 = cycles();
#ifndef HOST
    if (use_hw) {
        ACC[1] = waddr; ACC[2] = XBUF; ACC[3] = OBUF; ACC[4] = N; ACC[5] = D; ACC[0] = 1;
        while (ACC[0] & 1) for (volatile int d = 0; d < 8; d++) ;
    } else
#endif
    {
        const int8_t *W = (const int8_t *)PTR(waddr);
        for (int r = 0; r < D; r++, W += N) {
            int32_t s = 0;
            for (int c = 0; c < N; c++) s += W[c] * xq[c];
            acc[r] = s;
        }
    }
    mv_cycles += cycles() - t0;
    for (int r = 0; r < D; r++) out[r] = (int32_t)((acc[r] * k) >> 24);
}

static void rope(int32_t *v, int heads, int pos) {
    const int32_t *t = sect(9) + pos * hs;
    for (int h = 0; h < heads; h++, v += hs)
        for (int i = 0; i < hs; i += 2) {
            int64_t a = v[i], b = v[i + 1];
            v[i]     = (int32_t)((a * t[i] - b * t[i + 1]) >> 16);
            v[i + 1] = (int32_t)((a * t[i + 1] + b * t[i]) >> 16);
        }
}

static void forward(int token, int pos) {
    int32_t *logits = (int32_t *)PTR(SCRATCH);
    int32_t *att    = logits + MAXV;
    int32_t *x      = att + MAXS;
    int32_t *xn     = x + MAXD;
    int32_t *q      = xn + MAXD;
    int32_t *k      = q + MAXD;
    int32_t *v      = k + MAXD;
    int32_t *o      = v + MAXD;
    int32_t *h1     = o + MAXD;
    int32_t *h3     = h1 + MAXH;

    // Dequantize INT8 token embedding row into Q16 x[]
    const int8_t *emb = (const int8_t *)PTR(MODEL + H[8]) + token * dim;
    for (int i = 0; i < dim; i++) x[i] = (int32_t)emb[i] * emb_scale;

    for (int l = 0; l < nl; l++) {
        rmsnorm(xn, x, sect(10) + l * dim);
        matvec(l * 7 + 0, xn, q, dim, dim);
        matvec(l * 7 + 1, xn, k, dim, kvdim);
        matvec(l * 7 + 2, xn, v, dim, kvdim);
        rope(q, nh, pos);
        rope(k, nkv, pos);
        int32_t *kc = (int32_t *)PTR(KVC) + l * MAXS * kvdim * 2;
        int32_t *vc = kc + MAXS * kvdim;
        for (int i = 0; i < kvdim; i++) { kc[pos * kvdim + i] = k[i]; vc[pos * kvdim + i] = v[i]; }
        for (int h = 0; h < nh; h++) {
            int off = (h / (nh / nkv)) * hs;
            for (int t = 0; t <= pos; t++) {
                int64_t s = 0;
                for (int i = 0; i < hs; i++) s += (int64_t)q[h * hs + i] * kc[t * kvdim + off + i];
                att[t] = (int32_t)(((s >> 16) * inv_sqrt_hs) >> 16);
            }
            softmax(att, pos + 1);
            for (int i = 0; i < hs; i++) {
                int64_t s = 0;
                for (int t = 0; t <= pos; t++) s += (int64_t)att[t] * vc[t * kvdim + off + i];
                o[h * hs + i] = (int32_t)(s >> 16);
            }
        }
        matvec(l * 7 + 3, o, q, dim, dim);
        for (int i = 0; i < dim; i++) x[i] += q[i];
        rmsnorm(xn, x, sect(11) + l * dim);
        matvec(l * 7 + 4, xn, h1, dim, hid);
        matvec(l * 7 + 6, xn, h3, dim, hid);
        for (int i = 0; i < hid; i++) {
            int32_t a = h1[i], e = qexp(a < 0 ? a : -a);
            int32_t sg = (int32_t)((1ll << 32) / (65536 + e));
            if (a < 0) sg = 65536 - sg;
            int32_t s = (int32_t)(((int64_t)a * sg) >> 16);
            h1[i] = (int32_t)(((int64_t)s * h3[i]) >> 16);
        }
        matvec(l * 7 + 5, h1, q, hid, dim);
        for (int i = 0; i < dim; i++) x[i] += q[i];
    }
    rmsnorm(xn, x, sect(12));
    matvec(nl * 7, xn, logits, dim, vocab);
}

static void init(void) {
    H = (const int32_t *)PTR(MODEL);
    dim = H[1]; hid = H[2]; nl = H[3]; nh = H[4]; nkv = H[5]; vocab = H[6]; seq = H[7];
    emb_scale = H[255] ? H[255] : 65536;
    hs = dim / nh; kvdim = nkv * hs;
    inv_sqrt_hs = (int32_t)((1ll << 32) / isqrt64((uint64_t)hs << 32));
}

#ifdef HOST
void host_forward(int token, int pos, int32_t *out) {
    int32_t *logits = (int32_t *)PTR(SCRATCH);
    init();
    forward(token, pos);
    for (int i = 0; i < vocab; i++) out[i] = logits[i];
}
#else
int main(void) {
    volatile uint32_t *mb = (volatile uint32_t *)MAILBOX;
    int32_t *logits = (int32_t *)PTR(SCRATCH);
    mb[0] = 0xCAFEBABE;
    init();
    if (H[0] != 0x4C4C4D31) { mb[0] = 0xBAD00000; for (;;) ; }
    int np = mb[5], steps = mb[6];
    use_hw = mb[7] == 2 ? (IO[1] & 1) : mb[7];
    mb[4] = use_hw;
    if (steps > MAXS) steps = MAXS;
    if (steps > seq) steps = seq;
    mv_cycles = 0;
    IO[2] = 0;
    uint64_t t0 = cycles();
    int tok = mb[1024];
    int n = 0;
    for (int pos = 0; pos < steps; pos++) {
        forward(tok, pos);
        if (pos + 1 < np) tok = mb[1024 + pos + 1];
        else {
            int best = 0;
            for (int i = 1; i < vocab; i++) if (logits[i] > logits[best]) best = i;
            tok = best;
            if (tok == 1) break;
            mb[64 + n] = tok;
            mb[1] = ++n;
        }
        IO[0] = pos;
        uint64_t t = cycles() - t0;
        mb[2] = (uint32_t)t; mb[3] = (uint32_t)(t >> 32);
    }
    uint64_t t = cycles() - t0;
    mb[2] = (uint32_t)t; mb[3] = (uint32_t)(t >> 32);
    mb[8] = (uint32_t)mv_cycles; mb[9] = (uint32_t)(mv_cycles >> 32);
    mb[10] = IO[2]; mb[11] = IO[3];
    mb[0] = 0xD0E;
    for (;;) ;
}
#endif


