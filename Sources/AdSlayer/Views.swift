import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AdSlayerCore
#if canImport(Darwin)
import Darwin
#endif

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

/// 这些值在 body 里被高频读取（进度每跳一次就重新求值），缓存起来：
/// sysctlbyname / Info.plist 不必每次 body 都重新查。
private enum CachedSystemInfo {
    static let modelIdentifier: String? = {
        var buf = [CChar](repeating: 0, count: 64)
        var size = buf.count
        let rc = sysctlbyname("hw.machine", &buf, &size, nil, 0)
        return rc == 0 ? String(cString: buf) : nil
    }()
    static let appVersion: String =
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
}

private func appVersionText() -> String {
    // 版本号只显示 主.次.修订 三段，不带 (build) 括号后缀。
    CachedSystemInfo.appVersion
}

private func deviceModelIdentifier() -> String {
    CachedSystemInfo.modelIdentifier ?? UIDevice.current.model
}

// MARK: - Erosion UI 组件（移植自 /tmp/Erosion 源码）

/// 移植自 Erosion `App/UI/Lists/HeaderLabel.swift`。
struct HeaderLabel: View {
    var label: String
    var symbol: String

    init(_ label: String, symbol: String) {
        self.label = label
        self.symbol = symbol
    }

    var body: some View {
        if #available(iOS 19.0, *) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .frame(width: 22, alignment: .center)
                Text(label)
            }
        } else {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .frame(width: 18, alignment: .center)
                Text(label)
            }
        }
    }
}

/// 移植自 Erosion `App/UI/Lists/TerminalPlatter.swift`：固定高度 + 系统填充色圆角底板。
var terminalRad: CGFloat {
    if #available(iOS 19.0, *) { return 22 } else { return 14 }
}

struct TerminalPlatter: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(height: 250)
            .padding(.horizontal)
            .background(Color(.quaternarySystemFill), in: .rect(cornerRadius: terminalRad))
    }
}

/// 移植自 Erosion `App/UI/Interactions/ToolbarLabel.swift`。
struct ToolbarLabel: View {
    var label: String
    var symbol: String

    init(_ label: String, symbol: String) {
        self.label = label
        self.symbol = symbol
    }

    var body: some View {
        if #available(iOS 19.0, *) {
            Label(label, systemImage: symbol)
                .labelStyle(.iconOnly)
        } else {
            Text(label)
        }
    }
}

// MARK: - 根视图：原生 TabView（iOS 26 悬浮标签栏）

/// 两页：首页（扫描）/ 结果。使用原生 `TabView` + `.tabItem`，
/// iOS 26 上由系统绘制悬浮 Liquid Glass 标签栏，不再自绘底部胶囊。
struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView(selection: $model.selectedTab) {
            ScanView()
                .tabItem {
                    Label("扫描", systemImage: "house")
                }
                .tag(0)
            ListView()
                .tabItem {
                    Label("结果", systemImage: "list.bullet")
                }
                .tag(1)
        }
    }
}

// MARK: - 日志窗口（Erosion LogView 结构 + 单行裁切）

/// Erosion `LogView` 的终端窗：放在首页 List Section 里，由 `TerminalPlatter` 给固定高度、
/// 圆角与系统填充底板。每行严格只显示一条日志且不换行：超长内容向右延伸并被右缘裁切。
/// `Equatable` 让进度刷新（日志数组不变）时跳过整个窗口重排。
struct LogWindow: View, Equatable {
    let entries: [LogEntry]

