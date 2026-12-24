// llama2.c-style int8 inference on PicoRV32 + llm_accel (matmul) + attn_dot (attention)
// The matrix engine streams weights while the CPU rescales the previous result.
// Nothing here is tied to one model or context length: all sizes come from the model
// header, and the on-chip buffers are laid out at start-up.
#include <stdint.h>
#ifdef HOST
uint8_t *host_mem;
static uint32_t host_chip[0x40000 / 4];   // stands in for the on-chip RAMs
#define PTR(a) ((a) < 0x08000000u ? (void *)((uint8_t *)host_chip + (a)) \
                                  : (void *)(host_mem + ((a) - 0x08000000u)))
#else
#define PTR(a) ((void *)(uintptr_t)(a))
#endif

// SDRAM (64 MB): model at the bottom, mailbox at 63 MB, KV cache just below the mailbox
#define MODEL    0x08000000u
#define MAILBOX  0x0BF00000u
#define MB_PROF  16           // word offsets inside the mailbox
#define MB_PROMPT 1024
#define MB_OUT   4096

// 128 KB on-chip shared memory
#define SMEM      0x00020000u
#define SMEM_END  0x00040000u

#define ACC      ((volatile uint32_t *)0x10000000u)
#define IO       ((volatile uint32_t *)0x20000000u)
#define DOT      ((volatile uint32_t *)0x30000000u)
#define DOTV     0x30004000u  // 4096-word vector buffer inside the dot unit
#define DV_Q     0
#define DV_O     256
#define DV_ATT   1024
#define DOT_MAX_HS  256
#define DOT_MAX_POS 3072
#define CAP_MAGIC 0x4B560003u // read at IO+0x10
#define ACC_XBUF  0x10004000u  // inside the matrix engine
#define ACC_OBUF  0x10008000u  // two banks of 2048 words

#define MAXN     2048         // longest matmul input the accelerator takes
#define CHUNK    512          // matmul rows per accelerator call for the output layer

#define BARRIER() __asm__ volatile("" ::: "memory")

static const int32_t *H;
static int dim, hid, nl, nh, nkv, vocab, seq, hs, kvdim, use_hw, use_dot, max_pos;
static int32_t inv_sqrt_hs;
static uint64_t mv_cycles;

static const int32_t *expt, *norm_a, *norm_f, *norm_o, *ropet;
static int32_t *att, *x, *xn, *q, *k, *v, *o, *h1;
static uint32_t xbuf_a, obuf_a[2], kvbase, smem_top;
static int32_t *h_gate, *rope_row;

// Result of the output layer, gathered one chunk at a time
static uint32_t hash;
static int best;
static int32_t best_val;
static int32_t *logit_out;    // only the PC build asks for every logit

enum { P_OTHER, P_QUANT, P_MATMUL, P_NORM, P_ROPE_KV, P_QK, P_SOFTMAX, P_ATTV, P_SILU, P_COUNT };
static uint64_t prof[P_COUNT];
static uint32_t prof_t;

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
// Charge the cycles since the previous mark to one bucket
static inline void mark(int bucket) {
#ifndef HOST
    uint32_t t;
    __asm__ volatile("rdcycle %0" : "=r"(t));
    prof[bucket] += (uint32_t)(t - prof_t);
    prof_t = t;
#else
    (void)bucket;
#endif
}

