# AdSlayer

基于 iOS 26.5.1 沙盒逃逸原语（`worse_query` 为主、`hotd0g` 为后备）的“扫描 → 导出清单 → AI 判断 → 导回锁定”广告缓存处理工具。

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
    Exporter.swift       # JSON + 给 AI 的 prompt 文本
  AdSlayer/              # SwiftUI App
    AdSlayerApp.swift    # AppModel：mint token → 枚举 → scan → report
    Views.swift          # 扫描（进度条）/ 清单 / 锁定 三页
Config/
  Info.plist
  AdSlayer.entitlements  # 必须把你的 App Group 填进去
```

## 工作流

1. 在签名工具（SideStore / AltStore / Feather / Impactor…）里给 App 配置 App Group，
   **并与 `AdSlayer.entitlements` 里 `com.apple.security.application-groups` 的值保持一致**。
2. 打开 App → 扫描（快速/深度）→ 进度条跑完得到候选列表。
3. 清单页「导出」→ 生成 `adslayer-scan-*.json` → 发给 AI（Exporter 里附了 prompt 模板）。
4. AI 把要锁的项 `locked` 改成 `true`，回传 JSON。
5. 清单页「导入AI清单」→ 锁定页「按清单锁死已标记目录」。
6. 出问题可用「回滚（恢复权限）」。

## 关键限制（务必读）

- **只能锁目录级**：`chmod 0555` 让广告 SDK 写不进素材 → 开屏广告不弹。
  锁单个文件（0444）基本无效（SDK 下次会重建同名文件）。
- **纯联网广告拦不了**：权限层管不到网络；需要的话配 DNS 层过滤（AdGuard DNS 等）。
- **部分 App 会换目录/闪退**：SDK 写盘失败可能换目录（如 `Documents/TADCache`）或产生异常，
  需回滚或再锁新目录。
- **签名必须保留 App Group**：普通免费重签会丢 entitlement，逃逸直接失效。
- **hotd0g 的后备实现是占位**：上游 PoC 是 Xcode 工程，需你按 `lostfnm/hotd0g` 把
  `com.apple.siri.VoiceShortcuts.xpc` 的书签解析接进 `Hotd0gEngine.tryResolve`；
  当前主路径用 worse_query。

## 未在本沙箱验证

本机没有 Xcode / iOS SDK，只有 Clang，所以**没有真正编译成 IPA**——只做了括号/结构静态检查。
需要在装了 Xcode 的 Mac（或 CI）上打开工程、填 App Group、选签名，才能 `xcodebuild archive`。
