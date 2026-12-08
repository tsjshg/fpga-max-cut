/*
 * sa_cuda.cu — sa.c の焼きなましを NVIDIA の GPU（CUDA）で回す。結果は sa.c とビット単位で同じ。
 * 考え方は Mac の Metal 版（gpu/sa_gpu.metal・sa_gpu.m）と同じで、それを CUDA に移したもの。
 *
 * 入出力は sa.c と同じ（.adj・.sched・-R・-S・-t・--init・--final・-q、標準出力の形）。
 * --order rand・--rng sm64 は無い（sa_fast と同じ）。-j は受け付けるが使わない。
 *
 *   -e a|b        エンジン。既定は b
 *     a: 1 スレッド = 1 レプリカ。warp の 32 レーン（32 レプリカ）で頂点ごとの 32 bit の語
 *        （ビット lane = レーン lane のレプリカの色）を共有メモリに置き、全レーンが同じ頂点を同時に処理する。
 *        受け入れは __ballot_sync で語にし、全レーンが同じ値を書き戻す。乱数はレーンごとの xorshift64
 *     b: sa_fast と同じビットスライス。1 スレッドが 32 レプリカを持ち、頂点ごとの語（グローバルメモリ、
 *        [v][スレッド]）と、xorshift64 の状態を「ビットごとの語 64 本」で持つ。r < TH[ns] は語のまま上の桁から
 *        比べ、カット値は差 g = best − c の下 GL 桁をビットスライスで足し込み、桁あふれだけ 1 つずつ直す
 *   --tg 数       1 ブロックのスレッド数（32 の倍数）。既定 a: 64、b: 32
 *   --chunk 数    1 回の起動で回す周回数の上限（既定: スレッドあたり約 2^20 頂点ぶん）
 *   --pf 0|1|2    エンジン a の先読み。0: なし、1: 隣の番号を 2 頂点先・語を 1 頂点先に読む（Metal 版と同じ）、
 *                 2（既定）: 1 に加えて、直前の頂点が反転した場合としなかった場合の 2 通りの判定を先に作る（sa_a2）
 *   --amem sh|gl  エンジン a の語の置き場（sh: 共有メモリ、gl: グローバルメモリのまま）。既定 sh
 *   --adj sh|gl   エンジン a（--pf 0・1）の隣の番号の置き場。既定 sh（共有メモリに写す。収まらなければ gl）。
 *                 --pf 2 はいつも共有メモリ
 *
 * 時間（標準エラー）は、最初の起動から最後の起動が終わるまで（最初と最後のカット値を数えるカーネルは含めない）。
 */
#include <cuda_runtime.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define MAX_TARGETS 8
#define NONE UINT64_MAX
#define GOLDEN 0x9E3779B97F4A7C15ull
#define GL 4 /* エンジン b の差 g の下の桁数（Metal 版の既定と同じ） */

#define CK(x)                                                                                    \
    do {                                                                                         \
        cudaError_t e_ = (x);                                                                    \
        if (e_ != cudaSuccess) {                                                                 \
            fprintf(stderr, "%s:%d: CUDA のエラー: %s\n", __FILE__, __LINE__, cudaGetErrorString(e_)); \
            exit(1);                                                                             \
        }                                                                                        \
    } while (0)

struct Params {
    uint32_t seg0, seg1; /* この起動で回す段の組 [seg0, seg1) */
    uint64_t tb;         /* この起動の最初の試行番号 */
    uint32_t nth;        /* スレッドの総数（エンジン b: 語の並びの幅） */
    uint32_t n;          /* 頂点の数 */
    int nt;              /* 目標の数 */
    uint32_t pad;
};

/* ================= エンジン a ================= */

/* 状態: xs[p] = xorshift64（lo, hi）、st[p] = (c, best, 次の目標の番号, 0)、bt[p] = best_t、
 * hit[p*NT + j]、col[group*N + v]（group = p / 32） */
template <int D, int APF, int ADEV, int ASH>
__global__ void sa_a(uint32_t *col, uint2 *xs, int4 *st, uint64_t *bt, uint64_t *hit,
                     const uint16_t *__restrict__ adjg, const uint32_t *__restrict__ th,
                     const uint2 *__restrict__ seg, const int *__restrict__ tgt, Params P)
{
    constexpr int K = (D + 1) / 2;
    extern __shared__ uint32_t sm[];
    const uint32_t N = P.n;
    const int NT = P.nt;
    const uint32_t gid = blockIdx.x * blockDim.x + threadIdx.x;
    const uint32_t lane = threadIdx.x & 31, sg = threadIdx.x >> 5;
    const uint32_t nsg = blockDim.x >> 5;
    uint32_t *cg = col + (size_t)(gid / 32) * N;

    /* 隣の番号: 共有メモリに写すか、グローバルメモリのまま（読み取り専用のキャッシュ） */
    const uint16_t *adj;
    uint32_t *wbase = sm;
    if (ASH) {
        uint16_t *a = (uint16_t *)sm;
        for (uint32_t i = threadIdx.x; i < N * D; i += blockDim.x)
            a[i] = adjg[i];
        adj = a;
        wbase = sm + (N * D + 1) / 2;
        __syncthreads();
    } else {
        adj = adjg;
    }
    uint32_t *w;
    if (ADEV) {
        w = cg;
    } else {
        w = wbase + sg * N;
        for (uint32_t v = lane; v < N; v += 32)
            w[v] = cg[v];
        __syncwarp();
    }
    (void)nsg;

    uint32_t pw = 0, pn[D];
    uint16_t i1[D], i2[D];
    uint32_t v2 = 0;
    if (APF) {
        /* 先読み: 頂点 v を処理するとき、v+1 の語（自分と隣）と v+2 の隣の番号はもう読んである。
         * v+1 の語は v を書き戻す前に読むので、v+1 の隣に v があれば書き戻した値に直す */
        pw = w[0];
#pragma unroll
        for (int j = 0; j < D; j++) {
            pn[j] = w[adj[j]];
            i1[j] = adj[(1 % N) * D + j];
        }
        v2 = 2 % N;
    }
    uint2 x2 = xs[gid];
    uint32_t lo = x2.x, hi = x2.y;
    int4 s4 = st[gid];
    int c = s4.x, best = s4.y, nxt = s4.z;
    const uint64_t tb = P.tb;
    uint32_t tl = 0;
    for (uint32_t si = P.seg0; si < P.seg1; si++) {
        const uint2 sg2 = seg[si];
        const uint32_t *T = th + sg2.x * (D + 1);
        uint32_t TQ[K];
#pragma unroll
        for (int k = 0; k < K; k++)
            TQ[k] = T[k];
        for (uint32_t m = 0; m < sg2.y; m++) {
            const uint16_t *nb = adj;
            for (uint32_t v = 0; v < N; v++, tl++, nb += D) {
                /* xorshift64 を 32 bit の 2 語で */
                hi ^= __funnelshift_l(lo, hi, 13);
                lo ^= lo << 13;
                lo ^= __funnelshift_r(lo, hi, 7);
                hi ^= hi >> 7;
                hi ^= __funnelshift_l(lo, hi, 17);
                lo ^= lo << 17;
                uint32_t wv;
                int nd = 0; /* 違う色の隣の数 */
                if (APF) {
                    uint32_t nw[D];
                    wv = pw;
#pragma unroll
                    for (int j = 0; j < D; j++) {
                        nw[j] = pn[j];
                        i2[j] = i1[j];
                    }
                    /* v+1 の語を読み、v+2 の番号を読む */
                    pw = w[v + 1 == N ? 0 : v + 1];
#pragma unroll
                    for (int j = 0; j < D; j++)
                        pn[j] = w[i1[j]];
#pragma unroll
                    for (int j = 0; j < D; j++)
                        i1[j] = adj[v2 * D + j];
                    v2 = v2 + 1 == N ? 0 : v2 + 1;
#pragma unroll
                    for (int j = 0; j < D; j++)
                        nd += (int)(((nw[j] ^ wv) >> lane) & 1);
                } else {
                    wv = w[v];
#pragma unroll
                    for (int j = 0; j < D; j++)
                        nd += (int)(((w[nb[j]] ^ wv) >> lane) & 1);
                }
                const int ns = D - nd;
                const int dc = 2 * ns - D;
                uint32_t thr = TQ[0];
#pragma unroll
                for (int k = 1; k < K; k++)
                    thr = ns == k ? TQ[k] : thr;
                const bool acc = dc >= 0 || hi < thr;
                const uint32_t mk = __ballot_sync(0xFFFFFFFFu, acc);
                w[v] = wv ^ mk; /* 全レーンが同じ値を書く */
                if (APF) {
#pragma unroll
                    for (int j = 0; j < D; j++)
                        pn[j] = i2[j] == v ? wv ^ mk : pn[j]; /* i2 = v+1 の隣の番号 */
                }
                c += acc ? dc : 0;
                if (c > best) {
                    best = c;
                    const uint64_t t = tb + tl;
                    bt[gid] = t;
                    while (nxt < NT && c >= tgt[nxt]) {
                        hit[(size_t)gid * NT + nxt] = t;
                        nxt++;
                    }
                }
            }
        }
    }
    xs[gid] = make_uint2(lo, hi);
    st[gid] = make_int4(c, best, nxt, 0);
    if (!ADEV) {
        __syncwarp();
        for (uint32_t v = lane; v < N; v += 32)
            cg[v] = w[v];
    }
}

