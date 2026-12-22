import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AdSlayerCore

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView {
            ScanView().tabItem { Label("扫描", systemImage: "magnifyingglass") }
            ListView().tabItem { Label("清单", systemImage: "list.bullet") }
            LockView().tabItem { Label("锁定", systemImage: "lock.shield") }
        }
    }
}

// MARK: - Scan

struct ScanView: View {
    @EnvironmentObject var model: AppModel
    @State private var deep = false

    var body: some View {
        NavigationStack {
            Form {
                Section("逃逸") {
                    LabeledContent("App Group", value: model.appGroup)
                    LabeledContent("状态", value: model.status)
                    if let e = model.errorText { Text(e).foregroundStyle(.red).font(.footnote) }
                }
                Section("扫描") {
                    Toggle("深度扫描（更慢，扫描更深）", isOn: $deep)
                    if model.scanning {
                        ProgressView(value: Double(model.progress.done),
                                     total: Double(max(model.progress.total, 1)))
                        Text("\(model.progress.done)/\(model.progress.total)  \(model.progress.current)")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("取消") { model.cancelScan() }
                    } else {
                        Button(model.report == nil ? "开始扫描" : "重新扫描") { model.startScan(deep: deep) }
                            .buttonStyle(.borderedProminent)
                    }
                }
                Section("日志") {
                    ForEach(Array(model.logs.suffix(30).enumerated()), id: \.offset) { _, l in
                        Text(l).font(.caption2).foregroundStyle(.secondary)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Image(systemName: candidate.kind == .directory ? "folder" : "doc")
                Text((candidate.path as NSString).lastPathComponent)
                Spacer()
                Text("\(candidate.score)").foregroundStyle(.orange)
            }
            Text(candidate.path).font(.caption2).foregroundStyle(.secondary)
            Text("文件 \(candidate.fileCount) · \(candidate.totalBytes) B")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

struct ListView: View {
    @EnvironmentObject var model: AppModel
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            listContent
                .navigationTitle("清单")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("导出") { exportReport() }.disabled(model.report == nil)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("导入AI清单") { showImporter = true }
                    }
                }
                .fileImporter(isPresented: $showImporter,
                              allowedContentTypes: [.json]) { result in
                    switch result {
                    case .success(let url):
                        // 文件读取放到后台线程，超时/大文件时不阻塞主线程；回调回主线程更新 @Published。
                        let accessing = url.startAccessingSecurityScopedResource()
                        DispatchQueue.global(qos: .userInitiated).async {
                            let data = try? Data(contentsOf: url)
                            if accessing { url.stopAccessingSecurityScopedResource() }
                            DispatchQueue.main.async {
                                if let data = data {
                                    model.importReport(data)
                                } else {
                                    model.errorText = "无法读取所选 JSON 文件"
                                }
                            }
                        }
                    case .failure(let error):
                        model.errorText = "导入失败: \(error.localizedDescription)"
                    }
                }
        }
    }

    @ViewBuilder
    private var listContent: some View {
        List {
            if let r = model.report {
                section(r)
            } else {
                Text("还没有扫描结果，先到「扫描」页开始。").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func section(_ r: ScanReport) -> some View {
        let flagged = r.candidates.filter { $0.locked }.count
        Section("候选 \(r.candidates.count) 项 · 已标记 \(flagged) 项") {
            ForEach(r.candidates) { c in
                CandidateRow(candidate: c)
            }
        }
    }

    private func exportReport() {
        guard let report = model.report,
              let data = try? Exporter.export(report) else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("adslayer-scan-\(Int(Date().timeIntervalSince1970)).json")
        do {
            try data.write(to: tmp)
        } catch {
            model.errorText = "write export failed: \(error.localizedDescription)"
            return
        }
        let av = UIActivityViewController(activityItems: [tmp], applicationActivities: nil)
        av.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: tmp)
        }
        if let root = Self.topViewController() {
            // iPad: UIActivityViewController 以 popover 呈现，必须给 sourceView + sourceRect，否则崩溃。
            if let pop = av.popoverPresentationController {
                pop.sourceView = root.view
                pop.sourceRect = CGRect(x: root.view.bounds.midX, y: root.view.bounds.midY, width: 0, height: 0)
                pop.permittedArrowDirections = []
            }
            root.present(av, animated: true)
        }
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

    var body: some View {
        NavigationStack {
            Form {
                Section("执行") {
                    Button("按清单锁死已标记目录") { model.applyLocks() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.report == nil)
                    Button("回滚（恢复权限）") { model.rollbackLocks() }
                }
                if let e = model.errorText {
                    Section("错误") {
                        Text(e).foregroundStyle(.red).font(.footnote)
                    }
                }
                Section("说明") {
                    Text("锁死 = 清空目录 + chmod 0555 + 只读占位文件。\n对纯联网实时下发的广告无效（iOS 权限层拦不住）。")
                        .font(.footnote)
                }
                Section("日志") {
                    ForEach(Array(model.logs.suffix(20).enumerated()), id: \.offset) { _, l in
                        Text(l).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("锁定")
        }
    }
}
