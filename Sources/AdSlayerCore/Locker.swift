//
//  Locker.swift
//  AdSlayerCore
//
//  Applies "lock ad cache" to a directory:
//    1. (optional) clear existing ad assets
//    2. chmod 0555 on the directory, 0444 on files inside
//    3. drop a read-only `.adslayer-lock` marker so an SDK that re-creates the
//       directory can be detected later
//  Every mutation is preceded by a LockRecord so Rollback can restore original
//  permissions (and whether the entry existed at all).
//
//  What file permissions CAN and CANNOT do:
//    * On a directory, 0555 blocks write/create/unlink by the owning app ->
//      an SDK cannot write new ad assets -> splash ads can't display.
//    * Locking a single file (0444) is weak: SDKs regenerate the file next launch.
//      So we default to directory-level locking.
//    * Pure network-fetched ads that are rendered straight from memory are NOT
//      stoppable by permissions; that is an inherent limit (Erosion has it too).
//

import Foundation

public struct LockError: Error, CustomStringConvertible {
    public let path: String
    public let code: Int32
    public var description: String { "chmod failed at \(path): errno \(code)" }
}

/// Persistent whitelist (App / AppGroup / exact path), ported in spirit from
/// Erosion-CN `AdWhitelistStore`: batch locking must skip whitelisted apps,
/// and a curated crash-prone app (什么值得买) is pre-seeded so the default
/// "lock all" never bricks it.
public final class WhitelistStore: @unchecked Sendable {
    public enum Kind: String, Codable, Sendable { case bundleID, exactPath }

    public struct Rule: Codable, Identifiable, Hashable, Sendable {
        public var id: String { "\(kind.rawValue):\(target.lowercased())" }
        public let kind: Kind
        public let target: String
        public let note: String
        public let addedAt: Date

        public init(kind: Kind, target: String, note: String = "", addedAt: Date = Date()) {
            self.kind = kind; self.target = target; self.note = note; self.addedAt = addedAt
        }
    }

    public static let shared = WhitelistStore()
    private static let defaultsKey = "adslayer.whitelistRules.v1"
    private static let seededKey = "adslayer.whitelistSeeded.v1"
    private let lock = NSLock()
    private var rules: [Rule]

    private init() {
        var loaded: [Rule] = []
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([Rule].self, from: data) {
            loaded = decoded
        }
        if !UserDefaults.standard.bool(forKey: Self.seededKey) {
            UserDefaults.standard.set(true, forKey: Self.seededKey)
            if !loaded.contains(where: { $0.kind == .bundleID && $0.target.caseInsensitiveCompare("com.smzdm.client.ios") == .orderedSame }) {
                loaded.append(Rule(kind: .bundleID, target: "com.smzdm.client.ios",
                                   note: "已知锁死开屏目录会触发启动闪退 / Known splash lock crash"))
                if let data = try? JSONEncoder().encode(loaded) {
                    UserDefaults.standard.set(data, forKey: Self.defaultsKey)
                }
            }
        }
        self.rules = loaded
    }

    public func snapshot() -> [Rule] {
        lock.lock(); defer { lock.unlock() }; return rules
    }

    public func isContainerWhitelisted(id: String, isAppGroup: Bool) -> Bool {
        let idLower = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !idLower.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        return rules.contains { rule in
            guard rule.kind == .bundleID else { return false }
            let r = rule.target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !r.isEmpty else { return false }
            if r == idLower { return true }
            if isAppGroup && (idLower == "group." + r || idLower.hasPrefix("group." + r + ".")) { return true }
            return false
        }
    }

    public func isPathWhitelisted(_ rawPath: String) -> Bool {
        let canon = Self.canonical(rawPath)
        guard !canon.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        return rules.contains { rule in
            guard rule.kind == .exactPath else { return false }
            let ruleCanon = Self.canonical(rule.target)
            return canon == ruleCanon || canon.hasPrefix(ruleCanon + "/")
        }
    }

    @discardableResult
    public func addBundleRule(_ rawID: String, note: String = "") -> Rule? {
        let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !id.contains("/"), id.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        let rule = Rule(kind: .bundleID, target: id, note: note.trimmingCharacters(in: .whitespacesAndNewlines))
        lock.lock()
        if let i = rules.firstIndex(where: { $0.id == rule.id }) { rules[i] = rule } else { rules.insert(rule, at: 0) }
        persistLocked()
        lock.unlock()
        return rule
    }

