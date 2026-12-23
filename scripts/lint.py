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
    # 5) App-layer files that reference AdSlayerCore types must import the module.
    if os.path.basename(os.path.dirname(p)) == 'AdSlayer' and 'import AdSlayerCore' not in s:
        if re.search(r'\b(Exporter|ScanReport|Candidate|LockRecord|Scanner|Locker|MCM|PathLeak)\b', s):
            hygiene_fail.append("%s uses AdSlayerCore types without import AdSlayerCore" % name)
if hygiene_fail:
    print("HYGIENE FAIL:")
    for x in hygiene_fail: print("  " + x)
else:
    print("concurrency/API hygiene OK")

# ---- spec drift guards -------------------------------------------------------
# 锚定到上游 forcequitOS/worse_query 的源码事实与该项目的构建约束，
# 防止「凭记忆改常量 / 改调用方式」再次引入不一致。
spec_fail = []
qe = open(os.path.join(SRC, 'AdSlayerCore', 'QueryEngine.swift'), encoding='utf-8').read()
required = [
    ('classAppContainer: UInt64 = 7', 'container class 7 (upstream)'),
    ('partCaches: UInt64 = 3', 'part 3 = Library/Caches (upstream)'),
    ('flagsIOS26: UInt64 = 0x0000000800000000', 'alt flags for iOS 26 AppGroup (upstream)'),
    ('flagsDefault: UInt64 = 0x0000008000000000', 'default flags (upstream)'),
    ('"container_query_set_group_identifiers"', 'upstream query symbol'),
    ('"container_query_operation_set_flags"', 'upstream flags symbol'),
    ('"container_query_operation_set_part"', 'upstream part symbol'),
    ('"container_copy_sandbox_token"', 'upstream token symbol'),
    ('free(token)', 'sandbox token is a malloc string and must be free()d'),
    ('operatingSystemVersion.majorVersion', 'flags rule must follow upstream majorVersion==26 && Shared/AppGroup'),
]
for needle, desc in required:
    if needle not in qe:
        spec_fail.append('QueryEngine.swift missing: ' + desc)
if 'xpc_release(token' in qe or 'xpcRelease(token' in qe:
    spec_fail.append('QueryEngine.swift: sandbox token must not be released with xpc_release')

app_text = open(os.path.join(SRC, 'AdSlayer', 'AdSlayerApp.swift'), encoding='utf-8').read()
if 'PathLeak.children' not in app_text:
    spec_fail.append('AdSlayerApp.swift: missing PathLeak enumeration fallback (parent-dir mint is not allowed on iOS 26)')
if 'mintAccessHandles' not in app_text:
    spec_fail.append('AdSlayerApp.swift: lock/rollback must re-mint sandbox extensions')

# 进度可见性：pathleak 阶段必须上报进度，否则 UI 停在 0/0 看起来像卡死。
leak = open(os.path.join(SRC, 'AdSlayerCore', 'PathLeak.swift'), encoding='utf-8').read()
if 'onProgress' not in leak:
    spec_fail.append('PathLeak.swift: children() must expose onProgress so the slow inode walk is visible')
if 'onProgress:' not in app_text or '定位 · 已找到' not in app_text:
    spec_fail.append('AdSlayerApp.swift: pathleak step must wire onProgress to short progress lines')
if 'postStatus' not in app_text:
    spec_fail.append('AdSlayerApp.swift: scan phase status (postStatus) missing')
if not os.path.exists(os.path.join(SRC, 'AdSlayerCore', 'PathLeak.swift')):
    spec_fail.append('AdSlayerCore/PathLeak.swift missing')

# 日志刷屏防护：高频 inode/容器读数只能刷进度行，不能写进日志。
if 'postLog("pathleak: 找到第' in app_text or 'postLog("pathleak: 已检查' in app_text:
    spec_fail.append('AdSlayerApp.swift: high-frequency pathleak readings must not be written to logs')
