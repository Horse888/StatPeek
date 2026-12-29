# Mole 的磁盘扫描与安全清理

**StatPeek 已把内置盘快扫做成独立的原生功能。** 用户主动发起，先看哪些文件可重建、清理后有什么影响，再勾选并确认。需要扩大检查范围时，才调用 Mole 进行只读深扫。

## 公开资料能确认什么

[Mole for Mac](https://github.com/tw93/Mole-App) 是带菜单栏入口的 SwiftUI 应用。官方桌面仓库提供指南和反馈入口，未公开原生界面源码。[官方授权说明](https://github.com/tw93/Mole/blob/main/CONTRIBUTING.md#licensing) 区分了桌面应用与 GPL 命令行项目。下文的界面行为来自官方说明。代码分析固定在与本机 Homebrew 安装版一致的 [Mole CLI V1.67.0](https://github.com/tw93/Mole/tree/V1.67.0)，其中 [Go 与 Bubble Tea 实现的交互界面](https://github.com/tw93/Mole/blob/V1.67.0/cmd/analyze/main.go#L108-L127) 运行在终端。

### Mac 界面的两个入口

- [清理](https://mole.fit/mac-cleaner) 先判断文件归属和恢复成本。可再生缓存优先展示，重新下载成本高的内容留给用户复核，个人资料不进入常规清理。清单展示名称、路径和大小，跳过运行中应用的缓存，执行前重查保护范围。当前说明中，缓存默认永久删除，也可改为移到废纸篓。
- [磁盘分析](https://mole.fit/mac-disk-analyzer) 用矩形树图定位大目录，可下钻、在 Finder 中显示或重扫单个目录。无法读取的目录仍显示并允许重试。大文件不会自动勾选，普通文件移除走废纸篓。APFS 共享块、快照等会影响实际可回收空间。

[作者的设计说明](https://github.com/tw93/tw93.github.io/blob/main/_posts/2026-08-16-mole-mac.md#L60-L70) 提到短任务避免闪现加载动画，长任务才显示忙碌状态，结果区域预留空间。[未进入功能时不增加常驻定时器、监听和采样](https://github.com/tw93/tw93.github.io/blob/main/_posts/2026-08-16-mole-mac.md#L96)。

### CLI 的扫描与保护机制

| 阶段 | 源码证据与行为 |
|---|---|
| 定位占用 | [实时扫描](https://github.com/tw93/Mole/blob/V1.67.0/cmd/analyze/live_scan.go#L139-L187) 先列直接子项，再[逐项回传结果](https://github.com/tw93/Mole/blob/V1.67.0/cmd/analyze/live_scan.go#L282-L310)。读取失败有独立状态。[扫描器](https://github.com/tw93/Mole/blob/V1.67.0/cmd/analyze/scanner.go#L357-L390) 只计链接自身大小，避免重复统计目标。 |
| 控制开销 | [并发限制](https://github.com/tw93/Mole/blob/V1.67.0/cmd/analyze/scanner.go#L117-L162) 分别约束目录工作量、排队任务和 `du` 子进程，最多同时运行 4 个 `du`。[分析器参数](https://github.com/tw93/Mole/blob/V1.67.0/cmd/analyze/constants.go#L7-L66) 限制大文件榜为 20 项，子目录缓存设 5,000 项和 50 MiB 上限。 |
| 识别候选 | [清理模块](https://github.com/tw93/Mole/blob/V1.67.0/bin/clean.sh#L936-L980) 排除受保护路径、白名单与编译模型缓存。[项目检查](https://github.com/tw93/Mole/blob/V1.67.0/lib/clean/project.sh#L506-L529) 识别 Git 元数据、密钥文件和跟踪内容。[无法完成验证时保留](https://github.com/tw93/Mole/blob/V1.67.0/lib/clean/project.sh#L588-L604)。 |
| 估算容量 | [项目占用提示](https://github.com/tw93/Mole/blob/V1.67.0/lib/clean/hints.sh#L158-L222) 默认给遍历约 15 秒，最多计入 3 个成功测量的样本。这个提示只能帮助定位。[清理预览](https://github.com/tw93/Mole/blob/V1.67.0/bin/clean.sh#L295-L365) 单独按对象身份去重，已测父目录覆盖的子项不再累加。 |
| 执行复核 | [路径校验](https://github.com/tw93/Mole/blob/V1.67.0/lib/core/file_ops.sh#L1160-L1330) 检查路径穿越、上级链接、活跃缓存和数据库占用。[最终项目检查](https://github.com/tw93/Mole/blob/V1.67.0/lib/clean/project.sh#L1320-L1353) 复核活动状态、扫描根、父目录与目标身份，再交给[移除函数](https://github.com/tw93/Mole/blob/V1.67.0/lib/core/file_ops.sh#L1473-L1555)。 |

## StatPeek 的设计取舍

1. **内置盘快扫。** 只查固定缓存位置和受限项目根的已知生成路径。在后台线程分批核验，限制条目数和时长，合并重复请求，关闭面板即取消。快扫无需安装 Mole。可选深扫仅使用隔离的 `--dry-run` 预览，外接盘需主动加入。
2. **先看汇总，再看文件。** 主卡片只计内置盘通过核验的文件。按项目与类别折叠显示数量、容量和重建影响，展开后查看路径和单项大小。分别提示未扫描、部分可查、无候选和尚未勾选。只读占用不加入可选容量。
3. **逐文件授权。** 默认不选。先核对所选，再独立确认本轮单卷清单。保护名单内仅允许经专门核验的可重建缓存临时放行，保留原规则。源码、签名、调试符号、在用文件和无法确认归属的内容继续保护。执行前重查规则、卷、路径、文件身份与占用，变动即跳过。
4. **分开验证。** 用模拟移除验证授权范围与跳过行为。单独记录主动扫描耗时和面板收起后的 CPU、内存、磁盘读写与进程功率。预览只报告估算值，实际清理后再按同卷可用空间变化报告结果。

## 代码入口

- [磁盘卡片与任务管理](../StatPeek/SettingsViewController.swift) 用 AppKit 玻璃胶囊和 SF Symbols，检查任务以 utility 优先级运行。任务运行中禁用重复操作，关闭后取消。没有新增定时器、后台服务或下载。
- [扫描与执行](../StatPeek/DiskCleanup.swift) 把面板检查、快扫和深扫分开。快扫预算 8 秒，最多 512 个候选，其中项目文件最多 128 个。容量取已核验文件的已分配块数。实际释放量受 APFS 共享块等因素影响。
- [项目核验](../StatPeek/TieredCleanup.swift) 只遍历限定根和模块布局。未配置项目根时尝试主目录下 Developer、Projects 和 Code，空配置则停用。按目录、文件名、格式、源码、Git、变更时间及实际占用筛选。快扫跳过目录容量遍历、DEX 与 Gradle 归档分析。
- [子进程与预览](../StatPeek/MolePreview.swift) 对 Git 和占用检查设置超时与输出上限。仅深扫启动隔离的 Mole 预览。StatPeek 自行决定可选范围与执行清单，没有移植 Mole 源码，也没有调用它的批量清除命令。
- [分组与确认](../StatPeek/CleanupReview.swift) 按已核验的容量排序，每页最多 24 行。进入分类不改变选择。最后确认生成有限期的单卷清单，逐项复核保护规则、设备、目录、文件身份和变更时间。界面明确提示确认后会永久删除。详见[复测记录](VALIDATION.md)。
