#!/usr/bin/env python3
"""DGX Spark の CPU（Cortex-X925 × 10 + A725 × 10、arm64・Linux）で、焼きなまし（sa_fast）と交換法（pt_fast）の
1 回の時間を測る（docs/spark.md）。到達の割合 p は M4 の大きな実行（data/m4/m4.json）と M5 の 256 系の実行
（data/m5/m5.json）の値を使う（どの機械も同じ種から同じ探索をする）。ここでは先頭のレプリカ・系の到達が
それと同じことだけ確かめる。

    python3 sw/spark_cpu.py      → data/spark/cpu.json

設定（レプリカ数 R・スレッド数・コアの指定）を振り、TTS99 は spark_report.py が目標ごとに最良の設定を選ぶ。
X925 だけ（taskset で CPU 5〜9・15〜19）と、20 コア全部の両方を測る。sa_fast / pt_fast は組（128 レプリカ）を
スレッドに動的に配るので、速さの違うコアが混じっても遅いほうに揃わない。
"""
import json
import os
import re
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OUT = os.path.join(ROOT, "data", "spark")
SEED = 1
X925 = "5-9,15-19"
GRAPHS = {"rr1024": "data/rr_n1024_d4_s1.adj", "G48": "data/gset/G48.adj", "G49": "data/gset/G49.adj",
          "G50": "data/gset/G50.adj"}
# (R, スレッド数, コアの指定)。R = 1,280 は M4 と同じ
SA_CONF = [(1280, 10, X925), (2560, 10, X925), (2560, 20, None), (5120, 20, None), (10240, 20, None),
           (20480, 20, None), (40960, 20, None)]
# (系の数, スレッド数, コアの指定)。1 系 = 16 レプリカ、80 系は M4 と同じ
PT_CONF = [(80, 10, X925), (160, 20, None), (320, 20, None), (640, 20, None)]
PT_TARGETS = [5868, 5872, 5876]


def run(cmd, pin):
    if pin:
        cmd = ["taskset", "-c", pin] + cmd
    p = subprocess.run(cmd, check=True, capture_output=True, text=True)
    sec = float(re.search(r"time ([\d.]+) s", p.stderr).group(1))
    rows = [ln.split() for ln in p.stdout.splitlines() if ln and ln[0].isdigit()]
    return sec, rows


def main():
    os.makedirs(OUT, exist_ok=True)
    subprocess.run(["make", "-s", "-C", HERE, "sa_fast", "pt_fast"], check=True)
    m4 = json.load(open(os.path.join(ROOT, "data/m4/m4.json")))
    m5 = json.load(open(os.path.join(ROOT, "data/m5/m5.json")))
    res = dict(sa=[], pt=[])

    for rec in m4:
        name, tau = rec["name"], rec["tau"]
        g = os.path.join(ROOT, GRAPHS[name])
        s = os.path.join(ROOT, "data/m4", f"{name}_t{tau}.sched")
        targets = sorted(rec["targets"])
        for R, j, pin in SA_CONF:
            runs = 1 if R * rec["n"] * tau > 2e12 else 2
            best = None
            for _ in range(runs):
                sec, rows = run([os.path.join(HERE, "sa_fast"), "-g", g, "-s", s, "-R", str(R), "-S", str(SEED),
                                 "-j", str(j)] + sum((["-t", str(t)] for t in targets), []), pin)
                k = min(R, rec["R_m4"])
                ok = [int(f[3]) for f in rows[:k]] == rec["best"][:k] and all(
                    [int(f[6 + i]) for f in rows[:k]] == rec["hits"][str(t)][:k] for i, t in enumerate(targets))
                if not ok:
                    raise SystemExit(f"{name} τ={tau} R={R}: M4 の実行と食い違う")
                best = sec if best is None else min(best, sec)
            res["sa"].append(dict(name=name, tau=tau, n=rec["n"], R=R, threads=j, cores="X925" if pin else "all",
                                  sec=best))
            print(f"sa {name} τ={tau} R={R} j={j} {'X925' if pin else 'all'}: {best:.3f} s "
                  f"({R * rec['n'] * tau / best:.3g} trials/s)", flush=True)

    g = os.path.join(ROOT, "data/gset/G50.adj")
    lad = os.path.join(ROOT, "data/m5/G50.ladder")
    for r in sorted(m5["pt"], key=lambda r: r["tau"]):
        tau = r["tau"]
        for S, j, pin in PT_CONF:
            runs = 1 if S * 16 * 3000 * tau > 2e12 else 2
            best = None
            for _ in range(runs):
                sec, rows = run([os.path.join(HERE, "pt_fast"), "-g", g, "-l", lad, "-w", str(tau), "-R", str(S),
                                 "-S", str(SEED), "-e", "1", "--lag", "1", "-j", str(j)]
                                + sum((["-t", str(t)] for t in PT_TARGETS), []), pin)
                k = min(S, r["systems"])
                for i, t in enumerate(PT_TARGETS):
                    hit = [any(int(rows[L * 16 + q][6 + i]) >= 0 for q in range(16)) for L in range(k)]
                    if hit != r["sys_hit"][str(t)][:k]:
                        raise SystemExit(f"pt τ={tau} S={S} 目標 {t}: 256 系の実行と食い違う")
                best = sec if best is None else min(best, sec)
            res["pt"].append(dict(tau=tau, systems=S, threads=j, cores="X925" if pin else "all", sec=best))
            print(f"pt G50 τ={tau} S={S} j={j} {'X925' if pin else 'all'}: {best:.3f} s "
                  f"({S * 16 * 3000 * tau / best:.3g} trials/s)", flush=True)

    with open(os.path.join(OUT, "cpu.json"), "w") as f:
        json.dump(res, f, indent=1)


if __name__ == "__main__":
    main()