# 带时间戳的日志模型与统一写入入口。
if 'struct LogEntry: Identifiable, Equatable' not in app_text or 'f.dateFormat = "HH:mm:ss"' not in app_text:
    spec_fail.append('AdSlayerApp.swift: timestamped LogEntry / HH:mm:ss formatter missing')
if '@Published var logs: [LogEntry]' not in app_text or 'func appendLog(_ line: String)' not in app_text or 'let entry = LogEntry(time: Date(), text: line)' not in app_text:
    spec_fail.append('AdSlayerApp.swift: logs must be [LogEntry] appended only via appendLog(_:)')
# 一次行为从开始到完成打包成一条会话记录（设置/锁定页按会话展示）
for needle, desc in [
    ('struct LogSession: Identifiable, Equatable', 'session-packed log model'),
    ('struct LogSession: Identifiable, Equatable, Sendable', 'log session crosses to disk queue (Sendable)'),
    ('@Published private(set) var sessions: [LogSession]', 'published sessions'),
    ('func beginSession()', 'session start hook'),
    ('func endSession(_ title: String)', 'session end hook'),
    ('@Published var respringRequested = false', 'respring presentation trigger'),
    ('.fullScreenCover(isPresented: $model.respringRequested)', 'respring sheet presentation'),
    ('func clearLogs()', 'settings must be able to clear the current log window'),
    ('var fileURL: URL? = nil', 'each session must point to its single log file'),
    ('LogArchive.write(session)', 'each session must be persisted as one categorized log file'),
    ('LogArchive.loadSessions()', 'history must be restored from log files on launch'),
    ('@Published private(set) var reportHistory: [ScanArchiveItem]', 'persistent scan-report history'),
    ('@Published var maxReportHistory: Int', 'configurable history retention limit'),
    ('ScanArchive.save(r, limit: limit)', 'archive each scan/import to flash storage (off main)'),
    ('ScanArchive.latestReport()', 'auto-restore latest scan report after respring/relaunch'),
    ('func deleteLogSession(_ session: LogSession)', 'delete a single log file'),
    ('func deleteAllLogSessions()', 'delete all log files'),
    ('func deleteReportHistory(_ item: ScanArchiveItem)', 'delete a single scan report'),
    ('func deleteAllReportHistory()', 'delete all scan reports'),
    ('func restoreReportHistory(_ item: ScanArchiveItem)', 'restore an archived scan report'),
]:
    if needle not in app_text:
        spec_fail.append('AdSlayerApp.swift missing: ' + desc)

archive = open(os.path.join(SRC, 'AdSlayer', 'LogArchive.swift'), encoding='utf-8').read()
for needle, desc in [
    ('enum LogCategory: Int, CaseIterable, Sendable', 'in-file log categories'),
    ('static func groupedEntries(_ entries: [LogEntry])', 'categorized grouping inside one file'),
    ('static func render(_ session: LogSession)', 'single-file renderer with header + categorized sections'),
    ('static func write(_ session: LogSession)', 'one session = one .log file'),
    ('static func loadSessions()', 'restore session list from .log files'),
    ('static func delete(_ url: URL)', 'delete a single log file'),
    ('static func deleteAll()', 'delete all log files'),
    ('static func share(_ url: URL)', 'share a single session log file'),
]:
    if needle not in archive:
        spec_fail.append('LogArchive.swift missing: ' + desc)

scanarchive = open(os.path.join(SRC, 'AdSlayer', 'ScanArchive.swift'), encoding='utf-8').read()
if 'struct ScanArchiveItem: Identifiable, Equatable, Sendable' not in scanarchive:
    spec_fail.append('ScanArchive.swift: ScanArchiveItem must be Sendable (crosses disk queue)')

# 回滚/锁定：没有访问授权必须明确失败；回滚失败的记录必须保留（不能静默当成功）。
locker = open(os.path.join(SRC, 'AdSlayerCore', 'Locker.swift'), encoding='utf-8').read()
if 'guard chmod(r.path, mode_t(r.originalMode)) == 0 else { failed.append(r.path); continue }' not in locker:
    spec_fail.append('Locker.swift: rollback must report chmod failures instead of silently ignoring them')