/* カット値を数える（最初と最後）。cnt[p] */
template <int D>
__global__ void count_a(const uint32_t *col, const uint16_t *adj, int *cnt, uint32_t N, uint32_t nth)
{
    const uint32_t gid = blockIdx.x * blockDim.x + threadIdx.x;
    if (gid >= nth)
        return;
    const uint32_t lane = gid & 31;
    const uint32_t *cg = col + (size_t)(gid / 32) * N;
    int c = 0;
    for (uint32_t v = 0; v < N; v++) {
        const uint32_t wv = cg[v];
        for (int j = 0; j < D; j++)
            c += (int)(((cg[adj[v * D + j]] ^ wv) >> lane) & 1);
    }
    cnt[gid] = c / 2;
}

/* エンジン a の先読み 2（--pf 2、既定）: 頂点 v の判定を「直前の頂点 v−1 がこのレプリカで反転した場合」と
 * 「しなかった場合」の両方で先に作り、v−1 の判定が出たら選ぶだけにする。
 *
 * v の隣の語は 1 頂点前（v−1 を書き戻す前）に読むので、v−1 の反転だけがまだ入っていない。v−1 が v の隣なら、
 * 隣の並びの 0 番に置き（ホストが並べ替える。隣の数を数えるだけなので順は結果に効かない）、0 番の値の
 * ビット 0 に印を立てる。反転した場合の違う色の隣の数は、0 番の隣のぶんだけ ±1 になる。
 *
 * 隣の番号は「語の並びの中のバイト位置」（番号 × 4）で、1 行 DP 個（D を 4 の倍数に切り上げ）に詰めて
 * 128 bit ずつ読む。n + 2 行に広げてある（行 n, n+1 = 行 0, 1）ので、2 頂点先の行を読むのに折り返しが要らない。 */
template <int D> struct Row {
    static constexpr int DP = (D + 3) & ~3;
    uint32_t a[DP];
};

template <int D>
__device__ __forceinline__ void load_row(Row<D> &r, const uint32_t *p)
{
#pragma unroll
    for (int k = 0; k < Row<D>::DP / 4; k++) {
        const uint4 q = reinterpret_cast<const uint4 *>(p)[k];
        r.a[4 * k] = q.x;
        r.a[4 * k + 1] = q.y;
        r.a[4 * k + 2] = q.z;
        r.a[4 * k + 3] = q.w;
    }
}

__device__ __forceinline__ uint32_t ldw(const char *wb, uint32_t off)
{
    return *reinterpret_cast<const uint32_t *>(wb + off);
}

