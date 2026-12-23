# iOS 连续按组已读后退出的排查记录

问题发生在 LiveContainer 中的 NetNewsWire，账号类型为 FreshRSS。原始排查基于提交 `39052228a`，后续修复在本地工作区验证。记录于 2026-12-23。手机上实际安装包的提交号与上次退出原因尚未核实。

## 结论

用户确认，FreshRSS 未读与星标两个列表中，较大的一项约有 5 万至 10 万条，连续处理多个通知组后更容易发现退出。优先排查同一账号多轮分页重叠造成的内存峰值，同时核查后台任务是否超时。该规模来自用户估计，实际返回的页数尚未测量。

修复前连续处理多组时，同一 FreshRSS 账号可以同时有数轮状态同步未结束。每一轮通常都要拉取整个账号的未读、星标 ID 列表。后台任务到期后的旧回调仍能结束下一轮任务。两者分别会放大内存和时间开销、破坏后台任务计数，本次分别处理。

尚无这次事件的系统报告。无法从 LiveContainer 显示选择器，或从通知已消失，判定 NetNewsWire 发生了代码崩溃、进程越过内存上限或系统超时终止。还要考虑设备整体内存压力、进程已被回收后宿主没有重启目标应用，以及动作根本没进入 NetNewsWire 的情况。[LiveContainer 的运行方式](https://github.com/LiveContainer/LiveContainer)决定了也要检查宿主进程的记录。

## 本次修复

- [通知入口](../iOS/AppDelegate.swift) 保留按账号和 thread 分组、去重和旧通知标识兼容。读取通知快照前登记任务。组操作在本地写入后只查文章仍存在且已读位已落库的 ID，按 500 条分批完成。只有确认已读的通知才会从这次快照中删除。同步监听器不会再扫描同一组。单条已读、划掉、星标同样只触发发送。普通刷新仍负责下载服务器状态。
- [FreshRSS 上传](../Modules/Account/Sources/Account/ReaderAPI/ReaderAPIAccountDelegate.swift) 与自动刷新共用[每账号一个发送者](../Modules/Account/Sources/Account/ReaderAPI/ReaderAPIStatusSender.swift)。收到新请求会在当前批次之后再次取数。通知处理拥有本轮上传的生命周期，队列超过 100 条也不另起上传任务。待发队列每次最多取 1,000 行，已确认的行按文章和状态类型移除。数据库入队和确认错误向上传递。断网、限流、无可用后台时间时，已成功入队的变更留待后续同步。文章状态与上传队列分属两个数据库，进程若恰好退出在两次写入之间，仍有丢失一次上传意图的窗口。
- [常规刷新分页](../Modules/Account/Sources/Account/ReaderAPI/ReaderAPICaller.swift) 用单个数组迭代累积，逐页检查取消、重复游标和无效响应。未完成的列表不参与本地对账。
- [后台任务管理](../iOS/BackgroundStatusWork.swift) 给重叠的工作共用一次后台时间，分别保留可取消的任务。过期时结束当前申请、取消对应任务和轮询，系统通知回调只完成一次。迟到的旧回调无法结束新一轮。最后一个任务正常结束后才触发小组件更新。
- [诊断记录](../iOS/NotificationDiagnostics.swift) 独立于普通错误日志等级。记录 UTC 时间、版本、会话、进程、动作和同账号重叠批次的随机编号、本地阶段、数量、并发数、耗时、上传、内存占用与余量、内存警告和过期。独立保留进行中的动作、最近 64 个事件、24 条历史中断及 8 条系统摘要。事件文件原子替换。专用导出不写入账号、文章 ID、网址、正文和令牌。
- [MetricKit](../iOS/NotificationMetrics.swift) 提取崩溃信号、异常代码、可用的二进制 UUID 与偏移、卡顿及后台退出统计。使用 iOS 27 SDK 构建并在新系统上运行时还可接收内存超限诊断。系统报告可能延迟、缺失或归在宿主名下，后台累计次数不能直接对应到某次操作。

## 再次退出后怎样取证

1. 重新打开 NetNewsWire。上次通知操作仍有未完成标记时，进入前台后会提示查看诊断。也可随时进入Settings → Troubleshooting → Error Log的「通知操作诊断」区域，选「复制通知诊断」或「分享通知诊断」。不需要先开启 Debug。该区域的分享按钮只导出诊断摘要。顶部的完整日志分享还包括普通日志，可能包含网址。
2. 保留点击时间、时区和连续处理的组数。重点查看 `action=group-read`、`active`、`footprint_MiB`、`available_MiB`、`expired`、`send error` 和系统报告。发送函数返回也可能是限流跳过。若所有动作均已完成后进程才被回收，下次不一定弹出提示。若宿主没有把动作交给应用，本次点击可能完全没有记录。
3. 未完成标记只能定位中断阶段。需结合下方的 JetsamEvent 或崩溃报告确认原因。导出前不要点清除，普通日志的「清除」也会清除已保存的通知历史。

## 修复后的本地验证

Xcode 27.1、Swift 6.4、iPhone 17 模拟器（iOS 26.5）。使用仓库原工程的 `NetNewsWire-iOS` 方案。模拟器采用本地临时签名，以满足钥匙串测试。iOS 真机 SDK 的 Release arm64 无签名构建通过。尚未在真机 LiveContainer 中验证后台时限、内存上限或 MetricKit 投递。

iOS 完整测试计划的 263 项 XCTest 和 106 项 Swift Testing 全部通过。模块测试覆盖 Account 129 项、ArticlesDatabase 27 项、SyncDatabase 5 项、RSCore 77 项。命令行 Swift 测试进程没有主应用的 Info.plist 时，原有的 [AppConfig](../Modules/RSCore/Sources/RSCore/AppConfig.swift) 会强制解包空值。已增加进程名后备值。不能由此推断手机退出也发生在这里。

- [FreshRSS 测试](../Modules/Account/Tests/AccountTests/ReaderAPI/ReaderAPIStatusTests.swift) 在独立测试账号和本地 HTTP 模拟响应下，按顺序核对 100 页、100,000 个 ID。模拟 4 组各 10 条，第一批挂起后合并余下 30 条。验证等待前台上传的通知任务可以独立取消。101 条组操作遇到 HTTP 503 后重试，累计 2 次修改请求，0 次列表或正文请求。积压 2,001 条分 3 批完成，空队列再次发送没有重复上传。
- [数据库测试](../Modules/ArticlesDatabase/Tests/ArticlesDatabaseTests/StatusDivergenceTests.swift) 跨 500 条边界，核实未读、仅有状态、缺失和缓存与数据库不一致的记录不会误判成已读。
- [iOS 测试](../Tests/NetNewsWire-iOSTests/NotificationActionLifecycleTests.swift) 覆盖重叠、过期、迟到回调、后台时间被拒绝、重启恢复、历史轮换、清除、分享文件及系统堆栈字段过滤。

### 模拟器实际操作

在临时模拟器停止应用后，为该应用的诊断文件注入一条合成的未完成操作，再启动应用。实测能从「上次通知操作未完成」进入「查看诊断」，并操作「复制通知诊断」和「分享通知诊断」。第一次实测发现分享面板空白，改为直接用导出文件控制面板展示后重测。系统首次分享面板显示 `NetNewsWire-Diagnostics.txt` 和保存到「文件」选项。核验文本含合成的中断阶段、原因未知及内存字段，不含同屏普通错误日志和网址。关闭面板后临时文件已删除。再次启动没有重复提示，中断历史仍可读取。测试结束已恢复模拟器原有记录。

此次分享界面的最后调整后，重跑了 15 项通知相关测试和 Release 构建，均通过。上面的完整测试计数不包含这次重复运行。这里模拟了中断留下的文件状态，没有主动制造真实的系统内存终止或验证宿主中的系统报告投递。

### 修复前后生产代码的分页对照

使用 `swiftc -O` 分别编译 `39052228a` 和本地修复版的完整 `retrieveItemIDs` 函数。用返回内存对象的测试会话代替网络及解码，每页输入 1,000 条连续的 16 位十进制 ID。4 个任务在每页等待彼此到齐，使分页充分重叠。每次独立启动一个进程，逐条核对返回值。下表是 `/usr/bin/time -l` 测得的 3 次 peak memory footprint 中位数。

| 每轮 ID 数 | 原版四轮 | 修复版四轮 |
| ---: | ---: | ---: |
| 50,000 | 93.36 MiB | 21.56 MiB |
| 100,000 | 336.88 MiB | 42.88 MiB |

与下文早期实验的循环原型相比，这里使用已加入取消和游标检查的实际函数，并且每页强制四个任务同步。改动后通知本身不触发列表拉取，这个实验是给常规刷新施加的额外压力。数据仅用于比较 Mac 测试进程的算法开销，不能推算整台 iPhone 或 LiveContainer 的占用和终止阈值。

## 修复前的一次点击

1. [UserNotificationManager.swift](../Shared/UserNotifications/UserNotificationManager.swift) 将该操作注册成后台动作。应用读取系统已投递的通知，按账号和 thread 筛选，并补回可能已经从通知中心消失的选中项。空 thread 仅处理当前项。去重依据是账号与文章 ID。这里不会把整个订阅源都标为已读。快照只提取标识信息，没有发现主动解码截图中附件的代码。
2. [AppDelegate.swift](../iOS/AppDelegate.swift) 恢复处理，增加同步计数，尝试申请后台时间。随后按账号写入已读状态，把变更放入同步队列。它又查询整篇文章，用查到的 ID 决定清除哪些通知，然后才调用系统完成回调。这里检查了文章存在性，没有逐条验证已读位或队列持久化结果。[StatusesTable.swift](../Modules/ArticlesDatabase/Sources/ArticlesDatabase/StatusesTable.swift) 没有向上传递 UPDATE 失败，[SyncDatabase.swift](../Modules/SyncDatabase/Sources/SyncDatabase/SyncDatabase.swift) 会在内部记录插入错误。通知消失不能证明更新已送达服务器。
3. [状态变化监听器](../Shared/UserNotifications/UserNotificationManager.swift) 遇到已读变化还会重新拉取已投递通知，兼容旧标识。它可能与原始快照的清除请求重叠。重复扫描会增加工作量，暂无证据说明重复删除本身触发崩溃。
4. 系统通知回调返回后，[AppDelegate.swift](../iOS/AppDelegate.swift) 仍对该账号调用 `syncArticleStatus()`。每轮结束时若仍在后台，还会尝试编码小组件并再次检查等待任务。小组件有可用性和运行中检查。同步计数只阻止部分挂起流程，不能把多个通知操作合并。单条已读、划掉通知等也共用这条路径。
5. [FreshRSS 状态同步](../Modules/Account/Sources/Account/ReaderAPI/ReaderAPIAccountDelegate.swift) 正常先发待上传变更，再按顺序读取未读、星标 ID 并做集合差。限流、配额或请求失败可改变流程。这里下载的是账号级 ID，不会为此下载全账号正文。[请求配置](../Modules/RSWeb/Sources/RSWeb/WebServices/URLSession+Webservice.swift) 将每主机连接数设为 1，允许等待网络，单请求和资源超时配置为 60 / 120 秒。连接数限制无法防止多轮逻辑同步同时持有中间数据，也不能保证后台时间充足。

## 修复前的隔离实验

在 Apple Silicon Mac、Xcode 27.1、Swift 6.4 上隔离验证。未运行 iOS 整体应用，未读取用户的文章或请求私人服务器。内存值是独立测试进程用 `/usr/bin/time -l` 记录的 peak memory footprint，单位 MiB，每种条件启动三个进程取中位数。各实验测量对象不同，数值不能相加或用作 iOS 杀进程阈值。

### 连续四组

- 生产的 [NotificationArticleGroup](../Shared/UserNotifications/NotificationArticleGroup.swift) 与仓库中 6 个 [分组单测](../Tests/NetNewsWireTests/NotificationArticleGroupTests.swift) 在隔离 Swift 包中全部通过。它们没有覆盖整个后台流程。
- 抽取 AppDelegate 的 `markNotificationArticles` 与计数函数，使用模拟账号、通知中心、后台状态。构造同账号 4 组各 10 条，上一组网络同步挂起后再提交下一组。收到 4 次完成回调，仍有 4 轮未完成的同步，计数从 1 增至 4。放行后计数回到 0。该实验验证可重叠，未测量实际网络并发度。
- 用项目 Release 版 `SyncDatabase` 的内存库，每轮插入 10 个不同的已读变更，前一轮尚未确认时再次取数。4 轮分别选中 10、20、30、40 条，40 条不同变更合计被选中 100 次。[选取 SQL](../Modules/SyncDatabase/Sources/SyncDatabase/SyncStatusTable.swift) 包含已经标为 selected 的行。能重复选中不代表实际发了 100 次 HTTP 请求。另有[待发记录超过 100 条时的主动发送](../Modules/Account/Sources/Account/ReaderAPI/ReaderAPIAccountDelegate.swift)，也应由同一套账号同步机制协调。

### 账号分页的内存开销

[ReaderAPICaller.swift](../Modules/Account/Sources/Account/ReaderAPI/ReaderAPICaller.swift) 每页请求 1,000 条。后续页递归传递累积数组，每层在已有数组上追加新页，旧数组可能被上层异步调用保留。服务端可返回 [continuation](https://github.com/FreshRSS/FreshRSS/blob/edge/p/api/greader.php)。在该实现中，页数增加时峰值增长明显快于 ID 数量增长。分页没有对重复返回的游标做保护，尚无证据表明本次发生了重复游标。

从源码抽取第 520–559 行的递归函数，沿用 ReaderAPIReferenceWrapper。假响应每页给 1,000 个连续的 16 位十进制字符串，逐页让出执行权。对照组使用相同请求构造，单数组循环追加。以优化编译运行，检查返回长度和每个 ID 的顺序。四轮实验同时启动四个任务，分别独立分页，模拟高度重叠。每列是完整测试进程的峰值，未计入网络解码、界面和宿主。行数为**每轮某一个列表**的大小，与通知条数无关。

| 每轮 ID 数 | 现有单轮 | 现有四轮 | 循环四轮 |
| ---: | ---: | ---: | ---: |
| 5,000 | 2.91 | 4.23 | 4.08 |
| 10,000 | 3.92 | 7.91 | 6.09 |
| 20,000 | 6.97 | 19.69 | 9.75 |
| 30,000 | 11.70 | 38.14 | 12.75 |
| 50,000 | 25.63 | 92.84 | 20.17 |
| 75,000 | 51.48 | 195.97 | 31.44 |
| 100,000 | 87.11 | 336.84 | 38.53 |

按用户提供的规模，若每页返回 1,000 条，仅较大列表就需约 50 至 100 个有数据的页面。相同规模的单轮与四轮重叠测试中，5 万条时峰值从 25.63 增至 92.84 MiB，10 万条时从 87.11 增至 336.84 MiB。实际点击四组并不保证四轮同步同时到达最后一页。优先记录同一账号每轮的起止时间、未读与星标各自的页数、同时未完成轮数和进程内存。若页数还很少就已发生过期，应提高后台超时的排查优先级。

### 为清除通知额外读取正文

[ArticlesTable.swift](../Modules/ArticlesDatabase/Sources/ArticlesDatabase/ArticlesTable.swift) 使用全列联表查询。缓存未命中时，[Article 初始化](../Modules/ArticlesDatabase/Sources/ArticlesDatabase/Extensions/Article+Database.swift) 读取 HTML、纯文本、Markdown、摘要等并把对象放入[强引用缓存](../Modules/ArticlesDatabase/Sources/ArticlesDatabase/ArticlesTable.swift)。低内存和应用挂起时存在[清理路径](../Modules/Account/Sources/Account/AccountManager.swift)，多轮同步尚未结束时可能延后清理。这里只能证明峰值风险，未证实持续泄漏。

用仓库 Release 版 ArticlesDatabase 和独立 SQLite 测试库，冷缓存下标记 50 条已读，分别比较仅调用 markAsync 和之后追加 fetchArticlesAsync。每轮都核对了变更数和剩余未读数。正文为固定大小的合成 ASCII 内容。

| 每篇正文 | 仅标记 | 标记后回查 |
| ---: | ---: | ---: |
| 16 KiB | 2.83 | 4.17 |
| 256 KiB | 2.78 | 17.05 |
| 1 MiB | 2.83 | 56.28 |

如果正文已在缓存中，新增开销会小得多。截图里图标的显示尺寸无法推算本地文章大小。

### 后台到期和跨轮回调

从 [AppDelegate.swift](../iOS/AppDelegate.swift) 抽取等待与同步逻辑，用可控队列、任务 ID 和可延迟的同步替代 UIKit、网络和时钟，保留 MainActor 调度。两条路径均可复现状态错误。

- **等待任务。** A 在等同步，已经排入下一次轮询。系统通知 A 过期，处理器又提交一个 MainActor 任务就返回，此时尚未 end。MainActor 随后结束 A，旧轮询仍然存在。同步完成后启动 B。让 A 的轮询先执行且工作已空闲，它会拿共享字段结束 B，之后 B 的轮询又拿到无效 ID。模拟测试记录的结束参数依次为 A、B、无效值。实际并不保证每种时序都会提前结束 B，也没有证据表明给无效 ID 一定会崩溃。
- **普通退后台时启动的同步。** [prepare-background](../iOS/AppDelegate.swift) 到期后释放了标志和计数，但旧工作没有取消。下一轮开始时，旧同步才返回，因共用一个布尔值，它结束了新任务，出现还有一轮工作未完、计数已经为 0 的状态。这条路径需要退后台生命周期参与，连续按组操作本身不必然触发它。
- **超时风险。** 通知动作的 Task 没有保存可取消句柄。到期时若仍有同步，[suspendApplication](../iOS/AppDelegate.swift) 会直接退出，无法依赖它中止相关请求。若允许挂起，又会先进行保存、执行待办队列等工作，再结束等待任务。[Apple 对后台任务的说明](https://developer.apple.com/forums/thread/85066)要求到期回调迅速完成清理并结束任务。这里存在被 watchdog 终止的风险，模拟只证明时序错误。
- **历史。** 首版 `a7e204c96` 在组处理后触发所有账号的同步、准备退后台和尝试挂起。`02705ca3d` 与 `099a487eb` 调整计数、分组和回调顺序。合并 `1f5c48ddc` 后仍回查完整文章。该合并第二父提交里的 `5d6d6d292`、`d794eeafb` 提供了独立任务标识和过期取消的参考，修复前的分支没有保留这套完整做法。不能由首次出现时间认定历次退出同源。

## 系统报告与旧版日志

1. 在 NetNewsWire 的 Settings → Troubleshooting → Log Level 临时选 Debug，复现后调回原级别。记录最后一次点击、发现退出和再次打开的本地时间与时区，注明组数、网络状态、LiveContainer 版本和启动方式。若能再次进入应用，去 Error Log 使用 Copy Recent 复制已载入条目，或 Share Diagnostics 分享全部日志。先检查是否包含网址或私人信息。日志很多时优先复制最近记录。
2. 在 iPhone 的[设置 → 隐私与安全性 → 分析与改进 → 分析数据](https://developer.apple.com/videos/play/wwdc2022/10119/?time=1241)查相同时间窗口内的 LiveContainer、实际宿主名、NetNewsWire 和 JetsamEvent 报告。与进程名、时间、PID、二进制 UUID 交叉核对。报告有隐私信息，避免公开上传。需要符号化时保留对应构建的 dSYM。
3. 普通崩溃查异常类型、触发线程和栈。[watchdog](https://developer.apple.com/documentation/xcode/addressing-watchdog-terminations) 常见 `0x8badf00d`，继续看终止描述和事件类型。仅凭 SIGKILL 不够。[JetsamEvent](https://developer.apple.com/documentation/xcode/identifying-high-memory-use-with-jetsam-event-reports) 要核对被终止进程的 reason，不能仅凭它在列表里或占用最大就归因。`per-process-limit` 指向进程超限，`vm-pageshortage` 指向系统整体内存压力。内存量可用 rpages × pageSize 估算。
4. 修复前的 [NotificationActionLog](../iOS/NotificationActionLog.swift) 遵循日志级别，默认 Warning 会过滤收到动作、分组数量和多数生命周期记录。[ErrorLogDatabase](../Modules/ErrorLog/Sources/ErrorLog/ErrorLogDatabase.swift) 异步写入，最后几条可能丢失。Activity Log 在内存中，前台主线程监控在进入后台时停用。内存警告仅触发内部通知和缓存清理。没有发现覆盖通知操作的持久化阶段记录或 MetricKit 接入。查不到记录时，原因仍然未知。

## 后续真机复现建议

验收时对比同一账号单组、四组连续、四组间隔处理、单条已读、只打开通知和无操作后台放置。分别覆盖网络慢、断网、任务过期后重新进入、锁屏、已有刷新在途、冷缓存大正文。记录每次回调次数、每账号最大同步数、峰值和回落、服务端最终状态、未完成记录是否互相覆盖。若可用，再用相同构建原生安装对照宿主启动路径。要把“最后一次点击没有进入应用”“进入但未完成”“全部完成后进程被回收”分开统计。
