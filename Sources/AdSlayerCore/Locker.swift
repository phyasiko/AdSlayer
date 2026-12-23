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

public final class Locker: @unchecked Sendable {
    public init() {}

    /// `/var/mobile/Containers/Data/Application/<UUID>/...` -> container root
    /// (`/var/mobile/Containers/Data/Application/<UUID>`). Keeps the `/var` form.
    public static func containerRoot(ofPath path: String) -> String? {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("/private/var/") { p.removeFirst("/private".count) }
        while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
        let marker = "/var/mobile/Containers/Data/Application/"
        guard let r = p.range(of: marker) else { return nil }
        let tail = p[r.upperBound...]
        guard let uuid = tail.split(separator: "/").first.map(String.init),
              !uuid.isEmpty, uuid != ".", uuid != ".." else { return nil }
        return String(p[..<r.upperBound]) + uuid
    }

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
        if first == "library" {
            return rel.count >= 3 && rel[1] == "caches" && !rel[2].isEmpty
        }
        if first == "tmp" || first == "t" { return rel.count >= 2 }
        return false
    }

    /// Lock one candidate directory. Returns a LockRecord if applied.
    /// Returns nil when the path is missing, already read-only (nothing to do),
    /// or chmod fails.
    @discardableResult
    public func lock(_ candidate: Candidate, clearContents: Bool = true) -> LockRecord? {
        let path = candidate.path
        guard Self.isSafeToLock(path) else { return nil }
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
            // Step 0 (non-destructive): drop the read-only marker and chmod the dir
            // to 0555. If that chmod fails, nothing has been deleted yet -> return nil.
            let marker = (path as NSString).appendingPathComponent(".adslayer-lock")
            FileManager.default.createFile(atPath: marker,
                                           contents: Data("locked by AdSlayer\n".utf8))
            chmod(marker, 0o444)
            guard chmod(path, 0o555) == 0 else { return nil }

            // Step 1: clear contents if requested. unlink needs the parent dir writable,
            // so temporarily open it, delete the children, then re-lock.
            var cleared = false
            if clearContents {
                _ = chmod(path, 0o755)
                if let kids = try? FileManager.default.contentsOfDirectory(atPath: path) {
                    var removedAll = true
                    for n in kids where n != ".adslayer-lock" {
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
            // Step 2: re-apply 0555 and verify with lstat; restore original mode on failure.
            _ = chmod(path, 0o555)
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
            guard Self.isSafeToLock(r.path) else { failed.append(r.path); continue }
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
