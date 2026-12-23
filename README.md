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
    Scanner.swift        # 有界深度枚举容器、关键词/词典打分、逐 App 定制路径、进度回调
    AppIdentity.swift    # 容器 UUID → Bundle ID / 应用名（LaunchServices CSStore + xattr 回退）
    Locker.swift         # 清空 + chmod 0555 + 只读占位；白名单；记录/回滚
    Exporter.swift       # JSON 导出/导入 + 给 AI 的 prompt 文本
  AdSlayer/              # SwiftUI App（遵循 Apple HIG）
    AdSlayerApp.swift    # AppModel：扫描调度 / 会话打包日志 / 导入锁定回滚
    Views.swift          # 两页导航（扫描 / 结果）+ 右上角设置；Erosion 风格日志窗口
    LogArchive.swift     # 一次操作 = 一个 .log 文件，文件内按 5 类分节；落盘/恢复/删除/分享
    ScanArchive.swift    # 扫描清单持久化（Documents/Reports），注销/重启后仍可恢复/删除
    RespringView.swift   # 一键注销设备（WebKit 渲染压力，横向对比 Erosion 与 GestaltEdit）
    Assets.xcassets      # AppIcon（1024 单尺寸，暖橙棕渐变 + 45° 斜杠划过白色广告卡片，仿 Erosion 的极简图标风格）
Config/
  Info.plist
  AdSlayer.entitlements  # 必须把你的 App Group 填进去
scripts/
  gen_project.py         # 从 Sources 生成 AdSlayer.xcodeproj（含 framework 链接+嵌入）
  lint.py                # 静态自检 + spec guards（锚定上游常量/构建约束/UI 规则）
  prepush_check.py       # 推送编译前自检（强制，见「推送编译前自检」）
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
   候选按**应用大类分组**，展开应用后看具体广告文件夹。
   可搜索、只看已标记、左滑单条标记或右上角「批量」全选/取消；
   **「导出给 AI」始终包含全部候选，标记与批量按钮只影响「锁定」页的手动选择，不影响导出。**
6. **锁定前建议先注销设备（respring）一次**：应用多时逐个清后台很麻烦，respring 能一次清掉全部后台进程。
   已运行的 App 可能仍持有缓存文件句柄，POSIX 权限在 `open()` 时检查，注销后句柄关闭，锁定更彻底。
   首页「快捷操作」提供**「注销设备 (Respring)」按钮**（二次确认）。
   普通沙盒 App 没有进程控制权，因此不是 `killall SpringBoard`，而是用户空间 WebKit 渲染压力机制
   （横向对比 Erosion `Respring.swift` 与 GestaltEdit `NeoSpringView.swift` 后采用后者修正的 JS 开关写法）；
   它不是稳定 Apple API，可能随 iOS 更新失效，且会关闭包括 AdSlayer 在内的所有 App，失败时可点「取消」退出黑屏。
7. 到「结果」页底部「执行锁定」→「按清单锁死已标记目录」（二次确认）。已锁过的路径会自动跳过，不会覆盖原始权限记录。
8. 出问题可用「回滚全部」或每条记录旁的「恢复」（恢复原权限并清掉 `.adslayer-lock` 占位；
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

## 应用身份解析（横向对比后的选型）

**结果页此前「全都归入未知应用 / 只是文件夹列表」的根因**：旧版扫描数据 576 条候选的
`bundleId` / `appName` 全部为 nil（xattr 在沙盒下读取被拒，且没有备用身份通道），
分组键退化为 `"未知应用"`。本版新增 `AppIdentity.swift` 并接入 `AppModel.startScan`：

1. **LaunchServices CSStore2（主通道）**：`CSStoreLocator.findLatest` 用 `fsgetpath` 在 inode 空间
   定位 `com.apple.LaunchServices-*-v2.csstore`（`InternalDaemon/<UUID>/Library/Caches/`），
   用 worse_query `mint` 获取 `Library/Caches` 读权限后读取并解析 `bdsl` 魔数数据库；
   `CSStoreIndex.parse` 支持 iOS 26 / 27.0 / 27.2（含 27.2b/c/d 变体）六种 bundle record 布局，
   从容器字符串字段还原 `容器 UUID → bundle id` 与 CSStore 内置应用名。读取设 6 秒超时，
   避免 csstore 被锁时卡住扫描。
2. **容器 xattr（回退）**：`Locate.xattrBundleId` 同时尝试 `com.apple.containermanager.identifier`
   与 `com.apple.containermanager.identity`（iOS ≥ 27.2 为多行记录，取 `identifier:` 行），
   覆盖 `/var` 与 `/private/var` 两种路径拼写，两阶段 `getxattr` 不截断。
