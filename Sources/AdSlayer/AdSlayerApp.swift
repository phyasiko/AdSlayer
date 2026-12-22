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

/// UI state 只在主线程读写；后台扫描线程只读不可变数据并经 `DispatchQueue.main`
/// 回写，跨线程共享的 `cancelled` 用 NSLock 保护（GCD + Swift 5 项目惯例，避免
/// Swift 6 严格并发检查在不同 Xcode 版本下行为不一致）。
final class AppModel: ObservableObject {
    @Published var report: ScanReport?
    @Published var scanning = false
    @Published var progress: (done: Int, total: Int, current: String) = (0, 0, "")
    @Published var logs: [String] = []
    @Published var status: String = "idle"
    @Published var errorText: String?

    let mcm: MCM?
    let locker = Locker()
    private(set) var lockRecords: [LockRecord] = []

    private let cancelLock = NSLock()
    private var cancelled = false

    /// App Group from the signed entitlements. Override via UserDefaults if needed.
    var appGroup: String {
        let e = MCM.entitlementsAppGroups()
        return e.first ?? UserDefaults.standard.string(forKey: "adslayer.group") ?? "group.REPLACE_ME.adslayer"
    }

    init() {
        self.mcm = MCM()
    }

    /// Thread-safe: called from the UI while a background scan is running.
    func cancelScan() {
        cancelLock.lock()
        cancelled = true
        cancelLock.unlock()
    }

    private func isCancelled() -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelled
    }

    private func setCancelled(_ value: Bool) {
        cancelLock.lock()
        cancelled = value
        cancelLock.unlock()
    }

    /// Everything that touches the (escaped) filesystem runs off the main
    /// thread so the progress bar can actually repaint.
    ///
    /// 1) 枚举全部 App 容器根
    /// 2) 对每个容器：mint 一个沙盒扩展 → 扫描 → release
    /// 3) 汇总报告
    func startScan(deep: Bool = false) {
        guard !scanning else { return }
        setCancelled(false)
        scanning = true
        errorText = nil
        logs.removeAll()
        let group = appGroup
        let deviceName = UIDevice.current.name
        let systemVersion = UIDevice.current.systemVersion
        logs.append("App Group = \(group)")

        guard let mcm = self.mcm else {
            fail("worse_query symbols unavailable")
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // worse_query 每次只为一个目标路径签发扩展：逐容器 mint/扫描/release。
            let base = "/private/var/mobile/Containers/Data/Application"
            let roots = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
            let full = roots.map { base + "/" + $0 }
            self?.postLog("containers found: \(full.count)")

            let scanner = Scanner()
            var candidates: [Candidate] = []
            var escaped = 0
            var mintErrors: [Int: Int] = [:]
            var aborted = false
            var cancelledByUser = false

            for (i, container) in full.enumerated() {
                if self?.isCancelled() ?? true { cancelledByUser = true; break }
                self?.postProgress(i, full.count, (container as NSString).lastPathComponent)

                let h = mcm.mint(groupId: group, targetPath: container)
                if h >= 0 {
                    escaped += 1
                    let opts = ScanOptions(
                        depthLimit: deep ? 6 : 4,
                        maxEntriesPerContainer: deep ? 12000 : 4000,
                        progress: { _, _, _ in },
                        isCancelled: { [weak self] in self?.isCancelled() ?? true }
                    )
                    candidates += scanner.scan(containerRoots: [container], options: opts)
                    mcm.release()
                } else {
                    mintErrors[h, default: 0] += 1
                }
                if i == 0 {
                    self?.postLog("mint class-7 token => \(h)")
                    if h < 0 {
                        // 第一个容器就失败，说明 App Group entitlement 没配对或系统版本不匹配。
                        aborted = true
                        self?.fail("mint failed (\(h)). No escape active — check App Group entitlement / iOS version.")
                        break
                    }
                }
            }

            if aborted { return }
            // 用户中途取消：保留已扫出的部分候选，并复位 scanning（否则 UI 永远卡在扫描中）。
            if cancelledByUser || (self?.isCancelled() ?? true) {
                self?.finishCancelled(kept: candidates.count)
                return
            }

            let final = ScanReport(
                device: deviceName,
                osVersion: "iOS \(systemVersion)",
                escape: "worse_query",
                scanMode: deep ? "deep" : "fast",
                appsScanned: full.count,
                candidates: candidates
            )
            let errSummary = mintErrors.map { "\($0.key):\($0.value)" }.sorted().joined(separator: " ")
            self?.finishScan(final, escaped: escaped, total: full.count, errSummary: errSummary)
        }
    }

    // MARK: - main-thread hops

    private func postLog(_ line: String) {
        DispatchQueue.main.async { [weak self] in
            self?.logs.append(line)
        }
    }

    private func postProgress(_ done: Int, _ total: Int, _ current: String) {
        DispatchQueue.main.async { [weak self] in
            self?.progress = (done, total, current)
        }
    }

    private func finishCancelled(kept: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.scanning = false
            self.status = kept > 0 ? "cancelled: \(kept) candidates" : "cancelled"
            self.logs.append("cancelled by user")
        }
    }

    private func finishScan(_ report: ScanReport, escaped: Int, total: Int, errSummary: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.report = report
            self.scanning = false
            self.status = "done: \(report.candidates.count) candidates"
            self.logs.append("escaped containers: \(escaped)/\(total)")
            if !errSummary.isEmpty { self.logs.append("mint failures: \(errSummary)") }
            self.logs.append("done: \(report.candidates.count) candidates")
        }
    }

    private func fail(_ msg: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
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
            errorText = nil
        } catch {
            errorText = "import failed: \(error.localizedDescription)"
        }
    }

    func applyLocks() {
        guard let r = report else { return }
        guard !scanning else { return }
        // 清空目录 + chmod 可能涉及几十个目录，放到后台线程避免卡 UI。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let res = self.locker.apply(report: r)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.lockRecords += res.applied
                self.logs.append("locked \(res.applied.count), failed \(res.failed.count)")
                if !res.failed.isEmpty {
                    let names = res.failed.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                    self.logs.append("lock failed: \(names)")
                }
            }
        }
    }

    func rollbackLocks() {
        let records = lockRecords
        guard !records.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.locker.rollback(records)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.lockRecords.removeAll()
                self.logs.append("rolled back \(records.count)")
            }
        }
    }
}