    @discardableResult
    public func addPathRule(_ rawPath: String, note: String = "") -> Rule? {
        let canon = Self.canonical(rawPath)
        guard !canon.isEmpty, Locker.containerRoot(ofPath: canon) != nil else { return nil }
        let rule = Rule(kind: .exactPath, target: canon, note: note.trimmingCharacters(in: .whitespacesAndNewlines))
        lock.lock()
        if let i = rules.firstIndex(where: { $0.id == rule.id }) { rules[i] = rule } else { rules.insert(rule, at: 0) }
        persistLocked()
        lock.unlock()
        return rule
    }

    public func remove(id: String) {
        lock.lock()
        let before = rules.count
        rules.removeAll { $0.id == id }
        if rules.count != before { persistLocked() }
        lock.unlock()
    }

    public func removeMatchingContainer(id: String, isAppGroup: Bool) {
        let idLower = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !idLower.isEmpty else { return }
        lock.lock()
        let before = rules.count
        rules.removeAll { rule in
            guard rule.kind == .bundleID else { return false }
            let r = rule.target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if r == idLower { return true }
            if isAppGroup && (idLower == "group." + r || idLower.hasPrefix("group." + r + ".")) { return true }
            return false
        }
        if rules.count != before { persistLocked() }
        lock.unlock()
    }

    public func removeExactPath(_ rawPath: String) {
        let canon = Self.canonical(rawPath)
        lock.lock()
        let before = rules.count
        rules.removeAll { rule in
            guard rule.kind == .exactPath else { return false }
            let rc = Self.canonical(rule.target)
            return canon == rc || canon.hasPrefix(rc + "/")
        }
        if rules.count != before { persistLocked() }
        lock.unlock()
    }

    private func persistLocked() {
        if let data = try? JSONEncoder().encode(rules) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    static func canonical(_ raw: String) -> String {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("/private/var/") { p.removeFirst("/private".count) }
        while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
        if p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }
}

public final class Locker: @unchecked Sendable {
    public init() {}

    /// `/var/mobile/Containers/Data/Application/<UUID>/...` -> container root
    /// (`/var/mobile/Containers/Data/Application/<UUID>`). Keeps the `/var` form.
    public static func containerRoot(ofPath path: String) -> String? {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("/private/var/") { p.removeFirst("/private".count) }
        while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
        for marker in ["/var/mobile/Containers/Data/Application/",
                       "/var/mobile/Containers/Shared/AppGroup/"] {
            guard let r = p.range(of: marker) else { continue }
            let tail = p[r.upperBound...]
            guard let uuid = tail.split(separator: "/").first.map(String.init),
                  !uuid.isEmpty, uuid != ".", uuid != ".." else { return nil }
            return String(p[..<r.upperBound]) + uuid
        }
        return nil
    }

    /// Folder names that must never be locked / cleared even if a heuristic
    /// flags them as ad-related. Mirrors Erosion-CN's neverTouch list plus
    /// Apple runtime cache names that are not ads (SplashBoard, WebKit ...).
    public static let protectedDirectoryNames: Set<String> = [
        "splashboard", "webkit", "fscacheddata", "com.apple.nsurlsessiond",
        "cookies", "httpstorages", "preferences", "saved application state",
        "cloudkit", "snapshots", "flutter_assets", "shaders", "shadercache",
        "metadata", "payload", "avatars", "database", "databases",
        "documents", "downloads", "download", "uploads", "upload",
        "application support", "system", "bundle",
    ]

    /// Only app data containers under /var/mobile/Containers/Data/Application/<UUID>/ may be
    /// touched, only inside Library/Caches or tmp, and never the container root itself.
    /// Also rejects any "." / ".." component anywhere in the path.
    public static func isSafeToLock(_ path: String) -> Bool {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("/private/var/") { p.removeFirst("/private".count) }
        while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
        if p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        if !p.hasPrefix("/var/mobile/Containers/Data/Application/") { return false }
        let comps = p.split(separator: "/").map(String.init)
        if comps.contains("..") || comps.contains(".") { return false }
        guard comps.count >= 8 else { return false }
        let uuid = comps[5]
        if uuid.isEmpty || uuid.contains("..") { return false }
        let rel = comps.dropFirst(6).map { $0.lowercased() }
        guard let first = rel.first else { return false }
        let targetParts: [String]
        if first == "library" {
            guard rel.count >= 3, rel[1] == "caches", !rel[2].isEmpty else { return false }
            targetParts = Array(rel.dropFirst(2))
        } else if first == "tmp" || first == "t" {
            guard rel.count >= 2 else { return false }
            targetParts = Array(rel.dropFirst(1))
        } else {
            return false
        }
        for part in targetParts where part.isEmpty || part.hasPrefix(".com.apple.") {
            return false
        }
        // 受保护目录：即使被关键词误判也绝不锁定/清空。
        if targetParts.contains(where: { protectedDirectoryNames.contains($0) }) { return false }
        return true
    }

