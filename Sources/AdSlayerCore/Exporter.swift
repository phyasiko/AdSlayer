//
//  Exporter.swift
//  AdSlayerCore
//
//  JSON round-trip for the "scan -> send to AI -> get back -> import" loop.
//
//  Two export shapes:
//   * export()        — full ScanReport (for debugging / archiving)
//   * exportCompact() — AI-friendly minimal JSON (shorter keys, capped count)
//
//  Import is deliberately tolerant, because what comes back from a chat model
//  is rarely byte-perfect:
//   * markdown code fences / surrounding prose are stripped
//   * accepts a full ScanReport, a bare candidate array, {"locked":[...]},
//     {"paths":[...]}, or {"candidates":[...]} with reduced fields
//   * accepts a plain JSON array of path strings
//   * passes through "/private/var/..." and "/var/..." interchangeably
//   * unwraps `{"candidates": ...}` without requiring `locked` on every item
//   * REJECTS (does not lock) any path that is not a safe ad-cache location
//     (see Locker.isSafeToLock): container root, Documents, Library/Preferences, etc.
//

import Foundation

public enum ExporterError: Error, LocalizedError, CustomStringConvertible {
    case empty
    case notJSON
    case noUsableCandidates

    public var errorDescription: String? { description }
    public var description: String {
        switch self {
        case .empty: return "文件为空"
        case .notJSON: return "不是合法 JSON（可能是纯文本或格式被截断）"
        case .noUsableCandidates: return "JSON 里没有可识别的路径（需要 path 字段或路径字符串）"
        }
    }
}

public enum Exporter {

    // MARK: - Full export

