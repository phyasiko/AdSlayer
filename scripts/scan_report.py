#!/usr/bin/env python3
"""模拟一次"扫描 -> 导出"，并跑自检：
   - 构造一个假容器树（含广告缓存目录 + 普通目录）
   - 用与 Swift Scanner 相同的打分规则做一遍启发式
   - 输出 report JSON（和 App 导出格式对齐）
   - 再做一遍 lock 模拟（把候选目录里写一个占位文件 + 只读标记），验证算法闭环
这不是单元测试框架，是沙箱里能跑的"行为替身"，用来提前检验规则与连线路。
"""
import json, os, re, stat, tempfile, pathlib

STRONG = ["ksadsdk","ksad","gdt","gdtad","tadcache","tad","pangle","csj","bytedance",
          "splashad","splash","bootimage","launchad","adcache","adsdk","ad_sdk",
          "admob","unityads","vungle","applovin","inmobi","mopub","adcolony",
          "kwad","tencentad","tencent_ad","mediav","sigmob","mintegral","chartboost",
          "googletagmanager","campaign","interstitial","rewarded"]
WEAK = ["ad","ads","advert","promo","promotion","banner","sponsor","popup",
        "interstitial","market","recommend"]

def score(depth, path):
    name = os.path.basename(path).lower()
    rel = path.lower()
    s, reasons = 0, []
    hit = next((k for k in STRONG if k in name), None)
    if hit: s += 70; reasons.append(f"strong '{hit}'")
    w = next((k for k in WEAK if name == k or name.startswith(k+"_") or ("_"+k) in name), None)
    if w: s += 35; reasons.append(f"weak '{w}'")
    if "/library/caches/" in rel or "/tmp/" in rel: s += 15; reasons.append("caches/tmp")
    if "/documents/" in rel: s += 5; reasons.append("documents")
    return min(100, s), reasons

def build_fake_container(root):
    base = os.path.join(root, "Data", "Application", "FAKE-UUID-0001")
    dirs = [
        "Library/Caches/KSAdSDK", "Library/Caches/gdt", "Library/Caches/normal_cache",
        "tmp/TADCache", "Documents/TADCache", "Library/Caches/com.apple.nsurlsessiond",
        "Library/Application Support/CTBootImage",
    ]
    for d in dirs:
        p = os.path.join(base, d)
        os.makedirs(p, exist_ok=True)
        open(os.path.join(p, "sample.dat"), "wb").write(b"x" * 16)
    return base

def main():
    tmp = tempfile.mkdtemp(prefix="adslayer-sim-")
    print("sim container root:", tmp)
    base = build_fake_container(tmp)
    cands = []
    for dp, dn, fn in os.walk(base):
        depth = dp[len(base):].count(os.sep)
        for d in list(dn):
            p = os.path.join(dp, d)
            sc, reasons = score(depth, p)
            if sc >= 40:
                fc = len(os.listdir(p)) if os.path.isdir(p) else 0
                cands.append(dict(path=p, kind="directory", score=sc, reasons=reasons,
                                  fileCount=fc, locked=False))
                dn[:] = [x for x in dn if x != d]
    print("candidates:", len(cands))
    for c in cands:
        print(f"  [{c['score']:3d}] {os.path.join(*c['path'].split('/')[-3:])}  {c['reasons']}")
    report = dict(schema=1, escape="worse_query", scanMode="fast",
                  appsScanned=1, candidates=cands)
    out = pathlib.Path(tmp) / "adslayer-sim-report.json"
    out.write_text(json.dumps(report, ensure_ascii=False, indent=2))
    print("report:", out)

    # simulate lock of the candidates
    for c in cands:
        p = c["path"]
        marker = os.path.join(p, ".adslayer-lock")
        open(marker, "w").write("locked by AdSlayer\n")
        os.chmod(marker, 0o444)
        os.chmod(p, 0o555)
    for c in cands:
        m = os.stat(c["path"]).st_mode & 0o777
        print(f"locked mode {oct(m)} {os.path.basename(c['path'])}")
    # verify write into locked dir fails
    target = cands[0]["path"]
    try:
        open(os.path.join(target, "probe.txt"), "w").write("x")
        print("FAIL: write into locked dir succeeded (running as root?)")
    except PermissionError:
        print("OK: write into locked dir denied")
    # restore so tmp can be cleaned
    for c in cands:
        os.chmod(c["path"], 0o755)

if __name__ == "__main__":
    main()
