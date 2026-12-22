import SwiftUI
import Combine
import UIKit
import UniformTypeIdentifiers
import ObjectiveC
import AdSlayerCore

@main
@MainActor
struct AdSlayerApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup { ContentView().environmentObject(model) }
    }
}

/// Thread-safe accumulator for the parallel scan workers.
/// `@unchecked Sendable` is sound here because every field is only touched
/// while holding `lock`.
final class ScanCollectBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _candidates: [Candidate] = []
    private var _escaped = 0
    private var _mintErrors: [Int64: Int] = [:]
    private var _completed = 0

    func add(_ items: [Candidate]) {
        lock.lock(); _candidates += items; lock.unlock()
    }
    func markCompleted() -> Int {
        lock.lock(); _completed += 1; let v = _completed; lock.unlock(); return v
    }
    func bumpEscaped() {
        lock.lock(); _escaped += 1; lock.unlock()
    }
    func addMintError(_ key: Int64) {
        lock.lock(); _mintErrors[key, default: 0] += 1; lock.unlock()
    }
    var candidates: [Candidate] {
        lock.lock(); defer { lock.unlock() }; return _candidates
    }
    var escaped: Int {
        lock.lock(); defer { lock.unlock() }; return _escaped
    }
    var mintErrors: [Int64: Int] {
        lock.lock(); defer { lock.unlock() }; return _mintErrors
    }
}

/// UI state 只在主线程读写；`@MainActor` 把这一约定交给编译器强制，
/// 后台扫描线程只读不可变数据并经 `DispatchQueue.main` 回写，跨线程共享的
/// `cancelled` 用 NSLock 保护（GCD + Swift 5 项目惯例，避免 Swift 6 严格并发
/// 检查在不同 Xcode 版本下行为不一致）。
@MainActor
final class AppModel: ObservableObject {
    @Published var report: ScanReport?
    @Published var scanning = false
    @Published var progress: (done: Int, total: Int, current: String) = (0, 0, "")
    @Published var logs: [String] = []
    @Published var status: String = "idle"
    @Published var errorText: String?
    @Published var importing = false
    @Published var locking = false
    @Published var selectedTab: Int = 0
    @Published private(set) var lockRecords: [LockRecord] = []

    let mcm: MCM?
    let locker = Locker()

    // These three are touched from nonisolated helper methods (and the
    // background scan thread); they are protected by cancelLock / main-thread
    // discipline as before, so opt out of actor isolation explicitly.
    nonisolated(unsafe) private let cancelLock = NSLock()
    nonisolated(unsafe) private var cancelled = false
    nonisolated(unsafe) private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    /// App Group from the signed entitlements. Override via UserDefaults if needed.
    /// Cached: 每次访问都调 SecTask 既慢又可能被 SwiftUI body 反复求值。
    private lazy var cachedAppGroup: String = {
        let e = MCM.entitlementsAppGroups()
        return e.first ?? UserDefaults.standard.string(forKey: "adslayer.group") ?? "group.REPLACE_ME.adslayer"
    }()
    var appGroup: String { cachedAppGroup }

    init() {
        Self.installDocumentPickerCopyFix()
        self.mcm = MCM()
        self.lockRecords = Self.loadLockRecords()
    }

    /// SwiftUI `.fileImporter` 底层用 UIDocumentPickerViewController(asCopy: false)
    /// 打开「文件」/ iCloud 里的文件；本 App 沙盒里嵌套了 App Group 软链与沙盒扩展，
    /// 原地访问容易卡住或拿不到权限。强制 asCopy=true 让系统先复制到临时目录再交给
    /// App（与 Erosion 的处理一致）。
    private static func installDocumentPickerCopyFix() {
        let original = #selector(UIDocumentPickerViewController.init(forOpeningContentTypes:asCopy:))
        let replacement = #selector(UIDocumentPickerViewController.adslayer_init(forOpeningContentTypes:asCopy:))
        guard let o = class_getInstanceMethod(UIDocumentPickerViewController.self, original),
              let r = class_getInstanceMethod(UIDocumentPickerViewController.self, replacement) else { return }
        // 若系统未来改了选择器行为，用户仍可正常手动选文件（只是可能退回原有卡顿风险）。
        // 仅在两个方法都存在时交换，交换后再做一次 verify，失败则撤销交换。
        method_exchangeImplementations(o, r)
        if !class_respondsToSelector(UIDocumentPickerViewController.self, replacement) {
            method_exchangeImplementations(o, r)
        }
    }

