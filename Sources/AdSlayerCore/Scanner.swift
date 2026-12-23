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
//   * Depth is bounded by ScanDepth (fast 4 / deep 7 / max 10 levels) and entries
//     per container are capped (4000 / 12000 / 30000); matching ad dirs are not recursed.
//   * Container identity (bundleId / display name) is resolved ONCE per
//     container instead of once per candidate directory.
//   * Streaming - reports progress and honours cancellation on every step.
//

import Foundation
import Darwin

/// 扫描深度三档：快速 / 深度 / 极致。
/// 深度值算的是「目录下钻层数」（root 为第 0 层，Library 是第 1 层，…），
/// 例如 `Library/Caches/Ads` 是第 3 层，需要深度 >= 3 才扫得到。
public enum ScanDepth: String, CaseIterable, Sendable {
    case fast
    case deep
    case max

    public var depthLimit: Int {
        switch self {
        case .fast: return 4
        case .deep: return 7
        case .max: return 10
        }
    }

    public var maxEntriesPerContainer: Int {
        switch self {
        case .fast: return 4000
        case .deep: return 12000
        case .max: return 30000
        }
    }

    public var title: String {
        switch self {
        case .fast: return "快速"
        case .deep: return "深度"
        case .max: return "极致"
        }
    }

    /// 三个模式的简短介绍（设置页分段控件下方的说明按当前选择显示）。
    public var summary: String {
        switch self {
        case .fast: return "4 层 · 每容器 4000 项（最快，日常够用）"
        case .deep: return "7 层 · 每容器 12000 项（推荐，多找一层嵌套缓存）"
        case .max: return "10 层 · 每容器 30000 项（最全，可能慢数倍）"
        }
    }
}

public struct ScanOptions: Sendable {
    public var depthLimit: Int = ScanDepth.fast.depthLimit
    public var maxEntriesPerContainer: Int = ScanDepth.fast.maxEntriesPerContainer
    public var progress: (@Sendable (Int, Int, String) -> Void)
    public var isCancelled: (@Sendable () -> Bool)

    public init(depthLimit: Int = ScanDepth.fast.depthLimit,
                maxEntriesPerContainer: Int = ScanDepth.fast.maxEntriesPerContainer,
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
        // 中国区常见开屏/聚合广告 SDK（对齐 Erosion-CN 内置词典）
        "gromore", "topon", "anythink", "tradplus", "windad", "jadyun", "beizi",
        "octopusad", "ubixad", "qumeng", "tanxad", "tanxsdk", "baidumobad",
        "baidusplashad", "bdsplashad", "ttadsdk", "ttadsplashsimplecache",
        "ksadcache", "ksad_cache", "csjadcache", "buadsdk", "gdtmobsdk",
        "gdtadcache", "gdtnetcache", "startadimage", "preloadimagead",
        "qq_ad_cache", "bd_ad_cache", "splashadsimplecache",
    ]
    static let weakKeywords: [String] = [
        "ad", "ads", "advert", "promo", "promotion", "banner", "sponsor", "popup",
        "market", "recommend",
    ]


