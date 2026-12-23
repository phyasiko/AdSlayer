//
//  Models.swift
//  AdSlayerCore
//
//  Data model shared between scanner, exporter, importer and locker.
//

import Foundation

public enum EntryKind: String, Codable, Sendable { case directory, file }

/// One candidate an AI / human may decide to lock.
public struct Candidate: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    /// Absolute path on device, e.g. /var/mobile/Containers/Data/Application/<UUID>/Library/Caches/KSAdSDK
    public var path: String
    public var kind: EntryKind
    /// Owning app's bundle identifier when resolvable.
    public var bundleId: String?
    public var appName: String?
    /// Heuristic suspicion score 0...100 (produced by Scanner, informational).
    public var score: Int
    /// Why the scanner picked it.
    public var reasons: [String]
    /// File-level stats from a shallow listing.
    public var fileCount: Int
    public var totalBytes: Int64
    /// Up to N sample child names, so an AI can judge without seeing every file.
    public var sampleNames: [String]
    /// Set by the IMPORTER (AI or user). We export locked=false.
    public var locked: Bool

    public init(id: UUID = UUID(), path: String, kind: EntryKind, bundleId: String? = nil,
                appName: String? = nil, score: Int = 0, reasons: [String] = [],
                fileCount: Int = 0, totalBytes: Int64 = 0, sampleNames: [String] = [],
                locked: Bool = false) {
        self.id = id; self.path = path; self.kind = kind
        self.bundleId = bundleId; self.appName = appName
        self.score = score; self.reasons = reasons
        self.fileCount = fileCount; self.totalBytes = totalBytes
        self.sampleNames = sampleNames; self.locked = locked
    }
}

/// The full export blob — this is what the user sends to an AI.
public struct ScanReport: Codable, Sendable {
    public var schema: Int = 1
    public var createdAt: Date
    public var device: String
    public var osVersion: String
    public var escape: String          // "worse_query" | "none"
    public var scanMode: String        // "fast" | "deep" | "max"
    public var appsScanned: Int
    public var candidates: [Candidate]

    public init(schema: Int = 1, createdAt: Date = Date(), device: String, osVersion: String,
                escape: String, scanMode: String, appsScanned: Int, candidates: [Candidate]) {
        self.schema = schema
        self.createdAt = createdAt; self.device = device; self.osVersion = osVersion
        self.escape = escape; self.scanMode = scanMode
        self.appsScanned = appsScanned; self.candidates = candidates
    }
}

/// What gets recorded before a lock so it can be rolled back.
public struct LockRecord: Codable, Identifiable, Sendable {
    public var id: UUID = UUID()
    public var path: String
    public var originalMode: UInt16
    public var originalOwner: String
    public var existedBefore: Bool
    public var fileCount: Int
    /// Whether contents were deleted before setting read-only.
    public var cleared: Bool
    public var timestamp: Date = Date()

    public init(id: UUID = UUID(), path: String, originalMode: UInt16, originalOwner: String,
                existedBefore: Bool, fileCount: Int, cleared: Bool, timestamp: Date = Date()) {
        self.id = id; self.path = path; self.originalMode = originalMode
        self.originalOwner = originalOwner; self.existedBefore = existedBefore
        self.fileCount = fileCount; self.cleared = cleared; self.timestamp = timestamp
    }
}
