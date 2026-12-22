//
//  Scanner.swift
//  AdSlayerCore
//
//  Enumerates app data containers (reached through the sandbox-escape engine)
//  and produces Candidate ad-cache locations.
//
//  Performance notes (whole-disk scans are large):
//   * Never open() file contents; metadata only (readdir + lstat fallback).
//   * `readdir` gives d_type, so regular files cost no syscall at all
//     (previously every entry did an lstat).
//   * Depth is bounded (default 4 / deep 6) and entries per container are
//     capped (default 4000 / deep 12000); matching ad dirs are not recursed.
//   * Container identity (bundleId / display name) is resolved ONCE per
//     container instead of once per candidate directory.
//   * Streaming - reports progress and honours cancellation on every step.
//

import Foundation
import Darwin

public struct ScanOptions {
    public var depthLimit: Int = 4
    public var maxEntriesPerContainer: Int = 4000
    public var progress: (_ done: Int, _ total: Int, _ current: String) -> Void
    public var isCancelled: () -> Bool

    public init(depthLimit: Int = 4, maxEntriesPerContainer: Int = 4000,
                progress: @escaping (Int, Int, String) -> Void = { _,_,_ in },
                isCancelled: @escaping () -> Bool = { false }) {
        self.depthLimit = depthLimit
        self.maxEntriesPerContainer = maxEntriesPerContainer
        self.progress = progress
        self.isCancelled = isCancelled
    }
}

public final class Scanner {

    /// Keyword heuristics. Name match alone already flags many third-party ad SDK caches.
    static let strongKeywords: [String] = [
        "ksadsdk", "ksad", "gdt", "gdtad", "tadcache", "tad", "pangle", "csj", "bytedance",
        "splashad", "splash", "bootimage", "launchad", "adcache", "adsdk", "ad_sdk",
        "admob", "unityads", "vungle", "applovin", "inmobi", "mopub", "adcolony",
        "kwad", "tencentad", "tencent_ad", "mediav", "sigmob", "mintegral", "chartboost",
        "googletagmanager", "campaign", "interstitial", "rewarded",
    ]
    static let weakKeywords: [String] = [
        "ad", "ads", "advert", "promo", "promotion", "banner", "sponsor", "popup",
        "market", "recommend",
    ]

    public init() {}

    /// Enumerate candidate directories under each app container.
    /// `containerRoots` is obtained from an escape-capable enumerator; on-device
    /// that's `/private/var/mobile/Containers/Data/Application/*` reached after
    /// consuming the sandbox extension token.
    public func scan(containerRoots: [String], options: ScanOptions) -> [Candidate] {
        var results: [Candidate] = []
        let total = containerRoots.count
        for (i, root) in containerRoots.enumerated() {
            if options.isCancelled() { break }
            options.progress(i, total, (root as NSString).lastPathComponent)
            autoreleasepool {
                enumerateContainer(root: root, options: options, into: &results)
            }
        }
        options.progress(total, total, "done")
        return results.sorted { $0.score > $1.score }
    }

    // MARK: - Traversal

    private struct DirEntryInfo {
        let name: String
        let isDirectory: Bool
    }

    /// One `opendir/readdir` pass. Uses `d_type` to classify entries without
    /// lstat; falls back to lstat only for DT_UNKNOWN / DT_LNK.
    private static func listDirectory(_ path: String) -> [DirEntryInfo]? {
        guard let dir = opendir(path) else { return nil }
        defer { closedir(dir) }
        var out: [DirEntryInfo] = []
        while let ent = readdir(dir) {
            var raw = ent.pointee.d_name
            let rawSize = MemoryLayout.size(ofValue: raw)
            let name: String = withUnsafePointer(to: &raw) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: rawSize) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            // POSIX: DT_UNKNOWN=0, DT_DIR=4, DT_LNK=10
            let dtype = ent.pointee.d_type
            var isDir = false
            if dtype == 4 {
                isDir = true
            } else if dtype == 0 || dtype == 10 {
                var st = stat()
                if lstat(path + "/" + name, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR {
                    isDir = true
                }
            }
            out.append(DirEntryInfo(name: name, isDirectory: isDir))
        }
        return out
    }