for needle, desc in [
    ('if handles.isEmpty {', 'lock/rollback must fail loudly when no sandbox extension could be minted'),
    ('let failed = locker.rollback(records)', 'rollback must consume the failure list'),
    ('let failed = locker.rollback(target)', 'single rollback must consume the failure list'),
    ('self.lockRecords.removeAll { !failedSet.contains($0.path) }', 'failed rollback records must be kept for retry'),
    ('self.lockRecords.removeAll { $0.id == target.id }', 'single rollback removes only the restored record'),
    ('guard !self.scanning, !self.locking else { return }', 'async report restore must not overwrite a new scan/lock'),

]:
    if needle not in app_text:
        spec_fail.append('AdSlayerApp.swift missing: ' + desc)

# 编译守卫：Array.removeLast(_:) 返回 Void，赋给变量再遍历会编译失败（0.2.0 首次 CI 就挂在这）。
if '= sessions.removeLast(' in app_text:
    spec_fail.append('AdSlayerApp.swift: Array.removeLast(_:) returns Void; cannot bind/traverse it')
if 'Array(sessions.dropFirst(30))' not in app_text:
    spec_fail.append('AdSlayerApp.swift: endSession overflow must be sliced before removeLast')

# 反写检查：removeAll 条件必须是「不在失败集合里」（移除成功的），不能反过来。
if 'self.lockRecords.removeAll { failedSet.contains($0.path) }' in app_text:
    spec_fail.append('AdSlayerApp.swift: rollback removeAll is inverted (would drop failed records)')

respring = open(os.path.join(SRC, 'AdSlayer', 'RespringView.swift'), encoding='utf-8').read()
for needle, desc in [
    ('struct RespringSheet: View', 'one-tap respring sheet'),
    ('configuration.defaultWebpagePreferences.allowsContentJavaScript = true',
     'WebKit JS must be enabled on the configuration, not on a discarded temporary preferences object'),
    ('configuration.websiteDataStore = .nonPersistent()', 'non-persistent WebKit data store'),
]:
    if needle not in respring:
        spec_fail.append('RespringView.swift missing: ' + desc)

views = open(os.path.join(SRC, 'AdSlayer', 'Views.swift'), encoding='utf-8').read()
if 'model.logs.append(' in views:
    spec_fail.append('Views.swift: bypasses appendLog(_:) with model.logs.append')
# 设置/锁定页必须按会话打包，不能把全量日志直接铺开
for raw in ['ForEach(model.logs', 'ForEach(Array(model.logs']:
    if raw in views:
        spec_fail.append('Views.swift: raw log dump must be replaced by session-packed SessionLogSection')
