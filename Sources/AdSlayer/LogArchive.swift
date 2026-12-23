import Foundation
import UIKit

/// 一次操作（扫描 / 导入 / 锁定 / 回滚）日志的分类顺序。
/// 分类基于实际产生的日志文本，不改动任何原始日志行。
enum LogCategory: Int, CaseIterable, Sendable {
    case environment = 1
    case containers = 2
    case scanning = 3
    case actions = 4
    case results = 5

    var title: String {
        switch self {
        case .environment: return "环境与授权"
        case .containers: return "容器定位"
        case .scanning: return "扫描与候选"
        case .actions: return "导入 · 锁定 · 回滚"
        case .results: return "结果与异常"
        }
    }

    static func of(_ text: String) -> LogCategory {
        // 0.2.8 的 `[tag]` 审计格式优先，其后是旧中文短句与老版 .log 里的英文文案，
        // 三条路径都要能归类，保持向后兼容。
        if text.hasPrefix("[fail]") || text.hasPrefix("[err]") || text.hasPrefix("[done]")
            || text.hasPrefix("[ok]") || text.hasPrefix("ERROR") || text.hasPrefix("错误")
            || text.hasPrefix("cancelled by user") || text.hasPrefix("已取消")
            || text.hasPrefix("done:") || text.hasPrefix("完成：") || text.hasPrefix("扫描完成")
            || text.hasPrefix("扫描已取消") || text.hasPrefix("扫描失败")
            || text.hasPrefix("回滚失败") || text.hasPrefix("锁定失败") || text.hasPrefix("mint 失败") {
            return .results
        }
        if text.hasPrefix("[boot]") || text.hasPrefix("[env]") || text.hasPrefix("[auth]")
            || text.hasPrefix("App Group =") || text.hasPrefix("组 ") || text.contains("parent mint")
            || text.contains("父目录") || text.hasPrefix("mint class-7 token") || text.hasPrefix("首容器 mint") {
            return .environment
        }
        if text.hasPrefix("[leak]") || text.hasPrefix("[probe]") || text.contains("pathleak")
            || text.hasPrefix("正在枚举容器路径") || text.hasPrefix("容器总数")
            || text.hasPrefix("应用身份") {
            return .containers
        }
        if text.hasPrefix("[init]") || text.hasPrefix("[scan]")
            || text.hasPrefix("escaped containers:") || text.hasPrefix("已逃逸容器") {
            return .scanning
        }
        return .actions
    }
}

struct LogCategoryGroup: Identifiable {
    let category: LogCategory
    let entries: [LogEntry]
    var id: Int { category.rawValue }
}

/// 一次会话 = 一个自包含的 .log 文件：头部是本次操作的元信息，
/// 正文按分类分节，节内按时间顺序逐条保留原始日志，不另建 sidecar。
enum LogArchive {
    nonisolated(unsafe) private static let metaFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    nonisolated(unsafe) private static let fileStampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    nonisolated(unsafe) private static let lineTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// 0.2.8：DateFormatter 不是线程安全的。启动时后台 `loadSessions()` 解析旧文件，
    /// 同时主线程可能 `write()` 新会话，共用同一个 formatter 会偶发崩溃；统一加锁。
    nonisolated(unsafe) private static let formatterLock = NSLock()

    private static func metaString(_ date: Date) -> String {
        formatterLock.lock(); defer { formatterLock.unlock() }
        return metaFormatter.string(from: date)
    }

    private static func stampString(_ date: Date) -> String {
        formatterLock.lock(); defer { formatterLock.unlock() }
        return fileStampFormatter.string(from: date)
    }

    private static func parseMeta(_ text: String) -> Date? {
        formatterLock.lock(); defer { formatterLock.unlock() }
        return metaFormatter.date(from: text)
    }

    private static func parseLineTime(_ text: String) -> Date? {
        formatterLock.lock(); defer { formatterLock.unlock() }
        return lineTimeFormatter.date(from: text)
    }

    static func directory() -> URL? {
        guard let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = base.appendingPathComponent("Logs", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            return nil
        }
    }

    /// 按固定分类顺序分组，节内保持原始时间顺序。
    static func groupedEntries(_ entries: [LogEntry]) -> [LogCategoryGroup] {
        var byCategory: [LogCategory: [LogEntry]] = [:]
        for entry in entries {
            byCategory[LogCategory.of(entry.text), default: []].append(entry)
        }
        return LogCategory.allCases.compactMap { cat in
            guard let items = byCategory[cat], !items.isEmpty else { return nil }
            return LogCategoryGroup(category: cat, entries: items)
        }
    }

    /// 渲染单个日志文件的完整内容。
    static func render(_ session: LogSession) -> String {
        let groups = groupedEntries(session.entries)
        var lines: [String] = [
            "# AdSlayer 日志会话",
            "# 标题: \(session.title)",
            "# 开始: \(metaString(session.startedAt))",
            "# 结束: \(metaString(session.endedAt))",
            "# 明细: \(session.entries.count) 条 / \(groups.count) 类",
            "#"
        ]
        for group in groups {
            lines.append("")
            lines.append("【\(group.category.rawValue)】\(group.category.title)（\(group.entries.count) 条）")
            for entry in group.entries {
                lines.append("\(entry.timeText)  \(entry.text)")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// 把一次会话从开始到结束的全部日志写入一个独立文件；返回文件 URL。
    @discardableResult
    static func write(_ session: LogSession) -> URL? {
        guard let dir = directory() else { return nil }
        let suffix = UUID().uuidString.prefix(6)
        let name = "AdSlayer-\(stampString(session.startedAt))-\(suffix).log"
        let url = dir.appendingPathComponent(name)
        do {
            try render(session).write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    /// 启动 App 时从磁盘恢复历史会话列表（每个 .log 文件对应一条会话）。
    static func loadSessions() -> [LogSession] {
        guard let dir = directory() else { return [] }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let files = urls
            .filter { $0.pathExtension == "log" && $0.lastPathComponent.hasPrefix("AdSlayer-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        return files.prefix(30).compactMap { parse($0) }
    }

    private static func parse(_ url: URL) -> LogSession? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var title = (url.lastPathComponent as NSString).deletingPathExtension
        var startedAt = Date()
        var endedAt = Date()
        var entries: [LogEntry] = []

        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("# 标题: ") {
                title = String(line.dropFirst("# 标题: ".count))
            } else if line.hasPrefix("# 开始: "),
                      let d = parseMeta(String(line.dropFirst("# 开始: ".count))) {
                startedAt = d
            } else if line.hasPrefix("# 结束: "),
                      let d = parseMeta(String(line.dropFirst("# 结束: ".count))) {
                endedAt = d
            } else if line.count > 10 {
                let head = String(line.prefix(8))
                if line.hasPrefix(head + "  "), let time = parseLineTime(head) {
                    entries.append(LogEntry(time: time, text: String(line.dropFirst(10))))
                }
            }
        }
        return LogSession(startedAt: startedAt, endedAt: endedAt,
                          title: title, entries: entries, fileURL: url)
    }

    /// 删除单个日志文件。
    static func delete(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// 清空全部历史日志文件。
    static func deleteAll() {
        guard let dir = directory() else { return }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for url in urls where url.pathExtension == "log" {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 分享单个日志文件（历史记录里的某一次操作）。
    static func share(_ url: URL) {
        let av = UIActivityViewController(activityItems: [url], applicationActivities: nil)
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
