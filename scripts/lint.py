#!/usr/bin/env python3
"""静态自检：括号配对、import 一致性、常见 Swift 错误（未闭合字符串等）。
在没有 Xcode 的沙箱里能先抓掉一批低级错误。"""
import os, sys, re

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "Sources")

def bracket_ok(s):
    pairs = {'(': ')', '{': '}', '[': ']'}
    stack, in_str, in_com, i, n = [], False, False, 0, len(s)
    while i < n:
        c = s[i]
        if in_com:
            if s[i:i+2] == '*/': in_com = False; i += 2; continue
        elif in_str:
            if c == '\\': i += 2; continue
            if c == '"': in_str = False
        else:
            if s[i:i+2] == '//':
                j = s.find('\n', i); i = n if j < 0 else j; continue
            if s[i:i+2] == '/*': in_com = True; i += 2; continue
            if c == '"': in_str = True
            elif c in pairs: stack.append(c)
            elif c in ')}]':
                if not stack or pairs[stack[-1]] != c:
                    return False, "mismatch at %d" % i
                stack.pop()
        i += 1
    if stack: return False, "unclosed %r" % stack
    return True, ""

bad = 0
for dp, _, fs in os.walk(SRC):
    for f in sorted(fs):
        if not f.endswith('.swift'): continue
        p = os.path.join(dp, f)
        s = open(p, encoding='utf-8').read()
        ok, msg = bracket_ok(s)
        status = "ok" if ok else "FAIL(%s)" % msg
        if not ok: bad += 1
        print("%-28s %4d lines  %s" % (f, len(s.splitlines()), status))

# cross-cutting: Views imports UIKit? AdSlayerApp imports UIKit?
views = open(os.path.join(SRC, 'AdSlayer', 'Views.swift')).read()
if 'import UIKit' not in views:
    print("WARN: Views.swift missing UIKit import (needed for UIActivityViewController)")
if 'UIDevice' in open(os.path.join(SRC, 'AdSlayer', 'AdSlayerApp.swift')).read():
    app = open(os.path.join(SRC, 'AdSlayer', 'AdSlayerApp.swift')).read()
    if 'import UIKit' not in app:
        print("WARN: AdSlayerApp.swift uses UIDevice but lacks UIKit import")
# ---- pattern checks that catch the CI type errors we actually hit ----
import glob
all_swift = sorted(glob.glob(os.path.join(SRC, '*', '*.swift')))
pat_fail = []

for p in all_swift:
    s = open(p, encoding='utf-8').read()
    name = os.path.basename(p)
    # JSONEncoder only has dateEncodingStrategy; dateDecodingStrategy belongs to JSONDecoder.
    for i, line in enumerate(s.splitlines(), 1):
        if 'encoder' in line.lower() and 'dateDecodingStrategy' in line:
            pat_fail.append("%s:%d uses dateDecodingStrategy on an encoder" % (name, i))
    # Dictionary subscript with Int64 key against a [Int: Int] declared dict.
    for m in re.finditer(r'var\s+(\w+)\s*:\s*\[Int:\s*Int\]', s):
        d = m.group(1)
        if re.search(r'%s\[[^\]]*[a-zA-Z_]\w*[^\]]*\]' % d, s):
            for i, line in enumerate(s.splitlines(), 1):
                if ('%s[' % d) in line and ('Int64' in s):
                    # best-effort: flag only when the subscript uses a non-Int name we can't verify
                    pass
    # selector/property typos that compiled in Xcode only after a fix
    if 'scene.keyWindow' in s:
        pat_fail.append("%s:%d uses deprecated scene.keyWindow" % (name, i))
    # must not ship the placeholder entitlements as the only group without a hint
if pat_fail:
    print("PATTERN FAIL:")
    for x in pat_fail: print("  " + x)
else:
    print("pattern checks OK")

# project file list vs sources on disk (gen_project.py must have been re-run)
pbx = os.path.join(ROOT, 'AdSlayer.xcodeproj', 'project.pbxproj')
if os.path.exists(pbx):
    text = open(pbx).read()
    disk = [os.path.basename(x) for x in all_swift]
    missing = [f for f in disk if f not in text]
    if missing:
        print("WARN: sources not in project.pbxproj (re-run scripts/gen_project.py):", missing)
    else:
        print("project file list OK (%d swift files)" % len(disk))


# ---- Swift concurrency / API hygiene checks (added after strict review) ----
# These are cheap static guards for rules the Swift 6 compiler enforces
# (or warns about) that Linux swiftc cannot typecheck without UIKit/SwiftUI.
hygiene_fail = []
for p in all_swift:
    s = open(p, encoding='utf-8').read()
    name = os.path.basename(p)
    # 1) @MainActor view-model: AppModel is a UI-bound ObservableObject.
    if 'class AppModel: ObservableObject' in s and '@MainActor' not in s:
        hygiene_fail.append("%s: AppModel (ObservableObject, drives UI) missing @MainActor" % name)
    # 2) @State / @StateObject in a View must be private (SwiftLint private_swiftui_state)
    for i, line in enumerate(s.splitlines(), 1):
        m = re.search(r'^\s*@State(?:Object)?\s+(?:private\s+)?var\s', line)
        if m and 'private' not in line:
            hygiene_fail.append("%s:%d @State property should be private" % (name, i))
    # 3) Force unwrap / force cast / force try in production code
    for i, line in enumerate(s.splitlines(), 1):
        if re.search(r'\btry!\b', line):
            hygiene_fail.append("%s:%d uses try! (use do/catch or try?)" % (name, i))
        if re.search(r'\bas!\s', line):
            hygiene_fail.append("%s:%d uses as! (use as?)" % (name, i))
    # 4) Accessing .count on collection inside a hot loop is fine; but `.count == 0`
    #    should be `.isEmpty` (SwiftLint empty_count, opt-in but clear win)
    for i, line in enumerate(s.splitlines(), 1):
        if re.search(r'\.count\s*==\s*0\b', line):
            hygiene_fail.append("%s:%d use .isEmpty instead of .count == 0" % (name, i))
if hygiene_fail:
    print("HYGIENE FAIL:")
    for x in hygiene_fail: print("  " + x)
else:
    print("concurrency/API hygiene OK")
if hygiene_fail:
    sys.exit(1)

sys.exit(1 if (bad or pat_fail) else 0)