static const int32_t *sect(int i) { return (const int32_t *)PTR(MODEL + *(H + i)); }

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
    const int32_t *t = expt;
    int32_t v = *(t + (f >> 10)) + (((*(t + (f >> 10) + 1) - *(t + (f >> 10))) * (int32_t)(f & 1023)) >> 10);
    return i > 30 ? 0 : v >> i;
}
static void rmsnorm(int32_t *o, const int32_t *x, const int32_t *w) {
    uint64_t ss = 0;
    for (int i = 0; i < dim; i++) ss += (int64_t)*(x + i) * *(x + i);
    uint32_t rms = isqrt64(ss / dim);
    int64_t inv = (1ll << 32) / (rms < 16 ? 16 : rms);
    for (int i = 0; i < dim; i++) *(o + i) = (int32_t)(((((int64_t)*(x + i) * inv) >> 16) * *(w + i)) >> 16);
}
static void softmax(int32_t *p, int n) {
    int32_t m = *(p + 0);
    int64_t s = 0;
    for (int i = 1; i < n; i++) if (*(p + i) > m) m = *(p + i);
    for (int i = 0; i < n; i++) { *(p + i) = qexp(*(p + i) - m); s += *(p + i); }
    int64_t inv = (1ll << 32) / s;
    for (int i = 0; i < n; i++) *(p + i) = (int32_t)((*(p + i) * inv) >> 16);
}

// Quantize x to int8 into XBUF; returns the largest magnitude. One result serves every
// matrix that multiplies the same x, so x is scanned and packed only once.
static int32_t quantize(const int32_t *in, int N) {
    int32_t mx = 1;
    for (int i = 0; i < N; i++) { int32_t a = *(in + i) < 0 ? -*(in + i) : *(in + i); if (a > mx) mx = a; }
    int64_t mul = (127ll << 24) / mx;
    volatile uint32_t *xw = (volatile uint32_t *)PTR(xbuf_a);
    for (int i = 0; i < N; i += 4) {
        uint32_t w = 0;
        for (int j = 0; j < 4; j++) w |= (uint32_t)(uint8_t)((*(in + i + j) * mul) >> 24) << (8 * j);
        *(xw + (i / 4)) = w;
    }
    mark(P_QUANT);
    return mx;
}

// Start D rows of weights at waddr times XBUF into OBUF[bank]. In hardware this returns at
// once, and the CPU may work on the other bank until mm_wait().
static void mm_start(uint32_t waddr, int N, int D, int bank) {
    uint64_t t0 = cycles();
    BARRIER();   // XBUF must be written before the engine starts
#ifndef HOST
    if (use_hw) {
        *(ACC + 1) = waddr;
        *(ACC + 4) = N;
        *(ACC + 5) = D;
        *(ACC + 6) = (uint32_t)D * (N >> 2);
        *(ACC + 0) = 1u | ((uint32_t)bank << 1);
    } else
#endif
    {
        const int8_t *W = (const int8_t *)PTR(waddr);
        const int8_t *xq = (const int8_t *)PTR(xbuf_a);
        volatile int32_t *acc = (volatile int32_t *)PTR(obuf_a[bank]);
        for (int r = 0; r < D; r++, W += N) {
            int32_t s = 0;
            for (int c = 0; c < N; c++) s += *(W + c) * *(xq + c);
            *(acc + r) = s;
        }
    }
    mv_cycles += cycles() - t0;
    mark(P_MATMUL);
}

static void mm_wait(void) {
    uint64_t t0 = cycles();
#ifndef HOST
    if (use_hw) while (*(ACC + 0) & 1) ;
#endif
    BARRIER();
    mv_cycles += cycles() - t0;
    mark(P_MATMUL);
}

static inline uint32_t weights(int idx) { return MODEL + *(H + 14 + 2 * idx); }
static inline int64_t out_scale(int idx, int32_t mx) { return (int64_t)mx * *(H + 15 + 2 * idx) / 127; }

// (a * s) >> 24, using the two-instruction 32x32 multiply whenever s fits (same result)
static inline int32_t scaled(int32_t a, int64_t s) {
    if (s == (int32_t)s) return (int32_t)(((int64_t)a * (int32_t)s) >> 24);
    return (int32_t)((a * s) >> 24);
}

static void rescale(int bank, int64_t s, int32_t *out, int D) {
    const volatile int32_t *acc = (const volatile int32_t *)PTR(obuf_a[bank]);
    for (int r = 0; r < D; r++) *(out + r) = scaled(*(acc + r), s);
    mark(P_QUANT);
}