# UI 必须直接采用 Erosion 的 UI 源码结构与组件（原生 TabView / HeaderLabel / TerminalPlatter / ToolbarLabel）。
for needle, desc in [
    ('TabView(selection: $model.selectedTab)', 'native TabView root (iOS 26 floating Liquid Glass tab bar)'),
    ('.tabItem {', 'native tabItem labels'),
    ('.tag(0)', 'first tab tag'),
    ('.tag(1)', 'second tab tag'),
    ('struct HeaderLabel: View', 'Erosion HeaderLabel component'),
    ('struct TerminalPlatter: ViewModifier', 'Erosion TerminalPlatter component'),
    ('struct ToolbarLabel: View', 'Erosion ToolbarLabel component'),
    ('.modifier(TerminalPlatter())', 'log window must sit inside Erosion TerminalPlatter'),
    ('Color(.quaternarySystemFill)', 'Erosion terminal platter fill'),
    ('struct LogWindow: View, Equatable', 'log window must skip re-render when entries are unchanged'),
    ('LogWindow(entries: model.logs, env: logEnvironment).equatable()', 'log window must be wrapped in .equatable()'),
    ('ScrollViewReader', 'auto-scroll log window to newest entry'),
    ('.clipShape(RoundedRectangle(cornerRadius: terminalRad))', 'home log window must clip overflowing lines'),
    ('proxy.scrollTo(Self.bottomID, anchor: .bottom)', 'newest log must sit at the bottom (sentinel row, no animation)'),
    ('.lineLimit(1)', 'home log lines must never wrap'),
    ('.fixedSize(horizontal: true, vertical: false)', 'home log lines must clip at the right edge instead of wrapping'),
    ('CachedSystemInfo.appVersion', 'version/model lookup must be cached outside body'),
    ('NavigationStack {', 'Erosion NavigationStack-per-tab structure'),
    ('.navigationTitle("AdSlayer")', 'home navigation title'),
    ('.listStyle(.insetGrouped)', 'Erosion insetGrouped list style'),
    ('HeaderLabel("日志", symbol: "apple.terminal")', 'Erosion-style log section header'),
    ('HeaderLabel("操作", symbol: "gear")', 'Erosion-style actions section header'),
    ('Button("注销设备 (Respring)")', 'home must have a real respring button'),
    ('model.respringRequested = true', 'respring button must trigger the respring sheet'),
    ('struct SettingsView: View', 'settings sheet'),
    ('struct SessionLogSection: View', 'session-packed log section in settings'),
    ('struct ReportHistorySection: View', 'settings must present persistent scan-report history'),
    ('model.maxReportHistory = max(1, model.maxReportHistory - 1)', 'configurable scan-report retention count (minus on the left)'),
    ('model.maxReportHistory = min(50, model.maxReportHistory + 1)', 'configurable scan-report retention count (plus on the right)'),
    ('model.deleteLogSession(session)', 'individual log file deletion'),
    ('model.deleteReportHistory(item)', 'individual scan report deletion'),
    ('model.deleteAllLogSessions()', 'delete all log files with confirmation'),
    ('model.deleteAllReportHistory()', 'delete all scan reports with confirmation'),
    ('HeaderLabel("日志历史记录", symbol: "doc.text")', 'settings must present one log file per operation'),
    ('SessionDetailView(session: session)', 'tap a session to reveal its categorized entries'),
    ('LogArchive.groupedEntries(session.entries)', 'session detail must group entries by category inside one file'),
    ('LogArchive.share(url)', 'session detail must be able to share the single log file'),
    ('LogEntryRow(entry: entry, compact: false)', 'session detail must render separate timestamped rows'),
    ('HeaderLabel("执行锁定", symbol: "lock")', 'lock actions merged into results page'),
    ('建议先注销设备清空后台再执行', 'lock confirmation must remind the user to respring first'),
    ('private struct AppBucket: Identifiable', 'candidate list must group by app'),
    ('groupedCandidates(', 'candidate list must use app grouping'),
    ('DisclosureGroup', 'app groups must be collapsible'),
]:
    if needle not in views:
        spec_fail.append('Views.swift missing: ' + desc)

# 0.2.5 修复守卫：日志窗环境横幅 / 实时进度行 / 删除禁动画 / 步进器无中间数字 / 去掉 done-total。
# 0.2.5 遵循首版布局：扫描选项一行标题 + 右侧三按钮，下方说明；日志从顶部向下排。
for needle, desc in [
    ('Text("扫描模式")', 'settings scan options must be one row: 扫描模式 + right-side 3-way segmented buttons'),
    ('.pickerStyle(.segmented)', 'scan mode buttons must be segmented picker'),
    ('.summary)', 'scan mode intro must sit under the row'),
]:
    if needle not in views:
        spec_fail.append('Views.swift missing: ' + desc)

