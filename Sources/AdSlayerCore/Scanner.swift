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

public struct ScanOptions: Sendable {
    public var depthLimit: Int = 4
    public var maxEntriesPerContainer: Int = 4000
    public var progress: (@Sendable (Int, Int, String) -> Void)
    public var isCancelled: (@Sendable () -> Bool)

    public init(depthLimit: Int = 4, maxEntriesPerContainer: Int = 4000,
                progress: @escaping @Sendable (Int, Int, String) -> Void = { _,_,_ in },
                isCancelled: @escaping @Sendable () -> Bool = { false }) {
        self.depthLimit = depthLimit
        self.maxEntriesPerContainer = maxEntriesPerContainer
        self.progress = progress
        self.isCancelled = isCancelled
    }
}

public final class Scanner: @unchecked Sendable {

    /// Keyword heuristics. Name match alone already flags many third-party ad SDK caches.
    /// 强特征：足够独特、按「分词/边界」匹配不会误伤普通目录。
    /// 注意不要放 "tad" 这种短串——它会被 "metadata" 命中。
    static let strongKeywords: [String] = [
        "ksadsdk", "ksad", "gdt", "gdtad", "tadcache", "pangle", "csj", "bytedance",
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

    /// 把目录名按常见分隔符（- _ . 空格 大小写切换）切成小写 token。
    /// 例：KSAdSDK -> ["ks","ad","sdk","ksadsdk"], Metadata -> ["metadata"]。
    static func tokens(of name: String) -> Set<String> {
        var out: Set<String> = []
        out.insert(name.lowercased())
        // 驼峰切分：每个大写字母开新词；连续大写（如 SDK）整体算一个词。
        var words: [String] = []
        var cur = ""
        let chars = Array(name)
        for (i, ch) in chars.enumerated() {
            if ch.isUppercase {
                let prevLower = i > 0 && chars[i - 1].isLowercase
                let nextLower = i + 1 < chars.count && chars[i + 1].isLowercase
                if !cur.isEmpty && (prevLower || nextLower) {
                    words.append(cur); cur = String(ch)
                } else {
                    cur.append(ch)
                }
            } else if !ch.isLetter && !ch.isNumber {
                if !cur.isEmpty { words.append(cur); cur = "" }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { words.append(cur) }
        for w in words {
            let lw = w.lowercased()
            out.insert(lw)
            out.insert(String(lw.prefix(3)))
        }
        return out
    }

    private func scoreDirectory(name: String, path: String) -> (Int, [String]) {
        let rel = path.lowercased()
        let toks = Self.tokens(of: name)
        var score = 0
        var reasons: [String] = []
        // 强特征要求「整个 token 包含该关键词」或「关键词正好是 token」，
        // 避免 "tad" 命中 "Metadata" 这类子串误报。
        if let k = Self.strongKeywords.first(where: { k in
            toks.contains { $0 == k || $0.hasPrefix(k) || $0.hasSuffix(k) }
        }) {
            score += 70; reasons.append("name contains strong ad keyword '\(k)'")
        }
        if let k = Self.weakKeywords.first(where: { toks.contains($0) }) {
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

    /// Load the container metadata plist without the deprecated NSDictionary(contentsOfFile:).
    private static func readMetadataPlist(_ container: String) -> [String: Any]? {
        let path = (container as NSString).appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    /// Bundle identifier from the container's extended attribute.
    /// Works without permission to read the container root's metadata plist
    /// (the sandbox token only covers `Library/Caches`, part 3):
    ///   * iOS < 27.2: xattr "com.apple.containermanager.identifier" -> plain bundle id
    ///   * iOS >= 27.2: xattr "com.apple.containermanager.identity" -> multi-line record
    ///     containing "identifier: <bundle id>"
    ///
    /// Improvements over the `getBIDFromXattr` reference implementation:
    ///   * two-phase `getxattr` (query size, then allocate) so long values are never
    ///     silently truncated by a fixed 512-byte buffer
    ///   * scans all lines for `identifier:` instead of assuming the last line holds it
    ///   * trims whitespace / NUL padding before returning
    public static func xattrBundleId(container: String) -> String? {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let useIdentity = os.majorVersion > 27 || (os.majorVersion == 27 && os.minorVersion >= 2)
        let key = useIdentity ? "com.apple.containermanager.identity"
                              : "com.apple.containermanager.identifier"
        let size = container.withCString { path in getxattr(path, key, nil, 0, 0, 0) }
        guard size > 0, size <= 64 * 1024 else { return nil }
        var buf = [CChar](repeating: 0, count: size + 1)
        let len = container.withCString { path in
            buf.withUnsafeMutableBufferPointer { b in
                getxattr(path, key, b.baseAddress, b.count - 1, 0, 0)
            }
        }
        guard len > 0 else { return nil }
        let str = String(cString: buf)
        if useIdentity {
            // 取最后一条包含 "identifier:" 的记录，兼容末尾附带其它字段的情况。
            guard let line = str.split(separator: "\n")
                .last(where: { $0.contains("identifier:") }) else { return nil }
            let bid = line.replacingOccurrences(of: "identifier:", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return bid.isEmpty ? nil : bid
        }
        let bid = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return bid.isEmpty ? nil : bid
    }

    /// Read the bundle identifier from a data container:
    ///   1) container xattr (needs no container-root read permission; verified across
    ///      upstream worse_query / Erosion / Filos)
    ///   2) fallback to `<container>/.com.apple.mobile_container_manager.metadata.plist`
    public static func metadataIdentifier(container: String) -> String? {
        if let bid = xattrBundleId(container: container) { return bid }
        guard let dict = readMetadataPlist(container) else { return nil }
        return dict["MCMMetadataIdentifier"] as? String
    }

    /// Display name when the container metadata carries an embedded Info.plist.
    public static func displayName(container: String) -> String? {
        guard let dict = readMetadataPlist(container) else { return nil }
        guard let data = dict["MCMMetadataInfoPlist"] as? Data,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let info = plist as? [String: Any] else { return nil }
        return (info["CFBundleDisplayName"] ?? info["CFBundleName"]) as? String
    }
}
