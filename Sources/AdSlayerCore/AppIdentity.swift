//
//  AppIdentity.swift
//  AdSlayerCore
//
//  Container UUID -> bundle identifier + localized app display name.
//
//  Sources (in order of reliability, verified against Erosion / Erosion-CN /
//  worse_finder / worse_query research):
//
//   1. LaunchServices CSStore2 database ("bdsl"):
//        /var/mobile/Containers/Data/InternalDaemon/<UUID>/Library/Caches/
//            com.apple.LaunchServices-<id>-v2.csstore
//      Read through a worse_query sandbox extension (InternalDaemon children are
//      reachable on iOS 26/27). Bundle records are preceded by
//      [u32 id][u32 recordSize]; fields are string references (id << 2) into a
//      string pool of [u32 id][u32 length][UTF-8][padding].
//      Layouts adapted from Kianuni/Erosion-CN CSStoreResolver (GPL-3.0-or-later)
//      and melvinsh/worse_finder LSStore.m.
//
//   2. Container xattr (upstream worse_query / Erosion getBIDFromXattr):
//        com.apple.containermanager.identifier  (iOS <= 27.0)
//        com.apple.containermanager.identity    (iOS >= 27.2, "identifier: <bid>")
//      Tried on both /var and /private/var path spellings, older & newer keys.
//
//   3. Container metadata plist (requires container read access):
//        .com.apple.mobile_container_manager.metadata.plist
//        MCMMetadataIdentifier / MCMMetadataInfoPlist.
//
//   4. Heuristics (last resort, only inside a container we can list):
//        Library/Preferences/<bundleid>.plist
//        Library/Saved Application State/<bundleid>.savedState
//
//  Display names: LSApplicationProxy.applicationProxyForIdentifier: ->
//  localizedName / itemName (works inside the sandbox for a known bundle ID),
//  then CSStore names, then a built-in table of common system / Chinese apps.
//

import Foundation
import Darwin

// MARK: - Normalisation helpers

public enum IdentityPath {
    /// Canonical `/var/...` spelling used as keys everywhere in AdSlayer.
    public static func normalize(_ raw: String) -> String {
        var p = (raw as NSString).standardizingPath
        if p.hasPrefix("/private/var/") {
            p = String(p.dropFirst("/private".count))
        }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// `/private/var/...` spelling (what fsgetpath / sandbox extensions see).
    public static func privateVar(_ raw: String) -> String {
        let n = normalize(raw)
        return n.hasPrefix("/var/") ? "/private" + n : n
    }
}

// MARK: - Result map

public struct AppIdentityMap: Sendable {
    /// `/var/mobile/Containers/Data/Application/<UUID>` -> bundle id
    public let containerToBundle: [String: String]
    /// bundle id -> localized display name
    public let displayNames: [String: String]
    /// human-readable origin, e.g. "CSStore 26" / "none"
    public let source: String
    /// short diagnostic line for the scan log
    public let diagnostics: String

    public init(containerToBundle: [String: String] = [:],
                displayNames: [String: String] = [:],
                source: String = "none",
                diagnostics: String = "") {
        self.containerToBundle = containerToBundle
        self.displayNames = displayNames
        self.source = source
        self.diagnostics = diagnostics
    }

    public func bundleId(forContainer root: String) -> String? {
        let key = IdentityPath.normalize(root)
        if let b = containerToBundle[key], !b.isEmpty { return b }
        // Callers may pass a child path inside the container; match the container prefix.
        for (container, bid) in containerToBundle where key.hasPrefix(container + "/") {
            if !bid.isEmpty { return bid }
        }
        return nil
    }

    public func displayName(forBundle bundleId: String) -> String? {
        if let n = displayNames[bundleId], !n.isEmpty { return n }
        if let n = AppIdentityLookup.builtInDisplayName(bundleId), !n.isEmpty { return n }
        return nil
    }