for needle, desc in [
    ('struct LogEnvironment: Equatable', 'log window must show a Python-REPL style environment banner'),
    ('let deviceLine: String', 'log window header must put model + system version on ONE line'),
    ('deviceLine = deviceModelIdentifier() + " · iOS "', 'model and iOS version must share the first line'),
    ('Text(env.deviceLine)', 'log window header must render the combined model/system line'),
    ('Text(env.state)', 'log window header must render the current environment ready state'),
    ('当前环境已就绪……', 'ready state must be exactly 当前环境已就绪…… (six dots)'),
    ('init(state: String = RuntimeState.probing)', 'environment state must start in probing (real boot check)'),
    ('当前环境检测中……', 'second header line must show the boot-probe in-progress state'),
    ('if !entries.isEmpty', 'log window must have NO empty-state hint sentence'),
    ('t.hasPrefix("[leak]")', '[tag] audit log lines must be colour-coded'),
    ('static func displayText(', 'log lines must be length-clipped before rendering'),
    ('onChange(of: entries.last?.id)', 'log window must follow every newly appended progress line'),
    ('enum RuntimeState', 'log window environment status states (ready / probing / notInjected)'),
    ('enum RuntimeState {', 'log window environment status states'),
    ('struct LaunchLoadingView: View', 'launch loading screen while local data loads'),
    ('ProgressView()', 'launch loading screen must show a spinner'),
    ('正在加载本地数据', 'launch loading screen caption'),
    ('model.booting', 'ContentView must switch between the loading shell and tabs'),
    ('func deleteWithoutAnimation(', 'history row deletion must run in a disabled-animation transaction'),
    ('deleteWithoutAnimation { model.deleteLogSession(session) }', 'single log delete must not animate'),
    ('deleteWithoutAnimation { model.deleteReportHistory(item) }', 'single report history delete must not animate'),
    ('deleteWithoutAnimation { model.deleteAllLogSessions() }', 'delete-all logs must not animate'),
    ('deleteWithoutAnimation { model.deleteAllReportHistory() }', 'delete-all reports must not animate'),
    ('.animation(nil, value: model.sessions)', 'settings list must not animate session removals'),
    ('.animation(nil, value: model.reportHistory)', 'settings list must not animate report-history removals'),
    ('Color.clear', 'log scroll view must end with a bottom sentinel'),
    ('env: logEnvironment', 'scan page must pass live environment/status into LogWindow'),
    # 0.2.5：日志行不带时间戳；模式说明放在卡片外 footer。
    ('HeaderLabel("扫描选项", symbol: "magnifyingglass")\n                } footer: {', 'scan mode explanation must sit in Section footer (outside the card)'),
    # 0.2.7：进度不再画在按钮上，取消是一个清楚的行按钮。
    ('Button("取消扫描")', 'scanning must expose a plain 取消扫描 row button'),
    ('.foregroundStyle(.red)', 'cancel row button must be visually distinct'),
]:
    if needle not in views:
        spec_fail.append('Views.swift missing: ' + desc)

for banned, desc in [
    ('AdSlayer 就绪。点「开始扫描」后', 'log window must NOT show an empty-state hint sentence'),
    ('准备就绪，点「开始扫描」', 'log window must NOT show an empty-state hint sentence'),
    ('if entries.isEmpty {', 'log window must NOT render an empty-state text branch'),
    ('Picker("扫描深度", selection: $scanDepthRaw)', 'settings must not fall back to a full-width standalone scan-depth picker'),
    ('withAnimation(.easeOut(duration: 0.15))', 'log auto-scroll must NOT be wrapped in withAnimation (SwiftUI AttributeGraph crash)'),
    ('LazyVStack(alignment: .leading, spacing: 2)', 'log window must use VStack (max 300 rows), not LazyVStack'),
    ('Text("\\(model.maxReportHistory)")', 'retention stepper must show only minus/plus, no number between them'),
    ('Text("\\(model.progress.done)/\\(model.progress.total)")', 'scan page must not show the fixed-looking done/total counter'),
    ('Text("' + chr(92) + '(entry.timeText)  ' + chr(92) + '(entry.text)")', 'log window lines must not show timestamps'),
    ('private var statusLine: String', 'no status caption outside the log window'),
    ('Text(statusLine)', 'no status caption outside the log window'),
    ('Text(model.progress.current)', 'scanning must not show per-container caption under a progress bar'),
    ('ProgressView(value: fraction)', 'scanning must not add a separate progress bar besides the capsule button'),
    ('.clipShape(Capsule())', 'scanning must NOT clip progress into a capsule'),
    ('Color.green.opacity(0.85)', 'scanning must NOT have a green fill on the button'),
    ('Text("取消")', 'scanning must NOT show the ugly ✕ 取消 hint inside a capsule'),
    ('private var fraction: Double', 'scan page must NOT compute a progress fraction for a button'),
    ('GeometryReader { geo in', 'scan page must NOT measure the button width for a progress fill'),
    ('Color(.quaternarySystemFill).opacity(0.55)', 'log window must not have a separate grey banner layer'),
    ('Button("拷贝当前日志")', 'settings must not expose copy-current-log'),
    ('Button("清空当前日志"', 'settings must not expose clear-current-log'),
    ('@State private var showClearConfirm', 'settings clear-log confirmation state must be removed'),
    ('HeaderLabel("当前运行日志"', 'settings current-run log section must be removed'),
    ('AdSlayer \\(CachedSystemInfo.appVersion)', 'log window header must not show the app version/build'),
    ('enum LogStatusKind: Equatable', 'log window header must not carry the old status-dot environment'),
    ('env.runtime', 'log window header must not show CPU/memory/group line'),
]:
    if banned in views:
        spec_fail.append('Views.swift must not contain: ' + desc)