    private func enumerateContainer(root: String, options: ScanOptions, into out: inout [Candidate]) {
        // Identity resolved once per container (was re-read per candidate dir).
        let bundleId = Locate.bundleId(forContainer: root)
        let appName = Locate.appName(forContainer: root)

        var count = 0
        var stack: [(path: String, depth: Int)] = [(root, 0)]
        while let item = stack.popLast() {
            if count >= options.maxEntriesPerContainer || options.isCancelled() { return }
            guard let entries = Self.listDirectory(item.path) else { continue }
            for e in entries {
                if count >= options.maxEntriesPerContainer || options.isCancelled() { return }
                count += 1
                guard e.isDirectory else { continue }
                let p = item.path + "/" + e.name
                let (score, reasons) = scoreDirectory(name: e.name, path: p)
                if score >= 40 {
                    let (fc, bytes, samples) = shallowStats(p)
                    out.append(Candidate(
                        path: p, kind: .directory,
                        bundleId: bundleId, appName: appName,
                        score: score, reasons: reasons,
                        fileCount: fc, totalBytes: bytes, sampleNames: samples
                    ))
                    // A strong ad dir: don't recurse it (we'd only harvest noise).
                    continue
                }
                if item.depth < options.depthLimit {
                    stack.append((p, item.depth + 1))
                }
            }
        }
    }

    private func shallowStats(_ dir: String) -> (Int, Int64, [String]) {
        guard let entries = Self.listDirectory(dir) else { return (0, 0, []) }
        var fc = 0; var bytes: Int64 = 0; var samples: [String] = []
        for e in entries.prefix(500) {
            fc += 1
            let p = dir + "/" + e.name
            var st = stat()
            if lstat(p, &st) == 0 { bytes += Int64(st.st_size) }
            if samples.count < 12 { samples.append(e.name) }
        }
        return (fc, bytes, samples)
    }

    private func scoreDirectory(name: String, path: String) -> (Int, [String]) {
        let lname = name.lowercased()
        let rel = path.lowercased()
        var score = 0
        var reasons: [String] = []
        if let k = Self.strongKeywords.first(where: { lname.contains($0) }) {
            score += 70; reasons.append("name contains strong ad keyword '\(k)'")
        }
        if let k = Self.weakKeywords.first(where: { lname == $0 || lname.hasPrefix($0 + "_") || lname.contains("_" + $0) }) {
            score += 35; reasons.append("name matches weak ad keyword '\(k)'")
        }
        // Typical ad caches live under these parents.
        if rel.contains("/library/caches/") || rel.contains("/tmp/") { score += 15; reasons.append("inside Caches/tmp (typical ad SDK cache location)") }
        if rel.contains("/documents/") { score += 5; reasons.append("inside Documents") }
        return (min(100, score), reasons)
    }
}

/// Pluggable identity lookup so Scanner stays testable off-device.
public enum Locate {
    nonisolated(unsafe) public static var bundleIdLookup: (String) -> String? = { Locate.metadataIdentifier(container: $0) }
    nonisolated(unsafe) public static var appNameLookup: (String) -> String? = { Locate.displayName(container: $0) }
    public static func bundleId(forContainer root: String) -> String? { bundleIdLookup(root) }
    public static func appName(forContainer root: String) -> String? { appNameLookup(root) }

    /// Read the bundle identifier from a data container's metadata plist:
    ///   <container>/.com.apple.mobile_container_manager.metadata.plist
    ///   -> MCMMetadataIdentifier (e.g. "com.example.app")
    public static func metadataIdentifier(container: String) -> String? {
        let path = (container as NSString).appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
        guard let dict = NSDictionary(contentsOfFile: path) else { return nil }
        return dict["MCMMetadataIdentifier"] as? String
    }

    /// Display name when the container metadata carries an embedded Info.plist.
    public static func displayName(container: String) -> String? {
        let path = (container as NSString).appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
        guard let dict = NSDictionary(contentsOfFile: path) else { return nil }
        guard let data = dict["MCMMetadataInfoPlist"] as? Data,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let info = plist as? [String: Any] else { return nil }
        return (info["CFBundleDisplayName"] ?? info["CFBundleName"]) as? String
    }
}
