//
//  ScanArchive.swift
//  AdSlayer
//
//  Persistent scan-report history in Documents/Reports (flash storage, NOT RAM).
//  A respring or app relaunch terminates the process and wipes in-memory state;
//  archiving each finished scan/import keeps the result recoverable.
//

import Foundation
import UIKit
import AdSlayerCore

struct ScanArchiveItem: Identifiable, Equatable, Sendable {
    let fileURL: URL
    let savedAt: Date
    let candidateCount: Int
    let flaggedCount: Int
    let totalBytes: Int64
    let scanMode: String

    var id: String { fileURL.lastPathComponent }
    var fileName: String { fileURL.lastPathComponent }
    var timeText: String { ScanArchive.displayFormatter.string(from: savedAt) }
    var modeText: String {
        switch scanMode {
        case "max": return "极致扫描"
        case "deep": return "深度扫描"
        default: return "快速扫描"
        }
    }
}

enum ScanArchive {
    nonisolated(unsafe) static let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    nonisolated(unsafe) private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static func directory() -> URL? {
        guard let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = base.appendingPathComponent("Reports", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            return nil
        }
    }

    private static func sortedFiles() -> [URL] {
        guard let dir = directory() else { return [] }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return urls
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("AdSlayer-report-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private static func decode(_ url: URL) -> ScanReport? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(ScanReport.self, from: data)
    }

    /// 写入一份完整报告快照，并按上限清理最旧文件。
    @discardableResult
    static func save(_ report: ScanReport, limit: Int) -> URL? {
        guard let dir = directory(),
              let data = try? Exporter.export(report) else { return nil }
        let suffix = UUID().uuidString.prefix(6)
        let name = "AdSlayer-report-\(stampFormatter.string(from: Date()))-\(suffix).json"
        let url = dir.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            prune(limit: limit)
            return url
        } catch {
            return nil
        }
    }

    static func loadItems() -> [ScanArchiveItem] {
        return sortedFiles().compactMap { url in
            guard let report = decode(url) else { return nil }
            let stamp = String(url.lastPathComponent.dropFirst("AdSlayer-report-".count).prefix(15))
            let savedAt = stampFormatter.date(from: stamp) ?? report.createdAt
            return ScanArchiveItem(
                fileURL: url,
                savedAt: savedAt,
                candidateCount: report.candidates.count,
                flaggedCount: report.candidates.filter { $0.locked }.count,
                totalBytes: report.candidates.reduce(Int64(0)) { $0 + $1.totalBytes },
                scanMode: report.scanMode
            )
        }
    }

    static func loadReport(_ item: ScanArchiveItem) -> ScanReport? {
        decode(item.fileURL)
    }

    static func latestReport() -> ScanReport? {
        guard let first = sortedFiles().first else { return nil }
        return decode(first)
    }

    static func prune(limit: Int) {
        for url in sortedFiles().dropFirst(max(1, limit)) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func delete(_ item: ScanArchiveItem) {
        try? FileManager.default.removeItem(at: item.fileURL)
    }

    static func deleteAll() {
        for url in sortedFiles() {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func share(_ item: ScanArchiveItem) {
        let av = UIActivityViewController(activityItems: [item.fileURL], applicationActivities: nil)
        if let pop = av.popoverPresentationController {
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
                ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            let root = scene?.windows.first { $0.isKeyWindow }?.rootViewController
                ?? scene?.windows.first?.rootViewController
            pop.sourceView = root?.view
            pop.sourceRect = CGRect(x: (root?.view.bounds.midX ?? 0),
                                    y: (root?.view.bounds.midY ?? 0), width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
            ?? scene?.windows.first?.rootViewController
        while let p = top?.presentedViewController { top = p }
        top?.present(av, animated: true)
    }
}