for needle, desc in [
    ('nonisolated static func progressLogText(', 'short progress-line builder (progress = scrolling log lines)'),
    ('private var lastProgressLoggedDone', 'one progress line per completed step (no duplicate spam)'),
    ('"[scan] \(done)/\(total)"', 'progress lines must be short [scan] N/M audit lines'),
    ('"[leak] 定位 · 已找到 \(found) 个"', 'pathleak progress line must be short'),
    ('guard scanning else { return }', 'stale progress / duplicate finish must be ignored after scan ends'),
    ('guard scanning else { return }   // 只允许一次收尾', 'finish must run once (no duplicate archive)'),
    ('Locate.installMintAccess', 'scan must install tokenized mintAccess hook'),
    ('Locate.clearMintAccess', 'scan must clear only its own mintAccess hook'),
    ('Int(clamping: limit)', 'pathleak progress must clamp UInt64->Int instead of trapping'),
    ('appendLog("[done] ', 'completion must append one short [done] audit line'),
    ('return (1...50).contains(v) ? v : 3', 'default scan-report retention must be 3'),
    ('@Published var booting = true', 'AppModel must start in booting state'),
    ('@Published var runtimeState', 'AppModel must publish the runtime injection state'),
    ('private func runBootProbe()', 'app must run a lightweight boot environment probe on launch'),
    ('guard !scanning else { return }', 'boot probe must bail out if a real scan already started'),
    ('postProbeLog(', 'boot probe results must be streamed into the log window'),
    ('postProbeState(', 'boot probe must decide the second header line'),
    ('setProbeAborted(', 'starting a real scan must abort late boot-probe logs'),
    ('maxInode: 240_000', 'boot probe must use a bounded (shallow) inode overview, not a deep scan'),
    ('[boot] 内核接口', 'boot probe must report the kernel interface'),
    ('[leak] 定位 ', 'boot probe must report which container it located'),
    ('[ok] 容器大类 ', 'boot probe must report how many container categories await deep scan'),
    ('[init] ', 'scan log must use the [init] audit tag'),
    ('RuntimeState.probing', 'runtime state must have probing value'),
    ('RuntimeState.ready', 'runtime state must have ready value'),
    ('RuntimeState.notInjected', 'runtime state must have notInjected value'),
    ('self.booting = false', 'booting must end once local disk data has loaded'),
    ('[scan] 载入容器 \(containers.count)', 'scan start log must announce container loading'),
]:
    if needle not in app_text:
        spec_fail.append('AdSlayerApp.swift missing: ' + desc)