template <int D, int ADEV>
__global__ void sa_a2(uint32_t *col, uint2 *xs, int4 *st, uint64_t *bt, uint64_t *hit,
                      const uint32_t *__restrict__ adjx, const uint32_t *__restrict__ th,
                      const uint2 *__restrict__ seg, const int *__restrict__ tgt, Params P)
{
    constexpr int K = (D + 1) / 2;
    constexpr int DP = Row<D>::DP;
    extern __shared__ uint4 sm4[];
    uint32_t *sm = reinterpret_cast<uint32_t *>(sm4);
    const uint32_t N = P.n;
    const int NT = P.nt;
    const uint32_t gid = blockIdx.x * blockDim.x + threadIdx.x;
    const uint32_t lane = threadIdx.x & 31, sg = threadIdx.x >> 5;
    uint32_t *cg = col + (size_t)(gid / 32) * N;

    uint32_t *adj = sm;
    const uint32_t na = (N + 2) * DP;
    for (uint32_t i = threadIdx.x; i < na; i += blockDim.x)
        adj[i] = adjx[i];
    uint32_t *w;
    if (ADEV) {
        w = cg;
    } else {
        w = sm + na + sg * N;
        for (uint32_t v = lane; v < N; v += 32)
            w[v] = cg[v];
    }
    __syncthreads();
    const char *wb = reinterpret_cast<const char *>(w);

    /* 頂点 0 の自分の語・隣の語と、頂点 1 の隣の番号 */
    uint32_t wv = w[0], pn[D];
    Row<D> r0, i1;
    load_row<D>(r0, adj);
    load_row<D>(i1, adj + DP);
    uint32_t hp = r0.a[0] & 1;
#pragma unroll
    for (int j = 0; j < D; j++)
        pn[j] = ldw(wb, r0.a[j] & ~1u);
    bool accp = false; /* 起動の頭では語はすべて書き戻し済みなので「反転しなかった」側を選ぶ */

    uint2 x2 = xs[gid];
    uint32_t lo = x2.x, hi = x2.y;
    int4 s4 = st[gid];
    int c = s4.x, best = s4.y, nxt = s4.z;
    const uint64_t tb = P.tb;
    uint32_t tl = 0;
    /* best の更新は分岐なしで: この起動の中で最後に更新した試行番号 btl をレジスタに持ち、最後に書く。
     * 次の目標の値 tn もレジスタに持ち、届いたとき（まれ）だけ分岐する */
    uint32_t btl = 0xFFFFFFFFu;
    int tn = nxt < NT ? tgt[nxt] : 0x7FFFFFFF;
    for (uint32_t si = P.seg0; si < P.seg1; si++) {
        const uint2 sg2 = seg[si];
        const uint32_t *T = th + sg2.x * (D + 1);
        uint32_t TQ[K];
#pragma unroll
        for (int k = 0; k < K; k++)
            TQ[k] = T[k];
        for (uint32_t mm = 0; mm < sg2.y; mm++) {
            const uint32_t *a2 = adj + 2 * DP; /* 頂点 v+2 の行 */
#pragma unroll 2
            for (uint32_t v = 0; v < N; v++, tl++, a2 += DP) {
                /* v+1 の語（自分と隣）と v+2 の番号を先に読む（v−1 までの書き戻しは済んでいる） */
                const uint32_t pw = w[v + 1 == N ? 0 : v + 1];
                uint32_t qn[D];
                Row<D> i2;
#pragma unroll
                for (int j = 0; j < D; j++)
                    qn[j] = ldw(wb, j == 0 ? i1.a[0] & ~1u : i1.a[j]);
                const uint32_t hq = i1.a[0] & 1;
                load_row<D>(i2, a2);

#ifdef A_NORNG
                hi += lo;
#else
                hi ^= __funnelshift_l(lo, hi, 13);
                lo ^= lo << 13;
                lo ^= __funnelshift_r(lo, hi, 7);
                hi ^= hi >> 7;
                hi ^= __funnelshift_l(lo, hi, 17);
                lo ^= lo << 17;
#endif

                /* 2 通りの判定（nd0: v−1 が反転しなかった場合の違う色の隣の数、nd1: 反転した場合） */
                const int b0 = (int)(((pn[0] ^ wv) >> lane) & 1);
                int nd0 = b0;
#pragma unroll
                for (int j = 1; j < D; j++)
                    nd0 += (int)(((pn[j] ^ wv) >> lane) & 1);
                const int nd1 = nd0 + (hp ? 1 - 2 * b0 : 0);
                uint32_t th0 = TQ[0], th1 = TQ[0];
#pragma unroll
                for (int k = 1; k < K; k++) {
                    th0 = nd0 == D - k ? TQ[k] : th0;
                    th1 = nd1 == D - k ? TQ[k] : th1;
                }
                const bool a0 = 2 * nd0 <= D || hi < th0;
                const bool a1 = 2 * nd1 <= D || hi < th1;
                const bool acc = accp ? a1 : a0;
                const int nd = accp ? nd1 : nd0;

#ifdef A_NOBALLOT
                const uint32_t mk = acc ? 1u << lane : 0u;
#else
                const uint32_t mk = __ballot_sync(0xFFFFFFFFu, acc);
#endif
#ifndef A_NOSTORE
                w[v] = wv ^ mk; /* 全レーンが同じ値を書く */
#else
                lo ^= mk;
#endif
                accp = acc;
                wv = pw;
                hp = hq;
#pragma unroll
                for (int j = 0; j < D; j++)
                    pn[j] = qn[j];
                i1 = i2;

                c += acc ? D - 2 * nd : 0;
#ifndef A_NOTRK
                const bool imp = c > best;
                btl = imp ? tl : btl;
                best = imp ? c : best;
                if (imp && c >= tn) {
                    const uint64_t t = tb + tl;
                    while (nxt < NT && c >= tgt[nxt]) {
                        hit[(size_t)gid * NT + nxt] = t;
                        nxt++;
                    }
                    tn = nxt < NT ? tgt[nxt] : 0x7FFFFFFF;
                }
#endif
            }
        }
    }
    xs[gid] = make_uint2(lo, hi);
    st[gid] = make_int4(c, best, nxt, 0);
    if (btl != 0xFFFFFFFFu)
        bt[gid] = tb + btl;
    if (!ADEV) {
        __syncwarp();
        for (uint32_t v = lane; v < N; v += 32)
            cg[v] = w[v];
    }
}

/* ================= エンジン b ================= */

/* 状態（スレッド q、そのレプリカ p = 32q + i）:
 *   col[v*nth + q]、xb[b*nth + q]（xorshift64 の状態のビット b）、gp[j*nth + q]（g の下の桁 j）、
 *   hh[p]（g の上の桁）、best[p]、nx[p]（次の目標の番号）、bt[p]、hit[p*NT + j] */
