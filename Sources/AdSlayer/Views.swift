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
                        Button("开始扫描") { model.startScan(deep: deep) }
                            .buttonStyle(.borderedProminent)
                    }
                }
                Section("日志") {
                    ForEach(model.logs.suffix(30), id: \.self) { l in
                        Text(l).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("AdSlayer")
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
                    if case .success(let urls) = result, let url = urls.first {
                        if url.startAccessingSecurityScopedResource() {
                            defer { url.stopAccessingSecurityScopedResource() }
                            if let data = try? Data(contentsOf: url) { model.importReport(data) }
                        }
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
        try? data.write(to: tmp)
        let av = UIActivityViewController(activityItems: [tmp], applicationActivities: nil)
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let root = scene.keyWindow?.rootViewController {
            root.present(av, animated: true)
        }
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
                Section("说明") {
                    Text("锁死 = 清空目录 + chmod 0555 + 只读占位文件。\n对纯联网实时下发的广告无效（iOS 权限层拦不住）。")
                        .font(.footnote)
                }
                Section("日志") {
                    ForEach(model.logs.suffix(20), id: \.self) { l in
                        Text(l).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("锁定")
        }
    }
}