3. **metadata plist / 文件名（兜底）**：`.com.apple.mobile_container_manager.metadata.plist` 的
   `MCMMetadataIdentifier` / `MCMMetadataInfoPlist`，再不行才用 `Library/Preferences/<bundleid>.plist`、
   `Saved Application State/<bundleid>.savedState` 文件名。
4. **显示名**：`LSApplicationProxy.applicationProxyForIdentifier:`（沙盒内可应答）→ CSStore 名 →
   内置常见系统 / 中国区 App 中文名表；都没有时显示 Bundle ID，不把 Bundle ID 冒充中文应用名。
5. 扫描结果按应用池 `AppBucket` 分组（`bundleId` 为稳定键、`appName` 为标题），跨容器去重、
   按分数 + 应用名排序，结果页按应用折叠展示。

### Erosion / Erosion-CN 广告锁定与白名单调研结论（本版已吸收）

- **已采纳**：白名单存储 + 默认防闪退 App；`neverTouchOrDescend` 保护目录；`exactAdSDKMap`
  精确词典（88 项，覆盖 KSAdSDK / 穿山甲 / 优量汇 / 百度百青藤 / TopOn / TradPlus / GroMore /
  Sigmob / Mintegral / 章鱼 / 倍孜 / Tanx 等）；`appSpecificAdPaths` 按 App 定制路径（27 个 App、66 条，
  如腾讯视频 TADCache/QAD、微博 wb_ad_cache、知乎 ZHAdCache、京东 startADImage 等）；
  Erosion-CN 边界 token 规则（`ad/ads` + 修饰词）；目录锁定「先 0755 → 清空 → 哨兵 → 0555 → 校验」顺序；
  AppGroup 容器安全边界与系统前缀黑名单；`shouldIgnoreContainerID` 等。
- **未采纳 / 差异说明**：Erosion-CN 的 `applySingleFileReadOnlyLock` 会把单文件配置截断为最小空负载
  （0444）；AdSlayer 只对**目录**做「清空 + 只读」，单文件保持「仅 0444」（清空配置有让 App 无法启动的风险，
  且现网候选以目录为主）。哨兵文件名不同：AdSlayer 用 `.adslayer-lock`，Erosion-CN 用 `.erosion_adlock`——
  两者互不识别；AdSlayer 清理时会同时保留两种哨兵，但不会把 `.erosion_adlock` 当作自己锁的标记。
- **已知固有局限（与 Erosion 相同）**：纯联网实时下发、内存渲染的广告权限层拦不住；部分 App 锁死目录后会
  换目录或闪退（这正是白名单存在的意义）。


（早期调研）`MCM.mint()` 固定给 `Library/Caches`（`partCaches = 3`）签扩展，拿不到容器根 metadata plist，
因此必须另找通道解析应用身份。对比过四条路径：

| 通道 | 得到的 | 结论 |
|---|---|---|
| `getxattr com.apple.containermanager.identifier` / `identity` | Bundle ID | 上游 `worse_query`、Erosion、Filos 共同验证；普通沙盒可读 ✅ 采用 |
| 容器根 `.com.apple.mobile_container_manager.metadata.plist` 的 `MCMMetadataInfoPlist` | 本地化应用名（`CFBundleDisplayName` / `CFBundleName`） | 当前 `partCaches=3` 读不到；保留作自动升级 ⚠️ |
| `LSApplicationWorkspace` / `LSApplicationProxy.localizedName` | 本地化应用名 | 私有 API + 平台权限（`canmaplsdatabase`），自签 App 不可用 ❌ |
| `LSCopyApplicationURLsForBundleIdentifier` | — | Apple 文档标注仅 macOS 10.10–12，iOS 不存在 ❌ |

Erosion 文件浏览器实际是把 xattr 返回的 **Bundle ID 直接当成容器显示名**（`FileItemHelpers.swift`），
并非中文本地化应用名。AdSlayer 不照搬这个做法：分组主键用稳定的 Bundle ID，显示标题优先用
CSStore / `LSApplicationProxy` 提供的本地化名称，再退到内置中文名表；都拿不到时才显示 Bundle ID，
不把 Bundle ID 冒充成中文应用名。`Locate.xattrBundleId` 相比参考实现做了两处改进：
两阶段 `getxattr` 动态取长度避免 512 字节截断；在 `identity` 的所有行中定位 `identifier:` 而非假定最后一行。

## 首页布局、导航、日志显示与版本管理

- **根视图直接采用 Erosion 的 UI 源码结构**：`ContentView` 是原生 `TabView` + `.tabItem`
  （两页：「扫描」/「结果」），iOS 26 由系统绘制悬浮 Liquid Glass 标签栏，不再自绘底部胶囊按钮。