// Output layer: vocab rows in chunks. The next chunk streams while this one is rescaled.
static void output_layer(const int32_t *in) {
    int idx = nl * 7;
    int64_t s = out_scale(idx, quantize(in, dim));
    int bank = 0;
    mm_start(weights(idx), dim, vocab < CHUNK ? vocab : CHUNK, bank);
    for (int r0 = 0; r0 < vocab; r0 += CHUNK, bank ^= 1) {
        int D = vocab - r0 < CHUNK ? vocab - r0 : CHUNK;
        mm_wait();
        int next = r0 + CHUNK;
        if (next < vocab)
            mm_start(weights(idx) + (uint32_t)next * dim, dim, vocab - next < CHUNK ? vocab - next : CHUNK, bank ^ 1);
        const volatile int32_t *acc = (const volatile int32_t *)PTR(obuf_a[bank]);
        for (int r = 0; r < D; r++) {
            int32_t l = scaled(*(acc + r), s);
            hash = ((hash << 5) | (hash >> 27)) ^ (uint32_t)l;
            if (r0 + r == 0 || l > best_val) { best_val = l; best = r0 + r; }
            if (logit_out) *(logit_out + r0 + r) = l;
        }
        mark(P_QUANT);
    }
}

// One matrix, nothing to overlap with
static void matvec(int idx, const int32_t *in, int32_t *out, int N, int D) {
    int64_t s = out_scale(idx, quantize(in, N));
    mm_start(weights(idx), N, D, 0);
    mm_wait();
    rescale(0, s, out, D);
}

static void rope(int32_t *v, int heads) {
    const int32_t *t = rope_row;
    for (int h = 0; h < heads; h++, v += hs)
        for (int i = 0; i < hs; i += 2) {
            int64_t a = *(v + i), b = *(v + i + 1);
            *(v + i)     = (int32_t)((a * *(t + i) - b * *(t + i + 1)) >> 16);
            *(v + i + 1) = (int32_t)((a * *(t + i + 1) + b * *(t + i)) >> 16);
        }
}

#ifndef HOST
static void dot_run(uint32_t row0, int len, int rows, int a, int r, int attv) {
    *(DOT + 1) = row0;
    *(DOT + 2) = (uint32_t)kvdim * 4;
    *(DOT + 3) = len;
    *(DOT + 4) = rows;
    *(DOT + 5) = a;
    *(DOT + 6) = r;
    *(DOT + 7) = inv_sqrt_hs;
    BARRIER();
    *(DOT + 0) = attv;
    while (*(DOT + 0) & 1) ;
    BARRIER();
}

// The unit streams K and V from SDRAM itself; the CPU only does the softmax
static void attention_hw(uint32_t kc, uint32_t vc, int pos) {
    int32_t *vec = (int32_t *)PTR(DOTV);
    volatile int32_t *vv = (volatile int32_t *)PTR(DOTV);
    for (int i = 0; i < dim; i += hs) {
        int h = i / hs, off = (h / (nh / nkv)) * hs;
        for (int j = 0; j < hs; j++) *(vv + DV_Q + j) = *(q + i + j);
        dot_run(kc + off * 4, hs, pos + 1, DV_Q, DV_ATT, 0);
        mark(P_QK);
        softmax(vec + DV_ATT, pos + 1);
        mark(P_SOFTMAX);
        dot_run(vc + off * 4, hs, pos + 1, DV_ATT, DV_O, 1);
        for (int j = 0; j < hs; j++) *(o + i + j) = *(vv + DV_O + j);
        mark(P_ATTV);
    }
}
#endif