    public var isEmpty: Bool { containerToBundle.isEmpty }
}

// MARK: - LaunchServices proxy display names

public enum AppIdentityLookup {
    /// Built-in names for common Apple + mainland-China apps (fallback when
    /// LaunchServices cannot answer, e.g. LSApplicationProxy missing).
    private static let builtInNames: [String: String] = [
        "com.apple.AppStore": "App Store",
        "com.apple.mobilesafari": "Safari 浏览器",
        "com.apple.weather": "天气",
        "com.apple.news": "Apple News",
        "com.apple.stocks": "股市",
        "com.apple.mobilemail": "邮件",
        "com.apple.MobileSMS": "信息",
        "com.apple.mobilephone": "电话",
        "com.apple.mobileslideshow": "照片",
        "com.apple.Photos": "照片",
        "com.apple.camera": "相机",
        "com.apple.mobilecal": "日历",
        "com.apple.mobilenotes": "备忘录",
        "com.apple.reminders": "提醒事项",
        "com.apple.Maps": "地图",
        "com.apple.Music": "Apple 音乐",
        "com.apple.tv": "Apple TV",
        "com.apple.podcasts": "播客",
        "com.apple.iBooks": "图书",
        "com.apple.Health": "健康",
        "com.apple.Passbook": "钱包",
        "com.apple.Preferences": "设置",
        "com.apple.mobiletimer": "时钟",
        "com.apple.calculator": "计算器",
        "com.apple.VoiceMemos": "语音备忘录",
        "com.apple.facetime": "FaceTime 通话",
        "com.apple.MobileAddressBook": "通讯录",
        "com.apple.DocumentsApp": "文件",
        "com.apple.findmy": "查找",
        "com.apple.Home": "家庭",
        "com.apple.shortcuts": "快捷指令",
        "com.apple.Translate": "翻译",
        "com.apple.Fitness": "健身",
        "com.apple.freeform": "无边记",
        "com.apple.Passwords": "密码",
        "com.apple.tips": "提示",
        "com.apple.PosterBoard": "锁屏墙纸 (PosterBoard)",
        "com.tencent.xin": "微信",
        "com.tencent.mqq": "QQ",
        "com.ss.iphone.ugc.Aweme": "抖音",
        "tv.danmaku.bilianime": "哔哩哔哩",
        "com.xingin.discover": "小红书",
        "com.taobao.taobao4iphone": "淘宝",
        "com.alipay.iphoneclient": "支付宝",
        "com.360buy.jdmobile": "京东",
        "com.jingdong.app.mall": "京东",
        "com.meituan.imeituan": "美团",
        "com.dianping.dpscope": "大众点评",
        "cn.10086.app": "中国移动",
        "com.tencent.live4iphone": "腾讯视频",
        "com.dragon.read": "番茄小说",
        "ctrip.com": "携程旅行",
        "ctrip.wireless": "携程旅行",
        "com.cainiao.cnwireless": "菜鸟",
        "com.netease.cloudmusic": "网易云音乐",
        "com.tencent.QQMusic": "QQ音乐",
        "com.zhihu.ios": "知乎",
        "com.sina.weibo": "微博",
        "com.baidu.BaiduMobile": "百度",
        "com.autonavi.amap": "高德地图",
        "com.tencent.smoba": "王者荣耀",
        "com.tencent.jkchess": "金铲铲之战",
        "com.miHoYo.Yuanshen": "原神",
        "com.miHoYo.hkrpg": "崩坏：星穹铁道",
        "com.miHoYo.Nap": "绝区零",
        "com.hypergryph.arknights": "明日方舟",
        "com.mojang.minecraftpe": "我的世界 (Minecraft)",
        "com.NSSurge.inc.surge-ios": "Surge",
        "com.nssurge.inc.surge-ios": "Surge",
        "com.luo.quantumult-x": "Quantumult X",
        "com.liguangming.Shadowrocket": "Shadowrocket",
        "com.loon.loon": "Loon",
        "ws.stash.app": "Stash",
        "org.telegram.Telegram-iOS": "Telegram",
        "com.openai.chat": "ChatGPT",
        "com.smzdm.client.ios": "什么值得买",
        // Erosion-CN knownAppNames 其余条目
        "com.tencent.tmgp.pubgmhd": "和平精英",
        "com.miHoYo.GenshinImpact": "原神 (国际服)",
        "com.chucklefish.stardewvalley": "星露谷物语",
        "com.and.games505.TerrariaPaid": "泰拉瑞亚",
        "com.popcap.ios.PvZ2": "植物大战僵尸 2",
        "com.SoulGame.SoulKnight": "元气骑士",
        "com.locojoy.balatro": "小丑牌 (Balatro)",
        // 国际常用 App（GitHub 等）
        "com.github.stormbreaker.prod": "GitHub",
        "com.github.PasswordManager": "GitHub",
        "com.burbn.instagram": "Instagram",
        "com.atebits.Tweetie2": "X (Twitter)",
        "com.google.ios.youtube": "YouTube",
        "com.google.ios.maps": "Google 地图",
        "com.google.ios.chrome": "Chrome",
        "com.google.Gmail": "Gmail",
        "com.google.Drive": "Google 云端硬盘",
        "com.google.ios.gemini": "Gemini",
        "com.spotify.client": "Spotify",
        "com.netflix.Netflix": "Netflix",
        "com.apple.mobilesafari": "Safari 浏览器",
        "com.apple.Passbook": "钱包",
        "com.apple.DocumentsApp": "文件",
        "com.apple.journal": "手记",
        "com.apple.Bridge": "Watch",
        "com.apple.measure": "测距仪",
        "com.apple.compass": "指南针",
        "com.apple.Magnifier": "放大器",
        "com.apple.HearingApp": "听觉",
        "com.apple.siri": "Siri",
        // Apple 自带（补充）
        "com.apple.Pages": "Pages 文稿",
        "com.apple.Numbers": "Numbers 表格",
        "com.apple.Keynote": "Keynote 讲演",
        "com.apple.iMovie": "iMovie 剪辑",
        "com.apple.garageband": "库乐队",
        "com.apple.clips": "可立拍",
        "com.apple.MobileStore": "iTunes Store",
        "com.apple.ios.StoreKitUIService": "App Store",
        "com.apple.mobilegarageband": "库乐队",
        "com.apple.MusicUIService": "Apple 音乐",
    ]