- 每页各自 `NavigationStack` + `List(.insetGrouped)`（Erosion `ContentView` / `TweaksView` 结构）：
  首页 `HeaderLabel("日志", symbol: "apple.terminal")` 分区里是 `LogWindow` 套用 Erosion 的
  `TerminalPlatter`（250 高、`Color(.quaternarySystemFill)`、`terminalRad` 圆角终端底板），
  0.2.5 起日志分区**不再有卡片外的 footer 状态行**；0.2.8 起抬头第一行是手机型号 + 系统版本同一行、第二行是启动自检结论；
  `HeaderLabel("操作", symbol: "gear")` 分区为原生 List 行按钮（开始/重新扫描、注销设备）——
  **已去掉首页「查看结果（N 项）」按钮**，结果通过底部「结果」标签页进入。
  设置入口是首页 toolbar 右上角齿轮 → `.sheet` 的 `SettingsView`（Erosion `SettingsView` 的
  `List` + `HeaderLabel` 分区 + `ToolbarLabel` 关闭按钮结构）。
- 组件结构移植自 `/tmp/Erosion` 源码：`HeaderLabel`（`App/UI/Lists/HeaderLabel.swift`）、
  `TerminalPlatter`（`App/UI/Lists/TerminalPlatter.swift`）、`ToolbarLabel`
  （`App/UI/Interactions/ToolbarLabel.swift`）；已移除自定义 `eros*` 配色与自定义字号体系，
  全部回到系统 List / Section / footer 样式。
- **日志窗口严格单行**：`lineLimit(1)` + `fixedSize(horizontal: true, vertical: false)` + 窗口右缘裁切，
  每行只对应一条日志，超长内容向右延伸并隐藏，不换行、不折叠、不产生横向滚动条；
  日志文案统一改成中文短句（如「组 group.xxx」「容器总数 302」「完成：576 个候选」），能放进窗口。
- **扫描模式三档**（`ScanDepth`）：快速 4 层 / 每容器 4000 项、深度 7 层 / 12000 项（默认推荐）、
  极致 10 层 / 30000 项；深度按目录下钻层数计（`Library/Caches/Ads` 是第 3 层）。
  设置页「扫描选项」卡片内为一行 **「扫描模式」 + 右侧三段按钮**（快速 / 深度 / 极致），
  说明放在卡片**外面下方**的 Section footer（系统默认浅灰小字，与首版一致，不再占白框内一行）。
- **候选行里的胶囊不再只写一个数字**：改成「确认 / 高度嫌疑 / 可疑 + 分数」（如「高度嫌疑 70」），
  点击候选行弹出中文原因（`reasons`），列表里不再堆英文注释。
- **复制 / 导出二合一**：结果页工具栏只有「复制」（精简 JSON + AI 提示词进剪贴板）与
  「导出」（同一份精简 JSON 存文件并分享），不再有导出格式菜单；已去掉「已锁记录」列表，
  回滚仍用「回滚全部」。
- 设置页的日志 / 扫描历史每行只有一行（标题 + 时间等要点），不显示文件名，也不再排两行；
  分享入口放进左滑操作（不再在行尾放小图标）。
- 日志历史记录、**扫描深度三档（快速 / 深度 / 极致）**、关于信息**全部收进「设置」**；
  扫描结果页负责搜索、导出/导入、标记、应用分组与执行锁定/回滚。
- `AppModel.logs` 为 `[LogEntry]`，每条带生成时间，统一经 `appendLog(_:)` 写入（上限 300 条）；
  首页终端窗只显示文本行（0.2.5 起不显示 `HH:mm:ss` 前缀），设置页日志文件详情仍显示逐条时间戳。
- **0.2.5：日志从顶部开始向下排（Yoson 风格）**：列表贴顶排列，不再把整块内容压到窗口底部；
  新日志到达时无动画滚到末尾（哨兵行），用户上滑回看旧日志时不会被强行拽回。
- **0.2.5：日志窗是统一终端（不分层）**：环境/状态与日志使用同一字号、同一底色、同一左边距，
  不再单独做灰底横幅与分隔线；日志行不带时间戳（错误红、实时进度青蓝、完成绿、其余主色），日志窗外不显示任何状态文字。
- **0.2.7：日志窗抬头只有两行**：第一行 `iPhone18,4 · iOS 26.5.1`（机型 `hw.machine` 与系统版本**同一行**），
  第二行只写当前环境状态 `当前环境已就绪……`（就绪时固定这句 + 六个点；准备中蓝、未就绪红），不显示软件版本、
  AdSlayer 字样、CPU/内存/组、状态/条数。状态由 `AppModel.runtimeState` / `RuntimeState` 在启动、扫描、mint 成功与收尾时更新。
