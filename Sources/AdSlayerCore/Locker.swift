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

public final class Locker {
    public init() {}

    /// Lock one candidate directory. Returns a LockRecord if applied.
    /// Returns nil when the path is missing, already read-only (nothing to do),
    /// or chmod fails.
    @discardableResult
    public func lock(_ candidate: Candidate, clearContents: Bool = true) -> LockRecord? {
        let path = candidate.path
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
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
            // 1. optionally clear ad assets (record honestly whether all were removed)
            var cleared = false
            if clearContents {
                if let kids = try? FileManager.default.contentsOfDirectory(atPath: path) {
                    var removedAll = true
                    for n in kids {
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
            // 2. drop the marker BEFORE chmod 0555 (chmod makes the dir read-only,
            //    so a createFile afterwards would fail with EACCES).
            let marker = (path as NSString).appendingPathComponent(".adslayer-lock")
            FileManager.default.createFile(atPath: marker,
                                           contents: Data("locked by AdSlayer\n".utf8))
            chmod(marker, 0o444)
            // 3. chmod dir 0555 -> SDK cannot write/create/unlink ad assets
            guard chmod(path, 0o555) == 0 else { return nil }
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

    /// Restore a single previously locked entry.
    public func rollback(_ record: LockRecord) {
        rollback([record])
    }

    /// Restore a set of previously locked entries using the saved LockRecords.
    public func rollback(_ records: [LockRecord]) {
        for r in records {
            // Restore original permissions first, then remove our marker file.
            // Contents that were cleared can't be undeleted here.
            chmod(r.path, mode_t(r.originalMode))
            let marker = (r.path as NSString).appendingPathComponent(".adslayer-lock")
            try? FileManager.default.removeItem(atPath: marker)
        }
    }

    /// Verify a path is currently read-only (matching the lock).
    public func isLocked(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & 0o777) == 0o555 || (st.st_mode & 0o777) == 0o444
    }
}