    /// 白名单检查（App / AppGroup / 精确路径）：批量锁定时必须跳过。
    public static func isWhitelisted(_ path: String, bundleId: String? = nil) -> Bool {
        let store = WhitelistStore.shared
        if store.isPathWhitelisted(path) { return true }
        if let bid = bundleId, !bid.isEmpty {
            if store.isContainerWhitelisted(id: bid, isAppGroup: false) { return true }
        }
        // 路径本身带 AppGroup 容器时按 group.<...> 处理（白名单里常见 group.xxx 形式）
        if let r = path.range(of: "/var/mobile/Containers/Shared/AppGroup/") {
            let tail = path[r.upperBound...]
            if let uuid = tail.split(separator: "/").first.map(String.init) {
                if store.isContainerWhitelisted(id: uuid, isAppGroup: true) { return true }
            }
        }
        return false
    }

    /// App Group 容器路径的安全边界（可锁定 Library/Caches 或 tmp 下子项，
    /// 但不能是容器根，也不能碰系统 Shared/SystemGroup、Bundle、InternalDaemon、PluginKitPlugin）。
    public static func isSafeAppGroupPath(_ path: String) -> Bool {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("/private/var/") { p.removeFirst("/private".count) }
        while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
        if p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        let marker = "/var/mobile/Containers/Shared/AppGroup/"
        guard let r = p.range(of: marker) else { return false }
        let tail = p[r.upperBound...]
        let comps = tail.split(separator: "/").map(String.init)
        guard comps.count >= 3 else { return false }   // <UUID>/<sub>/...
        if comps.contains("..") || comps.contains(".") { return false }
        let uuid = comps[0]
        guard UUID(uuidString: uuid) != nil else { return false }
        let rel = comps.dropFirst().map { $0.lowercased() }
        guard let first = rel.first else { return false }
        let targetParts: [String]
        if first == "library" {
            guard rel.count >= 3, rel[1] == "caches" else { return false }
            targetParts = Array(rel.dropFirst(2))
        } else if first == "tmp" || first == "t" {
            guard rel.count >= 2 else { return false }
            targetParts = Array(rel.dropFirst(1))
        } else {
            return false
        }
        for part in targetParts {
            if part.isEmpty || part.hasPrefix(".com.apple.") { return false }
        }
        if targetParts.contains(where: { protectedDirectoryNames.contains($0) }) { return false }
        return true
    }

    /// 明确禁止的系统容器前缀（对齐 Erosion-CN 的安全黑名单）。
    public static let forbiddenSystemPrefixes: [String] = [
        "/var/containers/Shared/SystemGroup", "/var/containers/Bundle",
        "/var/mobile/Containers/Data/InternalDaemon", "/var/mobile/Containers/Data/PluginKitPlugin",
        "/var/containers/Data/System", "/System", "/usr", "/bin", "/sbin", "/Library", "/etc",
    ]

    public static func isForbiddenSystemPath(_ path: String) -> Bool {
        let p = WhitelistStore.canonical(path)
        return forbiddenSystemPrefixes.contains { p == $0 || p.hasPrefix($0 + "/") }
    }

    public static func shouldIgnoreContainerID(_ id: String, isAppGroup: Bool) -> Bool {
        let lower = id.lowercased()
        let protected: Set<String> = ["com.jbdotparty.erosion", "com.apple.posterboard",
                                      "com.apple.springboard", "com.apple.preferences", "com.apple.mobilephone"]
        if protected.contains(lower) { return true }
        if isAppGroup {
            let ignored = ["group.com.apple.", "systemgroup.", "group.com.jbdotparty.", "group.com.nssurge.",
                           "group.com.liguangming.", "group.com.luo.", "group.com.loon", "group.ws.stash."]
            return ignored.contains { lower.hasPrefix($0) }
        }
        return lower.hasPrefix("com.apple.")
    }

    /// 统一入口：是否允许锁定该路径（数据容器 + AppGroup 容器，排除系统前缀与白名单）。
    public static func isSafeToTouch(_ path: String, bundleId: String? = nil) -> Bool {
        if isForbiddenSystemPath(path) { return false }
        if isWhitelisted(path, bundleId: bundleId) { return false }
        return isSafeToLock(path) || isSafeAppGroupPath(path)
    }