    // MARK: - Curated per-app ad cache paths (ported from Erosion-CN appSpecificAdPaths)
    // 只在该 App 容器确实存在对应路径时才收录，命中即视为广告缓存（score 100）。
    static let appSpecificAdPaths: [String: [(relPath: String, zh: String)]] = [
        "com.sina.weibo": [
            ("Documents/wb_ad_cache", "微博开屏广告缓存"),
            ("Library/Caches/wb_ad_cache", "微博开屏广告缓存"),
            ("Documents/WBAdCache", "微博广告素材缓存"),
            ("Library/Caches/WBAdCache", "微博广告素材缓存"),
            ("Library/Caches/wbad_splash", "微博开屏素材"),
        ],
        "com.sina.weibolite": [
            ("Documents/wb_ad_cache", "微博轻享版广告缓存"),
            ("Library/Caches/wb_ad_cache", "微博轻享版广告缓存"),
            ("Library/Caches/WBAdCache", "微博广告缓存"),
        ],
        "com.zhihu.ios": [
            ("Library/Caches/ZHAdCache", "知乎开屏广告缓存"),
            ("Library/Caches/ZHSplashAd", "知乎开屏广告"),
            ("Documents/ZHAdCache", "知乎广告缓存"),
            ("Library/Caches/LaunchAdCache", "知乎启动广告缓存"),
        ],
        "com.netease.cloudmusic": [
            ("Library/Caches/NEAdCache", "网易云开屏广告缓存"),
            ("Library/Caches/AdCache", "网易云广告缓存"),
            ("Documents/AdCache", "网易云广告缓存"),
        ],
        "com.tencent.QQMusic": [
            ("Library/Caches/QMAdCache", "QQ音乐开屏广告缓存"),
            ("Documents/QMAdCache", "QQ音乐广告缓存"),
            ("Library/Caches/TADCache", "腾讯广告缓存 (TAD)"),
        ],
        "tv.danmaku.bilianime": [
            ("Library/Caches/SplashAd", "B站开屏广告缓存"),
            ("Library/Caches/BiliSplashAd", "B站开屏广告"),
            ("Documents/SplashAd", "B站开屏广告"),
        ],
        "com.bilibili.app.in": [
            ("Library/Caches/SplashAd", "B站国际版开屏广告"),
        ],
        "com.xingin.discover": [
            ("Library/Caches/XYAdCache", "小红书广告缓存"),
            ("Library/Caches/XHSSplashAd", "小红书开屏广告"),
        ],
        "com.taobao.taobao4iphone": [
            ("Documents/TBDocuments/bootImagebiz", "淘宝开屏启动配置 (bootImagebiz)"),
            ("Documents/TBDocuments/bootImageDoc", "淘宝开屏启动缓存 (bootImageDoc)"),
            ("Documents/TBDocuments/bootImagesDoc", "淘宝开屏启动缓存 (bootImagesDoc)"),
            ("Library/Caches/TanxAd", "阿里妈妈 Tanx 广告"),
            ("Library/Caches/TanxSDK", "阿里妈妈 Tanx SDK"),
            ("Documents/SplashAd", "淘宝开屏广告"),
        ],
        "com.taobao.fleamarket": [
            ("Library/Caches/TanxAd", "闲鱼 Tanx 广告缓存"),
            ("Library/Caches/SplashAd", "闲鱼开屏广告"),
        ],
        "com.360buy.jdmobile": [
            ("Library/Caches/startADImage", "京东开屏广告图片 (startADImage)"),
            ("Library/Caches/JADYun", "京东直投广告 SDK"),
            ("Library/Caches/JDAdSDK", "京东广告 SDK"),
        ],
        "com.jingdong.app.mall": [
            ("Library/Caches/startADImage", "京东开屏广告图片 (startADImage)"),
            ("Library/Caches/JADYun", "京东直投广告 SDK"),
            ("Library/Caches/JDAdSDK", "京东广告 SDK"),
        ],
        "com.meituan.imeituan": [
            ("Library/Caches/MTSplashAd", "美团开屏广告"),
            ("Library/Caches/SplashAd", "美团开屏广告缓存"),
        ],
        "com.dianping.dpscope": [
            ("Documents/splashes_new", "大众点评开屏广告 (splashes_new)"),
            ("Library/Caches/DPSplashAd", "大众点评开屏广告"),
            ("Library/Caches/SplashAd", "大众点评广告缓存"),
        ],
        "cn.10086.app": [
            ("Library/DownloadCenter", "中国移动开屏与推广素材 (DownloadCenter)"),
        ],
        "com.tencent.live4iphone": [
            ("Library/Caches/QAD/PreloadImageAdOrderCache", "腾讯视频 QAD 预加载广告"),
            ("Library/Caches/QAD/QADWatchHistoryAdCache", "腾讯视频 QAD 历史广告缓存"),
            ("Library/Caches/QAD/maxViewAdCacheFolderName", "腾讯视频 QAD 开屏闪屏广告"),
            ("Library/Caches/TAD/PushAdPendantCache", "腾讯视频 TAD 挂件推送广告"),
            ("Library/Caches/TADCache", "腾讯视频 TAD 广告缓存"),
            ("Documents/TADCache", "腾讯视频 TAD 文档广告缓存"),
        ],
        "com.dragon.read": [
            ("Documents/TTAdSplashSimpleCache", "番茄小说开屏广告缓存 (TTAdSplashSimpleCache)"),
        ],
        "ctrip.com": [
            ("Library/Caches/LoadingImages", "携程开屏启动图缓存 (LoadingImages)"),
        ],
        "ctrip.wireless": [
            ("Library/Caches/LoadingImages", "携程开屏启动图缓存 (LoadingImages)"),
        ],
        "com.autonavi.amap": [
            ("Library/Caches/AmapSplashAd", "高德开屏广告"),
            ("Library/Caches/SplashAd", "高德广告缓存"),
        ],
        "com.baidu.BaiduMobile": [
            ("Library/Caches/BaiduMobAd", "百度百青藤广告"),
            ("Library/Caches/BDAdCache", "百度开屏广告缓存"),
        ],
        "com.baidu.tieba": [
            ("Library/Caches/BaiduMobAd", "贴吧百青藤广告"),
            ("Library/Caches/TBAdCache", "贴吧广告缓存"),
        ],
        "com.baidu.netdisk": [
            ("Library/Caches/BaiduMobAd", "网盘百青藤广告"),
            ("Library/Caches/BDSplashAd", "网盘开屏广告"),
        ],
        "com.gemd.iting": [
            ("Library/Caches/XMLYAdCache", "喜马拉雅广告缓存"),
            ("Documents/XMLYAdCache", "喜马拉雅广告缓存"),
        ],
        "com.hupu.games": [
            ("Library/Caches/HupuAdCache", "虎扑开屏广告"),
        ],
        "com.douban.frodo": [
            ("Library/Caches/DoubanAdCache", "豆瓣开屏广告"),
        ],
        "com.cainiao.cnwireless": [
            ("Library/Caches/com.pinterest.PINDiskCache.CNLaunchSplashFileDiskCache", "菜鸟开屏广告缓存 (CNLaunchSplash)"),
        ],
    ]


