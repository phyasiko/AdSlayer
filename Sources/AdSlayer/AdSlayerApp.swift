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
/// 0.2.8：`text` 改为可变，用于底部「实时进度行」原位刷新（同一个 id 改文案，不追加刷屏）。
struct LogEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let time: Date
    var text: String

    init(id: UUID = UUID(), time: Date = Date(), text: String) {
        self.id = id
        self.time = time
        self.text = text
    }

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
        return (1...50).contains(v) ? v : 3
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
    /// 0.2.8：启动后本地加载阶段（启动外壳只显示一行“正在加载本地数据…”而不是把空日志窗晾着）。
    @Published var booting = true
    /// 0.2.8：抬头第二行由启动自检决定，初始「当前环境检测中……」，预检通过才显示已就绪。
    @Published var runtimeState: String = RuntimeState.probing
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
    /// 0.2.8：用户点「开始扫描」后中止迟到的启动预检日志，避免混进扫描日志。
    nonisolated(unsafe) private var probeAborted = false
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
        // 0.2.8：启动时不要把磁盘读同步压在首帧上（30 个日志文件解析 + 最多 50 份历史清单
        // JSON 解码都放后台），也不再空着日志窗等——booting 让启动外壳在加载期间显示
        // 一行「正在加载本地数据…」，完成后设回 false，UI 才切到正常扫描页。
        diskQueue.async { [weak self] in
            let sessions = LogArchive.loadSessions()
            let history = ScanArchive.loadItems()
            let latest = ScanArchive.latestReport()
            let lockRecords = Self.loadLockRecords()
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self = self else { return }
                if self.sessions.isEmpty { self.sessions = sessions }
                if self.reportHistory.isEmpty { self.reportHistory = history }
                if self.report == nil { self.report = latest }
                if self.lockRecords.isEmpty { self.lockRecords = lockRecords }
                self.booting = false
                // 0.2.8：本地数据加载完立刻开始一次轻量环境自检（不深入扫描），
                // 结果逐行写进日志窗，完成后第二行才变成「当前环境已就绪……」。
                self.runBootProbe()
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
        setProbeAborted(true)
        scanning = true
        status = "scanning…"
        errorText = nil
        beginBackgroundWork()
        logs.removeAll()
        beginSession()
        progress = (0, 0, "")
        lastProgressLogAt = .distantPast
        lastProgressLoggedDone = -1
        let group = appGroup
        let deviceName = UIDevice.current.name
        let systemVersion = UIDevice.current.systemVersion
        appendLog("[init] \(depth.title) · \(depth.depthLimit)L/\(depth.maxEntriesPerContainer)E")
        // 机型 / 系统版本只在日志窗抬头出现一次（LogEnvironment.deviceLine），
        // 扫描日志里不再重复打印；deviceName / systemVersion 仍用于报告元数据。
        appendLog("[env] \(group)")
        appendLog("[auth] class-7 · 扩展消费中")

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
                    self.postLog("[auth] 父目录令牌 · \(full.count) 容器")
                } else {
                    self.postLog("[auth] 父目录 \(parentHandle) · 逐容器")
                    mcm.release(handle: parentHandle)
                }
            } else {
                self.postLog("[auth] 父目录 \(parentHandle) · 回退")
            }

            // ② 父目录列表拿不到时，用 fsgetpath 反查容器路径（与官方 pathleak 同算法）。
            if full.isEmpty {
                self.postLog("[leak] fsgetpath · 反查容器")
                self.postStatus("正在定位容器（可能需要几十秒）…")
                // 高频 inode / 容器读数只刷新进度行（原位更新），不写入日志：
                // 日志区只保留阶段里程碑，避免 300+ 条 "找到第 N 个容器" 疯狂刷屏。
                full = PathLeak.children(
                    of: base,
                    isCancelled: { [weak self] in self?.isCancelled() ?? true },
                    onProgress: { [weak self] scanned, limit, found in
                        guard let self = self else { return }
                        // Int(clamping:) 防止 inode 超过 Int.max 时进度换算 trap（闪退）。
                        self.postProgress(Int(clamping: min(scanned, limit)), Int(clamping: limit),
                                          "[leak] 定位 · 已找到 \(found) 个")
                    }
                )
                self.postLog("[leak] 定位完成 · \(full.count) 容器")
            }

            self.postLog("[leak] 容器大类 \(full.count)")
            if !full.isEmpty { self.postEnvironment(RuntimeState.ready) }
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
            self.postLog("[scan] \(containers.count) 容器 · 并发 4")
            self.postStatus("扫描 \(containers.count) 个容器…")
            self.postProgress(0, containers.count, "")

            let scanner = Scanner()
            // 应用身份：先解析 LaunchServices CSStore（InternalDaemon 的 csstore，经 worse_query 扩展读取），
            // 把 容器 UUID -> bundle id / 应用名 的映射交给扫描器；失败时扫描器内部回退 xattr / metadata plist。
            // 注意：csstore 可能被系统锁住不可读，设 6 秒时间上限，避免长卡顿拖慢扫描。
            //
            // Locate.mintAccess：给回退链（xattr / metadata plist / Preferences 文件名）临时拿到容器访问令牌用，
            // 这样 CSStore 未命中时，未授权容器里的身份信息也能读出来（令牌当场释放）。
            // 用 install/clear 令牌成对管理：旧扫描迟到的清理不会误删新扫描刚装的钩子。
            let mintToken = Locate.installMintAccess { [weak mcm] path in
                guard let mcm = mcm else { return nil }
                let h = mcm.mint(groupId: group, targetPath: path)
                guard h >= 0 else { return nil }
                return { mcm.release(handle: h) }
            }
            defer { Locate.clearMintAccess(mintToken) }   // deferred flag lives until this closure returns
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
                self.postLog("[scan] 身份映射 · 逐容器回退")
            } else {
                self.postLog("[scan] 身份映射 · \(identity.displayNames.count) 应用名")
            }
            self.postLog("[scan] 载入容器 \(containers.count)")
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
                let short = String(name.prefix(8))
                flight.wait()
                allDone.enter()
                scanQueue.async {
                    let found = scanner.scan(containerRoots: [container], options: opts, identity: identity)
                    if releaseAfter { mcm.release(handle: handle) }
                    box.add(found)
                    let done = box.markCompleted()
                    self.postProgress(done, containers.count, short)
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
                        if i == 0 { self.postLog("[auth] 首容器 mint · \(h)") }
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

    // MARK: - Boot probe (0.2.8)

    /// 0.2.8：打开 App 就做一次**轻量环境自检**，不深入扫描（不枚举任何容器内的文件）：
    /// ① `MCM` 内核接口 / 漏洞符号是否可用；
    /// ② class-7 容器查询能否签发沙盒扩展令牌；
    /// ③ `PathLeak` 以有限 inode 上界做一次概览，得到「容器大类」数量与最后定位到的容器短码。
    /// 结果以 `[tag]` 审计日志逐行写进日志窗；自检通过才把抬头第二行从
    ///「当前环境检测中……」切到「当前环境已就绪……」。
    private func runBootProbe() {
        // 用户已在磁盘加载完成前点了开始扫描：不要重置中止标志、也不要再发预检日志。
        guard !scanning else { return }
        let group = appGroup
        let base = "/private/var/mobile/Containers/Data/Application"
        setProbeAborted(false)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            guard let mcm = self.mcm else {
                self.postProbeLog("[fail] worse_query 符号不可用")
                self.postProbeState(RuntimeState.notInjected)
                return
            }
            self.postProbeLog("[boot] 内核接口 · worse_query")
            let handle = mcm.mint(groupId: group, targetPath: base)
            if handle >= 0 { mcm.release(handle: handle) }
            mcm.release()
            self.postProbeLog(handle >= 0 ? "[auth] 父目录令牌 · 已签发"
                                          : "[auth] 逐容器授权 · 可用")
            if self.isProbeAborted() { return }

            // 概览只用有限上界，绝不跑完整 pathleak（完整遍历留给 startScan）。
            let found = PathLeak.children(
                of: base, maxInode: 240_000,
                isCancelled: { [weak self] in self?.isProbeAborted() ?? true }
            )
            if self.isProbeAborted() { return }
            let short = found.last.map { String(($0 as NSString).lastPathComponent.prefix(8)) } ?? "—"
            self.postProbeLog("[leak] 定位 \(short) · 概览 \(found.count)")
            if found.isEmpty {
                self.postProbeLog("[ok] 环境自检完成 · 待深入检查")
            } else {
                self.postProbeLog("[ok] 容器大类 \(found.count) · 待深入检查")
            }
            self.postProbeState(RuntimeState.ready)
        }
    }

    nonisolated private func setProbeAborted(_ value: Bool) {
        cancelLock.lock()
        probeAborted = value
        cancelLock.unlock()
    }

    nonisolated private func isProbeAborted() -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return probeAborted
    }

    /// 启动预检日志：只在未进入扫描、且预检未被中止时落到日志窗。
    nonisolated private func postProbeLog(_ line: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            guard let self = self, !self.scanning, !self.isProbeAborted() else { return }
            self.appendLog(line)
        }
    }

    /// 自检结论回写抬头第二行（不经过扫描态 guard）。
    nonisolated private func postProbeState(_ state: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            guard let self = self, !self.scanning, !self.isProbeAborted() else { return }
            if self.runtimeState != state { self.runtimeState = state }
        }
    }

    // MARK: - main-thread hops

    nonisolated private func postLog(_ line: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            self?.applyLog(line)
        }
    }

    nonisolated private func postEnvironment(_ state: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            guard let self = self, self.scanning else { return }
            if self.runtimeState != state { self.runtimeState = state }
        }
    }

    nonisolated private func postProgress(_ done: Int, _ total: Int, _ current: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            self?.applyProgress(done, total, current)
        }
    }

    /// 0.2.8：进度不再画在按钮上，也不再原位刷新一条固定进度行；改为在日志窗里
    /// 逐行往下追加「检测到哪里」的短日志（0.12s 节流、同一 done 只写一行），
    /// 让日志像终端一样持续滚动；日志窗底部哨兵保证最新一行始终可见。
    /// 扫描结束后才到的迟到进度（worker 与 finish 都在主队列排队）直接丢弃。
    private func applyProgress(_ done: Int, _ total: Int, _ current: String) {
        guard scanning else { return }
        let p = progress
        if p.done != done || p.total != total || p.current != current {
            progress = (done, total, current)
        }
        guard done != lastProgressLoggedDone else { return }
        let now = Date()
        let finishedStep = total > 0 && done >= total
        if now.timeIntervalSince(lastProgressLogAt) >= 0.12 || finishedStep {
            lastProgressLogAt = now
            lastProgressLoggedDone = done
            appendLog(Self.progressLogText(done: done, total: total, current: current))
        }
    }

    nonisolated private func postStatus(_ text: String) {
        DispatchQueue.main.async { @MainActor [weak self] in
            guard let self = self, self.scanning else { return }
            if self.status != text { self.status = text }
        }
    }

    /// MainActor-isolated: only runs via DispatchQueue.main.async.
    private func applyLog(_ line: String) {
        appendLog(line)
    }

    private var sessionStartedAt: Date?
    private var sessionEntries: [LogEntry] = []

    /// 0.2.8：进度日志节流（0.12s），避免一个 runloop 内刷出几十行；
    /// lastProgressLoggedDone 保证同一个已完成数只写一行短日志。
    private var lastProgressLogAt = Date.distantPast
    private var lastProgressLoggedDone = -1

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
    /// 0.2.8：进度也是普通日志，逐行往下追加，由日志窗底部哨兵自动跟随滚动。
    func appendLog(_ line: String) {
        let entry = LogEntry(time: Date(), text: line)
        logs.append(entry)
        if logs.count > 300 { logs.removeFirst(logs.count - 300) }
        if sessionStartedAt != nil { sessionEntries.append(entry) }
    }

    /// 0.2.8：进度日志统一 `[tag]` 审计格式且必须短（≤ 32 字），单行不被右缘裁掉。
    /// 定位阶段 `[leak] 定位 · 已找到 N 个`，扫描阶段 `[scan] N/M · 容器短码`。
    nonisolated static func progressLogText(done: Int, total: Int, current: String) -> String {
        let c = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if c.hasPrefix("[leak]") { return c }
        if total > 0 && done >= total { return "[done] 检测完成 \(total)/\(total)" }
        if total > 0 {
            return c.isEmpty ? "[scan] \(done)/\(total)" : "[scan] \(done)/\(total) · \(c)"
        }
        return c.isEmpty ? "[scan] 准备中…" : c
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
                self.appendLog("[ok] 已恢复清单 \(item.fileName)")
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
        guard scanning else { return }   // 防止重复收尾（取消 + 失败竞态）
        if !partial.candidates.isEmpty {
            report = partial
        }
        scanning = false
        endBackgroundWork()
        let kept = partial.candidates.count
        status = kept > 0 ? "cancelled: kept \(kept) candidates" : "cancelled"
        runtimeState = RuntimeState.ready
        appendLog("[ok] 已取消 · 保留 \(kept) 项")
        appendLog("[ok] 已取消（用户）")
        endSession("扫描已取消 · 保留 \(kept) 项")
        archiveCurrentReport()
    }

    private func applyFinished(_ report: ScanReport, escaped: Int, total: Int, errSummary: String) {
        guard scanning else { return }   // 只允许一次收尾（避免重复存档/重复日志）
        self.report = report
        scanning = false
        endBackgroundWork()
        status = "done: \(report.candidates.count) candidates"
        runtimeState = RuntimeState.ready
        appendLog("[done] \(report.candidates.count) 候选 · \(total)/\(total)")
        appendLog("[done] 已逃逸 \(escaped)/\(total)")
        if !errSummary.isEmpty { appendLog("[err] mint 失败 \(String(errSummary.prefix(20)))") }
        appendLog("[done] \(report.candidates.count) 个候选")
        endSession("扫描完成 · \(report.candidates.count) 项")
        archiveCurrentReport()
    }

    private func applyFailure(_ msg: String) {
        guard scanning else { return }
        errorText = msg
        scanning = false
        endBackgroundWork()
        status = "error"
        runtimeState = RuntimeState.notInjected
        appendLog("[fail] \(msg)")
        appendLog("[err] \(msg)")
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
                    self.appendLog("[ok] 导入完成 · \(flagged) 项待锁")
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
            appendLog("[ok] 无可锁定目录")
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
                    self.appendLog("[err] 无扩展 · 锁定未执行")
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
                self.appendLog("[ok] 锁定 \(res.applied.count) · 失败 \(res.failed.count)")
                if !res.failed.isEmpty {
                    let names = res.failed.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                    self.appendLog("[err] 锁定失败 \(names)")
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
                    self.appendLog("[err] 无扩展 · 回滚未执行")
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
                self.appendLog("[ok] 回滚 \(okCount) · 失败 \(failed.count)")
                if !failed.isEmpty {
                    let names = failed.prefix(3).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                    self.appendLog("[err] 回滚失败 \(names)")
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
                    self.appendLog("[err] 无扩展 · 恢复未执行")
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
                    self.appendLog("[ok] 已恢复 \((target.path as NSString).lastPathComponent)")
                    self.endSession("恢复单项 · \((target.path as NSString).lastPathComponent)")
                } else {
                    self.appendLog("[err] 恢复失败 \((target.path as NSString).lastPathComponent)")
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
