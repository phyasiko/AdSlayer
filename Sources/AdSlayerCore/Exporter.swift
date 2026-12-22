//
//  Exporter.swift
//  AdSlayerCore
//
//  JSON round-trip for the "scan -> send to AI -> get back -> import" loop.
//

import Foundation

public enum Exporter {

    public static func export(_ report: ScanReport) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(report)
    }

    public static func exportString(_ report: ScanReport) throws -> String {
        String(data: try export(report), encoding: .utf8) ?? ""
    }

    /// Accepts either the full ScanReport object or a bare JSON array of
    /// Candidate objects (the two shapes Prompt instructs the AI to return).
    public static func importReport(_ data: Data) throws -> ScanReport {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let report = try? dec.decode(ScanReport.self, from: data) {
            return report
        }
        // Fallback: bare candidate array -> wrap into a minimal report.
        let candidates = try dec.decode([Candidate].self, from: data)
        let device = UserDefaults.standard.string(forKey: "adslayer.import.device") ?? "imported"
        return ScanReport(device: device, osVersion: "", escape: "worse_query",
                          scanMode: "imported", appsScanned: 0, candidates: candidates)
    }

    /// A human-readable variant for pasting into a chat with an AI, plus the
    /// exact instructions so the AI knows it must flip `locked` to true and
    /// return *valid JSON* in the same schema.
    public static func promptText(for report: ScanReport) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let json = (try? String(data: enc.encode(report), encoding: .utf8)) ?? ""
        return """
        You are reviewing an iOS app data-container scan produced by AdSlayer.
        Each candidate is a directory/file under an app's sandbox container.
        Your job: decide which entries are AD-related (splash / reward / interstitial
        / ad SDK caches, ad asset folders, ad config) and should be locked read-only.
        Set `"locked": true` on those entries and leave others false.
        Return ONLY the JSON array of candidate objects you want locked, or the
        full report with `locked` updated — valid JSON, no prose.

        Scan report:
        \(json)
        """
    }
}