    public static func export(_ report: ScanReport) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(report)
    }

    public static func exportString(_ report: ScanReport) throws -> String {
        String(data: try export(report), encoding: .utf8) ?? ""
    }

    // MARK: - Compact (AI-friendly) export

    /// Minimal JSON for pasting into an AI chat: short keys, no UUIDs, no
    /// timestamps, capped to `maxCandidates` (sorted by score, highest first).
    public static func exportCompact(_ report: ScanReport, maxCandidates: Int = 600) throws -> Data {
        let sorted = report.candidates.sorted { $0.score > $1.score }
        let slice = Array(sorted.prefix(max(1, maxCandidates)))
        var items: [[String: Any]] = []
        items.reserveCapacity(slice.count)
        for c in slice {
            var d: [String: Any] = [
                "path": c.path,
                "kind": c.kind.rawValue,
                "score": c.score,
            ]
            if let a = c.appName, !a.isEmpty { d["app"] = a }
            if let b = c.bundleId, !b.isEmpty { d["bundle"] = b }
            if c.fileCount > 0 { d["files"] = c.fileCount }
            if c.totalBytes > 0 { d["size"] = c.totalBytes }
            if !c.sampleNames.isEmpty { d["samples"] = Array(c.sampleNames.prefix(8)) }
            items.append(d)
        }
        let root: [String: Any] = [
            "schema": 2,
            "device": report.device,
            "os": report.osVersion,
            "escape": report.escape,
            "appsScanned": report.appsScanned,
            "totalCandidates": report.candidates.count,
            "exported": items.count,
            "truncated": report.candidates.count > items.count,
            "candidates": items,
        ]
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    public static func compactString(_ report: ScanReport, maxCandidates: Int = 600) throws -> String {
        String(data: try exportCompact(report, maxCandidates: maxCandidates), encoding: .utf8) ?? ""
    }

    // MARK: - Import

    /// Backwards-compatible entry point (no base report to merge into).
    public static func importReport(_ data: Data) throws -> ScanReport {
        try importReport(data, base: nil)
    }

    /// Import an AI/user-edited result. When `base` is the current in-app scan
    /// report, metadata is preserved and only the `locked` flags are updated.
    public static func importReport(_ data: Data, base: ScanReport?) throws -> ScanReport {
        let root = try jsonRoot(from: data)

        var rawEntries: [Entry] = []
        var explicitMode = false

        if let dict = root as? [String: Any] {
            let candsNode = dict["candidates"] ?? dict["results"] ?? dict["items"]
            let selectedNode = dict["locked"] ?? dict["paths"] ?? dict["adPaths"]
                ?? dict["toLock"] ?? dict["lock"] ?? dict["ads"]
            if let node = candsNode {
                rawEntries = parseEntries(node)
                // Full ScanReport (schema 1), or items explicitly carrying `locked`.
                // Compact export uses schema 2, so importing one is treated as a selection.
                let schemaNum = intValue(dict["schema"])
                let isFullReport = (schemaNum != nil && schemaNum != 2) || dict["createdAt"] != nil
                explicitMode = isFullReport || rawEntries.contains { $0.explicitLocked != nil }
            } else if let node = selectedNode {
                rawEntries = parseEntries(node)
                explicitMode = false
            } else if dict["path"] != nil || dict["p"] != nil {
                rawEntries = parseEntries(dict)
                explicitMode = false
            } else {
                throw ExporterError.noUsableCandidates
            }
        } else if root is [Any] {
            rawEntries = parseEntries(root)
            explicitMode = rawEntries.contains { $0.explicitLocked != nil }
        } else {
            throw ExporterError.noUsableCandidates
        }

        // Normalise paths and de-duplicate (last occurrence wins).
        var byPath: [String: Entry] = [:]
        var order: [String] = []
        for e in rawEntries {
            let p = normalizePath(e.candidate.path)
            guard !p.isEmpty else { continue }
            var copy = e
            copy.candidate.path = p
            if byPath[p] == nil { order.append(p) }
            byPath[p] = copy
        }
        guard !byPath.isEmpty else { throw ExporterError.noUsableCandidates }

        var report = base ?? ScanReport(device: "imported", osVersion: "", escape: "worse_query",
                                        scanMode: "imported", appsScanned: 0, candidates: [])

        // De-duplicate the base list and remember indices by normalised path.
        var existingIdx: [String: Int] = [:]
        var deduped: [Candidate] = []
        deduped.reserveCapacity(report.candidates.count)
        for c in report.candidates {
            let p = normalizePath(c.path)
            if existingIdx[p] == nil {
                existingIdx[p] = deduped.count
                deduped.append(c)
            }
        }
        report.candidates = deduped

        // Container -> app identity, inherited by newly appended paths.
        var containerMeta: [String: (name: String?, bundle: String?)] = [:]
        for c in report.candidates {
            if let root = containerRoot(of: c.path), containerMeta[root] == nil {
                containerMeta[root] = (c.appName, c.bundleId)
            }
        }

        // Selection mode: everything not listed becomes unlocked; listed ones lock.
        // Explicit mode: untouched entries keep their previous state.
        if !explicitMode {
            for i in report.candidates.indices {
                let p = normalizePath(report.candidates[i].path)
                if byPath[p] == nil {
                    report.candidates[i].locked = false
                }
            }
        }

        for p in order {
            guard let e = byPath[p] else { continue }
            let wantLocked: Bool
            if explicitMode {
                wantLocked = e.explicitLocked ?? false
            } else {
                wantLocked = true
            }
            if let idx = existingIdx[p] {
                report.candidates[idx].locked = wantLocked
                if let v = e.candidate.appName { report.candidates[idx].appName = v }
                if let v = e.candidate.bundleId { report.candidates[idx].bundleId = v }
                if let v = e.candidate.score { report.candidates[idx].score = v }
                if let v = e.candidate.kind { report.candidates[idx].kind = v }
                if let v = e.candidate.fileCount, v > 0 { report.candidates[idx].fileCount = v }
                if let v = e.candidate.totalBytes, v > 0 { report.candidates[idx].totalBytes = v }
                if let v = e.candidate.sampleNames, !v.isEmpty { report.candidates[idx].sampleNames = v }
                if let v = e.candidate.reasons, !v.isEmpty { report.candidates[idx].reasons = v }
            } else {
                // 新路径（不在当前扫描结果里）：只接受 Library/Caches 或 tmp 下的广告目录，
                // 防止导入的 JSON 写入 Documents/容器根等位置后被锁死清空。
                guard Locker.isSafeToTouch(p, bundleId: e.candidate.bundleId) else { continue }
                let meta = containerRoot(of: p).flatMap { containerMeta[$0] }
                let c = Candidate(
                    path: p,
                    kind: e.candidate.kind ?? probeKind(p),
                    bundleId: e.candidate.bundleId ?? meta?.bundle,
                    appName: e.candidate.appName ?? meta?.name,
                    score: e.candidate.score ?? 0,
                    reasons: e.candidate.reasons ?? ["标记来源：AI / 手动导入"],
                    fileCount: e.candidate.fileCount ?? 0,
                    totalBytes: e.candidate.totalBytes ?? 0,
                    sampleNames: e.candidate.sampleNames ?? [],
                    locked: wantLocked
                )
                existingIdx[p] = report.candidates.count
                report.candidates.append(c)
            }
        }
        return report
    }

    // MARK: - Prompt

    /// Instructions + compact JSON, ready to paste into an AI chat.
    public static func promptText(for report: ScanReport, maxCandidates: Int = 600) -> String {
        let json = (try? compactString(report, maxCandidates: maxCandidates)) ?? ""
        return """
        你是 iOS 去广告助手。下面是一次 AdSlayer 扫描得到的候选目录 JSON。
        每个候选是某个 App 沙盒里的目录或文件（kind=directory 时按目录理解，samples 是里面的示例文件名，app/bundle 是所属 App）。

        任务：判断哪些候选属于广告（开屏 / 插屏 / 激励视频广告缓存、广告 SDK 目录如 KSAdSDK / Pangle / GDT / AdMob / AppLovin、广告素材或配置），应当锁定。

        输出要求（必须严格遵守）：
        1. 只输出一个合法的 JSON 对象，不要解释，不要 markdown 代码块之外的文字。
        2. 格式：{"locked": ["/完整/路径/1", "/完整/路径/2"]}
        3. 路径必须从输入中逐字原样复制，不要改写、不要拼接、不要省略。
        4. 不确定的不要锁；锁死会清空目录内容并把目录设为只读（0555）。
        5. 只能选择路径形如 /var/mobile/Containers/Data/Application/<UUID>/Library/Caches/... 或 .../tmp/... 的候选；
           App 容器根目录、Documents、Library/Preferences 等一律不能锁（会被程序拒绝）。
        6. 没有合适的候选时返回 {"locked": []}。

        扫描数据：
        \(json)
        """
    }

    // MARK: - Internal parsing

    private struct LooseCandidate {
        var path: String
        var kind: EntryKind?
        var bundleId: String?
        var appName: String?
        var score: Int?
        var reasons: [String]?
        var fileCount: Int?
        var totalBytes: Int64?
        var sampleNames: [String]?
        var locked: Bool?
    }

    private struct Entry {
        var candidate: LooseCandidate
        var explicitLocked: Bool?
    }

    private static func jsonRoot(from data: Data) throws -> Any {
        guard !data.isEmpty else { throw ExporterError.empty }
        var text: String?
        if let s = String(data: data, encoding: .utf8) {
            text = s
        } else if let s = String(data: data, encoding: .utf16) {
            text = s
        }
        guard var t = text else { throw ExporterError.notJSON }
        if t.hasPrefix("\u{FEFF}") { t.removeFirst() }

        // Strip markdown code fences, with or without a language tag.
        if let first = t.range(of: "```") {
            var body = t[first.upperBound...]
            if let nl = body.firstIndex(of: "\n"),
               body.distance(from: body.startIndex, to: nl) <= 20 {
                body = body[body.index(after: nl)...]
            }
            if let end = body.range(of: "```", options: .backwards) {
                body = body[..<end.lowerBound]
            }
            t = String(body)
        }

        let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8),
                                                        options: [.fragmentsAllowed]) {
            return obj
        }

        // Last resort: take the outermost {...} / [...] slice.
        guard let start = trimmed.firstIndex(where: { $0 == "{" || $0 == "[" }) else {
            throw ExporterError.notJSON
        }
        let isObject = trimmed[start] == "{"
        let close: Character = isObject ? "}" : "]"
        guard let end = trimmed.lastIndex(of: close), start <= end else {
            throw ExporterError.notJSON
        }
        let slice = String(trimmed[start...end])
        if let obj = try? JSONSerialization.jsonObject(with: Data(slice.utf8),
                                                        options: [.fragmentsAllowed]) {
            return obj
        }
        throw ExporterError.notJSON
    }

    private static func parseEntries(_ node: Any) -> [Entry] {
        if let arr = node as? [Any] {
            return arr.compactMap { any in
                if let s = any as? String {
                    let p = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    return p.isEmpty ? nil : Entry(candidate: LooseCandidate(path: p), explicitLocked: nil)
                }
                guard let c = parseLoose(any) else { return nil }
                return Entry(candidate: c, explicitLocked: c.locked)
            }
        }
        if let c = parseLoose(node) {
            return [Entry(candidate: c, explicitLocked: c.locked)]
        }
        return []
    }

    private static func parseLoose(_ any: Any) -> LooseCandidate? {
        guard let dict = any as? [String: Any] else { return nil }
        func str(_ keys: [String]) -> String? {
            for k in keys {
                if let v = dict[k] as? String {
                    let s = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { return s }
                }
            }
            return nil
        }
        guard let path = str(["path", "p", "directory", "dir", "file"]) else { return nil }
        var c = LooseCandidate(path: path)
        if let rawKind = str(["kind", "type"])?.lowercased() {
            if rawKind.contains("file") { c.kind = .file }
            else if rawKind.contains("dir") { c.kind = .directory }
        }
        c.appName = str(["appName", "app", "app_name", "name"])
        c.bundleId = str(["bundleId", "bundle", "bundle_id", "bundleID"])
        c.score = intValue(dict["score"] ?? dict["s"])
        c.fileCount = intValue(dict["fileCount"] ?? dict["files"] ?? dict["count"])
        c.totalBytes = int64Value(dict["totalBytes"] ?? dict["size"] ?? dict["bytes"])
        c.reasons = stringArray(dict["reasons"] ?? dict["why"])
        c.sampleNames = stringArray(dict["sampleNames"] ?? dict["samples"] ?? dict["names"])
        c.locked = boolValue(dict["locked"] ?? dict["lock"] ?? dict["isAd"] ?? dict["ad"])
        return c
    }

    private static func intValue(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let n = v as? NSNumber { return n.intValue }
        if let d = v as? Double { return Int(d) }
        if let s = v as? String { return Int(s) }
        return nil
    }

    private static func int64Value(_ v: Any?) -> Int64? {
        if let i = v as? Int64 { return i }
        if let i = v as? Int { return Int64(i) }
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String { return Int64(s) }
        return nil
    }

    private static func boolValue(_ v: Any?) -> Bool? {
        guard let v = v else { return nil }
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        if let s = v as? String {
            switch s.lowercased() {
            case "true", "yes", "1": return true
            case "false", "no", "0": return false
            default: return nil
            }
        }
        return nil
    }

    private static func stringArray(_ v: Any?) -> [String]? {
        if let arr = v as? [String] { return arr }
        if let arr = v as? [Any] { return arr.compactMap { $0 as? String } }
        if let s = v as? String, !s.isEmpty { return [s] }
        return nil
    }

    private static func probeKind(_ path: String) -> EntryKind {
        var st = stat()
        guard lstat(path, &st) == 0 else { return .directory }
        return (st.st_mode & S_IFMT) == S_IFDIR ? .directory : .file
    }

    /// "/private/var/..." and "/var/..." are the same tree; normalise for comparison.
    private static func normalizePath(_ raw: String) -> String {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        p = p.trimmingCharacters(in: CharacterSet(charactersIn: "`\"'"))
        if p.hasPrefix("/private/var/") {
            p = String(p.dropFirst("/private".count))
        }
        while p.contains("//") {
            p = p.replacingOccurrences(of: "//", with: "/")
        }
        if p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// `/var/mobile/Containers/Data/Application/<UUID>/...` -> container root.
    private static func containerRoot(of rawPath: String) -> String? {
        let p = normalizePath(rawPath)
        for marker in ["/Containers/Data/Application/", "/Containers/Shared/AppGroup/"] {
            guard let r = p.range(of: marker) else { continue }
            let tail = p[r.upperBound...]
            guard let uuid = tail.split(separator: "/").first.map(String.init), !uuid.isEmpty else { continue }
            return String(p[..<r.upperBound]) + uuid
        }
        return nil
    }
}