static void attention_sw(const int32_t *kc, const int32_t *vc, int pos) {
    for (int h = 0; h < nh; h++) {
        int off = (h / (nh / nkv)) * hs;
        for (int t = 0; t <= pos; t++) {
            int64_t s = 0;
            const int32_t *kt = kc + t * kvdim + off;
            for (int i = 0; i < hs; i++) s += (int64_t)*(q + h * hs + i) * *(kt + i);
            *(att + t) = (int32_t)(((s >> 16) * inv_sqrt_hs) >> 16);
        }
        mark(P_QK);
        softmax(att, pos + 1);
        mark(P_SOFTMAX);
        for (int i = 0; i < hs; i++) {
            int64_t s = 0;
            for (int t = 0; t <= pos; t++) s += (int64_t)*(att + t) * *(vc + t * kvdim + off + i);
            *(o + h * hs + i) = (int32_t)(s >> 16);
        }
        mark(P_ATTV);
    }
}

static void embed(int token) {
    if (*(H + 251)) {       // int8 embedding shared with the output layer (large models)
        const int8_t *e = (const int8_t *)sect(8) + (uint32_t)token * dim;
        int32_t s = *(H + 15 + 2 * nl * 7);
        for (int i = 0; i < dim; i++) *(x + i) = (int32_t)(((int64_t)*(e + i) * s) >> 8);
    } else {
        const int32_t *e = sect(8) + (uint32_t)token * dim;
        for (int i = 0; i < dim; i++) *(x + i) = *(e + i);
    }
}

static void forward(int token, int pos) {
    embed(token);
    // only this position's cos/sin row is needed: fetch it from SDRAM once, not per layer and head
    const int32_t *rt = ropet + pos * hs;
    for (int i = 0; i < hs; i++) *((volatile int32_t *)rope_row + i) = *(rt + i);
    mark(P_OTHER);
    for (int l = 0; l < nl; l++) {
        rmsnorm(xn, x, norm_a + l * dim);
        mark(P_NORM);
        // q, k, v share one input: each result is rescaled while the next matrix streams
        int32_t mx = quantize(xn, dim);
        mm_start(weights(l * 7 + 0), dim, dim, 0);
        mm_wait();
        mm_start(weights(l * 7 + 1), dim, kvdim, 1);
        rescale(0, out_scale(l * 7 + 0, mx), q, dim);
        mm_wait();
        mm_start(weights(l * 7 + 2), dim, kvdim, 0);
        rescale(1, out_scale(l * 7 + 1, mx), k, kvdim);
        mm_wait();
        rescale(0, out_scale(l * 7 + 2, mx), v, kvdim);
        rope(q, nh);
        rope(k, nkv);
        uint32_t kc = kvbase + (uint32_t)l * max_pos * kvdim * 8;
        uint32_t vc = kc + (uint32_t)max_pos * kvdim * 4;
        int32_t *kp = (int32_t *)PTR(kc), *vp = (int32_t *)PTR(vc);
        for (int i = 0; i < kvdim; i++) {
            *(kp + pos * kvdim + i) = *(k + i);
            *(vp + pos * kvdim + i) = *(v + i);
        }
        mark(P_ROPE_KV);
#ifndef HOST
        if (use_dot) attention_hw(kc, vc, pos);
        else
#endif
            attention_sw(kp, vp, pos);
        matvec(l * 7 + 3, o, q, dim, dim);
        for (int i = 0; i < dim; i++) *(x + i) += *(q + i);
        mark(P_OTHER);
        rmsnorm(xn, x, norm_f + l * dim);
        mark(P_NORM);
        // w1 and w3 share xn. SiLU of w1's result runs while w3 streams.
        mx = quantize(xn, dim);
        mm_start(weights(l * 7 + 4), dim, hid, 0);
        mm_wait();
        mm_start(weights(l * 7 + 6), dim, hid, 1);
        rescale(0, out_scale(l * 7 + 4, mx), h1, hid);
        for (int i = 0; i < hid; i++) {
            int32_t a = *(h1 + i), e = qexp(a < 0 ? a : -a);
            int32_t sg = (int32_t)((1ll << 32) / (65536 + e));
            if (a < 0) sg = 65536 - sg;
            *(h_gate + i) = (int32_t)(((int64_t)a * sg) >> 16);
        }
        mark(P_SILU);
        mm_wait();
        int64_t s3 = out_scale(l * 7 + 6, mx);
        const volatile int32_t *a3 = (const volatile int32_t *)PTR(obuf_a[1]);
        for (int i = 0; i < hid; i++)
            *(h1 + i) = (int32_t)(((int64_t)*(h_gate + i) * scaled(*(a3 + i), s3)) >> 16);
        mark(P_SILU);
        matvec(l * 7 + 5, h1, q, hid, dim);
        for (int i = 0; i < dim; i++) *(x + i) += *(q + i);
        mark(P_OTHER);
    }
    rmsnorm(xn, x, norm_o);
    mark(P_NORM);
    output_layer(xn);
}

