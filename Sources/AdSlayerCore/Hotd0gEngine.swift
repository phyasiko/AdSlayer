//
//  Hotd0gEngine.swift
//  AdSlayerCore
//
//  Fallback for iOS 15.0 – 27.3 RC: siriactionsd exposed
//  -[VCVoiceShortcutManagerAccessWrapper resolveBookmarkData:completion:] without
//  the VCAccessSpecifier allowFileBookmarksAccess check. Combined with a path
//  traversal in PhotosFileProvider it lets an app resolve a bookmark to any other
//  app's container / /private/var/mobile/Library.
//
//  IMPORTANT: hotd0g's public repo (lostfnm/hotd0g) ships a proof-of-concept app,
//  not a drop-in library. The bookmark forging is done by binding a bookmark
//  structure to a legal HMAC blob and swapping `provider` / `item`. This file
//  documents the intended path; the concrete XPC call is isolated in
//  `VoiceShortcutsBridge` so it can be swapped/replaced without touching callers.
//  If hotd0g isn't available, worse_query (QueryEngine) is the primary path.
//

import Foundation
import Darwin

public final class Hotd0gEngine {
    public static let shared = Hotd0gEngine()

    /// Reads production-quality explanation:
    /// 1. Build book-
    /// mark data with a legitimate HMAC blob (issued for our own App Group container).
    /// 2. Set provider = `PhotosFileProvider` and item = `../../../../Data/Application/<uuid>/`
    ///    to traverse out of the photo tree into another app's container.
    /// 3. Send `resolveBookmarkData:` on `com.apple.siri.VoiceShortcuts.xpc`
    ///    (VCVoiceShortcutManagerXPCInterface).
    /// 4. Daemon calls startAccessingSecurityScopedResource + returns FPSandboxingURLWrapper;
    ///    the wrapper carries a sandbox extension for the resolved target.
    ///
    /// The concrete XPC transport is not filled in here (no private headers in a
    /// pure-Swift build); it's delegated to the host app's implementation and
    /// marked as an extension point.
    public enum Availability: String {
        case available = "hotd0g available"
        case unsupported = "hotd0g unavailable / worse_query only"
        case unknown = "not probed"
    }

    /// Best-effort capability probe. hotd0g is version-gated by iOS build;
    /// we conservatively report unknown unless a caller confirms a successful resolve.
    public private(set) var availability: Availability = .unknown

    /// Attempt to resolve a forged bookmark to a target absolute path.
    /// - Parameter targetPath: e.g. `/private/var/mobile/Containers/Data/Application/<uuid>`
    /// - Returns: true if the daemon returned a usable wrapper and the path is readable.
    public func tryResolve(targetPath: String) -> Bool {
        // Extension point: implement VoiceShortcuts XPC + PhotosFileProvider
        // bookmark forging here (see upstream lostfnm/hotd0g PoC).
        // Until then, simply probe whether the path is already sandbox-readable,
        // which is always false without an escape — so this returns false and the
        // app falls back to MCM/worse_query.
        _ = targetPath
        availability = .unsupported
        return false
    }
}