    public static func builtInDisplayName(_ bundleId: String) -> String? {
        builtInNames[bundleId]
    }

    /// 常见「名字没解析出来」时的猜测：按 bundleId 的前缀/片段给出可读名，
    /// 只用于展示（例如 CoreStore 未命中时），绝不用于锁定判定。
    public static func nickname(for bundleId: String) -> String? {
        let b = bundleId.lowercased()
        let rules: [(String, String)] = [
            ("com.github.", "GitHub"),
            ("com.tencent.", "腾讯"),
            ("com.alibaba.", "阿里"),
            ("com.taobao.", "淘宝"),
            ("com.alipay.", "支付宝"),
            ("com.jingdong.", "京东"),
            ("com.360buy.", "京东"),
            ("com.meituan.", "美团"),
            ("com.dianping.", "大众点评"),
            ("com.xingin.", "小红书"),
            ("com.ss.iphone.", "抖音"),
            ("com.bytedance.", "字节跳动"),
            ("com.baidu.", "百度"),
            ("com.sina.", "新浪"),
            ("com.netease.", "网易"),
            ("com.google.", "Google"),
            ("com.apple.", "Apple"),
            ("com.microsoft.", "Microsoft"),
            ("com.facebook.", "Meta"),
            ("com.meta.", "Meta"),
            ("com.amazon.", "Amazon"),
            ("com.spotify.", "Spotify"),
            ("org.telegram.", "Telegram"),
            ("com.openai.", "ChatGPT"),
            ("com.anthropic.", "Claude"),
            ("com.tencent.xin", "微信"),
            ("com.tencent.mqq", "QQ"),
        ]
        for (prefix, name) in rules where b.hasPrefix(prefix) || b.contains("." + prefix) {
            return name
        }
        return nil
    }

    nonisolated(unsafe) private static var proxyClass: AnyClass?

