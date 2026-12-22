import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AdSlayerCore

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView(selection: $model.selectedTab) {
            ScanView()
                .tabItem { Label("扫描", systemImage: "magnifyingglass") }
                .tag(0)
            ListView()
                .tabItem { Label("清单", systemImage: "list.bullet") }
                .tag(1)
            LockView()
                .tabItem { Label("锁定", systemImage: "lock.shield") }
                .tag(2)
        }
    }
}

// MARK: - Scan

struct ScanView: View {
    @EnvironmentObject var model: AppModel
    @State private var deep = false

    private var fraction: Double {
        min(1, Double(model.progress.done) / Double(max(model.progress.total, 1)))
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("版本", value: Self.appVersion)
                    LabeledContent("App Group", value: model.appGroup)
                    LabeledContent("状态", value: model.status)
                } header: {
                    Text("沙盒逃逸")
                } footer: {
                    Text("worse_query：App Group + MCM class-7 查询 → 沙盒扩展。仅能拦截本地缓存类广告。")
                }

                if model.appGroup.contains("REPLACE_ME") {
                    Section {
                        Label("当前 App Group 是占位值，签名前必须替换为真实 App Group（否则 mint 返回 -1，逃逸失效）。", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }

                Section {
                    Toggle("深度扫描", isOn: $deep)
                        .disabled(model.scanning)
                    if model.scanning {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: fraction)
                            Text("\(model.progress.done)/\(model.progress.total)  \(model.progress.current)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Button("取消扫描", role: .cancel) { model.cancelScan() }
                    } else {
                        Button(model.report == nil ? "开始扫描" : "重新扫描") {
                            model.startScan(deep: deep)
                        }
                        .buttonStyle(.borderedProminent)
                        if let r = model.report, !r.candidates.isEmpty {
                            Button("查看清单（\(r.candidates.count) 项）") {
                                model.selectedTab = 1
                            }
                        }
                    }
                } header: {
                    Text("扫描")
                } footer: {
                    Text("深度扫描：深度 6 层 / 每容器 12000 项；默认：4 层 / 4000 项。扫描期间请保持 App 在前台，切到后台系统会暂停。")
                }

                Section("日志") {
                    if model.logs.isEmpty {
                        Text("暂无日志").foregroundStyle(.secondary).font(.caption)
                    } else {
                        ForEach(Array(model.logs.suffix(30).enumerated()), id: \.offset) { _, l in
                            Text(l).font(.caption)
                                .foregroundStyle(l.hasPrefix("ERROR") || l.hasPrefix("pathleak") ? .primary : .secondary)
                        }
                    }
                }
            }
            .navigationTitle("AdSlayer")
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

// MARK: - List / export

/// One candidate row (split out so the List body type-checks fast).
struct CandidateRow: View {
    let candidate: Candidate

    private var displayName: String {
        (candidate.path as NSString).lastPathComponent
    }

    private var appContext: String {
        switch (candidate.appName, candidate.bundleId) {
        case let (n?, b?): return "\(n) · \(b)"
        case let (n?, nil): return n
        case let (nil, b?): return b
        default: return "未知应用"
        }
    }

    private var sizeText: String {
        formatBytes(candidate.totalBytes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").foregroundStyle(.tint)
                Text(displayName).font(.body.weight(.medium)).lineLimit(1)
                Spacer()
                Text("\(candidate.score)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                    .foregroundStyle(.orange)
                if candidate.locked {
                    Image(systemName: "lock.fill").font(.caption).foregroundStyle(.red)
                }
            }
            Text(appContext).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text("\(candidate.fileCount) 个文件 · \(sizeText)")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

struct ListView: View {
    @EnvironmentObject var model: AppModel
    @State private var showImporter = false
    @State private var onlyFlagged = false
    @State private var query = ""

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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

    var body: some View {
        NavigationStack {
            listContent
                .navigationTitle("清单")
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
            } else {
                emptyRow(title: "还没有扫描结果", subtitle: "先到「扫描」页开始扫描")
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
        let flagged = r.candidates.filter { $0.locked }
        let visible = visibleCandidates(r)
        let flaggedBytes = flagged.reduce(Int64(0)) { $0 + $1.totalBytes }
        let totalBytes = r.candidates.reduce(Int64(0)) { $0 + $1.totalBytes }

        Section {
            Toggle("只看已标记", isOn: $onlyFlagged)
        } footer: {
            Text("「导出给 AI」生成精简 JSON，发给 AI 后把返回的 JSON 用「导入」导回；也可左滑手动标记。")
        }

        Section {
            if visible.isEmpty {
                Text(emptyText(r))
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(visible) { c in
                    CandidateRow(candidate: c)
                        .swipeActions(edge: .trailing) {
                            Button(c.locked ? "取消标记" : "标记") { model.toggleLock(c) }
                                .tint(c.locked ? .gray : .red)
                        }
                }
            }
        } header: {
            Text("候选 \(r.candidates.count) 项（\(formatBytes(totalBytes))）· 已标记 \(flagged.count) 项（\(formatBytes(flaggedBytes))）")
        } footer: {
            if visible.count != r.candidates.count {
                Text("当前显示 \(visible.count) 项")
            }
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
        model.logs.append("copied AI prompt (\(min(report.candidates.count, 600)) candidates)")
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

// MARK: - Lock / rollback

struct LockView: View {
    @EnvironmentObject var model: AppModel
    @State private var confirmLock = false

    private var flagged: [Candidate] {
        model.report?.candidates.filter { $0.locked } ?? []
    }

    private var flaggedBytes: Int64 {
        flagged.reduce(Int64(0)) { $0 + $1.totalBytes }
    }

    private var recentRecords: [LockRecord] {
        Array(model.lockRecords.suffix(50).reversed())
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("已标记候选", value: "\(flagged.count)（\(formatBytes(flaggedBytes))）")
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
                    .buttonStyle(.borderedProminent)
                    .disabled(flagged.isEmpty || model.locking || model.scanning)
                    Button("回滚全部（恢复权限）") { model.rollbackLocks() }
                        .disabled(model.lockRecords.isEmpty || model.locking || model.scanning)
                } header: {
                    Text("执行")
                } footer: {
                    Text("锁死 = 清空目录内容 + 写入只读占位文件 + chmod 0555。对纯联网实时下发的广告无效（iOS 权限层拦不住）。")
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
                        Text("已锁记录（最近 \(recentRecords.count) 条）")
                    } footer: {
                        Text("「恢复」只还原该目录的权限；已清空的内容无法恢复。")
                    }
                }

                if let e = model.errorText {
                    Section("错误") {
                        Text(e).foregroundStyle(.red).font(.footnote)
                    }
                }

                Section("日志") {
                    if model.logs.isEmpty {
                        Text("暂无日志").foregroundStyle(.secondary).font(.caption)
                    } else {
                        ForEach(Array(model.logs.suffix(20).enumerated()), id: \.offset) { _, l in
                            Text(l).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("锁定")
            .confirmationDialog("锁死 \(flagged.count) 个目录？",
                                isPresented: $confirmLock,
                                titleVisibility: .visible) {
                Button("清空并锁死", role: .destructive) { model.applyLocks() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会清空目录内的广告缓存文件并设为只读（0555）。可用「回滚」恢复权限，但已清空的内容无法恢复。")
            }
        }
    }
}
