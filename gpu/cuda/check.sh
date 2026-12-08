#!/bin/bash
# CUDA 版（gpu/cuda/sa_cuda、エンジン a・b）と sw/sa を突き合わせる（標準出力・--init・--final の塗り分け）。
# グラフとスケジュールとレプリカ数は gpu/check.sh（Metal 版）と同じ。
# 設定: エンジン a の既定（先読み 2: 2 通りの判定を先に作る）/ 起動を細かく分ける（--chunk 3、段の途中で切れる）・
# ブロックを小さく / 語をグローバルメモリに・ブロック 3 warp / 先読み 1（Metal 版と同じ）/ 先読みなし /
# 先読み 1 で隣の番号と語をグローバルメモリに / エンジン b の既定 / 細かく分けて小さいブロック。
# 全部一致すれば 0 で終わる。
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
make -s -C sw sa
make -s -C gpu/cuda sa_cuda
fail=0
python3 sw/gen_regular.py 128 5 --seed 3 -o "$tmp/rr_n128_d5.adj" 2>/dev/null
python3 sw/gen_regular.py 100 6 --seed 4 -o "$tmp/rr_n100_d6.adj" 2>/dev/null
for case in "data/rr_n256_d4_s1 4 410 420" "data/circ_n64_d4 4 76 86" "data/rr_n100_d4_s1 4 160 170" \
            "data/rr_n64_d3_s1 3 75 80" "data/rr_n1024_d3_s1 3 1200 1260" \
            "$tmp/rr_n128_d5 5 230 250" "$tmp/rr_n100_d6 6 210 230"; do
    read -r g d t1 t2 <<<"$case"
    for sched in "3 0.3 20 2" "0.8 0.2 4 5"; do
        read -r T0 T1 S m <<<"$sched"
        python3 sw/make_sched.py "$d" --T0 "$T0" --T1 "$T1" --stages "$S" --sweeps "$m" -o "$tmp/s"
        for R in 8 200 1000; do
            args=(-g "$g.adj" -s "$tmp/s" -R "$R" -S 11 -t 0 -t "$t1" -t "$t2")
            sw/sa "${args[@]}" -j 4 --init "$tmp/i0" --final "$tmp/f0" >"$tmp/o0" 2>/dev/null
            ng=""
            for opt in "-e a" "-e a --chunk 3 --tg 32" "-e a --amem gl --tg 96" "-e a --pf 1" "-e a --pf 0" "-e a --pf 1 --adj gl --amem gl" "-e b" "-e b --chunk 3 --tg 32"; do
                # shellcheck disable=SC2086
                gpu/cuda/sa_cuda "${args[@]}" $opt --init "$tmp/i1" --final "$tmp/f1" >"$tmp/o1" 2>/dev/null \
                    || { ng="$ng [$opt](失敗)"; continue; }
                cmp -s "$tmp/o0" "$tmp/o1" && cmp -s "$tmp/i0" "$tmp/i1" && cmp -s "$tmp/f0" "$tmp/f1" || ng="$ng [$opt]"
            done
            hits=$(grep "summary target $t2:" "$tmp/o0" | cut -d' ' -f4)
            if [ -n "$ng" ]; then echo "NG sa_cuda $(basename "$g") T0=$T0 R=$R:$ng"; fail=1
            else echo "OK sa_cuda $(basename "$g") T0=$T0 R=$R a・b × 設定 8 通り（目標 $t2 に $hits）"; fi
        done
    done
done
exit $fail