    /// Ask LaunchServices for a localized display name of a known bundle id.
    /// `+applicationProxyForIdentifier:` answers inside the sandbox even when
    /// enumerating LSApplicationWorkspace is denied (verified in worse_finder).
    public static func launchServicesName(for bundleId: String) -> String? {
        guard !bundleId.isEmpty else { return nil }
        if proxyClass == nil {
            proxyClass = NSClassFromString("LSApplicationProxy")
        }
        guard let cls = proxyClass else { return nil }
        let clsObj: AnyObject = cls
        let sel = NSSelectorFromString("applicationProxyForIdentifier:")
        guard clsObj.responds(to: sel) else { return nil }
        guard let unmanaged = clsObj.perform(sel, with: bundleId as NSString) else { return nil }
        guard let proxy = unmanaged.takeUnretainedValue() as? NSObject else { return nil }
        for key in ["localizedName", "itemName"] {
            if let v = proxy.value(forKey: key) as? String {
                let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }
}

// MARK: - CSStore2 (bdsl) parser

public enum CSStoreIndex {
    struct Layout {
        let label: String
        let bundleSize: Int
        let bundleID: Int
        let container: Int
        let name: Int
        let displayName: Int
        let pluginSize: Int
        let pluginBundleID: Int
        let pluginContainer: Int
    }

    /// Same layouts as Erosion-CN CSStoreResolver.m (iOS 26 -> 27.2 variants).
    static let layouts: [Layout] = [
        Layout(label: "27.0", bundleSize: 0x250, bundleID: 0x0c, container: 0x68, name: 0x6c, displayName: 0x74,
               pluginSize: 0x118, pluginBundleID: 0x00, pluginContainer: 0x54),
        Layout(label: "26", bundleSize: 0x23c, bundleID: 0x0c, container: 0x64, name: 0x68, displayName: 0x70,
               pluginSize: 0x104, pluginBundleID: 0x00, pluginContainer: 0x50),
        Layout(label: "27.2", bundleSize: 0x25c, bundleID: 0x0c, container: 0x6c, name: 0x70, displayName: 0x78,
               pluginSize: 0x120, pluginBundleID: 0x00, pluginContainer: 0x58),
        Layout(label: "27.2b", bundleSize: 0x25c, bundleID: 0x10, container: 0x6c, name: 0x70, displayName: 0x78,
               pluginSize: 0x120, pluginBundleID: 0x04, pluginContainer: 0x58),
        Layout(label: "27.2c", bundleSize: 0x25c, bundleID: 0x0c, container: 0x6c, name: 0x70, displayName: 0x78,
               pluginSize: 0x120, pluginBundleID: 0x04, pluginContainer: 0x58),
        Layout(label: "27.2d", bundleSize: 0x25c, bundleID: 0x10, container: 0x6c, name: 0x70, displayName: 0x78,
               pluginSize: 0x120, pluginBundleID: 0x00, pluginContainer: 0x58),
        // 27.2 之后新增 8 字节字段（bundleID 后移）的两种常见排布
        Layout(label: "27.2e", bundleSize: 0x25c, bundleID: 0x14, container: 0x70, name: 0x74, displayName: 0x7c,
               pluginSize: 0x120, pluginBundleID: 0x08, pluginContainer: 0x5c),
        Layout(label: "27.2f", bundleSize: 0x25c, bundleID: 0x08, container: 0x68, name: 0x6c, displayName: 0x74,
               pluginSize: 0x120, pluginBundleID: 0x00, pluginContainer: 0x54),
    ]

    private static let maxStringID: UInt32 = 0x0100_0000
    private static let containerPrefix = "/var/mobile/Containers/Data/Application/"
    private static let pluginPrefix = "/var/mobile/Containers/Data/PluginKitPlugin/"

    struct Result {
        let containers: [String: String]
        let plugins: [String: String]
        let displayNames: [String: String]
        let bundleNames: [String: String]
        let layout: String
    }

    @inline(__always)
    private static func rd32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }

    private static func isValidRef(_ ref: UInt32) -> Bool {
        ref != 0 && (ref & 3) == 0 && (ref >> 2) < maxStringID
    }

    private static func readString(_ b: [UInt8], _ o: Int) -> String? {
        let n = b.count
        guard o >= 0, o + 8 <= n else { return nil }
        let len = Int(rd32(b, o + 4))
        guard len > 0, len < 0x800, o + 8 + len <= n else { return nil }
        if len % 4 != 0, o + 8 + len < n, b[o + 8 + len] != 0 { return nil }
        let start = o + 8
        for i in 0..<len where b[start + i] == 0 { return nil }
        return String(bytes: b[start..<(start + len)], encoding: .utf8)
    }

    private static func looksLikeBundleId(_ s: String) -> Bool {
        guard s.count >= 3, s.count <= 200, s.contains("."), !s.hasPrefix(".") else { return false }
        for c in s.utf8 {
            let ok = (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 46 || c == 45 || c == 95
            if !ok { return false }
        }
        return true
    }

    private static func sanitizeName(_ s: String?) -> String? {
        guard let s = s else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains(".app/") else { return nil }
        for u in trimmed.unicodeScalars {
            if u.value < 0x20 || u.value == 0x7f { return nil }
            if (0x200b...0x200f).contains(u.value) || (0x202a...0x202e).contains(u.value)
                || (0x2060...0x206f).contains(u.value) || u.value == 0xfeff { return nil }
        }
        guard trimmed.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return nil }
        return trimmed
    }

    private static func validUUIDContainer(_ varPath: String, prefix: String) -> Bool {
        guard varPath.hasPrefix(prefix) else { return false }
        let uuid = String(varPath.dropFirst(prefix.count))
        guard uuid.count == 36 else { return false }
        return UUID(uuidString: uuid) != nil
    }

    /// Parse raw "bdsl" bytes. Returns nil if no layout produced a mapping.
    public static func parse(_ data: Data) -> (containers: [String: String], displayNames: [String: String], layout: String, diagnostics: String)? {
        guard data.count >= 0x1000, data.count <= 64 * 1024 * 1024 else { return nil }
        let bytes = [UInt8](data)
        guard bytes.count >= 8, bytes[0] == 0x62, bytes[1] == 0x64, bytes[2] == 0x73, bytes[3] == 0x6c else {
            return nil
        }
        let n = bytes.count
        // "<string>" marks the string heap; later copies win over earlier drafts with the same id.
        var heapStart = 0
        let heapNeedle: [UInt8] = Array("<string>".utf8)
        if n > heapNeedle.count {
            var i = 0
            while i <= n - heapNeedle.count {
                if bytes[i] == heapNeedle[0] && bytes[i + 1] == heapNeedle[1] {
                    var match = true
                    for k in 2..<heapNeedle.count where bytes[i + k] != heapNeedle[k] { match = false; break }
                    if match { heapStart = i; break }
                }
                i += 1
            }
        }

        var bestContainers: [String: String] = [:]
        var bestPlugins: [String: String] = [:]
        var bestDisplay: [String: String] = [:]
        var bestBundleNames: [String: String] = [:]
        var bestLayout = "none"
        var bestTotal = 0
        var bestNames = 0

        let maxRecordSize = 0x25c

        for layout in layouts {
            var needed = Set<UInt32>()
            var bundleRecords: [[UInt32]] = []   // [bidRef, nameRef, dispRef, containerRef]
            var pluginRecords: [[UInt32]] = []

            var o = 0
            while o + 8 <= n {
                let size = Int(rd32(bytes, o + 4))
                if size == layout.bundleSize && o + 8 + size <= n {
                    let u = o + 8
                    let r: [UInt32] = [
                        rd32(bytes, u + layout.bundleID),
                        rd32(bytes, u + layout.name),
                        rd32(bytes, u + layout.displayName),
                        rd32(bytes, u + layout.container),
                    ]
                    if isValidRef(r[0]) {
                        bundleRecords.append(r)
                        for v in r where isValidRef(v) { needed.insert(v >> 2) }
                    }
                } else if size == layout.pluginSize && o + 8 + size <= n {
                    let u = o + 8
                    let p: [UInt32] = [
                        rd32(bytes, u + layout.pluginBundleID),
                        rd32(bytes, u + layout.pluginContainer),
                    ]
                    if isValidRef(p[0]), isValidRef(p[1]) {
                        pluginRecords.append(p)
                        needed.insert(p[0] >> 2); needed.insert(p[1] >> 2)
                    }
                }
                o += 4
            }
            guard !bundleRecords.isEmpty else { continue }

            var strings: [UInt32: String] = [:]
            var paths: [UInt32: String] = [:]
            var heapSeen = Set<UInt32>()
            var off = 0
            while off + 8 <= n {
                let sid = rd32(bytes, off)
                if sid != 0, sid < maxStringID, needed.contains(sid) {
                    if let s = readString(bytes, off) {
                        let inHeap = off >= heapStart
                        if s.hasPrefix("/") {
                            if paths[sid] == nil || inHeap {
                                if paths[sid] == nil { paths[sid] = s }
                            }
                        } else {
                            if strings[sid] == nil || (inHeap && !heapSeen.contains(sid)) {
                                strings[sid] = s
                                if inHeap { heapSeen.insert(sid) }
                            } else if strings[sid] != s && inHeap && heapSeen.contains(sid) {
                                strings[sid] = s
                            }
                        }
                    }
                }
                off += 4
            }

            var appMap: [String: String] = [:]
            var conflicts = Set<String>()
            var disp: [String: String] = [:]
            var bnames: [String: String] = [:]
            for r in bundleRecords {
                guard let bid = strings[r[0] >> 2], looksLikeBundleId(bid) else { continue }
                if let raw = paths[r[3] >> 2] ?? strings[r[3] >> 2] {
                    let p = IdentityPath.normalize(raw)
                    if validUUIDContainer(p, prefix: containerPrefix) {
                        if let old = appMap[p], old != bid {
                            conflicts.insert(p)
                        } else {
                            appMap[p] = bid
                        }
                    }
                }
                if let nm = sanitizeName(strings[r[1] >> 2]), bnames[bid] == nil { bnames[bid] = nm }
                if let dn = sanitizeName(strings[r[2] >> 2]), disp[bid] == nil { disp[bid] = dn }
            }
            for p in conflicts { appMap.removeValue(forKey: p) }

            var pluginMap: [String: String] = [:]
            for p in pluginRecords {
                guard let bid = strings[p[0] >> 2], looksLikeBundleId(bid),
                      let raw = paths[p[1] >> 2] ?? strings[p[1] >> 2] else { continue }
                let path = IdentityPath.normalize(raw)
                if validUUIDContainer(path, prefix: pluginPrefix), pluginMap[path] == nil {
                    pluginMap[path] = bid
                }
            }

            // 名字数量也算命中质量：同一个 total 下，名字更多的布局（bundleID 偏移正确）胜出。
            let total = appMap.count + pluginMap.count
            let nameCount = Set(disp.keys).union(bnames.keys).count
            let quality = total * 1_000_000 + nameCount
            let bestQuality = bestTotal * 1_000_000 + bestNames
            if quality > bestQuality { bestNames = nameCount
                bestTotal = total
                bestContainers = appMap
                bestPlugins = pluginMap
                bestDisplay = disp
                bestBundleNames = bnames
                bestLayout = layout.label
            }
        }

        guard bestTotal > 0 else { return nil }
        // Fold CSStore display / bundle names into display names (bundle name fallback).
        var names = bestDisplay
        for (bid, bn) in bestBundleNames where names[bid] == nil {
            names[bid] = bn
        }
        let diag = "布局 \(bestLayout)，\(bestContainers.count) 个应用容器 / \(names.count) 个应用名"
        return (bestContainers, names, bestLayout, diag)
    }
}

// MARK: - Inode locator for the LaunchServices csstore

public enum CSStoreLocator {
    private static func isLSStoreName(_ path: String) -> Bool {
        guard let slash = path.lastIndex(of: "/") else { return false }
        let name = path[path.index(after: slash)...]
        return name.hasPrefix("com.apple.LaunchServices-") && name.hasSuffix(".csstore") && name.count > 34
    }