- **0.2.8：打开 App 就做一次环境自检**：`runBootProbe()` 在磁盘数据加载完成后立刻后台执行，检查
  `MCM` 内核接口、class-7 授权令牌，并用 `PathLeak` 以 `maxInode: 240_000` 做**浅概览**（不深入扫描任何容器），
  逐行写入 `[boot]/[auth]/[leak]/[ok]` 审计日志，报告定位到的容器短码与「容器大类 N · 待深入检查」；
  自检期间抬头第二行是 `当前环境检测中……`，通过后才显示 `当前环境已就绪……`。
- **0.2.8：日志改为 `[tag]` 审计终端风格**：`[init]/[env]/[auth]/[leak]/[scan]/[ok]/[done]/[err]/[fail]` 前缀分流配色
  （探测蓝、完成绿、失败红），扫描进度为 `[scan] 45/186 · 3F2A91C4`；日志窗不再有空态提示句。
- **0.2.7：进度只在日志框里体现**：删掉「开始扫描」按钮上的绿色胶囊进度条与「✕ 取消」提示，扫描中只留一个
  普通「取消扫描」行按钮；`applyProgress` 改为按 0.12s 节流、同一 done 只写一行的方式 `appendLog` 短进度日志
  （`检测 45/186 · 3F2A91C4` / `定位 · 已找到 186 个`），日志窗逐行往下翻并靠底部哨兵无动画贴底跟随。
  显示层 `LogWindow.displayText` 把超过 32 字的行截断加 `…`，落盘日志保留原文，保证窗口里每行都短、都看得见。
- **0.2.6：打开 App 的本地加载过程不再晾着空窗口**：`AppModel.booting = true` 期间（`diskQueue` 读取本地日志/历史清单/锁记录）
  首屏显示 `LaunchLoadingView`：盾牌图标 + AdSlayer + `ProgressView` +「正在加载本地数据…」，加载完成 `booting = false`
  以 `.easeInOut(duration: 0.28)` 平滑切到 `TabView`（`ContentView` 用 `ZStack` + `.transition(.opacity)`）。
  扫描开始日志新增两步说明：`正在载入本机环境 · iOS …`（系统版本）、`正在载入本机应用容器：N 个`（身份解析后）。
- **0.2.5：扫描进度合到「开始扫描」胶囊按钮**：点击开始扫描后，原按钮位置变成胶囊形进度按钮，
  绿色从左向右填充（填充被 `Capsule` 裁切，贴合上下半圆）；不再显示独立进度条、容器编号文案或单独取消按钮，
  胶囊中央显示白色「✕ 取消」提示，点击胶囊即可取消扫描。
- **0.2.5：扫描实时进度写进日志窗**：底部一条固定 id 的「实时进度行」原位改文案（0.25s 节流，不追加刷屏），
  pathleak 阶段显示 `正在定位容器：已找到 N 个 · 已检查 …`，扫描阶段显示 `扫描进度 45/180 · 容器 3F2A…`，
  收尾时变成 `扫描完成 180/180 · 576 个候选`；新日志插在进度行上方，进度行始终贴底。
  里程碑仍走 `appendLog`（开始扫描 / 组 / 容器总数 / 应用身份 / 已逃逸 / 完成）。
- **一次操作 = 一个日志文件**：扫描 / 导入 / 锁定 / 回滚从开始到结束的全部日志由
  `beginSession()` → `endSession(_:)` 通过 `LogArchive` 落盘到 `Documents/Logs/AdSlayer-<时间戳>-<短码>.log`
  （单文件自包含，不建 sidecar）。文件头部记录标题、起止时间与条目数，正文按 5 类分节：
  `【1】环境与授权`、`【2】容器定位`、`【3】扫描与候选`、`【4】导入 · 锁定 · 回滚`、`【5】结果与异常`，
  每节按时间顺序逐条保留原始日志。「设置 → 日志历史记录」一行对应一个文件，
  点进去按分类分节查看明细，右上角可分享；**左滑单条删除或点「全部删除」**；最多保留 30 个文件。
- **历史扫描清单（持久化，不存 RAM）**：`ScanArchive` 把每次扫描完成、取消但保留部分结果、
  以及成功导入的清单以完整 `ScanReport` JSON 存到 `Documents/Reports/AdSlayer-report-<时间戳>-<短码>.json`。
  注销设备（Respring）会杀掉所有 App 并清空内存，重启后 `AppModel.init()` 自动恢复最新一份，
  结果不再丢失。「设置 → 历史扫描清单」可点一条恢复为当前结果、分享该 JSON、左滑单条删除或全部删除；
  分区内用自绘步进器调整保留份数：**右边只有左减号 / 右加号两个按钮**（2 个按钮之间不再显示数字，当前份数只在上方「最多保存 N 份历史清单」里出现一次；1–50，默认 3），超出自动清理最旧文件。
