# AdSlayer

基于 iOS 26.x 沙盒逃逸原语（`worse_query`）的「扫描 → 导出清单 → AI 判断 → 导回锁定」广告缓存处理工具。

> 这是**文件级**能力，不是进程注入或越狱。它能锁死广告落盘缓存（开屏/视频广告的本地素材），
> 无法拦截纯联网实时下发、直接内存渲染的广告。

## 目录

```
Sources/
  AdSlayerCore/          # 纯逻辑，无 UI
    QueryEngine.swift    # worse_query：class-7 MCM 查询 + sandbox token（对照上游实现）
    PathLeak.swift       # fsgetpath 按 inode 枚举容器路径（上游 pathleak 同算法）
    Models.swift         # Candidate / ScanReport / LockRecord
    Scanner.swift        # 有界深度枚举容器、关键词打分、进度回调
    Locker.swift         # 清空 + chmod 0555 + 只读占位；记录/回滚
    Exporter.swift       # JSON 导出/导入 + 给 AI 的 prompt 文本
  AdSlayer/              # SwiftUI App（遵循 Apple HIG）
    AdSlayerApp.swift    # AppModel：父目录一次 mint 快路径 / 逐容器 mint 并发扫描
    Views.swift          # 扫描 / 清单（搜索、筛选）/ 锁定（单条回滚）三页
    Assets.xcassets      # AppIcon（1024 单尺寸）
Config/
  Info.plist
  AdSlayer.entitlements  # 必须把你的 App Group 填进去
scripts/
  gen_project.py         # 从 Sources 生成 AdSlayer.xcodeproj（含 framework 链接+嵌入）
  lint.py                # 静态自检（括号/结构）
  scan_report.py         # 离线打分 + lock 模拟
```

## 构建

GitHub Actions：**仅手动触发**（`workflow_dispatch`，不监听 push）跑 `.github/workflows/build-ipa.yml`。
runner 为 `macos-26-intel`（x64；同为 macOS 26，自带 iOS 26.5 SDK，与目标设备 iOS 26.5.1 对齐）。
选 Intel 而非 arm64：arm64 托管池长期容量不足，job 排队 15 分钟即被回收；Intel 池容量充足。
产物架构由 SDK + `-destination generic/platform=iOS` 决定，与构建机 CPU 无关，仍是 arm64 iOS App，产物完全一致。
（`macos-15` 最高只有 Xcode 26.3 + iOS 26.2 SDK 且 2027-11 停支持，故不再使用。）
workflow 会自动挑选已安装的最高 Xcode 26.x，
构建时关闭签名并清空 entitlements（`CODE_SIGN_ENTITLEMENTS=""`，避免占位 App Group 干扰构建），
用 `ditto` 打包保留 framework 符号链接（打包前仅 `test -d` 防空包），产物为未签名 `AdSlayer-unsigned.ipa`
（artifact `AdSlayer-unsigned-ipa`，保留 14 天）；失败时额外上传 `build.log`。本地构建：

```bash
xcodebuild -project AdSlayer.xcodeproj -scheme AdSlayer -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="" DEVELOPMENT_TEAM="" build
```

改了 `Sources/` 下文件清单后要重跑 `python3 scripts/gen_project.py` 生成工程。

## 工作流

1. 在签名工具（SideStore / AltStore / Feather / Impactor…）里给 App 配置 App Group，
   **并与 `AdSlayer.entitlements` 的 `com.apple.security.application-groups` 值保持一致**。
2. 打开 App → 扫描（快速/深度）→ 进度条跑完得到候选列表。
3. 清单页「导出」→「导出给 AI（精简 JSON）」（`adslayer-ai-*.json`，最多 600 条按分数排序，短键省 token）
   或「拷贝 AI 提示词」（内置判断标准与输出格式）；也可「导出完整 JSON」留档排查。
4. 把精简 JSON 发给 AI。AI 只需返回 `{"locked": ["/路径1", "/路径2"]}`（也兼容纯路径数组、
   全量 report、带 `locked` 的候选数组；自动剥离 markdown 代码块、容忍 `/var` 与 `/private/var` 混用）。
5. 清单页「导入」：与当前扫描报告按路径合并（补全 app/bundle 元数据），自动跳到清单页；
   可搜索、只看已标记、左滑单条标记或右上角「批量」全选/取消。
6. 锁定页「按清单锁死已标记目录」（二次确认）。已锁过的路径会自动跳过，不会覆盖原始权限记录。
7. 出问题可用「回滚全部」或每条记录旁的「恢复」（恢复原权限并清掉 `.adslayer-lock` 占位；
   锁定记录持久化，重启 App 后仍可回滚）。