template <int D>
__global__ void sa_b(uint32_t *col, uint32_t *xb, uint32_t *gp, int *hh, int *bestv, int *nx, uint64_t *bt,
                     uint64_t *hit, const uint32_t *__restrict__ adjm, const uint32_t *__restrict__ th,
                     const uint2 *__restrict__ seg, const int *__restrict__ tgt, const uint32_t *__restrict__ zs,
                     Params P)
{
    constexpr int K = (D + 1) / 2;
    constexpr int NB = D < 2 ? 1 : D < 4 ? 2 : D < 8 ? 3 : 4;
    constexpr int DB = NB + 2; /* δ = D − 2·ns（−D..D）の桁数 */
    const uint32_t nth = P.nth, N = P.n;
    const int NT = P.nt;
    const uint32_t q = blockIdx.x * blockDim.x + threadIdx.x;
    if (q >= nth)
        return;
    uint32_t X[64];
#pragma unroll
    for (int b = 0; b < 64; b++)
        X[b] = xb[b * nth + q];
    uint32_t G[GL + 1];
#pragma unroll
    for (int j = 0; j < GL; j++)
        G[j] = gp[j * nth + q];
    G[GL] = 0;
    uint32_t *cq = col + q;
    const uint64_t tb = P.tb;
    uint32_t tl = 0;
    for (uint32_t si = P.seg0; si < P.seg1; si++) {
        const uint2 sg2 = seg[si];
        const uint32_t *T = th + sg2.x * (D + 1);
        uint32_t TQ[K];
#pragma unroll
        for (int k = 0; k < K; k++)
            TQ[k] = T[k];
        const int z = (int)zs[sg2.x]; /* どのしきい値でも 0 の上の桁の数 */
        for (uint32_t m = 0; m < sg2.y; m++) {
            const uint32_t *nb = adjm;
            uint32_t *cv = cq;
            for (uint32_t v = 0; v < N; v++, tl++, nb += D, cv += nth) {
                /* xorshift64（語の XOR 155 回。nvcc が 3 入力の論理演算 LOP3 にまとめる） */
#ifndef NO_RNG
#pragma unroll
                for (int b = 63; b >= 13; b--)
                    X[b] ^= X[b - 13];
#pragma unroll
                for (int b = 0; b <= 56; b++)
                    X[b] ^= X[b + 7];
#pragma unroll
                for (int b = 63; b >= 17; b--)
                    X[b] ^= X[b - 17];
#else
                X[63] ^= v;
                X[62] += v;
#endif

                const uint32_t own = *cv;
                uint32_t Pb[NB];
#pragma unroll
                for (int b = 0; b < NB; b++)
                    Pb[b] = 0;
#pragma unroll
                for (int j = 0; j < D; j++) {
#ifdef NO_MEM
                    uint32_t e = ~(X[40 + j] ^ own); /* 隣の語を読まない */
#else
                    uint32_t e = ~(cq[nb[j]] ^ own);
#endif
#pragma unroll
                    for (int b = 0; b < NB; b++) {
                        const uint32_t cy = Pb[b] & e;
                        Pb[b] ^= e;
                        e = cy;
                    }
                }
                uint32_t EQ[D + 1];
#pragma unroll
                for (int k = 0; k <= D; k++) {
                    uint32_t e = ~0u;
#pragma unroll
                    for (int b = 0; b < NB; b++)
                        e &= ((k >> b) & 1) ? Pb[b] : ~Pb[b];
                    EQ[k] = e;
                }
                uint32_t NEG = 0;
#pragma unroll
                for (int k = 0; k < K; k++)
                    NEG |= EQ[k];

                /* LT = (r < TH[ns])。上の z 桁はどのしきい値でも 0 なので「r のその桁が全部 0 か」だけを見る。
                 * 残りの桁は上から比べ、どのレプリカも決まったら飛ばす。z は段ごとに一様なので、展開した列の
                 * 途中へ switch で飛び込む */
                uint32_t eq = NEG, LT = 0;
#ifdef NO_CMP
                LT = X[63] & X[62];
                (void)z;
#else
                uint32_t lead = 0;
                switch (z) {
                    case 32: lead |= X[32]; [[fallthrough]];
                    case 31: lead |= X[33]; [[fallthrough]];
                    case 30: lead |= X[34]; [[fallthrough]];
                    case 29: lead |= X[35]; [[fallthrough]];
                    case 28: lead |= X[36]; [[fallthrough]];
                    case 27: lead |= X[37]; [[fallthrough]];
                    case 26: lead |= X[38]; [[fallthrough]];
                    case 25: lead |= X[39]; [[fallthrough]];
                    case 24: lead |= X[40]; [[fallthrough]];
                    case 23: lead |= X[41]; [[fallthrough]];
                    case 22: lead |= X[42]; [[fallthrough]];
                    case 21: lead |= X[43]; [[fallthrough]];
                    case 20: lead |= X[44]; [[fallthrough]];
                    case 19: lead |= X[45]; [[fallthrough]];
                    case 18: lead |= X[46]; [[fallthrough]];
                    case 17: lead |= X[47]; [[fallthrough]];
                    case 16: lead |= X[48]; [[fallthrough]];
                    case 15: lead |= X[49]; [[fallthrough]];
                    case 14: lead |= X[50]; [[fallthrough]];
                    case 13: lead |= X[51]; [[fallthrough]];
                    case 12: lead |= X[52]; [[fallthrough]];
                    case 11: lead |= X[53]; [[fallthrough]];
                    case 10: lead |= X[54]; [[fallthrough]];
                    case 9: lead |= X[55]; [[fallthrough]];
                    case 8: lead |= X[56]; [[fallthrough]];
                    case 7: lead |= X[57]; [[fallthrough]];
                    case 6: lead |= X[58]; [[fallthrough]];
                    case 5: lead |= X[59]; [[fallthrough]];
                    case 4: lead |= X[60]; [[fallthrough]];
                    case 3: lead |= X[61]; [[fallthrough]];
                    case 2: lead |= X[62]; [[fallthrough]];
                    case 1: lead |= X[63]; [[fallthrough]];
                    default: break;
                }
                eq &= ~lead;
#define CMPB(b)                                                                          \
    if (eq != 0) {                                                                       \
        const uint32_t r = X[32 + (b)];                                                  \
        uint32_t tbit = 0;                                                               \
        _Pragma("unroll") for (int k = 0; k < K; k++) tbit |=                            \
            EQ[k] & (uint32_t)((int32_t)(TQ[k] << (31 - (b))) >> 31);                    \
        LT |= eq & tbit & ~r;                                                            \
        eq &= ~(r ^ tbit);                                                               \
    }
                switch (z) {
                    case 0: CMPB(31); [[fallthrough]];
                    case 1: CMPB(30); [[fallthrough]];
                    case 2: CMPB(29); [[fallthrough]];
                    case 3: CMPB(28); [[fallthrough]];
                    case 4: CMPB(27); [[fallthrough]];
                    case 5: CMPB(26); [[fallthrough]];
                    case 6: CMPB(25); [[fallthrough]];
                    case 7: CMPB(24); [[fallthrough]];
                    case 8: CMPB(23); [[fallthrough]];
                    case 9: CMPB(22); [[fallthrough]];
                    case 10: CMPB(21); [[fallthrough]];
                    case 11: CMPB(20); [[fallthrough]];
                    case 12: CMPB(19); [[fallthrough]];
                    case 13: CMPB(18); [[fallthrough]];
                    case 14: CMPB(17); [[fallthrough]];
                    case 15: CMPB(16); [[fallthrough]];
                    case 16: CMPB(15); [[fallthrough]];
                    case 17: CMPB(14); [[fallthrough]];
                    case 18: CMPB(13); [[fallthrough]];
                    case 19: CMPB(12); [[fallthrough]];
                    case 20: CMPB(11); [[fallthrough]];
                    case 21: CMPB(10); [[fallthrough]];
                    case 22: CMPB(9); [[fallthrough]];
                    case 23: CMPB(8); [[fallthrough]];
                    case 24: CMPB(7); [[fallthrough]];
                    case 25: CMPB(6); [[fallthrough]];
                    case 26: CMPB(5); [[fallthrough]];
                    case 27: CMPB(4); [[fallthrough]];
                    case 28: CMPB(3); [[fallthrough]];
                    case 29: CMPB(2); [[fallthrough]];
                    case 30: CMPB(1); [[fallthrough]];
                    case 31: CMPB(0); [[fallthrough]];
                    default: break;
                }
#undef CMPB
#endif
                const uint32_t ACC = ~NEG | LT;
                *cv = own ^ ACC;

#ifdef NO_TRK
                G[0] ^= ACC;
#else
                /* g += δ（受け入れたレプリカだけ δ = D − 2·ns） */
                uint32_t DL[DB];
#pragma unroll
                for (int j = 0; j < DB; j++) {
                    uint32_t e = 0;
#pragma unroll
                    for (int k = 0; k <= D; k++)
                        if (((D - 2 * k) >> j) & 1)
                            e |= k < K ? EQ[k] & LT : EQ[k];
                    DL[j] = e;
                }
                uint32_t cy = 0;
#pragma unroll
                for (int j = 0; j <= GL; j++) {
                    const uint32_t a = G[j], bb = DL[j < DB ? j : DB - 1];
                    const uint32_t s = a ^ bb;
                    G[j] = s ^ cy;
                    cy = (a & bb) | (cy & s);
                }
                const uint32_t WR = G[GL];
                if (WR != 0) {
                    uint32_t mk = WR;
                    while (mk) {
                        const int i = __ffs(mk) - 1;
                        mk &= mk - 1;
                        const uint32_t p = q * 32 + i;
                        if ((DL[DB - 1] >> i) & 1) { /* δ < 0: 負になった */
                            const int h = hh[p];
                            if (h > 0) {
                                hh[p] = h - 1;
                            } else {
                                /* g = lo − 2^GL < 0: best を超えた。g = 0 にする */
                                int lo = 0;
#pragma unroll
                                for (int j = 0; j < GL; j++)
                                    lo |= (int)((G[j] >> i) & 1) << j;
                                const int c = bestv[p] - (lo - (1 << GL));
                                bestv[p] = c;
                                const uint64_t t = tb + tl;
                                bt[p] = t;
                                int nt = nx[p];
                                if (nt < NT && c >= tgt[nt]) {
                                    while (nt < NT && c >= tgt[nt]) {
                                        hit[(size_t)p * NT + nt] = t;
                                        nt++;
                                    }
                                    nx[p] = nt;
                                }
#pragma unroll
                                for (int j = 0; j < GL; j++)
                                    G[j] &= ~(1u << i);
                            }
                        } else {
                            hh[p] += 1;
                        }
                    }
                    G[GL] = 0;
                }
#endif
            }
        }
    }
#pragma unroll
    for (int b = 0; b < 64; b++)
        xb[b * nth + q] = X[b];
#pragma unroll
    for (int j = 0; j < GL; j++)
        gp[j * nth + q] = G[j];
}

