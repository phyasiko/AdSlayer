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
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .fullScreenCover(isPresented: $model.respringRequested) {
                    RespringSheet()
                }
        }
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

/// One timestamped log line, so the log panel can show each entry as a
/// separate dated row instead of a wall of undifferentiated text.
struct LogEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let time: Date
    let text: String
    /// 列表里显示的时间：精确到秒（时间本身就是这一条日志的名字）。
    var timeText: String { logTimeFormatter.string(from: time) }
}

/// One complete operation (a scan, an import, a lock, a rollback) packed into
/// a single dated session and persisted as one self-contained .log file with
/// categorized sections inside. One row per file in Settings → Log History.
struct LogSession: Identifiable, Equatable, Sendable {
    let id = UUID()
    let startedAt: Date
    let endedAt: Date
    let title: String
    let entries: [LogEntry]
    var fileURL: URL? = nil
    /// 分类数在创建时算一次，列表渲染不再每次 body 重新分组。
    let categoryCount: Int

    init(startedAt: Date, endedAt: Date, title: String, entries: [LogEntry], fileURL: URL? = nil) {
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.title = title
        self.entries = entries
        self.fileURL = fileURL
        self.categoryCount = LogArchive.groupedEntries(entries).count
    }

    var timeRangeText: String {
        "\(logTimeFormatter.string(from: startedAt))–\(logTimeFormatter.string(from: endedAt))"
    }

    var fileName: String {
        fileURL?.lastPathComponent ?? "未落盘"
    }
}

/// Only read from MainActor SwiftUI bodies; opt out explicitly so Swift 6
/// strict concurrency does not flag a global DateFormatter reference.
nonisolated(unsafe) private let logTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f
}()

/// UI state 只在主线程读写；`@MainActor` 把这一约定交给编译器强制，
/// 后台扫描线程只读不可变数据并经 `DispatchQueue.main` 回写，跨线程共享的
/// `cancelled` 用 NSLock 保护（GCD + Swift 5 项目惯例，避免 Swift 6 严格并发
/// 检查在不同 Xcode 版本下行为不一致）。
@MainActor
final class AppModel: ObservableObject {
    @Published var report: ScanReport?
    @Published var scanning = false
    @Published var progress: (done: Int, total: Int, current: String) = (0, 0, "")
    @Published var logs: [LogEntry] = []
    @Published private(set) var sessions: [LogSession] = []
    @Published private(set) var reportHistory: [ScanArchiveItem] = []
    /// 自定义历史扫描清单保留份数（1–50），持久化到 UserDefaults。
    @Published var maxReportHistory: Int = {
        let v = UserDefaults.standard.integer(forKey: "adslayer.maxReportHistory")
        return (1...50).contains(v) ? v : 10
    }() {
        didSet {
            guard oldValue != maxReportHistory else { return }
            UserDefaults.standard.set(maxReportHistory, forKey: "adslayer.maxReportHistory")
            let limit = maxReportHistory
            // 清理文件 + 重扫目录解码都在后台做，避免拖动 Stepper 时主线程卡顿。
            diskQueue.async { [weak self] in
                ScanArchive.prune(limit: limit)
                let items = ScanArchive.loadItems()
                DispatchQueue.main.async { @MainActor [weak self] in
                    self?.reportHistory = items
                }
            }
        }
    }
    @Published var respringRequested = false
    @Published var status: String = "idle"
    @Published var errorText: String?
    @Published var importing = false
    @Published var locking = false
    @Published var selectedTab: Int = 0
    @Published private(set) var lockRecords: [LockRecord] = []