// Reserve words of on-chip shared memory; 0 if there is no room
static uint32_t alloc(uint32_t words) {
    if (words > (SMEM_END - smem_top) / 4) return 0;
    uint32_t a = smem_top;
    smem_top += words * 4;
    return a;
}

// volatile destination: keeps GCC from turning the loop into a memcpy call
static void copy_words(uint32_t dst, const int32_t *src, int n) {
    volatile int32_t *d = (volatile int32_t *)PTR(dst);
    for (int i = 0; i < n; i++) *(d + i) = *(src + i);
}
// A small read-only table: on chip if it fits, otherwise left in SDRAM
static const int32_t *cached(const int32_t *src, uint32_t words) {
    uint32_t a = alloc(words);
    if (!a) return src;
    copy_words(a, src, words);
    return (const int32_t *)PTR(a);
}

// Returns 0, or a mailbox error code. steps is clamped to what the model and SDRAM allow.
static uint32_t init(int steps) {
    const int32_t *model = (const int32_t *)PTR(MODEL);
    if (*model != 0x4C4C4D31) return 0xBAD00000u;
    smem_top = SMEM;
    uint32_t hdr = alloc(256);
    copy_words(hdr, model, 256);
    H = (const int32_t *)PTR(hdr);
    dim = *(H + 1); hid = *(H + 2); nl = *(H + 3); nh = *(H + 4); nkv = *(H + 5); vocab = *(H + 6); seq = *(H + 7);
    hs = dim / nh; kvdim = nkv * hs;
    if (dim > MAXN || hid > MAXN || (dim & 3) || (hid & 3) || nl > 16) return 0xBAD00002u;
    inv_sqrt_hs = (int32_t)((1ll << 32) / isqrt64((uint64_t)hs << 32));

    // The output matrix is the last thing in the model file
    uint32_t model_end = MODEL + *(H + 14 + 2 * nl * 7) + (uint32_t)vocab * dim;
    uint32_t per_pos = (uint32_t)nl * kvdim * 8;
    if (model_end >= MAILBOX) return 0xBAD00001u;
    uint32_t fit = (MAILBOX - model_end) / per_pos;
    if (steps > seq) steps = seq;
    if ((uint32_t)steps > fit) steps = fit;
    if (steps < 1) return 0xBAD00001u;
    max_pos = steps;
    kvbase = MAILBOX - per_pos * steps;

    int maxn = dim > hid ? dim : hid;
    int maxd = maxn > kvdim ? maxn : kvdim;
    if (maxd < CHUNK) maxd = CHUNK;
    uint32_t a_att = alloc(steps), a_vec = alloc(4 * dim + 2 * kvdim + 2 * hid);
    // software matmul keeps its buffers in shared memory; the engine has its own
    xbuf_a = alloc(maxn / 4);
    obuf_a[0] = alloc(maxd);
    obuf_a[1] = alloc(maxd);
    uint32_t a_exp = alloc(65), a_rope = alloc(hs);
    if (maxd > MAXN || !a_att || !a_vec || !xbuf_a || !obuf_a[0] || !obuf_a[1] || !a_exp || !a_rope)
        return 0xBAD00002u;
    rope_row = (int32_t *)PTR(a_rope);
    att = (int32_t *)PTR(a_att);
    x = (int32_t *)PTR(a_vec); xn = x + dim; q = xn + dim; o = q + dim;
    k = o + dim; v = k + kvdim; h1 = v + kvdim; h_gate = h1 + hid;
    copy_words(a_exp, sect(13), 65);
    expt = (const int32_t *)PTR(a_exp);
    norm_a = cached(sect(10), (uint32_t)nl * dim);
    norm_f = cached(sect(11), (uint32_t)nl * dim);
    norm_o = cached(sect(12), dim);
    ropet = sect(9);
    return 0;
}