## 扫描性能策略

- 先尝试对 `Data/Application` 父目录 mint 一次：若扩展覆盖子树，一个 token 扫全部容器（快路径）。
  **iOS 26 通常不允许对 App 容器父目录签发扩展**（上游 worse_query 的 `ContentView.swift` 注释：
  父目录扩展只在 AppGroup 与 iOS 27 的 System 目录可用），因此这一步失败是预期内的。
- 父目录拿不到容器列表时，自动改用 `PathLeak`（与上游 `pathleak.m` 同算法：`statfs` 取 fsid，
  用 `fsgetpath` 按 inode 1…N 反查 `/var/mobile/Containers/Data/Application/*` 的直接子项），
  再逐容器 mint → 最多 4 个扫描并发（`DispatchSemaphore` 限流）→ 扫完立即 `release(handle:)`。
- 目录枚举用 `opendir/readdir` 的 `d_type`，普通文件不再 `lstat`；每容器 metadata（bundleId/应用名）只解析一次。
- 有界：默认深度 4 / 每容器 4000 项；深度 6 / 12000 项；命中广告目录后不再向下递归。
- 取消扫描会保留已完成容器的候选并回到界面，不会卡在「扫描中」。
- 扫描、导入、锁定期间通过 `beginBackgroundTask` 申请短暂后台时间；仍建议保持前台。
- 扫描结束时释放所有扩展句柄；**锁定 / 回滚前会重新 mint**（`mintAccessHandles`），
  否则没有扩展时 `chmod` / 删除会被沙盒拒绝。

## 路径安全（可锁范围）

- 只能锁 `/var/mobile/Containers/Data/Application/<UUID>/Library/Caches/...` 或 `.../tmp/...`
  下的目录（`Locker.isSafeToLock`）；容器根目录、`Documents`、`Library/Preferences`、系统目录、
  含 `..` 的路径都会在锁定和导入时被拒绝，避免被 AI/JSON 误写路径后清空真实数据。
- 锁定顺序：先写只读占位 + `chmod 0555` 验证成功后才清空内容，最后再次校验 0555；任一步失败恢复原权限。

## 关键限制（务必读）

- **只能锁目录级**：`chmod 0555` 让广告 SDK 写不进素材 → 开屏广告不弹。
  锁单个文件（0444）基本无效（SDK 下次会重建同名文件）。
- **纯联网广告拦不了**：权限层管不到网络；需要的话配 DNS 层过滤（如 AdGuard DNS）。
- **部分 App 会换目录/闪退**：SDK 写盘失败可能换目录或产生异常，需回滚或再锁新目录。
- **签名必须保留 App Group**：普通免费重签会丢 entitlement，逃逸直接失效。
- `MCM.mint()` 本身是串行的（同一 App Group 的 `Library/Caches` 路径被复用），单次查询超时 8 秒；
  并发只发生在「已取得扩展后的扫描阶段」，每个容器各自持有句柄（`release(handle:)`）。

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

> flag 选择严格照上游 `worse_query/ContentView.swift`：只有目标路径包含
> `/var/mobile/Containers/Shared/AppGroup` **且** 系统主版本 == 26 时才用
> `0x0000000800000000`（alt flags）；其余（含所有 App 数据容器、iOS 27 的 AppGroup）一律用
> `0x0000008000000000`。`container_copy_sandbox_token` 返回的是 malloc 字符串，用 `free()` 释放
> （不是 xpc 对象，误用 `xpc_release` 会崩溃）。App 内日志会用 `MCM.describe(code)` 显示可读原因。

## 编译验证

本仓库用 GitHub Actions macOS runner（`macos-26-intel` + 自动切换 Xcode 26.x）实际编译验证，
产物为未签名 IPA，需自行签名（签名时须保留 App Group entitlement）。

打包步骤带两条回归校验：`otool -L` 拒绝任何非系统/非 `@rpath` 的绝对依赖；
`otool -D` 确认 `AdSlayerCore` 的 install name 为 `@rpath/...`（此前漏设
`DYLIB_INSTALL_NAME_BASE=@rpath` 导致安装后点击即闪退）。

`scripts/lint.py` 里的 spec guards 会把上述关键事实锚定住（上游常量、`free(token)`、
pathleak 回退、锁定前重新 mint、rpath 设置、workflow 校验），改坏即报错。
