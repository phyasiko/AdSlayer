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
print("lint", "FAILED" if bad else "OK")
sys.exit(1 if bad else 0)