#ifdef HOST
void host_forward(int token, int pos, int32_t *out) {
    init(0x7fffffff);
    logit_out = out;
    forward(token, pos);
}
#else
int main(void) {
    volatile uint32_t *mb = (volatile uint32_t *)MAILBOX;
    *(mb + 0) = 0xCAFEBABE;
    int np = *(mb + 5), steps = *(mb + 6);
    uint32_t err = init(steps);
    if (err) { *(mb + 0) = err; for (;;) ; }
    steps = max_pos;
    use_hw = *(mb + 7) == 2 ? (*(IO + 1) & 1) : *(mb + 7);
    if (use_hw && *(IO + 4) != CAP_MAGIC) { *(mb + 0) = 0xBAD00003u; for (;;) ; }  // old bitstream
    use_dot = use_hw && hs <= DOT_MAX_HS && max_pos <= DOT_MAX_POS;
    if (use_hw) {
        xbuf_a = ACC_XBUF;
        obuf_a[0] = ACC_OBUF;
        obuf_a[1] = ACC_OBUF + 0x2000u;
    }
    logit_out = 0;
    *(mb + 4) = use_hw;
    *(mb + 13) = use_dot;
    *(mb + 14) = max_pos;
    for (int i = 0; i < P_COUNT; i++) prof[i] = 0;
    mv_cycles = 0;
    hash = 0;                 // rolling hash of every logit, to compare runs bit for bit
    *(IO + 2) = 0;
    uint64_t t0 = cycles();
    prof_t = (uint32_t)t0;
    int tok = *(mb + MB_PROMPT);
    int n = 0;
    for (int pos = 0; pos < steps; pos++) {
        forward(tok, pos);
        *(mb + 12) = hash;
        if (pos + 1 < np) tok = *(mb + MB_PROMPT + pos + 1);
        else {
            tok = best;
            if (tok == 1) break;
            *(mb + MB_OUT + n) = tok;
            *(mb + 1) = ++n;
        }
        *(IO + 0) = pos;
        mark(P_OTHER);
        uint64_t t = cycles() - t0;
        *(mb + 2) = (uint32_t)t; *(mb + 3) = (uint32_t)(t >> 32);
    }
    mark(P_OTHER);
    uint64_t t = cycles() - t0;
    *(mb + 2) = (uint32_t)t; *(mb + 3) = (uint32_t)(t >> 32);
    *(mb + 8) = (uint32_t)mv_cycles; *(mb + 9) = (uint32_t)(mv_cycles >> 32);
    *(mb + 10) = *(IO + 2); *(mb + 11) = *(IO + 3);
    for (int i = 0; i < P_COUNT; i++) {
        *(mb + MB_PROF + 2 * i) = (uint32_t)prof[i];
        *(mb + MB_PROF + 1 + 2 * i) = (uint32_t)(prof[i] >> 32);
    }
    *(mb + 0) = 0xD0E;
    for (;;) ;
}
#endif