    let mcm: MCM?
    let locker = Locker()
    /// 历史清单/日志的磁盘读写统一串行，避免并发 prune / 重扫互相踩，也保序。
    private let diskQueue = DispatchQueue(label: "com.adslayer.disk", qos: .utility)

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
        // 启动时不要把磁盘读同步压在首帧上：30 个日志文件解析 + 最多 50 份历史
        // 清单 JSON 解码都放后台，完成后再回主线程填进空的 @Published 状态。
        // 用 isEmpty / == nil 判定，避免覆盖用户在加载期间新建的状态。
        diskQueue.async { [weak self] in
            let sessions = LogArchive.loadSessions()
            let history = ScanArchive.loadItems()
            let latest = ScanArchive.latestReport()
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self = self else { return }
                if self.sessions.isEmpty { self.sessions = sessions }
                if self.reportHistory.isEmpty { self.reportHistory = history }
                if self.report == nil { self.report = latest }
            }
        }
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
        // 交换后用 IMP 比对验证：交换生效时原 selector 的实现应等于替换方法的原 IMP；
        // 不生效就换回去，避免留下半交换状态（之前用 class_respondsToSelector 校验是恒真的假检查）。
        let replacementImp = method_getImplementation(r)
        method_exchangeImplementations(o, r)
        if method_getImplementation(o) != replacementImp {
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
    /// 扫描档位（快速 / 深度 / 极致）；旧的 `deep` 布尔入口保留兼容。
    func startScan(depth: ScanDepth) {
        startScan(deep: depth != .fast, depth: depth)
    }

    func startScan(deep: Bool = false) {
        startScan(deep: deep, depth: deep ? .deep : .fast)
    }

    func startScan(deep: Bool, depth: ScanDepth) {
        guard !scanning else { return }
        setCancelled(false)
        scanning = true
        status = "scanning…"
        errorText = nil
        beginBackgroundWork()
        logs.removeAll()
        beginSession()
        progress = (0, 0, "")
        let group = appGroup
        let deviceName = UIDevice.current.name
        let systemVersion = UIDevice.current.systemVersion
        appendLog("组 \(group)")
        appendLog("扫描档位 \(depth.title)（深度 \(depth.depthLimit) 层 · 每容器 \(depth.maxEntriesPerContainer) 项）")

        guard let mcm = self.mcm else {
            fail("worse_query symbols unavailable (\(MCM.initFailureReason ?? "unknown"))")
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let base = "/private/var/mobile/Containers/Data/Application"

            // ① 先试容器父目录一次 mint（iOS 27 的 AppGroup/System 等才支持父目录扩展；
            //    iOS 26 的 App 容器只允许逐容器 mint，见 PathLeak.swift 注释）。
            //    若扩展确实覆盖子树，一个 token 就能扫全部容器（快路径）。
            let parentHandle = mcm.mint(groupId: group, targetPath: base)
            var sharedHandle: Int64 = -1
            var full: [String] = []
            if parentHandle >= 0 {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
                if let first = names.first,
                   (try? FileManager.default.contentsOfDirectory(atPath: base + "/" + first)) != nil {
                    sharedHandle = parentHandle
                    full = names.map { base + "/" + $0 }
                    self.postLog("父目录授权成功：1 个令牌覆盖 \(full.count) 个容器")
                } else {
                    self.postLog("父目录 mint 返回 \(parentHandle)，子树不可读，改逐容器")
                    mcm.release(handle: parentHandle)
                }
            } else {
                self.postLog("父目录 mint 失败 (\(parentHandle))：\(MCM.describe(parentHandle))")
            }

            // ② 父目录列表拿不到时，用 fsgetpath 反查容器路径（与官方 pathleak 同算法）。
            if full.isEmpty {
                self.postLog("定位容器路径（pathleak），稍慢，进度会刷新…")
                self.postStatus("正在定位容器（可能需要几十秒）…")
                // 高频 inode / 容器读数只刷新进度行（原位更新），不写入日志：
                // 日志区只保留阶段里程碑，避免 300+ 条 "找到第 N 个容器" 疯狂刷屏。
                full = PathLeak.children(
                    of: base,
                    isCancelled: { [weak self] in self?.isCancelled() ?? true },
                    onProgress: { [weak self] scanned, limit, found in
                        guard let self = self else { return }
                        self.postProgress(Int(min(scanned, limit)), Int(limit),
                                          "正在定位容器：已找到 \(found) 个 · 已检查 \(scanned)/\(limit)")
                    }
                )
                self.postLog("pathleak 完成：\(full.count) 个容器")
            }

            self.postLog("容器总数 \(full.count)")
            if full.isEmpty {
                mcm.release()
                let why = parentHandle >= 0
                    ? "父目录已授权但无法列出子目录，且 pathleak 未找到容器"
                    : "父目录 mint = \(parentHandle)（\(MCM.describe(parentHandle))），pathleak 未找到容器"
                self.fail("未发现任何 App 容器：\(why)")
                return
            }
            // 不可变快照：下面的并发闭包只读这个 let，避免捕获可变 var。
            let containers = full
            self.postStatus("扫描 \(containers.count) 个容器…")
            self.postProgress(0, containers.count, "")

            let scanner = Scanner()
            // 应用身份：先解析 LaunchServices CSStore（InternalDaemon 的 csstore，经 worse_query 扩展读取），
            // 把 容器 UUID -> bundle id / 应用名 的映射交给扫描器；失败时扫描器内部回退 xattr / metadata plist。
            // 注意：csstore 可能被系统锁住不可读，设 6 秒时间上限，避免长卡顿拖慢扫描。
            //
            // Locate.mintAccess：给回退链（xattr / metadata plist / Preferences 文件名）临时拿到容器访问令牌用，
            // 这样 CSStore 未命中时，未授权容器里的身份信息也能读出来（令牌当场释放）。
            Locate.mintAccess = { [weak mcm] path in
                guard let mcm = mcm else { return nil }
                let h = mcm.mint(groupId: group, targetPath: path)
                guard h >= 0 else { return nil }
                return { mcm.release(handle: h) }
            }
            defer { Locate.mintAccess = nil }   // deferred flag lives until this closure returns
            final class IdentityBox: @unchecked Sendable {
                private let lock = NSLock()
                private var value: AppIdentityMap?
                func set(_ v: AppIdentityMap) { lock.lock(); value = v; lock.unlock() }
                func get() -> AppIdentityMap? { lock.lock(); defer { lock.unlock() }; return value }
            }
            let identityBox = IdentityBox()
            let identityGroup = DispatchGroup()
            identityGroup.enter()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let map = AppIdentityLoader.load(mcm: mcm, groupId: group, log: { line in
                    self?.postLog(line)
                })
                identityBox.set(map)
                identityGroup.leave()
            }
            _ = identityGroup.wait(timeout: .now() + 6)
            let identity = identityBox.get() ?? AppIdentityMap(source: "timeout", diagnostics: "CSStore 读取超时")
            if identity.isEmpty {
                self.postLog("应用身份：CSStore 未命中，逐容器回退")
            } else {
                self.postLog("应用身份：\(identity.containerToBundle.count) 个容器 → \(identity.displayNames.count) 个应用名")
            }
            // Concurrent scan workers mutate these through a lock; wrap them in a
            // Sendable box so strict concurrency does not flag the captured vars.
            let box = ScanCollectBox()

            let scanQueue = DispatchQueue(label: "com.adslayer.scan", qos: .userInitiated, attributes: .concurrent)
            let flight = DispatchSemaphore(value: 4)
            let allDone = DispatchGroup()
            let opts = ScanOptions(
                depthLimit: depth.depthLimit,
                maxEntriesPerContainer: depth.maxEntriesPerContainer,
                isCancelled: { [weak self] in self?.isCancelled() ?? true }
            )

            func submitScan(_ container: String, handle: Int64, releaseAfter: Bool) {
                let name = (container as NSString).lastPathComponent
                flight.wait()
                allDone.enter()
                scanQueue.async {
                    let found = scanner.scan(containerRoots: [container], options: opts, identity: identity)
                    if releaseAfter { mcm.release(handle: handle) }
                    box.add(found)
                    let done = box.markCompleted()
                    self.postProgress(done, containers.count, name)
                    flight.signal()
                    allDone.leave()
                }
            }

            var aborted = false
            var attempted = 0
            var failedCount = 0
            for (i, container) in containers.enumerated() {
                if self.isCancelled() { break }
                if sharedHandle >= 0 {
                    box.bumpEscaped()
                    submitScan(container, handle: sharedHandle, releaseAfter: false)
                } else {
                    let h = mcm.mint(groupId: group, targetPath: container)
                    attempted += 1
                    if h >= 0 {
                        box.bumpEscaped()
                        submitScan(container, handle: h, releaseAfter: true)
                    } else {
                        failedCount += 1
                        box.addMintError(h)
                        if i == 0 { self.postLog("首容器 mint 令牌 → \(h)") }
                        // 只有连续前 3 个容器都失败才认定逃逸本身不可用（App Group 未签对等）；
                        // 单个容器失败不应中断其余容器的扫描。
                        if failedCount >= 3 && failedCount == attempted {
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
                    scanMode: depth.rawValue,
                    appsScanned: containers.count,
                    candidates: cs
                )
                self.finishCancelled(partial: partial)
                return
            }

            let final = ScanReport(
                device: deviceName,
                osVersion: "iOS \(systemVersion)",
                escape: "worse_query",
                scanMode: depth.rawValue,
                appsScanned: full.count,
                candidates: cs
            )
            let errSummary = errs.map { "\($0.key):\($0.value)" }.sorted().joined(separator: " ")
            self.finishScan(final, escaped: esc, total: containers.count, errSummary: errSummary)
        }
    }

    /// 锁定 / 回滚前重新申请沙盒扩展：扫描结束时句柄已释放，没有扩展时
    /// chmod / 删除会被沙盒拒绝（之前漏了这一步会导致所有锁定都失败）。
    /// 先试父目录一次授权，失败再逐容器 mint；返回的句柄由调用方 release。
    nonisolated static func mintAccessHandles(mcm: MCM?, group: String,
                                              targetPaths: [String]) -> [Int64] {
        guard let mcm = mcm else { return [] }
        let containers = Set(targetPaths.compactMap { Locker.containerRoot(ofPath: $0) })
            .map { $0.hasPrefix("/var/") ? "/private" + $0 : $0 }
        guard !containers.isEmpty else { return [] }

        // 仅对「数据容器」尝试父目录一次授权；AppGroup 目标（Shared/AppGroup）逐个 mint
        // （iOS 26 父目录 mint 只对 AppGroup/System 生效，对 App 数据容器不生效）。
        let dataContainers = containers.filter { !$0.contains("/Shared/AppGroup/") }
        if !dataContainers.isEmpty {
            let base = "/private/var/mobile/Containers/Data/Application"
            let parent = mcm.mint(groupId: group, targetPath: base)
            if parent >= 0 {
                if let first = dataContainers.first,
                   (try? FileManager.default.contentsOfDirectory(atPath: first)) != nil {
                    // 父目录 token 覆盖全部数据容器；AppGroup 容器仍需单独授权。
                    var handles = [parent]
                    for container in containers where container.contains("/Shared/AppGroup/") {
                        let h = mcm.mint(groupId: group, targetPath: container)
                        if h >= 0 { handles.append(h) }
                    }
                    return handles
                }
                mcm.release(handle: parent)
            }
        }
        var handles: [Int64] = []
        for container in containers {
            let h = mcm.mint(groupId: group, targetPath: container)
            if h >= 0 { handles.append(h) }
        }
        return handles
    }

    // MARK: - main-thread hops

    nonisolated private func postLog(_ line: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            self?.applyLog(line)
        }
    }

    nonisolated private func postProgress(_ done: Int, _ total: Int, _ current: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            guard let self = self else { return }
            // 值没变就不写 @Published：避免 SwiftUI 无意义的整页重算。
            let p = self.progress
            if p.done == done && p.total == total && p.current == current { return }
            self.progress = (done, total, current)
        }
    }

    nonisolated private func postStatus(_ text: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            guard let self = self else { return }
            if self.status != text { self.status = text }
        }
    }

    /// MainActor-isolated: only runs via DispatchQueue.main.async.
    private func applyLog(_ line: String) {
        appendLog(line)
    }

    private var sessionStartedAt: Date?
    private var sessionEntries: [LogEntry] = []

    /// 开启一次操作会话；期间所有 `appendLog` 条目同时归入该会话。
    func beginSession() {
        sessionStartedAt = Date()
        sessionEntries = []
    }

    /// 把本次操作从开始到结束的全部日志写进一个独立 .log 文件（内部分类分节），
    /// 再作为一条会话记录插入历史（按时间倒序，最多保留 30 个文件）。
    func endSession(_ title: String) {
        guard let started = sessionStartedAt else { return }
        var session = LogSession(startedAt: started, endedAt: Date(),
                                 title: title, entries: sessionEntries)
        session.fileURL = LogArchive.write(session)
        sessions.insert(session, at: 0)
        if sessions.count > 30 {
            // Array.removeLast(_:) 返回 Void（不是被移除的元素），必须先取出再删。
            let overflow = Array(sessions.dropFirst(30))
            sessions.removeLast(overflow.count)
            for old in overflow {
                if let url = old.fileURL { try? FileManager.default.removeItem(at: url) }
            }
        }
        sessionStartedAt = nil
        sessionEntries = []
    }

    /// 主线程统一写入带时间戳的日志条目（自动限长，避免长时间运行无限增长）。
    /// 只记录里程碑，高频实时读数走 `progress` 原位刷新，不进日志。
    func appendLog(_ line: String) {
        let entry = LogEntry(time: Date(), text: line)
        logs.append(entry)
        if logs.count > 300 { logs.removeFirst(logs.count - 300) }
        if sessionStartedAt != nil { sessionEntries.append(entry) }
    }

    /// 设置页「清空当前日志」：只清首页显示，不影响已保存的日志文件。
    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - Persistent history (flash storage, survives respring)

    /// 历史清单的磁盘解码放后台（最多几十份 JSON），避免切换/刷新时卡主线程。
    private func refreshReportHistory() {
        diskQueue.async { [weak self] in
            let items = ScanArchive.loadItems()
            DispatchQueue.main.async { @MainActor [weak self] in
                self?.reportHistory = items
            }
        }
    }

    private func archiveCurrentReport() {
        guard let r = report else { return }
        let limit = maxReportHistory
        // 编码 + 写盘 + 重扫目录都不在主线程做，避免扫描结束瞬间掉帧。
        diskQueue.async { [weak self] in
            ScanArchive.save(r, limit: limit)
            let items = ScanArchive.loadItems()
            DispatchQueue.main.async { @MainActor [weak self] in
                self?.reportHistory = items
            }
        }
    }

    func deleteLogSession(_ session: LogSession) {
        guard let url = session.fileURL else { return }
        LogArchive.delete(url)
        sessions.removeAll { $0.id == session.id }
    }

    func deleteAllLogSessions() {
        LogArchive.deleteAll()
        sessions.removeAll()
    }

    func deleteReportHistory(_ item: ScanArchiveItem) {
        ScanArchive.delete(item)
        refreshReportHistory()
    }

    func deleteAllReportHistory() {
        ScanArchive.deleteAll()
        refreshReportHistory()
    }

    func restoreReportHistory(_ item: ScanArchiveItem) {
        guard !scanning, !locking, !importing else {
            errorText = "正在执行其他操作，请稍后再恢复历史清单"
            return
        }
        // 读一份报告可能几百 KB JSON，解码放后台再回主线程。
        diskQueue.async { [weak self] in
            let loaded = ScanArchive.loadReport(item)
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self = self else { return }
                // 异步解码期间若开始了新扫描/锁定，放弃这次恢复，避免旧清单覆盖新状态。
                guard !self.scanning, !self.locking else { return }
                guard let r = loaded else {
                    self.errorText = "历史清单无法读取：\(item.fileName)"
                    return
                }
                self.report = r
                self.status = "restored: \(r.candidates.count) candidates"
                self.beginSession()
                self.appendLog("已恢复历史清单：\(item.fileName)")
                self.endSession("恢复历史清单 · \(r.candidates.count) 项")
            }
        }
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
        appendLog("已取消（用户）")
        endSession("扫描已取消 · 保留 \(kept) 项")
        archiveCurrentReport()
    }

    private func applyFinished(_ report: ScanReport, escaped: Int, total: Int, errSummary: String) {
        self.report = report
        scanning = false
        endBackgroundWork()
        status = "done: \(report.candidates.count) candidates"
        appendLog("已逃逸容器 \(escaped)/\(total)")
        if !errSummary.isEmpty { appendLog("mint 失败 \(errSummary)") }
        appendLog("完成：\(report.candidates.count) 个候选")
        endSession("扫描完成 · \(report.candidates.count) 项")
        archiveCurrentReport()
    }

    private func applyFailure(_ msg: String) {
        errorText = msg
        scanning = false
        endBackgroundWork()
        status = "error"
        appendLog("错误：\(msg)")
        endSession("扫描失败")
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
                    self.beginSession()
                    self.appendLog("导入完成：已标记 \(flagged) 项待锁")
                    self.endSession("导入清单 · \(flagged) 项待锁")
                    self.archiveCurrentReport()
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
            if c.locked && (already.contains(c.path)
                            || !Locker.isSafeToTouch(c.path, bundleId: c.bundleId)
                            || Locker.isWhitelisted(c.path, bundleId: c.bundleId)) {
                pending.candidates[i].locked = false
            }
        }
        let snapshot = pending   // immutable capture for the background closure
        guard snapshot.candidates.contains(where: { $0.locked }) else {
            appendLog("没有新的可锁定目录（均已锁定）")
            return
        }
        locking = true
        beginSession()
        // 清空目录 + chmod 可能涉及几十个目录，放到后台线程避免卡 UI。
        let locker = self.locker
        let mcm = self.mcm
        let group = self.appGroup
        let targets = snapshot.candidates.filter { $0.locked }.map { $0.path }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let handles = Self.mintAccessHandles(mcm: mcm, group: group, targetPaths: targets)
            defer { if let mcm = mcm { for h in handles { mcm.release(handle: h) } } }
            // 没有扩展就拿不到任何容器权限：直接汇报失败原因，不做注定全部失败的空跑。
            if handles.isEmpty {
                DispatchQueue.main.async { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.locking = false
                    self.errorText = "无法获取访问授权（App Group 未配置或 entitlement 缺失），未执行锁定"
                    self.appendLog("错误：无 sandbox 扩展，锁定未执行")
                    self.endSession("锁定失败 · 无访问授权")
                }
                return
            }
            let res = locker.apply(report: snapshot)
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self = self else { return }
                self.lockRecords += res.applied
                self.saveLockRecords()
                self.locking = false
                self.appendLog("锁定成功 \(res.applied.count) · 失败 \(res.failed.count) · 令牌 \(handles.count)")
                if !res.failed.isEmpty {
                    let names = res.failed.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                    self.appendLog("锁定失败：\(names)")
                }
                self.endSession("锁定 \(res.applied.count) 项 · 失败 \(res.failed.count) 项")
            }
        }
    }

    func rollbackLocks() {
        let records = lockRecords
        guard !records.isEmpty, !locking, !scanning else { return }
        locking = true
        beginSession()
        let locker = self.locker
        let mcm = self.mcm
        let group = self.appGroup
        let targets = records.map { $0.path }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let handles = Self.mintAccessHandles(mcm: mcm, group: group, targetPaths: targets)
            defer { if let mcm = mcm { for h in handles { mcm.release(handle: h) } } }
            if handles.isEmpty {
                DispatchQueue.main.async { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.locking = false
                    self.errorText = "无法获取访问授权（App Group 未配置或 entitlement 缺失），未执行回滚"
                    self.appendLog("错误：无 sandbox 扩展，回滚未执行")
                    self.endSession("回滚失败 · 无访问授权")
                }
                return
            }
            let failed = locker.rollback(records)
            let failedSet = Set(failed)
            let okCount = records.count - failed.count
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self = self else { return }
                // 只移除真正恢复成功的记录；失败的留着可重试。
                self.lockRecords.removeAll { !failedSet.contains($0.path) }
                self.saveLockRecords()
                self.locking = false
                self.appendLog("回滚成功 \(okCount) · 失败 \(failed.count)")
                if !failed.isEmpty {
                    let names = failed.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                    self.appendLog("回滚失败：\(names)")
                }
                self.endSession("回滚全部 · 成功 \(okCount) 项 · 失败 \(failed.count) 项")
            }
        }
    }

    /// 单条回滚：只恢复指定记录对应的目录权限。
    func rollbackOne(_ record: LockRecord) {
        guard !locking, !scanning else { return }
        locking = true
        beginSession()
        let target = record
        let locker = self.locker
        let mcm = self.mcm
        let group = self.appGroup
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let handles = Self.mintAccessHandles(mcm: mcm, group: group, targetPaths: [target.path])
            defer { if let mcm = mcm { for h in handles { mcm.release(handle: h) } } }
            if handles.isEmpty {
                DispatchQueue.main.async { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.locking = false
                    self.errorText = "无法获取访问授权（App Group 未配置或 entitlement 缺失），未执行恢复"
                    self.appendLog("错误：无 sandbox 扩展，恢复未执行")
                    self.endSession("恢复失败 · 无访问授权")
                }
                return
            }
            let failed = locker.rollback(target)
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self = self else { return }
                self.locking = false
                if failed.isEmpty {
                    self.lockRecords.removeAll { $0.id == target.id }
                    self.saveLockRecords()
                    self.appendLog("已恢复 \((target.path as NSString).lastPathComponent)")
                    self.endSession("恢复单项 · \((target.path as NSString).lastPathComponent)")
                } else {
                    self.appendLog("错误：恢复失败 \((target.path as NSString).lastPathComponent)")
                    self.endSession("恢复失败 · \((target.path as NSString).lastPathComponent)")
                }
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
