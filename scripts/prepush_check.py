#!/usr/bin/env python3
"""推送编译前自检（pre-CI gate）。

本仓库在 macOS CI 上有付费额度，任何一次编译失败都是浪费：
在真正 git push / 触发 Actions 之前必须先跑本脚本，任何一项 FAIL 都不许推送。

规则（每次成员说「推送编译」时自动执行）：
  1. 工程文件：gen_project.py 能通过，且 Sources 下所有 .swift 都在 pbxproj 里。
  2. 规范守卫：scripts/lint.py（上游常量 / rpath / 打包标记 / 关键 UI 规格）。
  3. 语法解析：swiftc -parse 全部 Swift 源文件。
  4. 作用域自检（本脚本）：
     - `Self.member` 必须定义在当前类型（含 extension）里；
     - `TypeName.member`（项目内类型）必须在该类型里有定义；
     - 跨类型调用项目内 `static func` 必须带类型限定（`Type.name(`），
       防止把 `WhitelistStore.canonical` 写成裸 `canonical(` 或 `Self.canonical(`。
     本地 swiftc -parse 只做语法，不做类型检查，这一项专门补上本次
     编译失败的这一类笔误（历史：fsgetpath 指针类型、Locker 裸调用 canonical、
     Locker 里错误写 Self.canonical）。
     4b. Swift 语义/部署目标守卫（本轮新增）：
     - 计算属性带 getter/setter 不能再写 `= 初值`（历史：mintAccess 报
       "variable with getter/setter cannot have an initial value"）；
     - iOS 17+ 两参数 `.onChange(of:) { _, x in }` 在部署目标 16.0 上会报错，
       必须用单参数形式（历史：7 处 onChange 导致 0.2.1 编译失败）；
     - iOS 16.4+ 的 `.presentationCompactAdaptation` 等新 API 同样受部署目标限制。
  5. 敏感信息：工作区不允许出现 PAT / 私钥 / 临时 .pat 文件。
"""

import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def run(cmd, cwd=ROOT):
    p = subprocess.run(cmd, cwd=str(cwd), shell=isinstance(cmd, str))
    return p.returncode


# ---------------------------------------------------------------------------
# Swift 作用域自检
# ---------------------------------------------------------------------------

