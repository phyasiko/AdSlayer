import SwiftUI
import UIKit
import AdSlayerCore

@main
struct AdSlayerApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup { ContentView().environmentObject(model) }
    }
}

final class AppModel: ObservableObject {
    @Published var report: ScanReport?
    @Published var scanning = false
    @Published var progress: (done: Int, total: Int, current: String) = (0, 0, "")
    @Published var logs: [String] = []
    @Published var status: String = "idle"
    @Published var errorText: String?

    let mcm = MCM()
    let locker = Locker()
    var lockRecords: [LockRecord] = []
    private var cancelled = false

    /// App Group from the signed entitlements. Override in Settings if needed.
    var appGroup: String {
        let e = MCM.entitlementsAppGroups()
        return e.first ?? UserDefaults.standard.string(forKey: "adslayer.group") ?? "group.REPLACE_ME.adslayer"
    }

    func cancelScan() { cancelled = true }

    /// 1) 先探测逃逸是否可用（对自身 App Group Caches 做一次 mint 试探）
    /// 2) 枚举全部 App 容器根
    /// 3) 对每个容器目标：mint 一个沙盒扩展 → 扫描 → release
    /// 4) 汇总报告
    /// Everything that touches the (escaped) filesystem runs off the main
    /// thread so the progress bar can actually repaint.
    func startScan(deep: Bool = false) {
        cancelled = false
        scanning = true
        errorText = nil
        logs.removeAll()
        logs.append("App Group = \(appGroup)")

        let group = appGroup
        let mcm = self.mcm
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            guard let mcm = mcm else { self.fail("worse_query symbols unavailable"); return }

            // worse_query 每次只为一个目标路径签发扩展：逐容器 mint/扫描/release。
            let base = "/private/var/mobile/Containers/Data/Application"
            let roots = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
            let full = roots.map { base + "/" + $0 }
            DispatchQueue.main.async { self.logs.append("containers found: \(full.count)") }

            let scanner = Scanner()
            var candidates: [Candidate] = []
            var escaped = 0

            for (i, container) in full.enumerated() {
                if self.cancelled { break }
                DispatchQueue.main.async {
                    self.progress = (i, full.count, (container as NSString).lastPathComponent)
                }
                let h = mcm.mint(groupId: group, targetPath: container)
                if h >= 0 {
                    escaped += 1
                    let opts = ScanOptions(
                        depthLimit: deep ? 6 : 4,
                        maxEntriesPerContainer: deep ? 12000 : 4000,
                        progress: { _, _, _ in },
                        isCancelled: { [weak self] in self?.cancelled ?? false }
                    )
                    candidates += scanner.scan(containerRoots: [container], options: opts)
                    mcm.release()
                }
                if i == 0 {
                    DispatchQueue.main.async {
                        self.logs.append("mint class-7 token => \(h)")
                        if h >= 0 { self.status = "escaped" }
                    }
                }
                if i == 0 && h < 0 {
                    self.fail("mint failed (\(h)). No escape active — check App Group entitlement.")
                    return
                }
            }

            let report = ScanReport(
                device: self.deviceName,
                osVersion: "iOS \(self.systemVersion)",
                escape: "worse_query",
                scanMode: deep ? "deep" : "fast",
                appsScanned: full.count,
                candidates: candidates
            )
            DispatchQueue.main.async {
                self.report = report
                self.scanning = false
                self.status = "done: \(candidates.count) candidates"
                self.logs.append("escaped containers: \(escaped)/\(full.count)")
                self.logs.append("done: \(candidates.count) candidates")
            }
        }
    }

    private var deviceName: String { UIDevice.current.name }
    private var systemVersion: String { UIDevice.current.systemVersion }

    private func fail(_ msg: String) {
        DispatchQueue.main.async {
            self.errorText = msg
            self.scanning = false
            self.status = "error"
            self.logs.append("ERROR: \(msg)")
        }
    }

    // MARK: import AI-updated report, then lock flagged entries
    func importReport(_ data: Data) {
        do {
            let r = try Exporter.importReport(data)
            report = r
            let flagged = r.candidates.filter { $0.locked }.count
            status = "imported: \(flagged) flagged to lock"
            logs.append("imported report: \(flagged) flagged to lock")
        } catch {
            errorText = "import failed: \(error.localizedDescription)"
        }
    }

    func applyLocks() {
        guard let r = report else { return }
        let res = locker.apply(report: r)
        lockRecords += res.applied
        logs.append("locked \(res.applied.count), failed \(res.failed.count)")
    }

    func rollbackLocks() {
        locker.rollback(lockRecords)
        lockRecords.removeAll()
        logs.append("rolled back")
    }
}