- **两类历史记录均可删除**：历史日志单条/全部删除；历史扫描清单单条/全部删除。
  全部删除均有二次确认；单条删除用左滑操作。设置页不再提供「拷贝当前日志 / 清空当前日志」分区。
- 版本号以 `scripts/gen_project.py` 的 `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` 为单一来源，
  `Config/Info.plist` 引用 `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)`；
  每改一版递增一位。当前版本 **0.2.9**。

## 主线程与性能（0.2.1 复查）

- 启动不再同步读盘：`AppModel.init` 只读 lock-records，日志会话 / 历史清单 / 最新报告
  由串行后台队列 `diskQueue`（`com.adslayer.disk`）加载后回主线程填充。
- 历史清单的保存、清理（`prune`）、重扫目录（`loadItems`）和单份恢复解码全部走 `diskQueue`；
  串行队列保证连续快速点减号/加号时不会被乱序的 prune 误删。
- `LogWindow` 改为 `Equatable` + `.equatable()`：扫描进度（每秒多次 `@Published`）
  不再重排最多 300 行的日志窗口；`postProgress` / `postStatus` 值不变时不发布。
- `sysctl hw.machine` 与版本号缓存进 `CachedSystemInfo`，不再每次 body 求值都调用。
- `LogSession.categoryCount` 在创建时算一次；`ListView.lockSection` 的已标记统计只过滤一次。
- 锁定 / 回滚 / 单条恢复：`mintAccessHandles` 返回空（没有沙盒扩展）时直接报错不出空跑；
  `Locker.rollback` 返回恢复失败的路径（chmod 失败不再当成功），失败记录保留在 lock-records 里可重试。

## 0.2.5 修复（5 个 bug + 架构复查 + 布局回调）


1. **扫描完成 / 进度再走一次时闪退**（根因）：`LogWindow` 旧实现是
   `ScrollViewReader` + `LazyVStack` + `withAnimation(.easeOut) { proxy.scrollTo(last.id, anchor: .bottom) }`。
   扫描完成的同一帧里 `ScanView` 把 `ProgressView` 分节切回按钮（整块 List 重新布局），同时追加多条日志触发
   `scrollTo` 动画 → SwiftUI `AttributeGraph`（`_ViewCache.layout` / `IncrementalScrollable.makeTarget`）
   在主线程崩溃。修复：去掉 `withAnimation` 与 `LazyVStack`（≤300 行改 `VStack`），滚动目标改成末尾
   1pt 哨兵行 `Self.bottomID`，`DispatchQueue.main.async` 下一轮主循环无动画贴底；
   `applyProgress` / `postStatus` 加 `guard scanning`，扫描结束后迟到的进度直接丢弃；
   `applyFinished` / `applyCancelled` / `applyFailure` 加 `guard scanning` 防重复收尾。
   顺带修掉三个并发隐患：`Locate.lastXattrError` 并发写 String 加锁；`AppIdentityLookup.proxyClass`
   不再缓存静态变量（改每次 `NSClassFromString`）；`Locate.mintAccess` 改成带 `UUID` 令牌的
   `installMintAccess` / `clearMintAccess`，旧扫描清理不会误清新扫描的钩子；
   pathleak 进度 `Int(...)` 改 `Int(clamping:)` 防 inode 超界 trap。
2. **日志框显示运行环境与状态（像 Python）**：`LogEnvironment` + `LogStatusKind`，日志窗顶部固定三行横幅
   （版本/构建 · iOS · 机型 · 架构 / CPU 核数 · 内存 · App Group / 状态点 + 当前状态 + 日志条数）。
3. **删除历史日志 / 历史扫描时重叠、虚化**：旧版左滑删除后 `List(.insetGrouped)` 对行消失做隐式动画，
   iOS 26 会在残留左滑位移的行快照上叠下方行上推 + 毛玻璃 → 重叠/虚化。修复：所有历史删除（单条日志、
   单条清单、全部删除）走 `deleteWithoutAnimation { ... }`（`withTransaction` + `disablesAnimations = true`），
   并在设置页 `List` 上加 `.animation(nil, value: model.sessions)` / `.animation(nil, value: model.reportHistory)`。
   顺带修掉 `LogArchive` 的 DateFormatter 跨线程共用问题（启动后台解析 + 主线程写日志）——统一加 `formatterLock`。
4. **保留份数步进器**：去掉两个按钮中间的数字，右边只留 `−` / `+`。
5. **日志框实时显示扫描进度**：见上「实时进度行」；扫描页进度区同时删掉 `done/total` 那行固定感很强的数字
   （`Text("\(model.progress.done)/\(model.progress.total)")`），只留进度条 + 当前阶段文案
   （0.2.5 起这两者合并成「开始扫描」胶囊按钮本身，见第 9 条）。