    private static func baselineInode() -> UInt64? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(".adslayer_cs_probe_\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8)) else { return nil }
        defer { try? FileManager.default.removeItem(at: url) }
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_ino > 0 else { return nil }
        return UInt64(st.st_ino)
    }

    private final class FinderState: @unchecked Sendable {
        private let lock = NSLock()
        private let chunk: UInt64 = 32768
        private var nextChunk = 0
        private var stopped = false
        private var candidates: [String] = []
        let totalChunks: Int
        let maxInode: UInt64
        let started = Date()
        let timeLimit: TimeInterval

        init(maxInode: UInt64, timeLimit: TimeInterval) {
            self.maxInode = maxInode
            self.timeLimit = timeLimit
            self.totalChunks = Int((maxInode + chunk - 1) / chunk)
        }

        func claimChunk() -> Int? {
            lock.lock(); defer { lock.unlock() }
            if stopped || nextChunk >= totalChunks { return nil }
            let c = nextChunk; nextChunk += 1
            return c
        }

        func record(_ path: String, containerHosted: Bool) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if stopped { return true }
            if !candidates.contains(path) {
                if containerHosted { candidates.insert(path, at: 0) } else { candidates.append(path) }
            }
            if containerHosted || candidates.count >= 4 {
                stopped = true
                return true
            }
            return false
        }

