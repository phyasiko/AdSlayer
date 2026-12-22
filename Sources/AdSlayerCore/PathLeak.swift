//
//  PathLeak.swift
//  AdSlayerCore
//
//  Container path enumeration, mirrors forcequitOS/worse_query `pathleak.m`
//  (fsgetpath brute force over inode numbers; needs NO sandbox permission).
//
//  Why this is required on iOS 26:
//    - worse_query can only mint a sandbox extension for app containers
//      (/var/mobile/Containers/Data/Application/*) on iOS 26; minting the
//      parent directory /var/mobile/Containers/Data/Application is rejected
//      (upstream ContentView.swift: "Only works on directories that can get a
//      parent directory extension (AppGroup and System on 27.x)").
//    - A sandboxed app cannot list the parent directory either, so the
//      container UUID list has to come from fsgetpath inode walking.
//
//  Algorithm (same as upstream):
//    1. take the filesystem id of /private/var (statfs);
//    2. for inode = 1...maxInode call fsgetpath(fsid, inode);
//    3. keep entries that are direct children of `dir`;
//    4. maxInode defaults to the inode of a freshly created file in our own
//       temp directory (app installed after the other apps -> its inodes are
//       higher), falling back to 7,500,000 like upstream/Erosion.
//

import Foundation
import Darwin

public enum PathLeak {

    /// Direct children of `dir`, e.g.
    /// `["/var/mobile/Containers/Data/Application/<UUID>", ...]`.
    /// Paths are returned without the `/private` prefix (upstream behaviour).
    ///
    /// - Parameters:
    ///   - isCancelled: polled every 64K inodes so a scan can be aborted.
    ///   - onProgress: called on the scanning thread every 64K inodes and on
    ///     every newly discovered container, with (scanned, limit, foundCount).
    ///     The caller is responsible for hopping to the main thread before
    ///     touching UI state. This exists so a long inode walk is not a silent
    ///     black box — without it the UI sits at 0/0 and looks hung.
    public static func children(of dir: String, maxInode: UInt64? = nil,
                                isCancelled: (() -> Bool)? = nil,
                                onProgress: ((_ scanned: UInt64, _ limit: UInt64, _ found: Int) -> Void)? = nil) -> [String] {
        var canonicalDir = dir
        while canonicalDir.count > 1 && canonicalDir.hasSuffix("/") { canonicalDir.removeLast() }
        if canonicalDir.hasPrefix("/private/var/") {
            canonicalDir.removeFirst("/private".count)
        }
        guard canonicalDir.hasPrefix("/") else { return [] }

        // fsgetpath lives in libsystem_kernel; resolve at runtime so we do not
        // depend on which SDK headers the toolchain exposes.
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)   // RTLD_DEFAULT
        var sym = dlsym(rtldDefault, "fsgetpath")
        if sym == nil, let h = dlopen("/usr/lib/system/libsystem_kernel.dylib", RTLD_NOW | RTLD_LOCAL) {
            sym = dlsym(h, "fsgetpath")
        }
        guard let sym = sym else { return [] }
        // ssize_t fsgetpath(char *buf, size_t buflen, fsid_t *fsid, uint64_t objid);
        typealias FSGetPath = @convention(c) (UnsafeMutablePointer<CChar>, Int, UnsafeRawPointer, UInt64) -> Int
        let getPath = unsafeBitCast(sym, to: FSGetPath.self)

        var sfs = statfs()
        if statfs(canonicalDir, &sfs) != 0 && statfs("/private/var", &sfs) != 0 {
            return []
        }

        // 与官方/Erosion 一致：用自己临时文件的 inode 作上界；失败回退 7,500,000。
        let limit = maxInode ?? baselineInode() ?? 7_500_000
        guard limit > 0 else { return [] }

        let pathMax = 1024   // PATH_MAX on Darwin
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: pathMax)
        defer { buf.deallocate() }

        var found: [String] = []
        var seen = Set<String>()
        var inode: UInt64 = 1
        // 上报节流：inode 步进 + 发现新容器都可达，避免每次都回调刷屏。
        var lastReportInode: UInt64 = 0
        let reportEvery: UInt64 = 65_536
        while inode <= limit {
            let n: Int = withUnsafePointer(to: &sfs.f_fsid) { fsidPtr in
                getPath(buf, pathMax, UnsafeRawPointer(fsidPtr), inode)
            }
            inode &+= 1
            if (inode & 0xFFFF) == 0 {
                if isCancelled?() == true { break }
            }
            guard n > 0 else {
                // 空 inode 也要定期上报，否则读数会长时间停在旧值。
                if inode - lastReportInode >= reportEvery {
                    lastReportInode = inode
                    onProgress?(inode, limit, found.count)
                }
                continue
            }

            var p = String(cString: buf)
            if p.hasPrefix("/private/var/") { p.removeFirst("/private".count) }
            guard p.hasPrefix(canonicalDir) else { continue }
            let rest = p.dropFirst(canonicalDir.count)
            guard rest.hasPrefix("/") else { continue }
            let child = rest.dropFirst()
            guard !child.isEmpty, !child.contains("/") else { continue }

            let full = canonicalDir + "/" + child
            if seen.insert(full).inserted {
                found.append(full)
                // 每发现一个容器立即上报——这是用户最关心的"有进展"信号。
                onProgress?(inode, limit, found.count)
                lastReportInode = inode
            }
        }
        // 收尾上报一次，确保进度条走到终点（即便 limit 正好被跳过）。
        onProgress?(min(inode, limit), limit, found.count)
        return found
    }

    /// Inode of a fresh file in our own temp dir -> upper bound for inode walk.
    private static func baselineInode() -> UInt64? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(".adslayer_baseline_\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8)) else {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: url) }
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_ino > 0 else { return nil }
        return UInt64(st.st_ino)
    }
}
