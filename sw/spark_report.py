#!/usr/bin/env python3
"""DGX Spark の集計: TTS99 を FPGA・M4（CPU・GPU）と並べる（docs/spark.md の表）。

    python3 sw/spark_report.py
    （data/spark/cpu.json・data/spark/gpu/tts.json、data/m4/*、data/m5/*、data/gpu/tts.json を読む）

到達の割合 p は M4 の大きな実行（焼きなまし 10,240 レプリカ、data/m4/m4.json）と M5 の 256 系の実行（交換法、
data/m5/m5.json）の値。時間は各機械の実測。FPGA・M4 は m4_report.py・m5_report.py・gpu/tts_report.py と同じ計算。
Spark は設定（R・スレッド・コア、GPU はエンジンと R）ごとに測った 1 回の時間から、目標ごとに TTS99 が最小のものを選ぶ。
G50・5876 は m4.json に目標が無く、p は 10 万周回の値（m5.json）だけ。GPU はその目標のために走らせた実行
（data/spark/gpu/tts.json に後から足したもの）だけを使う（M4 の GPU は走らせていないので —）。
"""
import json
import math
import os
from collections import defaultdict

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def tts(t, p, R):
    if p <= 0 or math.isnan(t):
        return math.inf
    P = 1 - (1 - p) ** R
    return t if P >= 0.99 else t * math.log(0.01) / math.log(1 - P)


def fmt(x):
    if math.isinf(x):
        return "—"
    if x >= 100:
        return f"{x:,.0f} s"
    if x >= 1:
        return f"{x:.2f} s"
    return f"{x * 1e3:.1f} ms"


def load(path):
    return json.load(open(os.path.join(ROOT, path)))


def main():
    m4 = load("data/m4/m4.json")
    m5 = load("data/m5/m5.json")
    cpu = load("data/spark/cpu.json")
    sgpu = load("data/spark/gpu/tts.json")
    mgpu = load("data/gpu/tts.json")
    fsa = {json.loads(l)["name"]: json.loads(l) for l in open(os.path.join(ROOT, "data/m4/fpga.jsonl"))}
    fpt = {json.loads(l)["name"]: json.loads(l) for l in open(os.path.join(ROOT, "data/m5/fpga_pt.jsonl"))}
    m4t = {}
    for line in open(os.path.join(ROOT, "data/m4/m4_r1280.txt")):
        f = line.split()
        if len(f) >= 3:
            m4t[f"{f[0]}_t{f[1]}"] = float(f[2])
    m4pt = {int(l.split()[0]): float(l.split()[1]) for l in open(os.path.join(ROOT, "data/m5/m4pt_r80.txt"))}
    scpu = defaultdict(list)
    for r in cpu["sa"]:
        scpu[(r["name"], r["tau"])].append(r)

    # 焼きなまし: (問題, 目標) → 機械 → (TTS99, τ, 付記)
    INF = (math.inf, 0, "")
    best = {}
    ptab = {}  # (問題, 目標, τ) → p
    for rec in m4:
        name, tau = rec["name"], rec["tau"]
        key = f"{name}_t{tau}"
        ps = {t: sum(1 for h in rec["hits"][str(t)] if h >= 0) / rec["R_m4"] for t in rec["targets"]}
        if name == "G50" and tau == 100000:
            ps[5876] = m5["sa_5876_tau100000"] / rec["R_m4"]
        for t, p in ps.items():
            ptab[(name, t, tau)] = p
            b = best.setdefault((name, t), defaultdict(lambda: INF))
            b["fpga"] = min(b["fpga"], (tts(fsa[key]["wall"], p, 896), tau, ""))
            b["m4"] = min(b["m4"], (tts(m4t[key], p, 1280), tau, ""))
            for r in scpu[(name, tau)]:
                b["scpu"] = min(b["scpu"], (tts(r["sec"], p, r["R"]), tau,
                                            f"R={r['R']:,}・{r['threads']} スレッド{'（X925）' if r['cores'] == 'X925' else ''}"))
    for src, k in ((mgpu, "mgpu"), (sgpu, "sgpu")):
        for m in src["meas"]:
            if not m["match"]:
                raise SystemExit(f"GPU の実行が M4 と食い違う: {m}")
            b = best[(m["name"], m["target"])]
            b[k] = min(b[k], (m["tts"], m["tau"], f"{m['engine']}・R={m['R']:,}"))

    ratio = lambda a, b: f"{a / b:.2f}" if not math.isinf(b) else "—"
    cell = lambda x: f"{fmt(x[0])}（τ={x[1]:,}）" if not math.isinf(x[0]) else "—"
    cellx = lambda x: f"{fmt(x[0])}（τ={x[1]:,}、{x[2]}）" if not math.isinf(x[0]) else "—"
    print("## 焼きなましの TTS99\n")
    print("| 問題 | 目標 | FPGA K=56 | M4 CPU 10 コア | M4 GPU | Spark CPU 20 コア | Spark GPU | Spark（良いほう） / M4 CPU | / M4 GPU | / FPGA |")
    print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    for (name, t), b in sorted(best.items(), key=lambda kv: (["rr1024", "G48", "G49", "G50"].index(kv[0][0]), kv[0][1])):
        s = min(b["scpu"][0], b["sgpu"][0])
        print(f"| {name} | {t} | {cell(b['fpga'])} | {cell(b['m4'])} | {cell(b['mgpu'])} | {cellx(b['scpu'])} | "
              f"{cellx(b['sgpu'])} | {ratio(s, b['m4'][0])} | {ratio(s, b['mgpu'][0])} | {ratio(s, b['fpga'][0])} |")

    print("\n## 交換法の TTS99（G50）\n")
    print("| 目標 | FPGA 交換法 K=48 | M4 交換法 10 コア | Spark CPU 交換法 | Spark 交換法 / M4 交換法 | Spark 焼きなまし（上の表の良いほう） |")
    print("|---:|---:|---:|---:|---:|---:|")
    for t in (5868, 5872, 5876):
        f, m, s = INF, INF, INF
        for r in m5["pt"]:
            P = sum(r["sys_hit"][str(t)]) / r["systems"]
            f = min(f, (tts(fpt[r["name"]]["wall"], P, 48), r["tau"], ""))
            m = min(m, (tts(m4pt[r["tau"]], P, 80), r["tau"], ""))
            for c in cpu["pt"]:
                if c["tau"] == r["tau"]:
                    s = min(s, (tts(c["sec"], P, c["systems"]), r["tau"],
                                f"{c['systems']} 系・{c['threads']} スレッド{'（X925）' if c['cores'] == 'X925' else ''}"))
        b = best[("G50", t)]
        sa = min(b["scpu"], b["sgpu"])
        print(f"| {t} | {cell(f)} | {cell(m)} | {cellx(s)} | {s[0] / m[0]:.2f} | {cellx(sa)} |")


if __name__ == "__main__":
    main()