6. **日志显示改成从上到下（Yoson 风格）**：`LogWindow` 不再把内容压在窗口底部，列表从顶部逐行向下排；
   `onAppear` 直接落在顶部，仅当新日志/实时进度行变化时无动画滚到末尾哨兵，避免「从底下冒出来」的观感。
7. **扫描模式做回首版布局**：设置页「扫描选项」里回到一行「扫描模式」+ 右侧三个分段按钮（快速 / 深度 / 极致），
   当前档位的介绍放到这一行下面，不再把分段控件单独占满整行；同步更新 `lint.py` 与 `prepush_check.py` 守卫。
8. **日志窗外部清空 + 去时间戳**：删掉日志卡片下方的 `v0.2.5 · iOS … · 状态` footer，环境信息只在窗内横幅；
   日志行去掉 `HH:mm:ss` 前缀，只显示正文。
9. **「开始扫描」按钮直接当进度条**：扫描中只在原按钮位置保留一个胶囊形按钮，内部用绿色从左向右填充进度，
   不显示容器编号/注释，也没有第二条进度条或单独「取消扫描」按钮（点胶囊取消）。
10. **模式说明移出白框**：设置页「扫描选项」的档位说明改为 Section footer，位于卡片外下方、系统浅灰小字。
11. **日志窗统一，不分层**：去掉顶部环境横幅的灰底与分隔线，环境/状态三行与日志同字号、同底色、同左边距，
    整个窗口是一个终端输出。
12. **取消扫描可见**：扫描中的胶囊进度条中央显示白色「✕ 取消」，点胶囊即取消并回到「开始扫描」。
13. **默认保留 3 份历史扫描清单**：`maxReportHistory` 首次默认值 10 → 3（仍可在设置页 1–50 调整）；
    设置页移除「当前运行日志」分区（「拷贝当前日志」「清空当前日志」两个按钮）。

**架构复查结论**（本轮已顺手加固的标 ✅，其余列为后续迭代项，未做大规模重构以免引入编译风险）：
- `AppModel` 是 1000 行级别的「上帝对象」：UI 状态 + 扫描调度 + 磁盘历史 + 锁定/回滚 + 日志会话都在一个类里。
  建议后续拆 `ScanCoordinator` / `HistoryStore` / `LockService` / `LiveLogStore`，本轮先收敛状态机（guard scanning、令牌化钩子）。
- 全局可变静态状态（`Locate.mintAccess`、`Locate.lastXattrError`、`AppIdentityLookup.proxyClass`）✅ 已加锁/令牌化/去缓存。
- `DateFormatter` 静态实例跨线程共用 ✅ 已加锁（`LogArchive`）；`ScanArchive` / `AppModel` 的 formatter 目前分别只在
  `diskQueue` 或主线程使用，后续统一收进加锁 helper。
- `Views.swift` 1260 行单文件（扫描页 / 设置页 / 结果页 / 组件）→ 建议按页面拆文件（需同步 `gen_project.py` 列表）。
- `TabView` 两页常驻，`report` 发布时未选中的 `ListView` 也会重建 body（分组/过滤在主线程）→ 后续可让结果页延迟构建。
- 离线验证只有 `scripts/scan_report.py` + 静态自检，没有单元测试；SwiftUI 行为只能在真机回归。

## 路径安全（可锁范围）

- 只能锁 `/var/mobile/Containers/Data/Application/<UUID>/Library/Caches/...` 或 `.../tmp/...`
  下的目录（`Locker.isSafeToLock`），以及 `.../Shared/AppGroup/<UUID>/Library/Caches/...` 或 `.../tmp/...`
  （`Locker.isSafeAppGroupPath`）；容器根目录、`Documents`、`Library/Preferences`、系统目录、
  含 `..` 的路径都会在锁定和导入时被拒绝，避免被 AI/JSON 误写路径后清空真实数据。
- **系统前缀黑名单 / 保护目录**：`Locker.forbiddenSystemPrefixes` 明确禁止 `Shared/SystemGroup`、
  `var/containers/Bundle`、`InternalDaemon`、`PluginKitPlugin`、`System`、`/usr`、`/bin` 等；
  `Locker.protectedDirectoryNames`（对齐 Erosion-CN `neverTouchOrDescend` 并补充 `SplashBoard`、`WebKit` 等）
  命中的目录在扫描打分与锁定两端都直接跳过。