    static func == (lhs: LogWindow, rhs: LogWindow) -> Bool {
        lhs.entries == rhs.entries
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if entries.isEmpty {
                        Text("[*] 等待操作… 开始扫描后运行日志会在这里逐行出现")
                            .font(.system(size: 10, weight: .regular, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    } else {
                        ForEach(entries) { entry in
                            Text(entry.text)
                                .font(.system(size: 10, weight: .regular, design: .monospaced))
                                .foregroundStyle(entry.text.hasPrefix("ERROR") || entry.text.hasPrefix("错误")
                                                 ? Color.red : Color.primary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .textSelection(.enabled)
                                .id(entry.id)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .clipShape(RoundedRectangle(cornerRadius: terminalRad))
            .onAppear { scrollToBottom(proxy) }
            // 观察最后一条的 id 而不是 count：日志达到 300 条上限后 count 不再变化，
            // 但新日志仍应把窗口滚到底部。
            .onChange(of: entries.last?.id) { _ in scrollToBottom(proxy) }
        }
        .contextMenu {
            Button {
                UIPasteboard.general.string = entries.map(\.text).joined(separator: "\n")
            } label: {
                Label("拷贝日志", systemImage: "doc.on.doc")
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        guard let last = entries.last else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            proxy.scrollTo(last.id, anchor: .bottom)
        }
    }
}

// MARK: - 会话日志（设置页）

/// One complete operation = one self-contained .log file. Settings lists one
/// row per file; tapping reveals its categorized sections inside that file.
struct SessionLogSection: View {
    @EnvironmentObject var model: AppModel
    @Binding var confirmClearAll: Bool

    var body: some View {
        Section {
            if model.sessions.isEmpty {
                Text("暂无日志文件。扫描、导入、锁定或回滚从开始到结束后会各生成一个日志文件。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.sessions) { session in
                    NavigationLink {
                        SessionDetailView(session: session)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(session.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text(session.timeRangeText)
                                    .font(.caption2.monospacedDigit())
                                Text("· \(session.entries.count) 条明细 · \(session.categoryCount) 类")
                                    .font(.caption2)
                            }
                            .foregroundStyle(.secondary)
                            Text(session.fileName)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        .padding(.vertical, 3)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("删除", role: .destructive) { model.deleteLogSession(session) }
                    }
                }
            }
        } header: {
            HStack {
                HeaderLabel("日志历史记录", symbol: "doc.text")
                Spacer()
                if !model.sessions.isEmpty {
                    Button("全部删除") { confirmClearAll = true }
                        .font(.caption.weight(.medium))
                }
            }
        } footer: {
            Text("一次操作从开始到结束的全部日志只写进同一个文件；文件内按 5 类分节。左滑单条删除，或全部删除。")
        }
    }
}

/// Persistent scan-report history: one .json snapshot per finished scan/import.
/// Survives respring and relaunch; tap to restore, swipe to delete.
struct ReportHistorySection: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Binding var confirmClearAll: Bool

    var body: some View {
        Section {
            Stepper(value: $model.maxReportHistory, in: 1...50) {
                Text("最多保存 \(model.maxReportHistory) 份历史清单")
                    .font(.subheadline.weight(.medium))
            }
            if model.reportHistory.isEmpty {
                Text("暂无历史扫描清单。扫描完成、取消后保留部分结果或导入清单时会各存一份，注销设备后仍可恢复。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.reportHistory) { item in
                    HStack(spacing: 6) {
                        Button {
                            model.restoreReportHistory(item)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(item.candidateCount) 项 · \(item.modeText)")
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Text(item.timeText)
                                        .font(.caption2.monospacedDigit())
                                    Text("· 已标记 \(item.flaggedCount) 项")
                                        .font(.caption2)
                                }
                                .foregroundStyle(.secondary)
                                Text(item.fileName)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                            .padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                        Spacer(minLength: 0)
                        Button {
                            ScanArchive.share(item)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("删除", role: .destructive) { model.deleteReportHistory(item) }
                    }
                }
            }
        } header: {
            HStack {
                HeaderLabel("历史扫描清单", symbol: "clock.arrow.circlepath")
                Spacer()
                if !model.reportHistory.isEmpty {
                    Button("全部删除") { confirmClearAll = true }
                        .font(.caption.weight(.medium))
                }
            }
        } footer: {
            Text("清单保存在应用文档目录（非内存），注销设备或重启后仍在；点一条恢复为当前结果，左滑单条删除。超过上限自动清理最旧的一份。")
        }
    }
}

private struct SessionDetailView: View {
    let session: LogSession

    private var groups: [LogCategoryGroup] {
        LogArchive.groupedEntries(session.entries)
    }

    var body: some View {
        List {
            if groups.isEmpty {
                Section {
                    Text("这次操作没有产生明细日志。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    HeaderLabel(session.title, symbol: "doc.text")
                }
            } else {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.entries) { entry in
                            LogEntryRow(entry: entry, compact: false)
                        }
                    } header: {
                        Text("【\(group.category.rawValue)】\(group.category.title)（\(group.entries.count) 条）")
                    }
                }
            }
            Section {
                LabeledContent("文件", value: session.fileName)
                LabeledContent("明细", value: "\(session.entries.count) 条 / \(groups.count) 类")
            } header: {
                HeaderLabel("日志文件", symbol: "info.circle")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("日志明细")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let url = session.fileURL {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        LogArchive.share(url)
                    } label: {
                        Label("分享日志", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
    }
}

/// One timestamped log row inside session detail (separated, not a wall of text).
struct LogEntryRow: View {
    let entry: LogEntry
    var compact: Bool = true

    private var isError: Bool {
        entry.text.hasPrefix("ERROR") || entry.text.hasPrefix("错误")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(entry.timeText)
                .font(compact
                      ? Font.system(size: 10, design: .monospaced)
                      : Font.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: compact ? 52 : 58, alignment: .leading)
            Text(entry.text)
                .font(compact
                      ? Font.system(size: 10, design: .monospaced)
                      : .footnote)
                .foregroundStyle(isError ? .red : .primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, compact ? 2 : 5)
        .padding(.horizontal, compact ? 0 : 8)
        .background(
            compact ? Color.clear : Color.secondary.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 6)
        )
    }
}

// MARK: - 首页（Erosion ContentView 结构）

struct ScanView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("adslayer.deepScan") private var deepScan = false
    @State private var showSettings = false
    @State private var confirmRespring = false

    private var fraction: Double {
        min(1, Double(model.progress.done) / Double(max(model.progress.total, 1)))
    }

    private var statusLine: String {
        "v\(appVersionText()) · iOS \(UIDevice.current.systemVersion) (\(deviceModelIdentifier())) · \(model.status)"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LogWindow(entries: model.logs).equatable()
                        .modifier(TerminalPlatter())
                } header: {
                    HeaderLabel("日志", symbol: "apple.terminal")
                } footer: {
                    Text(statusLine)
                        .font(.caption2)
                        .lineLimit(1)
                }

                Section {
                    if model.scanning {
                        Button("取消扫描") { model.cancelScan() }
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: fraction)
                            if !model.progress.current.isEmpty {
                                Text(model.progress.current)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Text("\(model.progress.done)/\(model.progress.total)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 4)
                    } else {
                        Button(model.report == nil ? "开始扫描" : "重新扫描") {
                            model.startScan(deep: deepScan)
                        }
                        Button("注销设备 (Respring)") { confirmRespring = true }
                    }
                } header: {
                    HeaderLabel("操作", symbol: "gear")
                } footer: {
                    Text("注销设备会关闭全部后台 App 的缓存文件句柄；扫描结果已自动保存到历史清单，注销后仍可恢复。历史清单、日志历史记录与扫描选项在右上角设置中。")
                }
            }
            .navigationTitle("AdSlayer")
            .listStyle(.insetGrouped)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("Settings", systemImage: "gear")
                            .labelStyle(.iconOnly)
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
            }
            .confirmationDialog("注销设备？", isPresented: $confirmRespring, titleVisibility: .visible) {
                Button("注销设备", role: .destructive) { model.respringRequested = true }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会通过 WebKit 渲染压力触发 SpringBoard 重启，所有 App（包括 AdSlayer）都会被关闭。建议在锁定前执行。")
            }
            .alert("错误", isPresented: Binding(
                get: { model.errorText != nil },
                set: { if !$0 { model.errorText = nil } }
            )) {
                Button("好", role: .cancel) { model.errorText = nil }
            } message: {
                Text(model.errorText ?? "")
            }
        }
    }
}

/// 设置「关于」的一行：标题左对齐，值固定在右侧单行显示。
/// 超长值（如 App Group / 系统型号）用尾部截断 + 缩字，不会掉到下一行破坏排版。
private struct AboutInfoRow: View {
    let title: String
    let value: String

    var body: some View {
        // 用 GeometryReader 而不是 Spacer 撑开：Spacer 会把长值挤压或推成换行，
        // 结果是 App Group 的值掉到标题下一行；这里让标题固定、值占右侧剩余宽度单行截断。
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Text(value)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .minimumScaleFactor(0.7)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

// MARK: - 设置（Erosion SettingsView 结构）

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("adslayer.deepScan") private var deepScan = false
    @State private var showClearConfirm = false
    @State private var confirmClearHistory = false
    @State private var confirmClearReports = false

    var body: some View {
        NavigationStack {
            List {
                ReportHistorySection(confirmClearAll: $confirmClearReports)
                SessionLogSection(confirmClearAll: $confirmClearHistory)

                Section {
                    Toggle("深度扫描", isOn: $deepScan)
                        .disabled(model.scanning)
                } header: {
                    HeaderLabel("扫描选项", symbol: "magnifyingglass")
                } footer: {
                    Text("深度扫描：深度 6 层 / 每容器 12000 项；默认：4 层 / 4000 项。")
                }

                Section {
                    Button("拷贝当前日志") {
                        UIPasteboard.general.string = model.logs.map(\.text).joined(separator: "\n")
                        model.appendLog("已拷贝当前运行日志")
                    }
                    Button("清空当前日志", role: .destructive) {
                        showClearConfirm = true
                    }
                } header: {
                    HeaderLabel("当前运行日志", symbol: "doc.on.doc")
                }

                Section {
                    // 「关于」统一用自定义行：长值（App Group / 系统版本）在同一行右对齐、
                    // 单行省略（中间截断），行高与左右排版和短值（版本/状态）完全一致。
                    AboutInfoRow(title: "版本", value: appVersionText())
                    AboutInfoRow(title: "系统", value: "iOS \(UIDevice.current.systemVersion) (\(deviceModelIdentifier()))")
                    AboutInfoRow(title: "App Group", value: model.appGroup)
                    AboutInfoRow(title: "状态", value: model.status)
                } header: {
                    HeaderLabel("关于", symbol: "info.circle")
                } footer: {
                    Text("注销设备属于用户空间 WebKit 渲染压力机制，不是稳定的 Apple API，可能随 iOS 更新失效，并会关闭所有 App。")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        ToolbarLabel("关闭", symbol: "xmark")
                    }
                }
            }
            .confirmationDialog("清空当前运行日志？", isPresented: $showClearConfirm, titleVisibility: .visible) {
                Button("清空", role: .destructive) { model.clearLogs() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只清空首页日志窗口的当前显示；已保存的日志历史文件会保留。")
            }
            .confirmationDialog("删除全部历史日志？", isPresented: $confirmClearHistory, titleVisibility: .visible) {
                Button("全部删除", role: .destructive) { model.deleteAllLogSessions() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会永久删除 Documents/Logs 里的全部日志文件，无法恢复。当前运行日志不受影响。")
            }
            .confirmationDialog("删除全部历史扫描清单？", isPresented: $confirmClearReports, titleVisibility: .visible) {
                Button("全部删除", role: .destructive) { model.deleteAllReportHistory() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会永久删除 Documents/Reports 里的全部历史清单，无法恢复；当前已显示的结果不会清空。")
            }
        }
    }
}

// MARK: - 结果页（列表 / 导出 / 锁定）

/// One candidate folder row inside an app group (split out so the List body
/// type-checks fast). Shows the path relative to the app's data container.
struct CandidateRow: View {
    let candidate: Candidate

    private var relativeFolder: String {
        let comps = (candidate.path as NSString).pathComponents
        // /var/mobile/Containers/Data/Application/<UUID>/Library/Caches/...
        if let idx = comps.lastIndex(of: "Application"), idx + 2 < comps.count {
            return comps[(idx + 2)...].joined(separator: "/")
        }
        return (candidate.path as NSString).lastPathComponent
    }

    private var sizeText: String {
        formatBytes(candidate.totalBytes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").foregroundStyle(.tint)
                Text(relativeFolder).font(.subheadline.weight(.medium)).lineLimit(1)
                Spacer()
                Text("\(candidate.score)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                    .foregroundStyle(.orange)
                if Locker.isWhitelisted(candidate.path, bundleId: candidate.bundleId) {
                    Image(systemName: "checkmark.shield.fill").font(.caption).foregroundStyle(.green)
                }
                if candidate.locked {
                    Image(systemName: "lock.fill").font(.caption).foregroundStyle(.red)
                }
            }
            Text("\(candidate.fileCount) 个文件 · \(sizeText)")
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// One app = one collapsible group; its candidate folders are listed inside.
private struct AppBucket: Identifiable {
    let id: String
    let title: String
    let bundleId: String?
    var items: [Candidate]
}

struct ListView: View {
    @EnvironmentObject var model: AppModel
    @State private var showImporter = false
    @State private var onlyFlagged = false
    @State private var confirmLock = false
    @State private var query = ""
    @State private var whitelistRules: [WhitelistStore.Rule] = WhitelistStore.shared.snapshot()
    @State private var showWhitelistEditor = false
    @State private var whitelistInput = ""
    @State private var whitelistNote = ""

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var flagged: [Candidate] {
        model.report?.candidates.filter { $0.locked } ?? []
    }

    private var recentRecords: [LockRecord] {
        Array(model.lockRecords.suffix(50).reversed())
    }

    private func visibleCandidates(_ r: ScanReport) -> [Candidate] {
        let q = trimmedQuery
        return r.candidates.filter { c in
            if onlyFlagged && !c.locked { return false }
            if q.isEmpty { return true }
            if c.path.lowercased().contains(q) { return true }
            if let n = c.appName?.lowercased(), n.contains(q) { return true }
            if let b = c.bundleId?.lowercased(), b.contains(q) { return true }
            return false
        }
    }

    /// Group by app identity: bundleId is the stable key (from the container
    /// xattr), displayName is used as the heading only when the container's
    /// embedded Info.plist was readable. Never present a bundleId as a
    /// localized app name.
    private func groupedCandidates(_ r: ScanReport) -> [AppBucket] {
        var order: [String] = []
        var buckets: [String: AppBucket] = [:]
        for c in visibleCandidates(r) {
            let key: String
            if let b = c.bundleId, !b.isEmpty { key = b }
            else if let n = c.appName, !n.isEmpty { key = n }
            else { key = "未知应用" }

            let title: String
            if let n = c.appName, !n.isEmpty { title = n }
            else { title = key }
            let bid: String? = (c.bundleId?.isEmpty == false) ? c.bundleId : nil

            if var bucket = buckets[key] {
                bucket.items.append(c)
                buckets[key] = bucket
            } else {
                order.append(key)
                buckets[key] = AppBucket(id: key, title: title, bundleId: bid, items: [c])
            }
        }
        return order.compactMap { buckets[$0] }.map { b in
            var sorted = b
            sorted.items.sort { $0.score > $1.score }
            return sorted
        }
    }

    var body: some View {
        NavigationStack {
            listContent
                .navigationTitle("扫描结果")
                .searchable(text: $query,
                            placement: .navigationBarDrawer(displayMode: .always),
                            prompt: "搜索应用、Bundle ID 或路径")
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Menu {
                            Button { exportReport(compact: true) } label: {
                                Label("导出给 AI（精简 JSON）", systemImage: "doc.text")
                            }
                            Button { exportReport(compact: false) } label: {
                                Label("导出完整 JSON", systemImage: "doc.text.fill")
                            }
                            Divider()
                            Button { copyPrompt() } label: {
                                Label("拷贝 AI 提示词", systemImage: "doc.on.doc")
                            }
                        } label: {
                            Label("导出", systemImage: "square.and.arrow.up")
                        }
                        .disabled(model.report == nil)
                    }
                    ToolbarItemGroup(placement: .navigationBarTrailing) {
                        if model.report != nil {
                            Menu {
                                Button { model.setAllLocked(true) } label: {
                                    Label("全部标记", systemImage: "checkmark.circle")
                                }
                                Button { model.setAllLocked(false) } label: {
                                    Label("全部取消标记", systemImage: "circle")
                                }
                            } label: {
                                Label("批量", systemImage: "checklist")
                            }
                        }
                        Button { showImporter = true } label: {
                            if model.importing {
                                ProgressView()
                            } else {
                                Label("导入", systemImage: "square.and.arrow.down")
                            }
                        }
                        .disabled(model.importing || model.scanning)
                    }
                }
                .fileImporter(isPresented: $showImporter,
                              allowedContentTypes: [.json, .plainText]) { result in
                    switch result {
                    case .success(let url):
                        model.importFile(url)
                    case .failure(let error):
                        model.errorText = "导入失败：\(error.localizedDescription)"
                    }
                }
                .confirmationDialog("锁死 \(flagged.count) 个目录？",
                                    isPresented: $confirmLock,
                                    titleVisibility: .visible) {
                    Button("清空并锁死", role: .destructive) { model.applyLocks() }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("会清空目录内的广告缓存文件并设为只读（0555）。建议先注销设备清空后台再执行；可用「回滚」恢复权限，但已清空的内容无法恢复。")
                }
                .alert("导入失败", isPresented: Binding(
                    get: { model.errorText != nil },
                    set: { if !$0 { model.errorText = nil } }
                )) {
                    Button("好", role: .cancel) { model.errorText = nil }
                } message: {
                    Text(model.errorText ?? "")
                }
        }
    }

    @ViewBuilder
    private var listContent: some View {
        List {
            if let r = model.report {
                section(r)
                lockSection
                whitelistSection
            } else {
                emptyRow(title: "还没有扫描结果", subtitle: "先到「扫描」页开始扫描，或在设置中恢复历史清单")
            }
        }
    }

    private func emptyRow(title: String, subtitle: String) -> some View {
        VStack(alignment: .center, spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .listRowBackground(Color.clear)
    }

    private func emptyText(_ r: ScanReport) -> String {
        if !trimmedQuery.isEmpty { return "没有匹配搜索的候选。" }
        if onlyFlagged { return "还没有已标记的候选；左滑某一行可手动标记。" }
        return "没有候选。"
    }

    @ViewBuilder
    private func section(_ r: ScanReport) -> some View {
        let visible = visibleCandidates(r)
        let flaggedBytes = flagged.reduce(Int64(0)) { $0 + $1.totalBytes }
        let totalBytes = r.candidates.reduce(Int64(0)) { $0 + $1.totalBytes }
        let buckets = groupedCandidates(r)

        Section {
            Toggle("只看已标记", isOn: $onlyFlagged)
        } footer: {
            Text("「导出给 AI」始终导出全部候选，不受标记影响；标记仅用于下方锁定选择。")
        }

        Section {
            if visible.isEmpty {
                Text(emptyText(r))
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(buckets) { bucket in
                    let bytes = bucket.items.reduce(Int64(0)) { $0 + $1.totalBytes }
                    DisclosureGroup {
                        ForEach(bucket.items) { c in
                            CandidateRow(candidate: c)
                                .swipeActions(edge: .trailing) {
                                    Button(c.locked ? "取消标记" : "标记") { model.toggleLock(c) }
                                        .tint(c.locked ? .gray : .red)
                                }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "app.badge").foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bucket.title)
                                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                                if let bid = bucket.bundleId, bid != bucket.title {
                                    Text(bid).font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary).lineLimit(1)
                                }
                                Text("\(bucket.items.count) 个文件夹 · \(formatBytes(bytes))")
                                    .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }
        } header: {
            HeaderLabel("按应用分组 · \(r.candidates.count) 项（\(formatBytes(totalBytes))）· 已标记 \(flagged.count) 项（\(formatBytes(flaggedBytes))）", symbol: "square.grid.2x2")
        } footer: {
            if visible.count != r.candidates.count {
                Text("当前显示 \(visible.count) 项 / \(buckets.count) 个应用")
            } else {
                Text("共 \(buckets.count) 个应用。应用名来自 LaunchServices CSStore（不可用时回退容器 xattr / metadata plist），都没有则显示 Bundle ID。")
            }
        }
    }

    @ViewBuilder
    private var lockSection: some View {
        let flaggedNow = flagged
        let flaggedBytesNow = flaggedNow.reduce(Int64(0)) { $0 + $1.totalBytes }
        Section {
            LabeledContent("已标记候选", value: "\(flaggedNow.count)（\(formatBytes(flaggedBytesNow))）")
            LabeledContent("已锁目录（可回滚）", value: "\(model.lockRecords.count)")
            Button {
                confirmLock = true
            } label: {
                HStack {
                    Text("按清单锁死已标记目录")
                    if model.locking {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(flaggedNow.isEmpty || model.locking || model.scanning)
            Button("回滚全部（恢复权限）") { model.rollbackLocks() }
                .disabled(model.lockRecords.isEmpty || model.locking || model.scanning)
        } header: {
            HeaderLabel("执行锁定", symbol: "lock")
        } footer: {
            Text("锁死 = 清空目录内容 + 写入只读占位文件 + chmod 0555。建议先注销设备清空后台再执行；对纯联网实时下发的广告无效。")
        }

        if !recentRecords.isEmpty {
            Section {
                ForEach(recentRecords) { record in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text((record.path as NSString).lastPathComponent)
                                .font(.subheadline).lineLimit(1)
                            Text(record.path)
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button("恢复") { model.rollbackOne(record) }
                            .buttonStyle(.borderless)
                            .disabled(model.locking || model.scanning)
                    }
                }
            } header: {
                HeaderLabel("已锁记录（最近 \(recentRecords.count) 条）", symbol: "clock.arrow.circlepath")
            } footer: {
                Text("「恢复」只还原该目录的权限；已清空的内容无法恢复。")
            }
        }
    }

    @ViewBuilder
    private var whitelistSection: some View {
        Section {
            if whitelistRules.isEmpty {
                Text("暂无白名单。被加入白名单的 App / AppGroup / 路径在批量锁定时会自动跳过。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(whitelistRules) { rule in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.kind == .bundleID ? "App / AppGroup" : "路径")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(rule.target)
                                .font(.subheadline.monospacedDigit())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if !rule.note.isEmpty {
                                Text(rule.note)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                        Button("移除") {
                            WhitelistStore.shared.remove(id: rule.id)
                            whitelistRules = WhitelistStore.shared.snapshot()
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                }
            }
            Button {
                showWhitelistEditor = true
            } label: {
                Label("添加白名单", systemImage: "plus.circle")
            }
        } header: {
            HStack {
                HeaderLabel("白名单（跳过锁定）", symbol: "checkmark.shield")
                Spacer()
                Text("\(whitelistRules.count) 条")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } footer: {
            Text("对齐 Erosion-CN：按 Bundle ID（含 AppGroup 前缀）或精确路径白名单；批量锁定「全部标记」时会自动跳过白名单内 App，避免锁死导致闪退。默认内置 com.smzdm.client.ios。")
        }
        .alert("添加白名单", isPresented: $showWhitelistEditor) {
            TextField("Bundle ID / AppGroup / 路径", text: $whitelistInput)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            TextField("备注（可选）", text: $whitelistNote)
            Button("添加") {
                let raw = whitelistInput.trimmingCharacters(in: .whitespacesAndNewlines)
                let note = whitelistNote.trimmingCharacters(in: .whitespacesAndNewlines)
                var added = false
                if raw.hasPrefix("/") {
                    if WhitelistStore.shared.addPathRule(raw, note: note) == nil {
                        model.errorText = "路径白名单需要位于 App 数据容器内（/var/mobile/Containers/Data/Application/…）"
                    } else { added = true }
                } else {
                    if WhitelistStore.shared.addBundleRule(raw, note: note) == nil {
                        model.errorText = "Bundle ID / AppGroup 不能为空且不能包含空格或斜杠"
                    } else { added = true }
                }
                whitelistRules = WhitelistStore.shared.snapshot()
                if added { whitelistInput = ""; whitelistNote = "" }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("输入 Bundle ID（如 com.example.app）或 AppGroup（group.xxx），或 /var/mobile/Containers/Data/Application/... 开头的精确路径。")
        }
    }

    private func exportReport(compact: Bool) {
        guard let report = model.report else { return }
        do {
            let data = compact ? try Exporter.exportCompact(report) : try Exporter.export(report)
            let ts = Int(Date().timeIntervalSince1970)
            let name = compact ? "adslayer-ai-\(ts).json" : "adslayer-full-\(ts).json"
            share(data, name: name)
        } catch {
            model.errorText = "导出失败：\(error.localizedDescription)"
        }
    }

    private func share(_ data: Data, name: String) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: tmp, options: .atomic)
        } catch {
            model.errorText = "写入导出文件失败：\(error.localizedDescription)"
            return
        }
        let av = UIActivityViewController(activityItems: [tmp], applicationActivities: nil)
        av.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: tmp)
        }
        guard let root = Self.topViewController() else {
            try? FileManager.default.removeItem(at: tmp)
            model.errorText = "无法打开分享面板"
            return
        }
        // iPad: UIActivityViewController 以 popover 呈现，必须给 sourceView + sourceRect，否则崩溃。
        if let pop = av.popoverPresentationController {
            pop.sourceView = root.view
            pop.sourceRect = CGRect(x: root.view.bounds.midX, y: root.view.bounds.midY, width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
        root.present(av, animated: true)
    }

    private func copyPrompt() {
        guard let report = model.report else { return }
        UIPasteboard.general.string = Exporter.promptText(for: report)
        model.appendLog("已拷贝 AI 提示词（\(min(report.candidates.count, 600)) 条候选）")
    }

    /// iOS 15+ keyWindow is deprecated; use the active foreground window scene.
    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
            ?? scene?.windows.first?.rootViewController
        while let p = top?.presentedViewController { top = p }
        return top
    }
}