    /// Exact lowercase folder-name -> Chinese ad SDK name (ported from Erosion-CN exactAdSDKMap).
    static let exactAdSDKNames: [String: String] = [
        "ksadsdk": "快手广告 SDK (KSAdSDK)",
        "ksadcache": "快手广告缓存",
        "ksad_cache": "快手广告缓存",
        "com.kwad.sdk": "快手联盟 (Kwad)",
        "kwadsdk": "快手联盟 SDK",
        "buadsdk": "穿山甲广告 (BUAdSDK)",
        "csjadsdk": "穿山甲广告 SDK",
        "csjadcache": "穿山甲广告缓存",
        "pangle_sdk": "穿山甲 Pangle SDK",
        "panglesdk": "穿山甲 Pangle SDK",
        "bytedancead": "字节广告缓存",
        "ttadsdk": "字节穿山甲 (TTAdSDK)",
        "pangolinad": "穿山甲广告 (Pangolin)",
        "gromoread": "GroMore 聚合广告",
        "gdtmobsdk": "腾讯优量汇 (GDTMobSDK)",
        "gdt_splash": "优量汇开屏缓存",
        "gdtsplash": "优量汇开屏缓存",
        "gdtadcache": "优量汇广告缓存",
        "gdtnetcache": "优量汇网络缓存",
        "tadcache": "腾讯广告缓存 (TADCache)",
        "tencentad": "腾讯广告缓存",
        "qq_ad_cache": "腾讯广告缓存",
        "ylhadsdk": "优量汇广告 SDK",
        "baidumobad": "百度百青藤广告",
        "bd_ad_cache": "百度广告缓存",
        "baidusplashad": "百度开屏广告",
        "bdsplashad": "开屏广告缓存 (BDSplashAd)",
        "beizisdk": "倍孜开屏广告 (BeiZi)",
        "beiziad": "倍孜广告缓存 (BeiZi)",
        "octopusad": "章鱼广告 (OctopusAd)",
        "jadyun": "京东直投广告 (JADYun)",
        "jdadsdk": "京东广告 SDK",
        "startadimage": "开屏广告图片缓存 (startADImage)",
        "ttadsplashsimplecache": "穿山甲开屏广告缓存 (TTAdSplashSimpleCache)",
        "sigmob": "Sigmob 广告 SDK",
        "windadsdk": "Sigmob / WindAd",
        "windad": "WindAd 广告缓存",
        "anythinksdk": "TopOn 聚合广告 (AnyThink)",
        "toponsdk": "TopOn 聚合广告 SDK",
        "tradplus": "TradPlus 聚合广告",
        "mintegral": "Mintegral 广告 SDK",
        "mtgadcache": "Mintegral 广告缓存",
        "tanxad": "阿里妈妈 Tanx 广告",
        "tanxsdk": "阿里妈妈 Tanx SDK",
        "sakuraad": "樱花广告 SDK",
        "ubixad": "优比客思广告 (UbixAd)",
        "qumengad": "趣盟广告 (QuMeng)",
        "googlemobileads": "Google Mobile Ads",
        "gadcache": "Google AdMob 缓存",
        "unityads": "Unity Ads 缓存",
        "unityadscache": "Unity Ads 缓存",
        "vunglecache": "Vungle 广告缓存",
        "vungle_cache": "Vungle 广告缓存",
        "applovin": "AppLovin 广告缓存",
        "chartboost": "Chartboost 广告缓存",
        "inmobicache": "InMobi 广告缓存",
        "ironsource": "ironSource 广告缓存",
        "splashad": "开屏广告缓存",
        "splashads": "开屏广告缓存",
        "splashadcache": "开屏广告缓存",
        "splash_ad": "开屏广告缓存",
        "splash_ads": "开屏广告缓存",
        "splashscreenad": "开屏广告缓存",
        "launchad": "启动开屏广告",
        "launchads": "启动开屏广告",
        "launchadcache": "启动广告缓存",
        "launch_ad": "启动广告缓存",
        "xhlaunchadcache": "XHLaunchAd 开屏广告",
        "xhlaunchad": "XHLaunchAd 开屏广告",
        "jwlaunchad": "JWLaunchAd 开屏广告",
        "openscreenad": "开屏广告目录",
        "open_screen_ad": "开屏广告目录",
        "adsplash": "开屏广告目录",
        "adcache": "应用内广告缓存",
        "adscache": "应用内广告缓存",
        "ad_cache": "应用内广告缓存",
        "ads_cache": "应用内广告缓存",
        "advertisingcache": "广告缓存目录",
        "startupad": "启动广告缓存",
        "startupads": "启动广告缓存",
        "bootad": "开机广告缓存",
        "wb_ad_cache": "微博开屏广告缓存",
        "wbadcache": "微博广告缓存",
        "zhadcache": "知乎广告缓存",
        "xyadcache": "小红书广告缓存",
        "qmadcache": "QQ音乐广告缓存",
        "xmlyadcache": "喜马拉雅广告缓存",
        "com.pinterest.pindiskcache.cnlaunchsplashfilediskcache": "菜鸟开屏广告缓存 (CNLaunchSplash)",
    ]