for banned, desc in [
    ('self.runtimeState = self.mcm == nil', 'environment state must NOT be hardcoded ready in init'),
    # 0.2.9：机型 / 系统版本只允许出现在日志窗抬头，扫描开始后不得再次打印。
    ('[env] iOS ', 'device model / iOS version must NOT be logged again after the header'),
    ('[env] \(deviceName)', 'device name must NOT be re-logged during scanning'),
    ('deviceModelIdentifier()', 'model identifier must NOT be re-read into scan logs'),
    ('UIDevice.current.systemVersion)', 'system version must NOT be re-logged during scanning'),
    ('func setLiveLog(', 'progress must NOT be a fixed in-place progress line'),
    ('liveProgressID', 'progress must NOT use a fixed UUID line'),
    ('nonisolated static func liveProgressText(', 'old live-progress text builder must be gone'),
]:
    if banned in app_text:
        spec_fail.append('AdSlayerApp.swift must not contain: ' + desc)

for needle, desc in [
    ('nonisolated(unsafe) private static let formatterLock = NSLock()', 'LogArchive DateFormatters must be lock-protected'),
    ('private static func metaString(', 'locked meta formatter helper'),
    ('private static func parseLineTime(', 'locked line-time parser helper'),
]:
    if needle not in archive:
        spec_fail.append('LogArchive.swift missing: ' + desc)

# 负向守卫：不允许退回自绘底部胶囊导航 / 自造配色 / 旧字号体系。
for banned, desc in [
    ('tabButton(title:', 'custom fake bottom tab bar must not come back'),
    ('bottomBar', 'custom fake bottom bar must not come back'),
    ('erosOuterCard', 'custom color palette must not come back'),
    ('erosBackground', 'custom background palette must not come back'),
    ('Font.eros', 'custom font scale must not come back'),
]:
    if banned in views:
        spec_fail.append('Views.swift must not reintroduce: ' + desc)

scanner = open(os.path.join(SRC, 'AdSlayerCore', 'Scanner.swift'), encoding='utf-8').read()
# ---- 本轮：应用身份 / 白名单 / 安全边界 / 首页与设置 UI 守卫 ----
identity = open(os.path.join(SRC, 'AdSlayerCore', 'AppIdentity.swift'), encoding='utf-8').read()
for needle, desc in [
    ('public struct AppIdentityMap: Sendable', 'identity map crosses to scan workers'),
    ('CSStoreIndex.parse', 'LaunchServices CSStore parser'),
    ('27.2b', '27.2 layout variants kept'),
    ('com.apple.containermanager.identity', 'iOS >= 27.2 xattr key fallback'),
    ('com.apple.containermanager.identifier', 'iOS < 27.2 xattr key fallback'),
    ('applicationProxyForIdentifier:', 'LaunchServices localized display name lookup'),
]:
    if needle not in identity and needle not in scanner:
        spec_fail.append('AppIdentity/Scanner missing: ' + desc)

if 'AppIdentityLoader.load(mcm: mcm, groupId: group' not in app_text:
    spec_fail.append('AdSlayerApp.swift: scan must load app identity from LaunchServices CSStore')
if 'scanner.scan(containerRoots: [container], options: opts, identity: identity)' not in app_text:
    spec_fail.append('AdSlayerApp.swift: scan worker must pass resolved identity map to Scanner')
for needle, desc in [
    ('public final class WhitelistStore', 'App/AppGroup/path whitelist store'),
    ('com.smzdm.client.ios', 'default crash-prone app whitelist seed'),
    ('isSafeAppGroupPath', 'App Group container safety boundary'),
    ('forbiddenSystemPrefixes', 'system path blocklist'),
    ('isSafeToTouch', 'unified lock safety gate'),
    ('isWhitelisted(', 'whitelist gate used by batch lock'),
]:
    if needle not in locker:
        spec_fail.append('Locker.swift missing: ' + desc)
if 'static let appSpecificAdPaths' not in scanner or 'static let exactAdSDKNames' not in scanner:
    spec_fail.append('Scanner.swift: Erosion-CN curated app paths / exact SDK dictionary missing')
if 'boundaryTokens(of:' not in scanner:
    spec_fail.append('Scanner.swift: Erosion-CN boundary token rule missing')