def mask_swift(src: str) -> str:
    """把注释与字符串字面量替换成空格（保留换行与长度），便于括号/花括号配对。"""
    out = []
    i, n = 0, len(src)
    block_depth = 0
    while i < n:
        c = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if block_depth:
            if c == "/" and nxt == "*":
                block_depth += 1
                out.append("  ")
                i += 2
                continue
            if c == "*" and nxt == "/":
                block_depth -= 1
                out.append("  ")
                i += 2
                continue
            out.append("\n" if c == "\n" else " ")
            i += 1
            continue
        if c == "/" and nxt == "/":
            while i < n and src[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if c == "/" and nxt == "*":
            block_depth = 1
            out.append("  ")
            i += 2
            continue
        if c == '"':
            triple = src[i:i + 3] == '"""'
            delim = '"""' if triple else '"'
            out.append(" " * len(delim))
            i += len(delim)
            while i < n:
                if src[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                    continue
                if src[i:i + len(delim)] == delim:
                    out.append(" " * len(delim))
                    i += len(delim)
                    break
                out.append("\n" if src[i] == "\n" else " ")
                i += 1
            continue
        out.append(c)
        i += 1
    return "".join(out)


def match_brace(masked: str, open_pos: int) -> int:
    depth = 0
    for i in range(open_pos, len(masked)):
        if masked[i] == "{":
            depth += 1
        elif masked[i] == "}":
            depth -= 1
            if depth == 0:
                return i
    return -1


def wipe_braces(interior: str) -> str:
    """去掉类型体内部所有 {...} 的内容（函数体、嵌套类型体），保留顶层成员声明。"""
    chars = list(interior)
    depth = 0
    for i, c in enumerate(interior):
        if c == "{":
            depth += 1
            chars[i] = " "
        elif c == "}":
            depth = max(0, depth - 1)
            chars[i] = " "
        elif depth > 0 and c != "\n":
            chars[i] = " "
    return "".join(chars)


TYPE_RE = re.compile(r"\b(class|struct|enum|actor|extension)\s+([A-Za-z_]\w*)")


def collect_types(masked_files):
    """返回 type_name -> {members:set, static_funcs:set, spans:[(file_idx,start,end)]}"""
    types = {}
    for fi, (path, masked) in enumerate(masked_files):
        for m in TYPE_RE.finditer(masked):
            kind, name = m.group(1), m.group(2)
            brace = masked.find("{", m.end())
            if brace < 0:
                continue
            # 跳过协议/类型别名/继承列表里没有花括号的情形：花括号前不能跨过 }
            close = match_brace(masked, brace)
            if close < 0:
                continue
            info = types.setdefault(name, {"members": set(), "static_funcs": set(),
                                           "spans": [], "files": set()})
            info["spans"].append((fi, brace, close))
            info["files"].add(fi)
            flat = wipe_braces(masked[brace + 1:close])
            header = masked[m.end():brace]
            info["members"].add("init")
            # 编译器合成成员：CaseIterable -> allCases；枚举原始值 -> rawValue
            if "CaseIterable" in header:
                info["members"].add("allCases")
            if kind == "enum" and re.search(r":\s*(String|Int|UInt|Int\d+|UInt\d+|Double|Float|Character)\b",
                                            header):
                info["members"].add("rawValue")
            # 方法 / 属性 / 嵌套类型 / typealias
            for mm in re.finditer(r"\b(func|var|let|typealias)\s+([A-Za-z_]\w*)", flat):
                info["members"].add(mm.group(2))
            for mm in re.finditer(r"\b(class|struct|enum|actor)\s+([A-Za-z_]\w*)", flat):
                info["members"].add(mm.group(2))
            # enum case（支持逗号分隔、带关联值）
            for mm in re.finditer(r"\bcase\s+([A-Za-z_]\w*(?:\([^)]*\))?(?:\s*,\s*[A-Za-z_]\w*(?:\([^)]*\))?)*)", flat):
                for item in mm.group(1).split(","):
                    nm = item.strip().split("(")[0].strip()
                    if nm:
                        info["members"].add(nm)
            # static func（含 class func）
            for mm in re.finditer(r"\b(func)\s+([A-Za-z_]\w*)", flat):
                head = flat[max(0, mm.start() - 60):mm.start()]
                # 同一行/同一段声明前的修饰符
                if re.search(r"\b(static|class)\s+(?:\w+\s+)*$", head.split("\n")[-1]):
                    info["static_funcs"].add(mm.group(2))
    return types


def owner_of(types, fi, pos):
    best = None
    best_len = None
    for name, info in types.items():
        for (f, b, e) in info["spans"]:
            if f == fi and b <= pos <= e:
                ln = e - b
                if best_len is None or ln < best_len:
                    best, best_len = name, ln
    return best


def check_symbols(src_dir: Path):
    files = sorted(src_dir.rglob("*.swift"))
    masked_files = []
    for p in files:
        masked_files.append((p, mask_swift(p.read_text(encoding="utf-8"))))
    types = collect_types(masked_files)
    errors = []

    # 项目内所有 static func 名 -> 所属类型集合（只保留唯一 owner 的）
    static_owner = {}
    for name, info in types.items():
        for fn in info["static_funcs"]:
            static_owner.setdefault(fn, set()).add(name)

    for fi, (path, masked) in enumerate(masked_files):
        rel = path.relative_to(src_dir)

        # 1) Self.member
        for m in re.finditer(r"\bSelf\.([A-Za-z_]\w*)", masked):
            mem = m.group(1)
            owner = owner_of(types, fi, m.start())
            if owner is None:
                continue
            if mem not in types[owner]["members"]:
                line = masked.count("\n", 0, m.start()) + 1
                errors.append(f"{rel}:{line}: Self.{mem} 不在类型 {owner} 的成员中")

        # 2) TypeName.member（项目内类型）
        for m in re.finditer(r"\b([A-Z][A-Za-z0-9_]*)\.([A-Za-z_]\w*)", masked):
            ty, mem = m.group(1), m.group(2)
            if ty not in types:
                continue
            if mem in {"init", "self", "Type", "allocate", "deallocate"}:
                continue
            if mem not in types[ty]["members"]:
                line = masked.count("\n", 0, m.start()) + 1
                errors.append(f"{rel}:{line}: {ty}.{mem} 在类型 {ty} 中没有定义")

        # 3) 裸调用跨类型 static func
        for fn, owners in static_owner.items():
            if len(owners) != 1:
                continue
            owner = next(iter(owners))
            for m in re.finditer(r"(?<![.\w])" + re.escape(fn) + r"\s*\(", masked):
                prefix = masked[max(0, m.start() - 20):m.start()]
                if re.search(r"\bfunc\s+$", prefix):
                    continue                       # 声明本身
                if re.search(r"\b(override|static|class)\s+$", prefix):
                    continue
                cur = owner_of(types, fi, m.start())
                if cur != owner:
                    line = masked.count("\n", 0, m.start()) + 1
                    errors.append(f"{rel}:{line}: 跨类型直接调用 static func {fn}()，"
                                  f"应写成 {owner}.{fn}()（定义在 {owner}）")
    return errors


def check_swift_semantics(src_dir: Path):
    """本轮新增的语义/部署目标守卫（本地 swiftc -parse 查不出、CI 才会炸的盲区）。"""
    errors = []
    # 部署目标从 scripts/gen_project.py 读取（单一来源），读不到就按 16.0
    deploy = "16.0"
    try:
        gp = (ROOT / "scripts/gen_project.py").read_text(encoding="utf-8", errors="ignore")
        m = re.search(r"IPHONEOS_DEPLOYMENT_TARGET = ([0-9.]+)", gp)
        if m:
            deploy = m.group(1)
    except Exception:
        pass

    for p in sorted(src_dir.rglob("*.swift")):
        rel = p.relative_to(src_dir)
        raw = p.read_text(encoding="utf-8")
        masked = mask_swift(raw)
        lines = raw.splitlines()

        # (a) 计算属性（var ... : T { get ... }）不能再带 `= 初值`
        # 看原始行：`var name: Type ... = ` 且同行/后续紧跟 `{` 且块内出现 get/set
        for i, line in enumerate(lines, 1):
            m = re.search(r"\bvar\s+([A-Za-z_]\w*)\s*:[^=\n]*=\s*(?:[^\n{]*?)\s*\{\s*$", line)
            if not m:
                continue
            # 找该行 `{` 对应的闭合，检查块内首行有 get/set
            tail = "\n".join(lines[i - 1:i + 3])
            if re.search(r"\{\s*\n\s*(?:get|set)\b|\{\s*(?:get|set)\b", tail):
                errors.append(f"{rel}:{i}: 计算属性 {m.group(1)} 带有初始值（计算属性不能有 = 初值；"
                              f"删掉 `= ...`，值放到 _私有存储变量里）")

        # (b) iOS 17+ 两参数 onChange：`.onChange(of: X) { _, y in`
        if _deploy_lt(deploy, "17.0"):
            for i, line in enumerate(lines, 1):
                if re.search(r"\.onChange\(of:\s*[^)]*\)\s*\{\s*_\s*,", line):
                    errors.append(f"{rel}:{i}: 两参数 onChange 需要 iOS 17+（部署目标 {deploy}），"
                                  f"改成 `.onChange(of: X) {{ newValue in` 单参数形式")

        # (c) iOS 16.4+ / 17+ API 黑名单（按部署目标）
        banned = []
        if _deploy_lt(deploy, "16.4"):
            banned.append(("presentationCompactAdaptation", "16.4"))
        if _deploy_lt(deploy, "17.0"):
            banned += [
                ("scrollBounceBehavior", "16.4"),
                ("scrollDismissesKeyboard", "16.0"),
                ("defaultScrollAnchor", "17.0"),
                ("scrollTargetBehavior", "17.0"),
                ("sensoryFeedback", "17.0"),
                ("symbolEffect", "17.0"),
                ("contentUnavailableView", "17.0"),
            ]
        for name, need in banned:
            if re.search(r"\." + name + r"\s*\(", masked):
                # 只有该 API 版本要求确实高于部署目标才报
                if _deploy_lt(deploy, need):
                    for i, line in enumerate(lines, 1):
                        if ("." + name + "(") in line or ("." + name + " (") in line:
                            errors.append(f"{rel}:{i}: `.{name}` 需要 iOS {need}+，部署目标为 {deploy}")
    return errors


def _deploy_lt(deploy: str, need: str) -> bool:
    def parse(v):
        return tuple(int(x) for x in v.split(".") if x.isdigit())
    a, b = parse(deploy), parse(need)
    n = max(len(a), len(b))
    a += (0,) * (n - len(a))
    b += (0,) * (n - len(b))
    return a < b


# ---------------------------------------------------------------------------
# 其余步骤
# ---------------------------------------------------------------------------

def swiftc_path():
    for cand in ("/tmp/swift-tc/usr/bin/swiftc",):
        if os.path.exists(cand):
            return cand
    try:
        out = subprocess.check_output(["xcrun", "-f", "swiftc"], text=True).strip()
        if out:
            return out
    except Exception:
        pass
    return "swiftc"


def find_swiftc_bin():
    for cand in ("/tmp/swift-tc/usr/bin/swiftc",):
        if os.path.exists(cand):
            return cand
    for p in os.environ.get("PATH", "").split(":"):
        f = os.path.join(p, "swiftc")
        if os.path.exists(f):
            return f
    return None


def check_secrets():
    pat = re.compile(r"(github_pat_[A-Za-z0-9_]{10,}|ghp_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|"
                     r"-----BEGIN [A-Z ]*PRIVATE KEY-----)")
    bad = []
    for p in ROOT.rglob("*"):
        if ".git" in p.parts:
            continue
        if p.name.startswith(".pat"):
            bad.append(f"{p.relative_to(ROOT)}: 残留 .pat 临时文件")
            continue
        if p.is_file() and p.stat().st_size < 2_000_000:
            try:
                txt = p.read_text(encoding="utf-8", errors="ignore")
            except Exception:
                continue
            if pat.search(txt):
                bad.append(f"{p.relative_to(ROOT)}: 含疑似凭据/私钥")
    return bad


def main(argv):
    src_dir = ROOT / "Sources"
    if len(argv) >= 3 and argv[1] == "--src":
        src_dir = Path(argv[2])
    failures = []

    print("== 1/5 工程文件（gen_project） ==")
    if src_dir == ROOT / "Sources":
        rc = run([sys.executable, str(ROOT / "scripts/gen_project.py")])
        if rc != 0:
            failures.append("gen_project.py 失败")
        print("gen_project:", "OK" if rc == 0 else "FAIL")
    else:
        print("（--src 模式，跳过）")

    print("== 2/5 规范守卫（lint.py） ==")
    if src_dir == ROOT / "Sources":
        rc = run([sys.executable, str(ROOT / "scripts/lint.py")])
        if rc != 0:
            failures.append("lint.py 失败")
        print("lint:", "OK" if rc == 0 else "FAIL")
    else:
        print("（--src 模式，跳过）")

    print("== 3/5 语法解析（swiftc -parse） ==")
    swiftc = find_swiftc_bin()
    swift_files = sorted(str(p) for p in src_dir.rglob("*.swift"))
    if swiftc is None:
        print("swiftc: 未找到（跳过语法解析，但不算通过——请先安装 Swift 工具链）")
        failures.append("swiftc 不可用，无法做 -parse")
    else:
        p = subprocess.run([swiftc, "-parse"] + swift_files, capture_output=True, text=True)
        if p.returncode != 0:
            tail = "\n".join((p.stdout + p.stderr).strip().splitlines()[-15:])
            print("swiftc -parse FAIL:\n" + tail)
            failures.append("swiftc -parse 失败")
        else:
            print(f"swiftc -parse: OK ({len(swift_files)} files)")

    print("== 4/5 作用域 + Swift 语义/部署目标自检 ==")
    errs = check_symbols(src_dir)
    errs += check_swift_semantics(src_dir)
    if errs:
        print(f"发现 {len(errs)} 处问题：")
        for e in errs[:30]:
            print("  -", e)
        failures.append(f"作用域/语义自检 {len(errs)} 处")
    else:
        print("作用域/语义自检: OK")

    print("== 5/5 敏感信息 ==")
    if src_dir == ROOT / "Sources":
        bad = check_secrets()
        if bad:
            for b in bad[:20]:
                print("  -", b)
            failures.append("发现疑似凭据/私钥残留")
        else:
            print("敏感信息: OK")
    else:
        print("（--src 模式，跳过）")

    print()
    if failures:
        print("自检 FAIL：" + "；".join(failures))
        print("不要推送 / 不要触发编译。先修复并重跑 scripts/prepush_check.py。")
        return 1
    print("自检 PASS：可以推送并触发编译。")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
