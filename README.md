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
  footer 为日志下方灰色小字状态行（`v0.2.1 · iOS … (iPhone18,4) · 状态`，**不单独成框**）；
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
- **扫描深度三档**（`ScanDepth`）：快速 4 层 / 每容器 4000 项、深度 7 层 / 12000 项（默认推荐）、
  极致 10 层 / 30000 项；深度按目录下钻层数计（`Library/Caches/Ads` 是第 3 层）。
  设置页「扫描选项」卡片内只放三段选择器，当前档位说明放在卡片外的 footer。
- **候选行里的胶囊不再只写一个数字**：改成「确认 / 高度嫌疑 / 可疑 + 分数」（如「高度嫌疑 70」），
  点击候选行弹出中文原因（`reasons`），列表里不再堆英文注释。
- **复制 / 导出二合一**：结果页工具栏只有「复制」（精简 JSON + AI 提示词进剪贴板）与
  「导出」（同一份精简 JSON 存文件并分享），不再有导出格式菜单；已去掉「已锁记录」列表，
  回滚仍用「回滚全部」。
- 设置页的日志 / 扫描历史每行只有一行（标题 + 时间等要点），不显示文件名，也不再排两行；
  分享入口放进左滑操作（不再在行尾放小图标）。
- 日志历史记录、清空/拷贝当前日志、**扫描深度三档（快速 / 深度 / 极致）**、关于信息**全部收进「设置」**；
  扫描结果页负责搜索、导出/导入、标记、应用分组与执行锁定/回滚。
- `AppModel.logs` 为 `[LogEntry]`，每条带 `HH:mm:ss` 生成时间，统一经 `appendLog(_:)` 写入（上限 300 条）；
  首页终端窗只显示文本行，设置页日志文件详情显示逐条时间戳。
- pathleak 的高频 inode / 容器读数只刷新进度行（`progress.current`），**不写进日志**，避免数百条重复行刷屏。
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
  分区内用自绘「左减号 · 数字 · 右加号」步进器调整保留份数（1–50，默认 10），超出自动清理最旧文件。
- **三类日志/清单均可删除**：当前运行日志「清空当前日志」；历史日志单条/全部删除；历史扫描清单单条/全部删除。
  全部删除均有二次确认；单条删除用左滑操作。
- 版本号以 `scripts/gen_project.py` 的 `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` 为单一来源，
  `Config/Info.plist` 引用 `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)`；
  每改一版递增一位。当前版本 **0.2.1**。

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
