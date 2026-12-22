# AdSlayer

基于 iOS 26.x 沙盒逃逸原语（`worse_query` 为主、`hotd0g` 为后备）的「扫描 → 导出清单 → AI 判断 → 导回锁定」广告缓存处理工具。

> 这是**文件级**能力，不是进程注入或越狱。它能锁死广告落盘缓存（开屏/视频广告的本地素材），
> 无法拦截纯联网实时下发、直接内存渲染的广告。

## 目录

```
Sources/
  AdSlayerCore/          # 纯逻辑，无 UI
    QueryEngine.swift    # worse_query：class-7 MCM 查询 + sandbox token
    Hotd0gEngine.swift   # hotd0g 后备（接口占位，需按上游 PoC 接 XPC 桥）
    Models.swift         # Candidate / ScanReport / LockRecord
    Scanner.swift        # 有界深度枚举容器、关键词打分、进度回调
    Locker.swift         # 清空 + chmod 0555 + 只读占位；记录/回滚
    Exporter.swift       # JSON 导出/导入 + 给 AI 的 prompt 文本
  AdSlayer/              # SwiftUI App
    AdSlayerApp.swift    # AppModel：逐容器 mint → 扫描 → release
    Views.swift          # 扫描（进度条）/ 清单 / 锁定 三页
Config/
  Info.plist
  AdSlayer.entitlements  # 必须把你的 App Group 填进去
scripts/
  gen_project.py         # 从 Sources 生成 AdSlayer.xcodeproj（含 framework 链接+嵌入）
  lint.py                # 静态自检（括号/结构）
  scan_report.py         # 离线打分 + lock 模拟
```

## 构建

GitHub Actions：`workflow_dispatch` 跑 `.github/workflows/build-ipa.yml`，runner 为 `macos-15`，
产物为未签名 `AdSlayer-unsigned.ipa`（artifact `AdSlayer-unsigned-ipa`）。
本地构建：

```bash
xcodebuild -project AdSlayer.xcodeproj -scheme AdSlayer -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" build
```

改了 `Sources/` 下文件清单后要重跑 `python3 scripts/gen_project.py` 生成工程。

## 工作流

1. 在签名工具（SideStore / AltStore / Feather / Impactor…）里给 App 配置 App Group，
   **并与 `AdSlayer.entitlements` 的 `com.apple.security.application-groups` 值保持一致**。
2. 打开 App → 扫描（快速/深度）→ 进度条跑完得到候选列表。
3. 清单页「导出」→ 生成 `adslayer-scan-*.json` → 发给 AI（`Exporter.promptText` 里有 prompt 模板）。
4. AI 把要锁的项 `locked` 改成 `true`，回传 JSON（全量 report 或仅候选数组均可导入）。
5. 清单页「导入AI清单」→ 锁定页「按清单锁死已标记目录」。
6. 出问题可用「回滚（恢复权限）」（恢复原权限并清掉 `.adslayer-lock` 占位）。

## 关键限制（务必读）

- **只能锁目录级**：`chmod 0555` 让广告 SDK 写不进素材 → 开屏广告不弹。
  锁单个文件（0444）基本无效（SDK 下次会重建同名文件）。
- **纯联网广告拦不了**：权限层管不到网络；需要的话配 DNS 层过滤（如 AdGuard DNS）。
- **部分 App 会换目录/闪退**：SDK 写盘失败可能换目录或产生异常，需回滚或再锁新目录。
- **签名必须保留 App Group**：普通免费重签会丢 entitlement，逃逸直接失效。
- **hotd0g 的后备实现是占位**：上游 PoC（`lostfnm/hotd0g`）需把
  `com.apple.siri.VoiceShortcuts.xpc` 的书签解析接进 `Hotd0gEngine.tryResolve`；
  当前主路径用 worse_query。
- 同一时刻 `MCM.mint()` 是串行的（同一 App Group 的 `Library/Caches` 路径被复用），
  单次查询超时 8 秒。

## worse_query 错误码（`MCM.mint` 返回值）

| 值 | 含义 |
|---|---|
| ≥0 | sandbox extension 句柄（用完调 `release()`） |
| -255 | 目标路径不存在（lstat 失败） |
| -1 | App Group 不可用（entitlement 没配对） |
| -2 | group id 字符串创建失败 |
| -3 | MCM query 创建失败 |
| -4 | 符号链接创建失败 |
| -5 | containermanagerd 拒绝查询 |
| -6 | 未签发 sandbox token |
| -7 | `sandbox_extension_consume` 失败 |
| -8 | 查询超时（8s） |

## 编译验证

本仓库用 GitHub Actions macOS runner（`macos-15`，Xcode 16）实际编译验证，
产物为未签名 IPA，需自行签名（签名时须保留 App Group entitlement）。