- **白名单（对齐 Erosion-CN `AdWhitelistStore`）**：`WhitelistStore` 持久化到 UserDefaults，
  支持 Bundle ID / AppGroup（`group.<bundle>` 前缀匹配）/ 精确路径规则；批量锁定时自动跳过白名单内
  App，并预置 `com.smzdm.client.ios`（锁死开屏目录会触发启动闪退 的已知案例）作为默认保护。
  结果页新增「白名单（跳过锁定）」分区可查看 / 添加 / 移除规则；候选行上会显示绿色盾牌标记。
- 锁定顺序（对齐 Erosion-CN `applyDirectorySentinelLock`）：先 `chmod 0755` 放开 → 清空内容 →
  `open(O_CREAT|O_TRUNC|O_WRONLY|O_NOFOLLOW)` 写 0 字节哨兵 `.adslayer-lock` 并 `chmod 0444` →
  `chmod 0555` → `lstat` 校验；任一步失败恢复原权限并返回 nil。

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

## 推送编译前自检（强制）

成员说「推送编译」时，在 `git push` / 触发 Actions 之前必须先运行：

```bash
python3 scripts/prepush_check.py
```

五项全过（输出 `自检 PASS`）才允许推送；任一项 FAIL 都不推送，避免浪费付费 CI 额度。
1. `scripts/gen_project.py` 重新生成工程通过（Sources 清单与 pbxproj 一致）；
2. `scripts/lint.py` 规范守卫通过；
3. `swiftc -parse` 全部 Swift 源文件语法通过；
4. Swift 作用域 + 语义/部署目标自检：
   - 作用域：`Self.member` 必须在当前类型（含 extension）成员中、`Type.member`
     必须在对应项目类型中定义、跨类型调用项目内 `static func` 必须带类型限定
     （历史：`Locker` 里写 `Self.canonical`、裸 `canonical(`）；
   - 语义：计算属性（带 `get`/`set` 的 `var`）不能再带 `= 初值`
     （历史：`mintAccess` 报 "variable with getter/setter cannot have an initial value"）；
   - 部署目标：部署目标为 16.0 时禁止 iOS 17+ 的两参数 `.onChange(of: X) { _, v in }`
     （必须用单参数形式）以及 `.presentationCompactAdaptation`（16.4+）、
     `scrollTargetBehavior` 等 17+ API（历史：0.2.1 就因为 7 处 onChange 编译失败）；
5. 工作区无 PAT / 私钥 / 临时 `.pat` 文件。

**本地 Linux 工具链只做 `-parse` 不做类型检查**，所以「语法能过但 CI 会炸」的三类问题
（跨类型误调用、计算属性初值、部署目标 API）都必须在这道关卡内解决；每次推送编译前
跑一次本脚本，并把新增的编译事故类型补进守卫里。

**编译后不轮询**：触发 Actions 后只执行一次 `gh run list` 拿到本次 run 链接
（`https://github.com/phyasiko/AdSlayer/actions/runs/<id>`）就返回，由用户自己点开看结果；
不要循环 `gh run view` 等待，避免空耗 token。

## 0.2.6 改动

1. **日志窗抬头不再显示软件版本**：`LogEnvironment` 由三行（`AdSlayer x.y.z (1) · iOS · 机型 · arm64` / CPU·内存·组 / 状态点 · 条数）收敛为两行：
   `device`（手机型号，`hw.machine`，如 `iPhone18,4`）与 `system`（`iOS \(UIDevice.current.systemVersion)`）。
   同步更新 `LogWindow` 头部（两行等宽小字，同字号、同底色、同左边距）、`ScanView.logEnvironment = LogEnvironment()`。
2. **启动加载外壳 `LaunchLoadingView`**：`AppModel.init` 的 `diskQueue.async` 读完 `LogArchive.loadSessions()` /
   `ScanArchive.loadItems()` / `ScanArchive.latestReport()` / `loadLockRecords()` 后回主线程填充并 `self.booting = false`；
   `ContentView` 在 `booting` 时显示盾牌图标 + AdSlayer + 转圈进度 +「正在加载本地数据…」的 `LaunchLoadingView`，
   以 `.easeInOut(duration: 0.28)` 淡入 `TabView`，不再出现“空日志窗”的白屏过程。
3. **扫描日志补两步载入说明**：`startScan` 追加 `正在载入本机环境 · iOS …`（起始）与 `正在载入本机应用容器：N 个`（应用身份解析完成、容器并发扫描开始前）。
4. 版本号 0.2.5 → 0.2.6（`gen_project.py`、`project.pbxproj`、`lint.py` 断言、`README.md`）；`lint.py` 去掉 `LogStatusKind` 守卫，
   新增 `device`/`system` 两行抬头、`LaunchLoadingView`、`booting` 与「正在载入本机环境/本机应用容器」守卫，并禁止旧三行横幅字段回流。

## 0.2.7 改动