    public init() {}

    /// Enumerate candidate directories under each app container.
    /// `containerRoots` is obtained from an escape-capable enumerator; on-device
    /// that's `/private/var/mobile/Containers/Data/Application/*` reached after
    /// consuming the sandbox extension token.
    public func scan(containerRoots: [String], options: ScanOptions,
                     identity: AppIdentityMap? = nil) -> [Candidate] {
        var results: [Candidate] = []
        let total = containerRoots.count
        for (i, root) in containerRoots.enumerated() {
            if options.isCancelled() { break }
            options.progress(i, total, (root as NSString).lastPathComponent)
            autoreleasepool {
                enumerateContainer(root: root, options: options, identity: identity, into: &results)
            }
        }
        // 跨容器去重：同一路径只保留第一次命中（同一 App 多个容器出现相同相对路径时）。
        var unique: [Candidate] = []
        var seen = Set<String>()
        for c in results where seen.insert(IdentityPath.normalize(c.path)).inserted {
            unique.append(c)
        }
        // 排序：先按分数降序，再按应用名、路径，保证结果页分组稳定。
        options.progress(total, total, "done")
        return unique.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            let an = a.appName ?? a.bundleId ?? ""
            let bn = b.appName ?? b.bundleId ?? ""
            if an != bn { return an < bn }
            return a.path < b.path
        }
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