/* カット値を数える（最初と最後）。cnt[32q + i] */
template <int D>
__global__ void count_b(const uint32_t *col, const uint32_t *adjm, int *cnt, uint32_t N, uint32_t nth)
{
    const uint32_t q = blockIdx.x * blockDim.x + threadIdx.x;
    if (q >= nth)
        return;
    uint32_t C[16];
    for (int b = 0; b < 16; b++)
        C[b] = 0;
    for (uint32_t v = 0; v < N; v++) {
        const uint32_t wv = col[(size_t)v * nth + q];
        for (int j = 0; j < D; j++) {
            uint32_t e = col[adjm[v * D + j] + q] ^ wv;
            for (int b = 0; b < 16; b++) {
                const uint32_t cy = C[b] & e;
                C[b] ^= e;
                e = cy;
            }
        }
    }
    for (int i = 0; i < 32; i++) {
        int c = 0;
        for (int b = 0; b < 16; b++)
            c |= (int)((C[b] >> i) & 1) << b;
        cnt[q * 32 + i] = c / 2;
    }
}

/* ================= ホスト ================= */

static uint64_t sm64(uint64_t *s)
{
    uint64_t z = (*s += GOLDEN);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}

static int n, d;
static uint32_t *adj;
static int S;
static uint32_t *sweeps;
static uint32_t *th;
static uint64_t total_sweeps;
static int ntargets;
static int32_t targets[MAX_TARGETS];
static uint64_t master_seed = 1;

static FILE *xopen(const char *path, const char *mode)
{
    FILE *f = fopen(path, mode);
    if (!f) {
        perror(path);
        exit(1);
    }
    return f;
}

static long long read_int(FILE *f, const char *path)
{
    int c;
    long long v;
    for (;;) {
        c = fgetc(f);
        if (c == '#') {
            while ((c = fgetc(f)) != '\n' && c != EOF)
                ;
        } else if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
            continue;
        } else {
            break;
        }
    }
    if (c == EOF) {
        fprintf(stderr, "%s: 途中で終わっている\n", path);
        exit(1);
    }
    ungetc(c, f);
    if (fscanf(f, "%lld", &v) != 1) {
        fprintf(stderr, "%s: 数でないものがある\n", path);
        exit(1);
    }
    return v;
}

static void load_graph(const char *path)
{
    FILE *f = xopen(path, "r");
    n = (int)read_int(f, path);
    d = (int)read_int(f, path);
    adj = (uint32_t *)malloc(sizeof(uint32_t) * n * d);
    for (int i = 0; i < n * d; i++) {
        long long u = read_int(f, path);
        if (u < 0 || u >= n || u == i / d) {
            fprintf(stderr, "%s: 頂点 %d の隣 %lld が範囲外か自己ループ\n", path, i / d, u);
            exit(1);
        }
        adj[i] = (uint32_t)u;
    }
    fclose(f);
    for (int v = 0; v < n; v++)
        for (int i = 0; i < d; i++) {
            uint32_t u = adj[v * d + i];
            int found = 0;
            for (int j = 0; j < d; j++)
                found += adj[u * d + j] == (uint32_t)v;
            if (found != 1) {
                fprintf(stderr, "%s: 辺 %d-%u が対称でないか多重辺\n", path, v, u);
                exit(1);
            }
        }
}

static void load_sched(const char *path)
{
    FILE *f = xopen(path, "r");
    int sd = (int)read_int(f, path);
    if (sd != d) {
        fprintf(stderr, "%s: d=%d だがグラフは d=%d\n", path, sd, d);
        exit(1);
    }
    S = (int)read_int(f, path);
    sweeps = (uint32_t *)malloc(sizeof(uint32_t) * S);
    th = (uint32_t *)malloc(sizeof(uint32_t) * S * (d + 1));
    total_sweeps = 0;
    for (int k = 0; k < S; k++) {
        sweeps[k] = (uint32_t)read_int(f, path);
        total_sweeps += sweeps[k];
        for (int j = 0; j <= d; j++)
            th[k * (d + 1) + j] = (uint32_t)read_int(f, path);
    }
    fclose(f);
}

static int R, RP;
static int NW;
static uint64_t *seeds;
static uint64_t *w0;

static void init_replicas(void)
{
    NW = (n + 63) / 64;
    seeds = (uint64_t *)malloc(sizeof(uint64_t) * RP);
    w0 = (uint64_t *)malloc(sizeof(uint64_t) * (size_t)RP * NW);
    for (int p = 0; p < RP; p++) {
        uint64_t st = master_seed + ((uint64_t)p << 32) * GOLDEN;
        uint64_t seed;
        do
            seed = sm64(&st);
        while (seed == 0);
        seeds[p] = seed;
        for (int k = 0; k < NW; k++)
            w0[(size_t)p * NW + k] = sm64(&st);
    }
}

static int color0(int p, int v)
{
    return (w0[(size_t)p * NW + v / 64] >> (v % 64)) & 1;
}

static void transpose32(uint32_t a[32])
{
    uint32_t m = 0x0000FFFFu;
    for (int j = 16; j != 0; j >>= 1, m ^= m << j)
        for (int k = 0; k < 32; k = (k + j + 1) & ~j) {
            uint32_t t = ((a[k] >> j) ^ a[k + j]) & m;
            a[k] ^= t << j;
            a[k + j] ^= t;
        }
}

static void pack32(int p0, int v0, uint32_t out[32])
{
    for (int i = 0; i < 32; i++)
        out[i] = (uint32_t)(w0[(size_t)(p0 + i) * NW + v0 / 64] >> (v0 % 64));
    transpose32(out);
}

static void dump_colors(const char *path, int (*get)(int p, int v))
{
    FILE *f = xopen(path, "w");
    char *line = (char *)malloc(n + 1);
    for (int p = 0; p < R; p++) {
        for (int v = 0; v < n; v++)
            line[v] = '0' + get(p, v);
        line[n] = '\n';
        fwrite(line, 1, n + 1, f);
    }
    free(line);
    fclose(f);
}

static void print_t(uint64_t t)
{
    if (t == NONE)
        printf(" -1");
    else
        printf(" %" PRIu64, t);
}

static void usage(void)
{
    fprintf(stderr, "使い方: sa_cuda -g graph.adj -s sched.sched [-R レプリカ数] [-S 主種] [-t 目標]...\n"
                    "          [-e a|b] [--tg スレッド数] [--chunk 周回数] [--pf 0|1|2] [--amem sh|gl] [--adj sh|gl]\n"
                    "          [--init 初期の塗り分けの書き出し先] [--final 最後の塗り分けの書き出し先] [-q]\n");
    exit(2);
}

static double now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + 1e-9 * ts.tv_nsec;
}

static uint32_t *g_col;
static int g_eng, g_nth;
static int color_final(int p, int v)
{
    if (g_eng == 'a')
        return (g_col[(size_t)(p / 32) * n + v] >> (p % 32)) & 1;
    return (g_col[(size_t)v * g_nth + p / 32] >> (p % 32)) & 1;
}

template <typename T> static T *dalloc(size_t count)
{
    T *p;
    CK(cudaMalloc(&p, sizeof(T) * (count ? count : 1)));
    CK(cudaMemset(p, 0, sizeof(T) * (count ? count : 1)));
    return p;
}

/* 次数ごとの起動（テンプレートの引数を実行時の値から選ぶ） */
struct Bufs {
    uint32_t *col, *xb, *gp, *adjm, *th, *zs;
    uint2 *xs, *seg;
    int4 *st;
    int *hh, *best, *nx, *tgt, *cnt;
    uint64_t *bt, *hit;
    uint16_t *adj16;
    uint32_t *adjx;
};