1. **抬头合并成一行**：`LogEnvironment` 由 `device` / `system` / `state` 三个字段改为 `deviceLine` + `state`；第一行
   `deviceLine = deviceModelIdentifier() + " · iOS " + UIDevice.current.systemVersion`，第二行只显示环境状态。
2. **第二行只写就绪状态**：`RuntimeState.ready = "当前环境已就绪……"`（六个点），`injecting = "当前环境准备中……"`，
   `notInjected = "当前环境未就绪"`；不再出现 `AdSlayer · 已注入 · 环境就绪` 之类长串。
3. **撤掉胶囊进度按钮**：`ScanView` 删除 `fraction` / `GeometryReader` / `Capsule` 绿色填充 / `✕ 取消` 提示，
   扫描中改为一个普通 `Button("取消扫描")`（红色）；进度不再画在按钮上。
4. **进度 = 日志框里往下翻的短日志**：`applyProgress` 不再 `setLiveLog` 原位刷新固定进度行（删除 `liveProgressID`、
   `liveProgressText`），改为节流追加 `progressLogText`（`检测 N/M · 容器短码`、`定位 · 已找到 N 个`、`检测完成 N/N`）；
   `LogWindow` 的 `onChange(of: entries.last?.id)` 每来一行无动画滚到哨兵行，保证最新检测位置可见。
5. **日志不会太长**：扫描阶段所有里程碑文案压短（`开始扫描 · 深度档` / `载入环境 · iOS 26.5.1` / `载入容器 186 个` 等），
   显示层再统一截断 32 字，落盘历史仍保留完整原文。
6. 版本号 0.2.6 → 0.2.7；`lint.py` 去掉胶囊进度相关守卫，新增同行抬头、就绪文案、`displayText` 截断、
   短进度日志、普通取消按钮与「禁止固定进度行回流」守卫。

## 0.2.8 改动

1. **去掉日志窗空态提示**：`LogWindow` 的空态不再显示「准备就绪，点开始扫描后日志会逐行下翻」，改成不渲染任何文字
   （`if !entries.isEmpty`）。打开 App 时启动自检会立刻写日志，窗口不再有空白占位句。
2. **「当前环境已就绪……」改为真实检查结果**：`runtimeState` 初始 `RuntimeState.probing`（`当前环境检测中……`，蓝色），
   `init()` 不再按 `mcm == nil` 硬编码 ready；`diskQueue` 读完本地数据、 `booting = false` 后调用 `runBootProbe()`：
   `MCM` 符号 → class-7 父目录 mint（当场释放）→ `PathLeak.children(maxInode: 240_000)` 浅概览，得到容器数量与
   最后定位到的容器 8 位短码。逐行写入 `[boot] 内核接口 · worse_query`、`[auth] …`、`[leak] 定位 XXXXXXXX · 概览 N`、
   `[ok] 容器大类 N · 待深入检查`，最后 `postProbeState(RuntimeState.ready)` 才把第二行切绿。失败时 `[fail]` + 未就绪。
3. **开始扫描的日志高端化**：全部里程碑与操作日志统一 `[tag]` 前缀（审计 CLI 风格），例如
   `[init] 深度 · 7L/12000E`、`[env] group.com.adslayer.shared`、`[auth] class-7 · 扩展消费中`、
   `[leak] fsgetpath · 反查容器`、`[scan] 186 容器 · 并发 4`、`[done] 576 候选 · 186/186`；
   进度行 `[scan] 45/186 · 3F2A91C4` / `[leak] 定位 · 已找到 186 个`；`LogWindow.color(for:)` 按前缀分色，
   `LogArchive.LogCategory.of` 同步支持 `[tag]` 归档分节。仍保留 32 字显示层截断与底部哨兵贴底跟随。
4. **预检与扫描互斥**：`probeAborted`（`cancelLock` 保护）在 `startScan` 时置 true，
   `postProbeLog` / `postProbeState` 在 `!scanning && !probeAborted` 时才回写，避免迟到的预检日志混进扫描日志。
5. 版本号 0.2.7 → 0.2.8；`lint.py` 新增启动自检、浅 inode 概览、`[tag]` 日志、无空态提示、禁止硬编码 ready 等守卫。

## 0.2.9 改动

1. **扫描日志不再重复机型 / 系统版本**：抬头 `LogEnvironment.deviceLine` 是这两项信息的唯一来源（随日志上滚），
   删掉 `startScan` 开头的 `appendLog("[env] iOS \(systemVersion) · \(deviceName)")`；
   `deviceName` / `systemVersion` 仍保留给报告元数据，不进入日志流。
2. `lint.py` 去掉「扫描开始必须打印 `[env] iOS`」的正向守卫，新增 4 条负向守卫机型/版本/设备名回流；
   版本号 0.2.8 → 0.2.9。
