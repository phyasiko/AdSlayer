//
//  Scanner.swift
//  AdSlayerCore
//
//  Enumerates app data containers (reached through the sandbox-escape engine)
//  and produces Candidate ad-cache locations.
//
//  Design notes (answering "scan whole disk is slow"):
//   * We do NOT read file contents and do NOT recurse infinitely.
//   * We enumerate each app container to a bounded depth (default 4) and only
//     feed directories whose name looks ad/SDK-related into the candidate list.
//   * Enumeration is streaming and reports progress via a closure, so the UI can
//     show a progress bar and cancel.
//   * Metadata only: lstat. Never open() image/video files.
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
        "admob", "unityads", "unityads", "vungle", "applovin", "inmobi", "mopub", "adcolony",
        "kwad", "tencentad", "tencent_ad", "mediav", "sigmob", "mintegral", "chartboost",
        "googletagmanager", "campaign", "interstitial", "rewarded",
    ]
    static let weakKeywords: [String] = [
        "ad", "ads", "advert", "promo", "promotion", "banner", "sponsor", "popup",
        "interstitial", "market", "recommend",
    ]
    static let adExtensions: Set<String> = ["png","jpg","jpeg","webp","gif","mp4","mov","webm","m3u8","js","json","zip","bin"]

    private let fm = FileManager.default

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
            enumerateContainer(root: root, options: options, into: &results)
        }
        options.progress(total, total, "done")
        return results.sorted { $0.score > $1.score }
    }

    private func enumerateContainer(root: String, options: ScanOptions, into out: inout [Candidate]) {
        var count = 0
        func walk(_ dir: String, _ depth: Int) {
            if count >= options.maxEntriesPerContainer || options.isCancelled() { return }
            let kids = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
            for name in kids {
                if count >= options.maxEntriesPerContainer { return }
                count += 1
                let p = (dir as NSString).appendingPathComponent(name)
                var st = stat()
                guard lstat(p, &st) == 0 else { continue }
                let isDir = (st.st_mode & S_IFMT) == S_IFDIR
                if isDir {
                    let (score, reasons) = scoreDirectory(name: name, path: p, dir: dir)
                    if score >= 40 {
                        let (fc, bytes, samples) = shallowStats(p)
                        out.append(Candidate(
                            path: p, kind: .directory,
                            bundleId: Locate.bundleId(forContainer: root),
                            appName: Locate.appName(forContainer: root),
                            score: score, reasons: reasons,
                            fileCount: fc, totalBytes: bytes, sampleNames: samples
                        ))
                        // A strong ad dir: don't recurse it (we'd only harvest noise).
                        continue
                    }
                    if depth < options.depthLimit { walk(p, depth + 1) }
                }
            }
        }
        walk(root, 0)
    }

    private func shallowStats(_ dir: String) -> (Int, Int64, [String]) {
        var fc = 0; var bytes: Int64 = 0; var samples: [String] = []
        let kids = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        for n in kids.prefix(500) {
            fc += 1
            let p = (dir as NSString).appendingPathComponent(n)
            var st = stat()
            if lstat(p, &st) == 0 { bytes += Int64(st.st_size) }
            if samples.count < 12 { samples.append(n) }
        }
        return (fc, bytes, samples)
    }

    private func scoreDirectory(name: String, path: String, dir: String) -> (Int, [String]) {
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
        // Size/shape signals: many small images.
        if let _ = Self.adExtensions.first(where: { lname.hasSuffix("." + $0) }) {
            // mostly used at file-level; skip
        }
        return (min(100, score), reasons)
    }
}

/// Pluggable identity lookup so Scanner stays testable off-device.
public enum Locate {
    nonisolated(unsafe) public static var bundleIdLookup: (String) -> String? = { _ in nil }
    nonisolated(unsafe) public static var appNameLookup: (String) -> String? = { _ in nil }
    public static func bundleId(forContainer root: String) -> String? { bundleIdLookup(root) }
    public static func appName(forContainer root: String) -> String? { appNameLookup(root) }
}