template <int D>
static void launch_run(int eng, int pf, int adev, int ash, int blocks, int tg, size_t shmem, const Bufs &B,
                       const Params &pr)
{
    if (eng == 'a' && pf == 2) {
        if (adev)
            sa_a2<D, 1><<<blocks, tg, shmem>>>(B.col, B.xs, B.st, B.bt, B.hit, B.adjx, B.th, B.seg, B.tgt, pr);
        else
            sa_a2<D, 0><<<blocks, tg, shmem>>>(B.col, B.xs, B.st, B.bt, B.hit, B.adjx, B.th, B.seg, B.tgt, pr);
    } else if (eng == 'a') {
#define LA(PF, DV, SH)                                                                                  \
    sa_a<D, PF, DV, SH><<<blocks, tg, shmem>>>(B.col, B.xs, B.st, B.bt, B.hit, B.adj16, B.th, B.seg, B.tgt, pr)
        if (pf && !adev && ash) LA(1, 0, 1);
        else if (pf && !adev && !ash) LA(1, 0, 0);
        else if (pf && adev && ash) LA(1, 1, 1);
        else if (pf && adev && !ash) LA(1, 1, 0);
        else if (!pf && !adev && ash) LA(0, 0, 1);
        else if (!pf && !adev && !ash) LA(0, 0, 0);
        else if (!pf && adev && ash) LA(0, 1, 1);
        else LA(0, 1, 0);
#undef LA
    } else {
        sa_b<D><<<blocks, tg>>>(B.col, B.xb, B.gp, B.hh, B.best, B.nx, B.bt, B.hit, B.adjm, B.th, B.seg, B.tgt, B.zs,
                                pr);
    }
}

template <int D> static void launch_count(int eng, int nth, const Bufs &B)
{
    const int tb = 64, nb = (nth + tb - 1) / tb;
    if (eng == 'a')
        count_a<D><<<nb, tb>>>(B.col, B.adj16, B.cnt, (uint32_t)n, (uint32_t)nth);
    else
        count_b<D><<<nb, tb>>>(B.col, B.adjm, B.cnt, (uint32_t)n, (uint32_t)nth);
}

template <int D> static void set_shmem(int adev, int ash, size_t shmem)
{
    if (shmem > 48 * 1024) {
#define SS(PF, DV, SH) CK(cudaFuncSetAttribute(sa_a<D, PF, DV, SH>, cudaFuncAttributeMaxDynamicSharedMemorySize, (int)shmem))
        SS(1, 0, 1);
        SS(1, 0, 0);
        SS(1, 1, 1);
        SS(1, 1, 0);
        SS(0, 0, 1);
        SS(0, 0, 0);
        SS(0, 1, 1);
        SS(0, 1, 0);
#undef SS
        CK(cudaFuncSetAttribute(sa_a2<D, 0>, cudaFuncAttributeMaxDynamicSharedMemorySize, (int)shmem));
        CK(cudaFuncSetAttribute(sa_a2<D, 1>, cudaFuncAttributeMaxDynamicSharedMemorySize, (int)shmem));
    }
    (void)adev;
    (void)ash;
}

#define BY_D(F, ...)                       \
    switch (d) {                           \
        case 2: F<2>(__VA_ARGS__); break;  \
        case 3: F<3>(__VA_ARGS__); break;  \
        case 4: F<4>(__VA_ARGS__); break;  \
        case 5: F<5>(__VA_ARGS__); break;  \
        case 6: F<6>(__VA_ARGS__); break;  \
        case 7: F<7>(__VA_ARGS__); break;  \
        default: F<8>(__VA_ARGS__); break; \
    }