for needle, desc in [
    ('public static func installMintAccess(', 'tokenized mintAccess install'),
    ('public static func clearMintAccess(', 'tokenized mintAccess clear'),
    ('private static var _lastXattrError: String = ""', 'xattr diagnostics must be lock-protected'),
]:
    if needle not in scanner:
        spec_fail.append('Scanner.swift missing: ' + desc)

for banned, desc in [
    ('Button("查看结果（', 'home must not show a separate view-results button (tab bar is the entry)'),
]:
    if banned in views:
        spec_fail.append('Views.swift must not contain: ' + desc)
for needle, desc in [
    ('struct AboutInfoRow: View', 'settings about rows must share one single-line right-aligned layout'),
    ('minimumScaleFactor(0.7)', 'long App Group / system value must shrink instead of wrapping'),
    ('HeaderLabel("白名单（跳过锁定）", symbol: "checkmark.shield")', 'whitelist management section on results page'),
]:
    if needle not in views:
        spec_fail.append('Views.swift missing: ' + desc)

for needle, desc in [
    ('com.apple.containermanager.identifier', 'iOS < 27.2 container xattr key'),
    ('com.apple.containermanager.identity', 'iOS >= 27.2 container xattr key'),
    ('public static func xattrBundleId(container: String)', 'xattr bundle id resolution'),
    ('MCMMetadataInfoPlist', 'localized display name from embedded Info.plist when readable'),
]:
    if needle not in scanner:
        spec_fail.append('Scanner.swift missing: ' + desc)

plist = open(os.path.join(ROOT, 'Config', 'Info.plist'), encoding='utf-8').read()
if '$(MARKETING_VERSION)' not in plist or '$(CURRENT_PROJECT_VERSION)' not in plist:
    spec_fail.append('Config/Info.plist: version must reference build settings')

pbx_path = os.path.join(ROOT, 'AdSlayer.xcodeproj', 'project.pbxproj')
if os.path.exists(pbx_path):
    pbx_text = open(pbx_path, encoding='utf-8').read()
    if pbx_text.count('DYLIB_INSTALL_NAME_BASE = "@rpath";') < 2:
        spec_fail.append('project.pbxproj: AdSlayerCore Debug/Release must set DYLIB_INSTALL_NAME_BASE=@rpath')
    if '@executable_path/Frameworks' not in pbx_text:
        spec_fail.append('project.pbxproj: app target missing @executable_path/Frameworks rpath')
    for src_name in ('PathLeak.swift', 'RespringView.swift', 'LogArchive.swift', 'ScanArchive.swift'):
        if src_name not in pbx_text:
            spec_fail.append('project.pbxproj: %s not in project (re-run scripts/gen_project.py)' % src_name)
    expected_ver = '0.2.9'
    if pbx_text.count('MARKETING_VERSION = ' + expected_ver + ';') != 4 or pbx_text.count('CURRENT_PROJECT_VERSION = 1;') != 4:
        spec_fail.append('project.pbxproj: all 4 configurations must be ' + expected_ver + ' / 1 (re-run scripts/gen_project.py)')

wf_path = os.path.join(ROOT, '.github', 'workflows', 'build-ipa.yml')
if os.path.exists(wf_path):
    wf_text = open(wf_path, encoding='utf-8').read()
    for needle, desc in [
        ('otool -L "$BIN"', 'package step must check executable dylib paths'),
        ('otool -D "$FW"', 'package step must check framework install name'),
        ('CODE_SIGNING_ALLOWED=NO', 'unsigned build flags'),
        ('ditto -c -k --sequesterRsrc --keepParent', 'framework symlink-safe packaging'),
    ]:
        if needle not in wf_text:
            spec_fail.append('build-ipa.yml missing: ' + desc)

if spec_fail:
    print("SPEC FAIL:")
    for x in spec_fail: print("  " + x)
else:
    print("spec guards OK (upstream constants / rpath / packaging checks)")

if hygiene_fail or spec_fail:
    sys.exit(1)

sys.exit(1 if (bad or pat_fail) else 0)