    /// Lock one candidate directory. Returns a LockRecord if applied.
    /// Returns nil when the path is missing, already read-only (nothing to do),
    /// or chmod fails.
    @discardableResult
    public func lock(_ candidate: Candidate, clearContents: Bool = true) -> LockRecord? {
        let path = candidate.path
        guard !Self.isForbiddenSystemPath(path) else { return nil }
        guard !Self.isWhitelisted(path, bundleId: candidate.bundleId) else { return nil }
        guard Self.isSafeToLock(path) || Self.isSafeAppGroupPath(path) else { return nil }
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        if (st.st_mode & S_IFMT) == S_IFLNK { return nil }
        // Already locked / read-only: skipping prevents overwriting the saved
        // original mode with 0555 (which would make rollback a no-op).
        if (st.st_mode & 0o222) == 0 { return nil }
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR

        let record = LockRecord(
            path: path,
            originalMode: UInt16(st.st_mode & 0o7777),
            originalOwner: "\(st.st_uid):\(st.st_gid)",
            existedBefore: true,
            fileCount: candidate.fileCount,
            cleared: false
        )

        if isDir {
            // 对齐 Erosion-CN 的顺序：先放开目录权限 → 清空内容 → 写 0 字节 0444 哨兵
            // （O_CREAT|O_TRUNC|O_WRONLY|O_NOFOLLOW）→ chmod 0555 → lstat 校验；任何一步
            // 失败都恢复原权限并返回 nil，避免「目录没锁却把内容清空了」。
            guard chmod(path, 0o755) == 0 else { return nil }
            var cleared = false
            if clearContents {
                if let kids = try? FileManager.default.contentsOfDirectory(atPath: path) {
                    var removedAll = true
                    for n in kids where n != ".adslayer-lock" && n != ".erosion_adlock" {
                        let child = (path as NSString).appendingPathComponent(n)
                        do {
                            try FileManager.default.removeItem(atPath: child)
                        } catch {
                            removedAll = false
                        }
                    }
                    cleared = removedAll
                }
            }
            let marker = (path as NSString).appendingPathComponent(".adslayer-lock")
            let fd = open(marker, O_CREAT | O_TRUNC | O_WRONLY | O_NOFOLLOW, mode_t(0o644))
            if fd >= 0 { close(fd) }
            _ = chmod(marker, 0o444)
            guard chmod(path, 0o555) == 0 else {
                _ = chmod(path, mode_t(record.originalMode))
                return nil
            }
            var check = stat()
            if lstat(path, &check) != 0 || (check.st_mode & 0o777) != 0o555 {
                _ = chmod(path, mode_t(record.originalMode))
                return nil
            }
            var r = record; r.cleared = cleared
            return r
        } else {
            // single file: lock read-only (weak; kept for completeness)
            guard chmod(path, 0o444) == 0 else { return nil }
            return record
        }
    }

    /// Lock all candidates flagged `locked == true` in an (imported) report.
    @discardableResult
    public func apply(report: ScanReport) -> (applied: [LockRecord], failed: [String]) {
        var applied: [LockRecord] = []
        var failed: [String] = []
        var seen = Set<String>()
        for c in report.candidates where c.locked {
            if !seen.insert(c.path).inserted { continue }
            if let r = lock(c) { applied.append(r) } else { failed.append(c.path) }
        }
        return (applied, failed)
    }

    /// Restore a single previously locked entry. Returns paths that could not
    /// be restored (empty array = fully restored).
    @discardableResult
    public func rollback(_ record: LockRecord) -> [String] {
        return rollback([record])
    }

    /// Restore a set of previously locked entries using the saved LockRecords.
    /// 返回无法恢复的路径（chmod 失败 / 路径不安全）；为空表示全部成功。
    /// 没有沙盒扩展权限时 chmod 会失败——绝不能当成功，调用方需保留失败记录。
    @discardableResult
    public func rollback(_ records: [LockRecord]) -> [String] {
        var failed: [String] = []
        for r in records {
            guard Self.isSafeToLock(r.path) || Self.isSafeAppGroupPath(r.path) else { failed.append(r.path); continue }
            // Restore original permissions first, then remove our marker file.
            // Contents that were cleared can't be undeleted here.
            guard chmod(r.path, mode_t(r.originalMode)) == 0 else { failed.append(r.path); continue }
            let marker = (r.path as NSString).appendingPathComponent(".adslayer-lock")
            try? FileManager.default.removeItem(atPath: marker)
        }
        return failed
    }

    /// Verify a path is currently read-only (matching the lock).
    public func isLocked(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & 0o777) == 0o555 || (st.st_mode & 0o777) == 0o444
    }
}