    // MARK: - Background task (scan keeps running briefly after backgrounding)

    private func beginBackgroundWork() {
        endBackgroundWork()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "AdSlayerScan") { [weak self] in
            self?.endBackgroundWork()
        }
    }

    private func endBackgroundWork() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Cancellation

    /// Thread-safe: called from the UI while a background scan is running.
    func cancelScan() {
        cancelLock.lock()
        cancelled = true
        cancelLock.unlock()
    }

    nonisolated private func isCancelled() -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelled
    }

    nonisolated private func setCancelled(_ value: Bool) {
        cancelLock.lock()
        cancelled = value
        cancelLock.unlock()
    }

    // MARK: - Scan

    /// Everything that touches the (escaped) filesystem runs off the main
    /// thread so the progress bar can actually repaint.
    ///
    /// 1) mint 容器父目录一次：若扩展对子目录生效，一个 token 就能扫全部容器（快路径）
    /// 2) 否则退回逐容器 mint → 并发扫描（最多 4 个在飞）→ 扫完立即释放该容器句柄
    /// 3) 汇总报告
    func startScan(deep: Bool = false) {
        guard !scanning else { return }
        setCancelled(false)
        scanning = true
        status = "scanning…"
        errorText = nil
        beginBackgroundWork()
        logs.removeAll()
        progress = (0, 0, "")
        let group = appGroup
        let deviceName = UIDevice.current.name
        let systemVersion = UIDevice.current.systemVersion
        logs.append("App Group = \(group)")

        guard let mcm = self.mcm else {
            fail("worse_query symbols unavailable (\(MCM.initFailureReason ?? "unknown"))")
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let base = "/private/var/mobile/Containers/Data/Application"

            // ① 先 mint 容器父目录：成功且能读子目录时，一次 mint 覆盖全部容器。
            let parentHandle = mcm.mint(groupId: group, targetPath: base)
            let roots = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
            var sharedHandle: Int64 = -1
            if parentHandle >= 0, let first = roots.first,
               (try? FileManager.default.contentsOfDirectory(atPath: base + "/" + first)) != nil {
                sharedHandle = parentHandle
                self.postLog("parent mint ok: 1 token covers \(roots.count) containers")
            } else if parentHandle >= 0 {
                self.postLog("parent mint returned \(parentHandle) but subtree unreadable; per-container mint")
                mcm.release(handle: parentHandle)
            } else {
                self.postLog("parent mint failed (\(parentHandle): \(MCM.describe(parentHandle))); unescaped listing gave \(roots.count) containers")
            }

            let full = roots.map { base + "/" + $0 }
            self.postLog("containers found: \(full.count)")
            if full.isEmpty {
                mcm.release()
                let why = parentHandle >= 0
                    ? "父目录已授权但无法列出子目录"
                    : "父目录 mint = \(parentHandle)（\(MCM.describe(parentHandle))）"
                self.fail("未发现任何 App 容器：\(why)")
                return
            }

            let scanner = Scanner()
            // Concurrent scan workers mutate these through a lock; wrap them in a
            // Sendable box so strict concurrency does not flag the captured vars.
            let box = ScanCollectBox()

            let scanQueue = DispatchQueue(label: "com.adslayer.scan", qos: .userInitiated, attributes: .concurrent)
            let flight = DispatchSemaphore(value: 4)
            let allDone = DispatchGroup()
            let opts = ScanOptions(
                depthLimit: deep ? 6 : 4,
                maxEntriesPerContainer: deep ? 12000 : 4000,
                isCancelled: { [weak self] in self?.isCancelled() ?? true }
            )

            func submitScan(_ container: String, handle: Int64, releaseAfter: Bool) {
                let name = (container as NSString).lastPathComponent
                flight.wait()
                allDone.enter()
                scanQueue.async {
                    let found = scanner.scan(containerRoots: [container], options: opts)
                    if releaseAfter { mcm.release(handle: handle) }
                    box.add(found)
                    let done = box.markCompleted()
                    self.postProgress(done, full.count, name)
                    flight.signal()
                    allDone.leave()
                }
            }

            var aborted = false
            for (i, container) in full.enumerated() {
                if self.isCancelled() { break }
                if sharedHandle >= 0 {
                    box.bumpEscaped()
                    submitScan(container, handle: sharedHandle, releaseAfter: false)
                } else {
                    let h = mcm.mint(groupId: group, targetPath: container)
                    if h >= 0 {
                        box.bumpEscaped()
                        submitScan(container, handle: h, releaseAfter: true)
                    } else {
                        box.addMintError(h)
                    }
                    if i == 0 {
                        self.postLog("mint class-7 token => \(h)")
                        if h < 0 {
                            aborted = true
                            self.fail("mint failed (\(h): \(MCM.describe(h)))")
                            break
                        }
                    }
                }
            }

            allDone.wait()
            if sharedHandle >= 0 { mcm.release(handle: sharedHandle) }
            mcm.release()   // 兜底：释放任何残留句柄
            if aborted { return }

            let cs = box.candidates
            let esc = box.escaped
            let errs = box.mintErrors

            if self.isCancelled() {
                let partial = ScanReport(
                    device: deviceName,
                    osVersion: "iOS \(systemVersion)",
                    escape: "worse_query",
                    scanMode: deep ? "deep" : "fast",
                    appsScanned: full.count,
                    candidates: cs
                )
                self.finishCancelled(partial: partial)
                return
            }

            let final = ScanReport(
                device: deviceName,
                osVersion: "iOS \(systemVersion)",
                escape: "worse_query",
                scanMode: deep ? "deep" : "fast",
                appsScanned: full.count,
                candidates: cs
            )
            let errSummary = errs.map { "\($0.key):\($0.value)" }.sorted().joined(separator: " ")
            self.finishScan(final, escaped: esc, total: full.count, errSummary: errSummary)
        }
    }

    // MARK: - main-thread hops

    nonisolated private func postLog(_ line: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            self?.applyLog(line)
        }
    }

    nonisolated private func postProgress(_ done: Int, _ total: Int, _ current: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            self?.progress = (done, total, current)
        }
    }

    /// MainActor-isolated: only runs via DispatchQueue.main.async.
    private func applyLog(_ line: String) {
        logs.append(line)
    }

    nonisolated private func finishCancelled(partial: ScanReport) {
        DispatchQueue.main.async { @MainActor [weak self] in
            self?.applyCancelled(partial)
        }
    }

    nonisolated private func finishScan(_ report: ScanReport, escaped: Int, total: Int, errSummary: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            self?.applyFinished(report, escaped: escaped, total: total, errSummary: errSummary)
        }
    }

    nonisolated private func fail(_ msg: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            self?.applyFailure(msg)
        }
    }

    // MainActor-isolated bodies; only invoked from DispatchQueue.main.async above.
    private func applyCancelled(_ partial: ScanReport) {
        if !partial.candidates.isEmpty {
            report = partial
        }
        scanning = false
        endBackgroundWork()
        let kept = partial.candidates.count
        status = kept > 0 ? "cancelled: kept \(kept) candidates" : "cancelled"
        logs.append("cancelled by user")
    }

    private func applyFinished(_ report: ScanReport, escaped: Int, total: Int, errSummary: String) {
        self.report = report
        scanning = false
        endBackgroundWork()
        status = "done: \(report.candidates.count) candidates"
        logs.append("escaped containers: \(escaped)/\(total)")
        if !errSummary.isEmpty { logs.append("mint failures: \(errSummary)") }
        logs.append("done: \(report.candidates.count) candidates")
    }

    private func applyFailure(_ msg: String) {
        errorText = msg
        scanning = false
        endBackgroundWork()
        status = "error"
        logs.append("ERROR: \(msg)")
    }

    // MARK: - Import (AI-updated report)

    /// 从「文件」选中的 URL 导入：安全作用域访问 + NSFileCoordinator（iCloud 占位
    /// 文件会先在协调读里下载完全）+ JSON 解码，全部在后台队列完成，最后回主线程。
    func importFile(_ url: URL) {
        guard !importing else { return }
        importing = true
        errorText = nil
        // 捕获当前报告（值语义 + COW），后台导入时与现有候选合并而不是整表覆盖。
        let base = report
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            var coordError: NSError?
            var readResult: Result<Data, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { readURL in
                readResult = Result { try Data(contentsOf: readURL) }
            }

            let result: Result<ScanReport, Error>
            if let e = coordError {
                result = .failure(e)
            } else if let r = readResult {
                result = r.flatMap { data in
                    Result<ScanReport, Error> { try Exporter.importReport(data, base: base) }
                }
            } else {
                let msg = "文件无法读取（可能仍在 iCloud 下载，请稍后再试）"
                result = .failure(NSError(domain: "AdSlayer", code: 1,
                                          userInfo: [NSLocalizedDescriptionKey: msg]))
            }

            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self = self else { return }
                self.importing = false
                switch result {
                case .success(let r):
                    self.report = r
                    let flagged = r.candidates.filter { $0.locked }.count
                    self.status = "imported: \(flagged) flagged to lock"
                    self.logs.append("imported report: \(flagged) flagged to lock")
                    self.errorText = nil
                    self.selectedTab = 1
                case .failure(let error):
                    self.errorText = "导入失败：\(Self.describe(error))"
                }
            }
        }
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? DecodingError {
            switch e {
            case .keyNotFound(let k, _):
                return "缺少字段 \(k.stringValue)"
            case .typeMismatch(_, let ctx):
                return "字段类型不对：\(ctx.codingPath.map { $0.stringValue }.joined(separator: "."))"
            case .valueNotFound(_, let ctx):
                return "字段为空：\(ctx.codingPath.map { $0.stringValue }.joined(separator: "."))"
            case .dataCorrupted(let ctx):
                return "不是合法 JSON（\(ctx.debugDescription)）"
            @unknown default:
                break
            }
        }
        return error.localizedDescription
    }

    /// 手动标记 / 取消标记某个候选（导入前后都可调整）。
    func toggleLock(_ candidate: Candidate) {
        guard var r = report,
              let idx = r.candidates.firstIndex(where: { $0.id == candidate.id }) else { return }
        r.candidates[idx].locked.toggle()
        report = r
    }

    /// 一次标记 / 取消全部候选。
    func setAllLocked(_ locked: Bool) {
        guard var r = report else { return }
        for i in r.candidates.indices { r.candidates[i].locked = locked }
        report = r
    }

    // MARK: - Lock / rollback

    func applyLocks() {
        guard let r = report, !locking, !scanning else { return }
        // 已经锁过的路径不重复锁（否则会覆盖原始权限记录，导致无法回滚）。
        // 不安全路径（容器根 / Documents / 系统目录等）直接跳过，绝不清理。
        let already = Set(lockRecords.map { $0.path })
        var pending = r
        for i in pending.candidates.indices {
            let c = pending.candidates[i]
            if c.locked && (already.contains(c.path) || !Locker.isSafeToLock(c.path)) {
                pending.candidates[i].locked = false
            }
        }
        let snapshot = pending   // immutable capture for the background closure
        guard snapshot.candidates.contains(where: { $0.locked }) else {
            logs.append("nothing new to lock (all selected paths already locked)")
            return
        }
        locking = true
        // 清空目录 + chmod 可能涉及几十个目录，放到后台线程避免卡 UI。
        let locker = self.locker
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let res = locker.apply(report: snapshot)
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self = self else { return }
                self.lockRecords += res.applied
                self.saveLockRecords()
                self.locking = false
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
        guard !records.isEmpty, !locking, !scanning else { return }
        locking = true
        let locker = self.locker
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            locker.rollback(records)
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self = self else { return }
                self.lockRecords.removeAll()
                self.saveLockRecords()
                self.locking = false
                self.logs.append("rolled back \(records.count)")
            }
        }
    }

    /// 单条回滚：只恢复指定记录对应的目录权限。
    func rollbackOne(_ record: LockRecord) {
        guard !locking, !scanning else { return }
        locking = true
        let target = record
        let locker = self.locker
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            locker.rollback(target)
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self = self else { return }
                self.lockRecords.removeAll { $0.id == target.id }
                self.saveLockRecords()
                self.locking = false
                self.logs.append("rolled back \((target.path as NSString).lastPathComponent)")
            }
        }
    }

    // MARK: - Lock record persistence (rollback survives app relaunch)

    nonisolated private static var lockRecordsURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("lock-records.json")
    }

    nonisolated private static func loadLockRecords() -> [LockRecord] {
        guard let url = lockRecordsURL, let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([LockRecord].self, from: data)) ?? []
    }

    private func saveLockRecords() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let url = Self.lockRecordsURL, let data = try? enc.encode(lockRecords) else { return }
        try? data.write(to: url, options: .atomic)
    }
}


extension UIDocumentPickerViewController {
    /// 经 method_exchangeImplementations 替换后，这里再调自身即执行系统原实现。
    @objc func adslayer_init(forOpeningContentTypes contentTypes: [UTType], asCopy: Bool) -> UIDocumentPickerViewController {
        return adslayer_init(forOpeningContentTypes: contentTypes, asCopy: true)
    }
}