    private func enumerateContainer(root: String, options: ScanOptions,
                                    identity: AppIdentityMap?,
                                    into out: inout [Candidate]) {
        // Identity resolved once per container (was re-read per candidate dir).
        // Priority: CSStore map (bulk, no per-container permission needed) ->
        // xattr / metadata plist -> Library/Preferences filename heuristic.
        var bundleId = identity?.bundleId(forContainer: root)
        if bundleId == nil { bundleId = Locate.bundleId(forContainer: root) }
        var appName: String? = nil
        if let bid = bundleId, !bid.isEmpty {
            appName = identity?.displayName(forBundle: bid)
                ?? AppIdentityLookup.launchServicesName(for: bid)
                ?? AppIdentityLookup.builtInDisplayName(bid)
                ?? AppIdentityLookup.nickname(for: bid)
                ?? Locate.displayName(forBundle: bid)
        }
        if appName == nil { appName = Locate.appName(forContainer: root) }
        if appName == nil, let bid = bundleId, !bid.isEmpty {
            appName = AppIdentityLookup.nickname(for: bid)
        }
        // 兜底：容器此刻已有访问令牌，直接从 metadata plist / Preferences 文件名补齐身份。
        // CSStore 未命中或布局不匹配时，这一步能把绝大多数 App 的 bundleId/名字补回来。
        if bundleId == nil || bundleId?.isEmpty == true || appName == nil || appName?.isEmpty == true {
            let probed = AppIdentityLoader.probeContainer(root, preferName: appName)
            if bundleId == nil || bundleId?.isEmpty == true, let b = probed.bundleId, !b.isEmpty {
                bundleId = b
            }
            if appName == nil || appName?.isEmpty == true, let n = probed.name, !n.isEmpty {
                appName = n
            }
            if appName == nil || appName?.isEmpty == true, let b = bundleId, !b.isEmpty {
                appName = AppIdentityLookup.launchServicesName(for: b)
                    ?? AppIdentityLookup.builtInDisplayName(b)
                    ?? AppIdentityLookup.nickname(for: b)
            }
        }

        var count = 0
        let normalizedRoot = IdentityPath.normalize(root)
        var emitted = Set<String>()
        func normalized(_ p: String) -> String { IdentityPath.normalize(p) }

        /// 逐 App 定制路径（对齐 Erosion-CN appSpecificAdPaths）：仅在路径确实存在时收录。
        if let bid = bundleId, !bid.isEmpty, let specs = Self.appSpecificAdPaths[bid] {
            for spec in specs {
                if options.isCancelled() { return }
                let full = (root as NSString).appendingPathComponent(spec.relPath)
                var st = stat()
                guard lstat(full, &st) == 0 else { continue }
                let fmt = st.st_mode & S_IFMT
                let isDir = fmt == S_IFDIR
                guard isDir || fmt == S_IFREG else { continue }
                let key = normalized(full)
                guard emitted.insert(key).inserted else { continue }
                let (fc, bytes, samples) = isDir ? shallowStats(full) : (1, Int64(st.st_size), [])
                out.append(Candidate(
                    path: full, kind: isDir ? .directory : .file,
                    bundleId: bid, appName: appName,
                    score: 100, reasons: ["App 专属广告路径：\(spec.zh) (\(spec.relPath))"],
                    fileCount: fc, totalBytes: bytes, sampleNames: samples
                ))
            }
        }

        var stack: [(path: String, depth: Int)] = [(root, 0)]
        while let item = stack.popLast() {
            if count >= options.maxEntriesPerContainer || options.isCancelled() { return }
            guard let entries = Self.listDirectory(item.path) else { continue }
            for e in entries {
                if count >= options.maxEntriesPerContainer || options.isCancelled() { return }
                count += 1
                guard e.isDirectory else { continue }
                let p = item.path + "/" + e.name
                let key = normalized(p)
                // 逐 App 定制路径已收录的目录不再按启发式重复登记。
                if emitted.contains(key) { continue }
                let (score, reasons) = scoreDirectory(name: e.name, path: p)
                if score >= 40 {
                    let (fc, bytes, samples) = shallowStats(p)
                    emitted.insert(key)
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
        _ = normalizedRoot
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

    /// Erosion-CN `splitBoundaryTokens`：按分隔符 + camelCase 边界切分，不做子串匹配。
    static func boundaryTokens(of raw: String) -> [String] {
        var tokens: [String] = []
        var cur = ""
        let scalars = Array(raw.unicodeScalars)
        for i in scalars.indices {
            let s = scalars[i]
            if s == "_" || s == "-" || s == "." || s == " " {
                if !cur.isEmpty { tokens.append(cur.lowercased()); cur.removeAll(keepingCapacity: true) }
                continue
            }
            let isUpper = s.value >= 65 && s.value <= 90
            if isUpper && !cur.isEmpty {
                let prev = scalars[i - 1]
                let prevLower = prev.value >= 97 && prev.value <= 122
                let nextLower = (i + 1 < scalars.count) && (scalars[i + 1].value >= 97 && scalars[i + 1].value <= 122)
                if prevLower || nextLower {
                    tokens.append(cur.lowercased())
                    cur.removeAll(keepingCapacity: true)
                }
            }
            cur.unicodeScalars.append(s)
        }
        if !cur.isEmpty { tokens.append(cur.lowercased()) }
        return tokens
    }

    private func scoreDirectory(name: String, path: String) -> (Int, [String]) {
        let lower = name.lowercased()
        // Never flag Apple/system runtime cache names as ad folders
        // (SplashBoard / WebKit / Snapshots ...): locking those breaks apps.
        if Locker.protectedDirectoryNames.contains(lower) { return (0, []) }
        // Erosion-CN 精确词典：已知广告 SDK / 缓存目录名，直接给最高分。
        if let exact = Self.exactAdSDKNames[lower] {
            return (100, ["已知广告 SDK 目录：\(exact)"])
        }
        let rel = path.lowercased()
        let toks = Self.tokens(of: name)
        var score = 0
        var reasons: [String] = []
        // 强特征要求「整个 token 包含该关键词」或「关键词正好是 token」，
        // 避免 "tad" 命中 "Metadata" 这类子串误报。
        if let k = Self.strongKeywords.first(where: { k in
            toks.contains { $0 == k || $0.hasPrefix(k) || $0.hasSuffix(k) }
        }) {
            score += 70; reasons.append("目录名含广告关键词 '\(k)'")
        }
        // Erosion-CN 边界 token 规则：name 含独立 ad/ads + 修饰词
        // (sdk/splash/launch/cache/banner/interstitial/mob) 时也判为广告目录。
        if score == 0 {
            let boundary = Self.boundaryTokens(of: name)
            let hasAd = boundary.contains("ad") || boundary.contains("ads")
            let mods: Set<String> = ["sdk", "splash", "launch", "cache", "banner", "interstitial", "mob"]
            if hasAd, boundary.contains(where: { mods.contains($0) }) {
                score += 60; reasons.append("目录名含独立 ad/ads + 修饰词（sdk/splash/cache 等）")
            }
        }
        if let k = Self.weakKeywords.first(where: { toks.contains($0) }) {
            score += 35; reasons.append("目录名含弱广告词 '\(k)'")
        }
        // Typical ad caches live under these parents.
        if rel.contains("/library/caches/") || rel.contains("/tmp/") { score += 15; reasons.append("位于 Caches/tmp（广告 SDK 缓存常见位置）") }
        if rel.contains("/documents/") { score += 5; reasons.append("位于 Documents") }
        return (min(100, score), reasons)
    }
}

/// Pluggable identity lookup so Scanner stays testable off-device.
public enum Locate {
    nonisolated(unsafe) public static var bundleIdLookup: (String) -> String? = { Locate.metadataIdentifier(container: $0) }
    nonisolated(unsafe) public static var appNameLookup: (String) -> String? = { Locate.displayName(container: $0) }
    public static func bundleId(forContainer root: String) -> String? { bundleIdLookup(root) }
    public static func appName(forContainer root: String) -> String? { appNameLookup(root) }

    /// Diagnostics from the last xattr attempt (batch containers only); shown in scan log.
    /// 并发扫描时多个 worker 同时写诊断串，必须加锁（Swift String 非原子，并发写会踩内存）。
    nonisolated(unsafe) public static var lastXattrError: String {
        get { diagLock.lock(); defer { diagLock.unlock() }; return _lastXattrError }
        set { diagLock.lock(); _lastXattrError = newValue; diagLock.unlock() }
    }
    nonisolated(unsafe) private static var _lastXattrError: String = ""
    nonisolated(unsafe) private static let diagLock = NSLock()

    private static func pathVariants(_ container: String) -> [String] {
        let norm = IdentityPath.normalize(container)
        var out: [String] = []
        out.append(container)
        if norm != container { out.append(norm) }
        let priv = IdentityPath.privateVar(norm)
        if priv != norm { out.append(priv) }
        return out
    }

    private static func looksLikeBundleId(_ s: String) -> Bool {
        guard s.count >= 3, s.count <= 200, s.contains("."), !s.hasPrefix(".") else { return false }
        for c in s.unicodeScalars {
            let ok = (c.value >= 48 && c.value <= 57) || (c.value >= 65 && c.value <= 90)
                || (c.value >= 97 && c.value <= 122) || c.value == 46 || c.value == 45 || c.value == 95
            if !ok { return false }
        }
        return true
    }

    private static func value(fromIdentityRecord str: String) -> String? {
        // iOS >= 27.2 format: multi-line record containing "identifier: <bundle id>"
        if let line = str.split(separator: "\n").last(where: { $0.contains("identifier:") }) {
            let bid = line.replacingOccurrences(of: "identifier:", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if looksLikeBundleId(bid) { return bid }
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return looksLikeBundleId(trimmed) ? trimmed : nil
    }

    private static func xattrValue(_ path: String, key: String) -> String? {
        // two-phase getxattr so long values are never truncated by a fixed buffer.
        let opts = XATTR_NOFOLLOW
        let size = path.withCString { p in getxattr(p, key, nil, 0, 0, opts) }
        guard size > 0, size <= 64 * 1024 else { return nil }
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size + 1, alignment: 1)
        defer { buf.deallocate() }
        buf.initializeMemory(as: UInt8.self, repeating: 0, count: size + 1)
        let len = path.withCString { p in
            getxattr(p, key, buf, size, 0, opts)
        }
        guard len > 0 else { return nil }
        return String(cString: buf.assumingMemoryBound(to: CChar.self))
    }

    /// Bundle id from container extended attributes. Tries both path spellings
    /// (/var vs /private/var) and both xattr generations; returns nil silently
    /// when the sandbox blocks xattr reads or the attribute is absent.
    public static func xattrBundleId(container: String) -> String? {
        let keys = ["com.apple.containermanager.identifier", "com.apple.containermanager.identity"]
        var lastErrno: Int32 = 0
        for path in pathVariants(container) {
            for key in keys {
                if let raw = xattrValue(path, key: key) {
                    if let bid = value(fromIdentityRecord: raw) { return bid }
                } else {
                    lastErrno = errno
                }
            }
        }
        if lastErrno != 0 { lastXattrError = "errno \(lastErrno)" }
        // Sandbox fallback: mint an extension for the container root, then retry xattr.
        if let mint = mintAccess, let release = mint(container) {
            defer { release() }
            for path in pathVariants(container) {
                for key in keys {
                    if let raw = xattrValue(path, key: key), let bid = value(fromIdentityRecord: raw) {
                        return bid
                    }
                }
            }
        }
        return nil
    }

    /// Optional hook installed by the app layer: returns a block that, when called,
    /// mints a sandbox extension for a container path and returns a release closure.
    /// Used as a fallback when the container metadata plist / xattr is not readable
    /// directly under the app's own sandbox (e.g. other apps' containers).
    /// Protected by a lock: scan workers read it concurrently, the app layer writes it.
    nonisolated(unsafe) public static var mintAccess: ((String) -> (() -> Void)?)? {
        get { mintLock.lock(); defer { mintLock.unlock() }; return _mintAccess?.fn }
        set { mintLock.lock(); _mintAccess = newValue.map { (id: UUID(), fn: $0) }; mintLock.unlock() }
    }
    nonisolated(unsafe) private static var _mintAccess: (id: UUID, fn: (String) -> (() -> Void)?)? = nil
    nonisolated(unsafe) private static let mintLock = NSLock()

    /// 0.2.8：带令牌的安装 / 卸载。扫描结束时清理自己的令牌；若期间已有新扫描
    /// 装上新的钩子（id 不同），旧清理不会把它误清成 nil。
    @discardableResult
    public static func installMintAccess(_ fn: @escaping (String) -> (() -> Void)?) -> UUID {
        let id = UUID()
        mintLock.lock()
        _mintAccess = (id: id, fn: fn)
        mintLock.unlock()
        return id
    }

    public static func clearMintAccess(_ id: UUID) {
        mintLock.lock()
        if _mintAccess?.id == id { _mintAccess = nil }
        mintLock.unlock()
    }

    private static func readMetadataPlist(_ container: String) -> [String: Any]? {
        let file = ".com.apple.mobile_container_manager.metadata.plist"
        for root in pathVariants(container) {
            let path = (root as NSString).appendingPathComponent(file)
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { continue }
            if let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
                return dict
            }
        }
        // Sandbox fallback: mint an extension for the container root and retry.
        if let mint = mintAccess, let release = mint(container) {
            defer { release() }
            for root in pathVariants(container) {
                let path = (root as NSString).appendingPathComponent(file)
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { continue }
                if let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
                    return dict
                }
            }
        }
        return nil
    }

    /// Bundle identifier from a data container: xattr -> metadata plist -> Preferences filename.
    public static func metadataIdentifier(container: String) -> String? {
        if let bid = xattrBundleId(container: container) { return bid }
        if let dict = readMetadataPlist(container),
           let bid = dict["MCMMetadataIdentifier"] as? String,
           !bid.isEmpty {
            return bid
        }
        return bundleIdFromFilenames(container: container)
    }

    /// Last-resort heuristic verified by worse_finder: third-party apps store
    /// Library/Preferences/<bundleid>.plist and Saved Application State entries.
    public static func bundleIdFromFilenames(container: String) -> String? {
        let pref = (container as NSString).appendingPathComponent("Library/Preferences")
        if let names = try? FileManager.default.contentsOfDirectory(atPath: pref) {
            for n in names where n.hasSuffix(".plist") && !n.hasPrefix(".") && !n.hasPrefix("com.apple.") {
                let bid = String(n.dropLast(6))
                if looksLikeBundleId(bid) { return bid }
            }
        }
        let saved = (container as NSString).appendingPathComponent("Library/Saved Application State")
        if let names = try? FileManager.default.contentsOfDirectory(atPath: saved) {
            for n in names where n.hasSuffix(".savedState") {
                let bid = String(n.dropLast(11))
                if looksLikeBundleId(bid) { return bid }
            }
        }
        return nil
    }

    /// Display name carried inside the container metadata plist (rarely readable).
    public static func displayName(container: String) -> String? {
        guard let dict = readMetadataPlist(container) else { return nil }
        guard let data = dict["MCMMetadataInfoPlist"] as? Data,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let info = plist as? [String: Any] else { return nil }
        return (info["CFBundleDisplayName"] ?? info["CFBundleName"]) as? String
    }

    /// Display name for a known bundle id: LaunchServices -> built-in table.
    public static func displayName(forBundle bundleId: String) -> String? {
        AppIdentityLookup.launchServicesName(for: bundleId)
            ?? AppIdentityLookup.builtInDisplayName(bundleId)
            ?? AppIdentityLookup.nickname(for: bundleId)
    }
}