int main(int argc, char **argv)
{
    const char *gpath = NULL, *spath = NULL, *init_path = NULL, *final_path = NULL;
    int quiet = 0, eng = 'b', tg = 0, pf = 2, adev = 0, ash = 1;
    long chunk = 0;
    R = 16;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        const char *v = i + 1 < argc ? argv[i + 1] : NULL;
#define NEED()       \
    do {             \
        if (!v)      \
            usage(); \
        i++;         \
    } while (0)
        if (!strcmp(a, "-g")) {
            NEED();
            gpath = v;
        } else if (!strcmp(a, "-s")) {
            NEED();
            spath = v;
        } else if (!strcmp(a, "-R")) {
            NEED();
            R = atoi(v);
        } else if (!strcmp(a, "-S")) {
            NEED();
            master_seed = strtoull(v, NULL, 0);
        } else if (!strcmp(a, "-t")) {
            NEED();
            if (ntargets == MAX_TARGETS)
                usage();
            targets[ntargets++] = atoi(v);
        } else if (!strcmp(a, "-j")) {
            NEED();
        } else if (!strcmp(a, "-e")) {
            NEED();
            eng = v[0];
            if ((eng != 'a' && eng != 'b') || v[1])
                usage();
        } else if (!strcmp(a, "--tg")) {
            NEED();
            tg = atoi(v);
        } else if (!strcmp(a, "--chunk")) {
            NEED();
            chunk = atol(v);
        } else if (!strcmp(a, "--pf")) {
            NEED();
            pf = atoi(v);
        } else if (!strcmp(a, "--amem")) {
            NEED();
            adev = !strcmp(v, "gl");
            if (!adev && strcmp(v, "sh"))
                usage();
        } else if (!strcmp(a, "--adj")) {
            NEED();
            ash = !strcmp(v, "sh");
            if (!ash && strcmp(v, "gl"))
                usage();
        } else if (!strcmp(a, "--init")) {
            NEED();
            init_path = v;
        } else if (!strcmp(a, "--final")) {
            NEED();
            final_path = v;
        } else if (!strcmp(a, "-q")) {
            quiet = 1;
        } else {
            usage();
        }
    }
    if (!gpath || !spath || R < 1)
        usage();
    for (int j = 1; j < ntargets; j++)
        if (targets[j] <= targets[j - 1]) {
            fprintf(stderr, "-t は小さい順に並べる\n");
            return 2;
        }
    load_graph(gpath);
    load_sched(spath);
    if (d < 2 || d > 8 || n > 65535 || n * d >= 65536) {
        fprintf(stderr, "sa_cuda: 2 ≤ d ≤ 8・n·d < 65536 だけ扱う（n=%d d=%d）\n", n, d);
        return 1;
    }
    const int K = (d + 1) / 2;

    cudaDeviceProp prop;
    CK(cudaGetDeviceProperties(&prop, 0));
    if (getenv("SA_CUDA_INFO"))
        fprintf(stderr, "%s: SM %d、共有メモリ/ブロック 最大 %zu（opt-in %zu）、L2 %d MB\n", prop.name,
                prop.multiProcessorCount, prop.sharedMemPerBlock, prop.sharedMemPerBlockOptin,
                prop.l2CacheSize >> 20);

    size_t shmem = 0;
    if (eng == 'a') {
        if (!tg)
            tg = 64;
        if (tg % 32) {
            fprintf(stderr, "--tg は 32 の倍数\n");
            return 1;
        }
        if (pf < 0 || pf > 2)
            usage();
        if (pf == 2)
            ash = 1;
        size_t adjb = !ash ? 0 : pf == 2 ? (size_t)(n + 2) * ((d + 3) & ~3) * 4 : ((size_t)n * d + 1) / 2 * 4;
        size_t wb = adev ? 0 : (size_t)(tg / 32) * n * 4;
        if (adjb + wb > prop.sharedMemPerBlockOptin && ash && pf != 2) {
            ash = 0;
            adjb = 0;
        }
        shmem = adjb + wb;
        if (shmem > prop.sharedMemPerBlockOptin) {
            fprintf(stderr, "共有メモリに収まらない（%zu バイト）。--tg を小さくするか --amem gl\n", shmem);
            return 1;
        }
        RP = (R + tg - 1) / tg * tg;
    } else {
        if (!tg)
            tg = 32;
        RP = (R + 32 * tg - 1) / (32 * tg) * (32 * tg);
    }
    const int nth = eng == 'a' ? RP : RP / 32;
    g_eng = eng;
    g_nth = nth;

    init_replicas();

    Bufs B;
    memset(&B, 0, sizeof B);
    {
        uint16_t *h16 = (uint16_t *)malloc(sizeof(uint16_t) * n * d);
        uint32_t *hm = (uint32_t *)malloc(sizeof(uint32_t) * n * d);
        for (int i = 0; i < n * d; i++) {
            h16[i] = (uint16_t)adj[i];
            hm[i] = adj[i] * (uint32_t)nth;
        }
        B.adj16 = dalloc<uint16_t>((size_t)n * d);
        B.adjm = dalloc<uint32_t>((size_t)n * d);
        CK(cudaMemcpy(B.adj16, h16, sizeof(uint16_t) * n * d, cudaMemcpyHostToDevice));
        CK(cudaMemcpy(B.adjm, hm, sizeof(uint32_t) * n * d, cudaMemcpyHostToDevice));
        /* --pf 2 の隣の番号: 語のバイト位置（番号 × 4）で 1 行 DP 個。直前の頂点が隣なら 0 番に置いてビット 0 に印。
         * n + 2 行に広げる */
        const int DP = (d + 3) & ~3;
        uint32_t *hx = (uint32_t *)calloc((size_t)(n + 2) * DP, sizeof(uint32_t));
        for (int v = 0; v < n; v++) {
            const uint32_t prev = (uint32_t)(v == 0 ? n - 1 : v - 1);
            uint32_t *row = hx + (size_t)v * DP;
            for (int j = 0; j < d; j++)
                row[j] = adj[v * d + j];
            for (int j = 0; j < d; j++)
                if (row[j] == prev) {
                    const uint32_t t = row[0];
                    row[0] = row[j];
                    row[j] = t;
                    break;
                }
            const int flag = row[0] == prev;
            for (int j = 0; j < d; j++)
                row[j] *= 4;
            row[0] |= (uint32_t)flag;
        }
        memcpy(hx + (size_t)n * DP, hx, sizeof(uint32_t) * 2 * DP);
        B.adjx = dalloc<uint32_t>((size_t)(n + 2) * DP);
        CK(cudaMemcpy(B.adjx, hx, sizeof(uint32_t) * (n + 2) * DP, cudaMemcpyHostToDevice));
        free(h16);
        free(hm);
        free(hx);
    }
    B.th = dalloc<uint32_t>((size_t)S * (d + 1));
    CK(cudaMemcpy(B.th, th, sizeof(uint32_t) * S * (d + 1), cudaMemcpyHostToDevice));
    B.tgt = dalloc<int>(MAX_TARGETS);
    CK(cudaMemcpy(B.tgt, targets, sizeof(int) * MAX_TARGETS, cudaMemcpyHostToDevice));
    {
        uint32_t *zs = (uint32_t *)malloc(sizeof(uint32_t) * S);
        for (int k = 0; k < S; k++) {
            uint32_t o = 0;
            for (int q = 0; q < K; q++)
                o |= th[k * (d + 1) + q];
            zs[k] = o ? (uint32_t)__builtin_clz(o) : 32;
        }
        B.zs = dalloc<uint32_t>(S);
        CK(cudaMemcpy(B.zs, zs, sizeof(uint32_t) * S, cudaMemcpyHostToDevice));
        free(zs);
    }
    const size_t ncol = (size_t)n * (eng == 'a' ? RP / 32 : nth);
    uint32_t *hcol = (uint32_t *)calloc(ncol, sizeof(uint32_t));
    for (int p0 = 0; p0 < RP; p0 += 32)
        for (int v0 = 0; v0 < n; v0 += 32) {
            uint32_t blk[32];
            pack32(p0, v0, blk);
            for (int j = 0; j < 32 && v0 + j < n; j++) {
                if (eng == 'a')
                    hcol[(size_t)(p0 / 32) * n + v0 + j] = blk[j];
                else
                    hcol[(size_t)(v0 + j) * nth + p0 / 32] = blk[j];
            }
        }
    B.col = dalloc<uint32_t>(ncol);
    CK(cudaMemcpy(B.col, hcol, sizeof(uint32_t) * ncol, cudaMemcpyHostToDevice));
    B.cnt = dalloc<int>(RP);
    B.bt = dalloc<uint64_t>(RP);
    B.hit = dalloc<uint64_t>((size_t)RP * (ntargets ? ntargets : 1));
    CK(cudaMemset(B.bt, 0xFF, sizeof(uint64_t) * RP));
    CK(cudaMemset(B.hit, 0xFF, sizeof(uint64_t) * (size_t)RP * (ntargets ? ntargets : 1)));

    BY_D(launch_count, eng, nth, B);
    CK(cudaGetLastError());
    int32_t *c0 = (int32_t *)malloc(sizeof(int32_t) * RP);
    CK(cudaMemcpy(c0, B.cnt, sizeof(int32_t) * RP, cudaMemcpyDeviceToHost));

    if (eng == 'a') {
        uint32_t *xs = (uint32_t *)malloc(sizeof(uint32_t) * 2 * RP);
        int32_t *st = (int32_t *)calloc(4 * (size_t)RP, sizeof(int32_t));
        for (int p = 0; p < RP; p++) {
            xs[2 * p] = (uint32_t)seeds[p];
            xs[2 * p + 1] = (uint32_t)(seeds[p] >> 32);
            st[4 * p] = c0[p];
            st[4 * p + 1] = c0[p];
        }
        B.xs = dalloc<uint2>(RP);
        B.st = dalloc<int4>(RP);
        CK(cudaMemcpy(B.xs, xs, sizeof(uint32_t) * 2 * RP, cudaMemcpyHostToDevice));
        CK(cudaMemcpy(B.st, st, sizeof(int32_t) * 4 * RP, cudaMemcpyHostToDevice));
        free(xs);
        free(st);
        BY_D(set_shmem, adev, ash, shmem);
    } else {
        uint32_t *xb = (uint32_t *)calloc(64 * (size_t)nth, sizeof(uint32_t));
        for (int q = 0; q < nth; q++)
            for (int i = 0; i < 32; i++) {
                uint64_t s = seeds[q * 32 + i];
                for (int b = 0; b < 64; b++)
                    xb[(size_t)b * nth + q] |= (uint32_t)((s >> b) & 1) << i;
            }
        B.xb = dalloc<uint32_t>(64 * (size_t)nth);
        CK(cudaMemcpy(B.xb, xb, sizeof(uint32_t) * 64 * nth, cudaMemcpyHostToDevice));
        free(xb);
        B.gp = dalloc<uint32_t>((size_t)GL * nth);
        B.hh = dalloc<int>(RP);
        B.best = dalloc<int>(RP);
        B.nx = dalloc<int>(RP);
        CK(cudaMemcpy(B.best, c0, sizeof(int32_t) * RP, cudaMemcpyHostToDevice));
    }

    /* 段と周回数の組を、起動ごとの区間に分ける（1 起動の周回数は chunk 以下） */
    if (chunk <= 0)
        chunk = (1L << 20) / n > 0 ? (1L << 20) / n : 1;
    if ((uint64_t)chunk * n >= (1ull << 31))
        chunk = (long)((1ull << 31) / n);
    uint32_t *segs = (uint32_t *)malloc(sizeof(uint32_t) * 2 * (S + total_sweeps / chunk + 2) * 2);
    int nseg = 0;
    int *cut = (int *)malloc(sizeof(int) * (S + total_sweeps / chunk + 4) * 2);
    int ncut = 0;
    cut[ncut++] = 0;
    long inchunk = 0;
    for (int k = 0; k < S; k++) {
        uint32_t left = sweeps[k];
        while (left > 0) {
            uint32_t take = (uint32_t)(left < (uint32_t)(chunk - inchunk) ? left : (uint32_t)(chunk - inchunk));
            segs[2 * nseg] = (uint32_t)k;
            segs[2 * nseg + 1] = take;
            nseg++;
            left -= take;
            inchunk += take;
            if (inchunk == chunk) {
                cut[ncut++] = nseg;
                inchunk = 0;
            }
        }
    }
    if (cut[ncut - 1] != nseg)
        cut[ncut++] = nseg;
    B.seg = dalloc<uint2>(nseg ? nseg : 1);
    CK(cudaMemcpy(B.seg, segs, sizeof(uint32_t) * 2 * nseg, cudaMemcpyHostToDevice));
    CK(cudaDeviceSynchronize());

    const int blocks = nth / tg;
    cudaEvent_t e0, e1;
    CK(cudaEventCreate(&e0));
    CK(cudaEventCreate(&e1));
    double t0 = now();
    CK(cudaEventRecord(e0));
    uint64_t tbase = 0;
    for (int ci = 0; ci + 1 < ncut; ci++) {
        Params pr;
        memset(&pr, 0, sizeof pr);
        pr.seg0 = (uint32_t)cut[ci];
        pr.seg1 = (uint32_t)cut[ci + 1];
        pr.tb = tbase;
        pr.nth = (uint32_t)nth;
        pr.n = (uint32_t)n;
        pr.nt = ntargets;
        for (int s = cut[ci]; s < cut[ci + 1]; s++)
            tbase += (uint64_t)segs[2 * s + 1] * n;
        BY_D(launch_run, eng, pf, adev, ash, blocks, tg, shmem, B, pr);
    }
    CK(cudaEventRecord(e1));
    CK(cudaEventSynchronize(e1));
    CK(cudaGetLastError());
    double sec = now() - t0;
    float gms = 0;
    CK(cudaEventElapsedTime(&gms, e0, e1));

    BY_D(launch_count, eng, nth, B);
    CK(cudaDeviceSynchronize());
    int32_t *cnt = (int32_t *)malloc(sizeof(int32_t) * RP);
    CK(cudaMemcpy(cnt, B.cnt, sizeof(int32_t) * RP, cudaMemcpyDeviceToHost));
    int32_t *best = (int32_t *)malloc(sizeof(int32_t) * RP), *fin = (int32_t *)malloc(sizeof(int32_t) * RP);
    if (eng == 'a') {
        int32_t *st = (int32_t *)malloc(sizeof(int32_t) * 4 * RP);
        CK(cudaMemcpy(st, B.st, sizeof(int32_t) * 4 * RP, cudaMemcpyDeviceToHost));
        for (int p = 0; p < RP; p++) {
            fin[p] = st[4 * p];
            best[p] = st[4 * p + 1];
        }
        free(st);
    } else {
        uint32_t *gp = (uint32_t *)malloc(sizeof(uint32_t) * GL * nth);
        int32_t *hh = (int32_t *)malloc(sizeof(int32_t) * RP);
        CK(cudaMemcpy(gp, B.gp, sizeof(uint32_t) * GL * nth, cudaMemcpyDeviceToHost));
        CK(cudaMemcpy(hh, B.hh, sizeof(int32_t) * RP, cudaMemcpyDeviceToHost));
        CK(cudaMemcpy(best, B.best, sizeof(int32_t) * RP, cudaMemcpyDeviceToHost));
        for (int p = 0; p < RP; p++) {
            int32_t lo = 0;
            for (int j = 0; j < GL; j++)
                lo |= (int32_t)((gp[(size_t)j * nth + p / 32] >> (p % 32)) & 1) << j;
            fin[p] = best[p] - ((hh[p] << GL) + lo);
        }
        free(gp);
        free(hh);
    }