        func timedOut() -> Bool {
            Date().timeIntervalSince(started) > timeLimit
        }

        func abort() {
            lock.lock(); stopped = true; lock.unlock()
        }

        func snapshot() -> [String] {
            lock.lock(); defer { lock.unlock() }
            return candidates
        }
    }

    /// Scan inodes top-down (freshly created/modified files sit near the
    /// baseline inode) to find the LaunchServices store without needing parent
    /// directory listing permission. Returns candidate paths, best first.
    public static func findLatest(maxInode: UInt64? = nil, timeLimit: TimeInterval = 12) -> [String] {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        var sym = dlsym(rtldDefault, "fsgetpath")
        if sym == nil, let h = dlopen("/usr/lib/system/libsystem_kernel.dylib", RTLD_NOW | RTLD_LOCAL) {
            sym = dlsym(h, "fsgetpath")
        }
        guard let sym = sym else { return [] }
        typealias FSGetPath = @convention(c) (UnsafeMutablePointer<CChar>, Int, UnsafeRawPointer, UInt64) -> Int
        let getPath = unsafeBitCast(sym, to: FSGetPath.self)

        var sfs = statfs()
        if statfs(NSHomeDirectory(), &sfs) != 0 && statfs("/private/var", &sfs) != 0 { return [] }
        let fsid = sfs.f_fsid

        let limit = maxInode ?? baselineInode() ?? 8_000_000
        guard limit > 0 else { return [] }
        let state = FinderState(maxInode: limit, timeLimit: timeLimit)
        let workers = 4
        let q = DispatchQueue.global(qos: .utility)
        let group = DispatchGroup()

        for _ in 0..<workers {
            group.enter()
            q.async {
                defer { group.leave() }
                let buf = UnsafeMutablePointer<CChar>.allocate(capacity: 1024)
                defer { buf.deallocate() }
                buf.initialize(repeating: 0, count: 1024)
                var localFsid = fsid
                while !state.timedOut() {
                    guard let c = state.claimChunk() else { return }
                    let offset = UInt64(c) * 32768
                    guard offset < limit else { return }
                    let last = limit - offset
                    let first = last > 32768 ? last - 32768 + 1 : 1
                    var ino = last
                    while ino >= first {
                        if (ino & 127) == 0 && state.timedOut() {
                            state.abort()
                            return
                        }
                        let n: Int = withUnsafePointer(to: &localFsid) { fp in
                            getPath(buf, 1024, UnsafeRawPointer(fp), ino)
                        }
                        if n > 0 {
                            let path = String(cString: buf)
                            if isLSStoreName(path) {
                                let hosted = path.contains("/Containers/")
                                if state.record(path, containerHosted: hosted) { return }
                            }
                        }
                        if ino == 1 { break }
                        ino -= 1
                    }
                }
                state.abort()
            }
        }
        _ = group.wait(timeout: .now() + timeLimit + 3)
        return state.snapshot()
    }
}

// MARK: - Loader

public enum AppIdentityLoader {
    /// Locate + read + parse the LaunchServices store using a worse_query
    /// sandbox extension. Returns an empty map (with a diagnostic) on failure.
    public static func load(mcm: MCM?, groupId: String, log: ((String) -> Void)? = nil) -> AppIdentityMap {
        let started = Date()
        guard let mcm = mcm else {
            let d = "MCM 不可用"
            log?("应用身份：\(d)")
            return AppIdentityMap(source: "none", diagnostics: d)
        }

        var candidates = CSStoreLocator.findLatest()
        if candidates.isEmpty {
            // Fallback: directly list the InternalDaemon container caches via a sandbox
            // extension (iOS 26/27 InternalDaemon children are reachable), avoiding the
            // inode walk when fsgetpath is restricted.
            candidates = directStoreCandidates(mcm: mcm, groupId: groupId)
        }
        guard let storePath = candidates.first else {
            let d = "未找到 LaunchServices csstore（回退 xattr）"
            log?("应用身份：\(d)")
            return AppIdentityMap(source: "none", diagnostics: d)
        }

        // Try every located store: grant the Caches dir first (that is the part
        // worse_query grants), then the container root and the file itself.
        var parsed: (containers: [String: String], displayNames: [String: String], layout: String, diagnostics: String)?
        var readPath = storePath
        outer: for candidate in candidates {
            let dirs = [(candidate as NSString).deletingLastPathComponent,
                        ((candidate as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent,
                        candidate]
            for target in dirs where !target.isEmpty {
                let handle = mcm.mint(groupId: groupId, targetPath: target)
                if handle >= 0 {
                    let data = try? Data(contentsOf: URL(fileURLWithPath: candidate))
                    mcm.release(handle: handle)
                    if let data = data, let p = CSStoreIndex.parse(data) {
                        parsed = p
                        readPath = candidate
                        break outer
                    }
                }
            }
        }

        guard let result = parsed else {
            let d = "csstore 读取/解析失败（无需扩展或布局不匹配）"
            log?("应用身份：\(d)，回退 xattr")
            return AppIdentityMap(source: "none", diagnostics: d)
        }

        // Enrich display names: LaunchServices localizedName first, then
        // CSStore names, then built-in table, then bundle-id nickname guess.
        var names: [String: String] = [:]
        let uniqueBundleIDs = Set(result.containers.values)
        let candidateIDs = Set(uniqueBundleIDs).union(result.displayNames.keys)
        for bid in candidateIDs {
            if let n = AppIdentityLookup.launchServicesName(for: bid), !n.isEmpty {
                names[bid] = n
            } else if let n = result.displayNames[bid], !n.isEmpty {
                names[bid] = n
            } else if let n = AppIdentityLookup.builtInDisplayName(bid) {
                names[bid] = n
            } else if let n = AppIdentityLookup.nickname(for: bid) {
                names[bid] = n
            }
        }
        // CSStore 里出现的应用名（即使该 App 没有数据容器）也保留，供分组/检索使用。
        for (bid, n) in result.displayNames where names[bid] == nil && !n.isEmpty {
            names[bid] = n
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        let diag = "\(result.diagnostics)，耗时 \(ms)ms（\((readPath as NSString).lastPathComponent)）"
        log?("应用身份：CSStore(\(result.layout)) \(diag)")
        return AppIdentityMap(containerToBundle: result.containers,
                              displayNames: names,
                              source: "CSStore \(result.layout)",
                              diagnostics: diag)
    }

    /// Read app identity (bundle id + display name) from a container that the caller
    /// has already given us sandbox access to (an active access token). Used during
    /// the scan, while each container is still authorized, to fill identities the
    /// CSStore / xattr fallback could not resolve.
    /// - Parameters:
    ///   - containerRoot: e.g. `/private/var/mobile/Containers/Data/Application/<UUID>`
    ///   - preferName: Current best display name; returned unchanged if nothing better.
    public static func probeContainer(_ containerRoot: String,
                                      preferName: String? = nil) -> (bundleId: String?, name: String?) {
        var bid: String? = Locate.bundleIdFromFilenames(container: containerRoot)
        var name: String? = nil
        if let dict = readContainerMetadata(containerRoot) {
            if bid == nil, let b = dict["MCMMetadataIdentifier"] as? String, looksLikeBundleIdString(b) {
                bid = b
            }
            if let data = dict["MCMMetadataInfoPlist"] as? Data,
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
               let info = plist as? [String: Any] {
                let n = (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String)
                let trimmed = n?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let t = trimmed, !t.isEmpty { name = t }
            }
        }
        if name == nil, let b = bid {
            name = AppIdentityLookup.launchServicesName(for: b)
                ?? AppIdentityLookup.builtInDisplayName(b)
                ?? AppIdentityLookup.nickname(for: b)
        }
        if let pref = preferName, !pref.isEmpty, name == nil { name = pref }
        return (bid, name)
    }

    private static func looksLikeBundleIdString(_ s: String) -> Bool {
        guard s.count >= 3, s.count <= 200, s.contains("."), !s.hasPrefix(".") else { return false }
        for c in s.unicodeScalars {
            let ok = (c.value >= 48 && c.value <= 57) || (c.value >= 65 && c.value <= 90)
                || (c.value >= 97 && c.value <= 122) || c.value == 46 || c.value == 45 || c.value == 95
            if !ok { return false }
        }
        return true
    }

    private static func readContainerMetadata(_ containerRoot: String) -> [String: Any]? {
        for name in [".com.apple.mobile_container_manager.metadata.plist",
                     "com.apple.mobile_container_manager.metadata.plist"] {
            let path = (containerRoot as NSString).appendingPathComponent(name)
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
                return dict
            }
        }
        return nil
    }

    /// Directly enumerate InternalDaemon container caches for LaunchServices csstore files.
    /// Sorted newest-mtime first. Returns `/var/...` normalized paths.
    static func directStoreCandidates(mcm: MCM, groupId: String) -> [String] {
        let base = "/private/var/mobile/Containers/Data/InternalDaemon"
        let handle = mcm.mint(groupId: groupId, targetPath: base)
        guard handle >= 0 else { return [] }
        defer { mcm.release(handle: handle) }
        let fm = FileManager.default
        guard let uuids = try? fm.contentsOfDirectory(atPath: base) else { return [] }
        var found: [(String, Date)] = []
        for u in uuids {
            let caches = base + "/" + u + "/Library/Caches"
            guard let names = try? fm.contentsOfDirectory(atPath: caches) else { continue }
            for n in names where n.hasPrefix("com.apple.LaunchServices-") && n.hasSuffix(".csstore") {
                let full = caches + "/" + n
                let date = (try? fm.attributesOfItem(atPath: full)[.modificationDate] as? Date) ?? Date.distantPast
                found.append((full, date))
            }
        }
        return found.sorted { $0.1 > $1.1 }.map { IdentityPath.normalize($0.0) }
    }
}