#if defined(NO_RNG) || defined(NO_CMP) || defined(NO_TRK) || defined(NO_MEM) || defined(A_NORNG) || defined(A_NOBALLOT) || defined(A_NOSTORE) || defined(A_NOTRK)
    const int ablation = 1; /* 部分を外した版（速さの切り分け用）。結果は正しくない */
#else
    const int ablation = 0;
#endif
    for (int p = 0; p < RP && !ablation; p++)
        if (cnt[p] != fin[p]) {
            fprintf(stderr, "レプリカ %d: 足し込んだカット値 %d と数え直した値 %d が違う\n", p, fin[p], cnt[p]);
            return 1;
        }
    uint64_t *bt = (uint64_t *)malloc(sizeof(uint64_t) * RP);
    uint64_t *hit = (uint64_t *)malloc(sizeof(uint64_t) * (size_t)RP * (ntargets ? ntargets : 1));
    CK(cudaMemcpy(bt, B.bt, sizeof(uint64_t) * RP, cudaMemcpyDeviceToHost));
    CK(cudaMemcpy(hit, B.hit, sizeof(uint64_t) * (size_t)RP * (ntargets ? ntargets : 1), cudaMemcpyDeviceToHost));

    printf("# n=%d d=%d edges=%d R=%d seed=%" PRIu64 " stages=%d sweeps=%" PRIu64 " order=seq rng=xs64\n", n, d,
           n * d / 2, R, master_seed, S, total_sweeps);
    if (!quiet) {
        printf("# p seed c0 best best_t final");
        for (int j = 0; j < ntargets; j++)
            printf(" hit_t[%d]", targets[j]);
        printf("\n");
        for (int p = 0; p < R; p++) {
            printf("%d %016" PRIx64 " %d %d", p, seeds[p], c0[p], best[p]);
            print_t(bt[p]);
            printf(" %d", fin[p]);
            for (int j = 0; j < ntargets; j++)
                print_t(hit[(size_t)p * ntargets + j]);
            printf("\n");
        }
    }
    long long sum = 0;
    int32_t mx = best[0], mn = best[0];
    for (int p = 0; p < R; p++) {
        sum += best[p];
        if (best[p] > mx)
            mx = best[p];
        if (best[p] < mn)
            mn = best[p];
    }
    printf("summary best: mean=%.3f min=%d max=%d\n", (double)sum / R, mn, mx);
    for (int j = 0; j < ntargets; j++) {
        int hits = 0;
        for (int p = 0; p < R; p++)
            hits += hit[(size_t)p * ntargets + j] != NONE;
        printf("summary target %d: %d/%d\n", targets[j], hits, R);
    }

    double trials = (double)R * total_sweeps * n;
    double trials_pad = (double)RP * total_sweeps * n;
    fprintf(stderr,
            "time %.3f s, %.3g trials/s (engine=%c R=%d padded=%d tg=%d launches=%d gpu=%.3f s, %.3g trials/s padded)\n",
            sec, trials / sec, eng, R, RP, tg, ncut - 1, gms / 1e3, trials_pad / sec);

    if (init_path)
        dump_colors(init_path, color0);
    if (final_path) {
        g_col = (uint32_t *)malloc(sizeof(uint32_t) * ncol);
        CK(cudaMemcpy(g_col, B.col, sizeof(uint32_t) * ncol, cudaMemcpyDeviceToHost));
        dump_colors(final_path, color_final);
    }
    return 0;
}
