<p align="center"><img src="docs/assets/app-icon.png" width="112" alt="StatPeek app icon"></p>

# StatPeek · 状态一瞥

A compact macOS menu bar monitor. Selected metrics appear in two rows of colored D/C/M/G labels and live values. Click for a vertically scrolling dashboard with metric cards, progress, native color picking and disk history. No main window or Dock icon.

一个无主窗口的 macOS 状态栏小工具。选中的设备信息直接以两行系统等宽字体的「D/C/M/G 字母 + 数值」展示，状态栏由原生控件按读数生成 1x/2x 图像交给系统按钮显示，避免状态项快照持续重绘。点击打开可上下滚动的仪表盘，上方设置、下方磁盘历史，左下角固定显示版本。

![真实状态栏截图](docs/assets/statusbar.png)

## 功能

- 磁盘剩余空间、系统 CPU 使用率、内存使用率估算、GPU 使用率。
- 状态栏持续每 2 秒刷新；浮层打开时预览四项，关闭后只采样选中项。勾选仅决定状态栏显示。
- 四项全选时，上行为磁盘和 CPU，下行为内存和 GPU；紧凑留白和列间隔减少菜单栏占用，刷新时保持宽度稳定。
- 四项各有原生 NSBox 紧凑配色卡片，百分比只在进度条右侧显示；磁盘显示总容量、已用、剩余，进度代表已用比例。采样中或不可用不画虚假的零进度。
- 标题旁显示真实 App 图标；浮层宽 336 点、理想高度 898 点，高度自适应内容，仅屏幕可用高度不足时纵向滚动；勾选框在每项最前；未勾选降低强调程度，仍预览实时读数。页脚左侧版本与右侧开机启动、退出保持水平对齐。
- 装饰图标使用彩色填充 SF Symbol，不加背景，与标题居中对齐、间隔 4 点；GPU 使用 cube.fill 表达 3D 图形渲染。macOS 14+ 出现时播放一次原生 Bounce，读数刷新不重播；macOS 13 静态，未选中、隐藏或减少动态效果时停止。状态栏仍使用 D/C/M/G 字母。
- 主浮层采用无箭头的一体玻璃面板，状态栏按下立即切换，再按立即关闭；点击其他应用、切走应用或 Escape 可关闭，颜色选择器保留主面板。macOS 26+ 使用系统液态玻璃；颜色入口使用小尺寸原生颜色井，不添加自建按钮背景，设置、清理、详情和退出使用带 SF Symbols 的系统玻璃胶囊，历史范围使用系统自动外观的原生分段控件，旧系统使用原生磨砂材质。退出带红色电源图标；开机启动为无背景勾选项。
- 行尾小尺寸原生颜色井默认打开 macOS 原生颜色 Popover，主浮层保持显示，配色即时更新；系统“更多颜色”入口仍可用。关闭主浮层会同步结束颜色 Popover，重开后可继续选色；读数刷新不覆盖正在编辑的颜色；任意 RGB 配色重启后恢复，单项修改不影响其他项。
- 固定页脚右侧的「开机自动启动」使用 macOS 原生登录启动项；勾选后在当前用户登录时启动，取消即注销。默认关闭，需要系统批准或设置失败时明确提示。
- 磁盘卡片只显示内置盘的可选容量。点「快速清理」扫描内置盘，按项目或类别展开，查看文件名、路径、占用与清理影响。ⓘ 可查看上一次检查或发起 Mole 深扫。逐项勾选，点「核对所选」，最后点「确认清理」或「放行并清理」才会永久删除所选文件，完成后显示同卷可用空间净变化、耗时与跳过情况。
- 内存卡片也可单独点击「一键清理」，首次授权后在同一脚本会话内使用系统的五分钟授权窗口，回收文件缓存占用的内存，直接查看空闲内存净变化和耗时。
- 磁盘保留一位小数，单位使用单字母，例如 `320.8G`。
- 后台每 5 分钟记录一次磁盘剩余空间，即使取消磁盘显示也继续记录；只保存本机，静默运行。
- 下方「磁盘记录」使用更紧凑的排版，剩余容量以青色突出；查看较上次增加或减少的一位小数 G 数，以及 24 小时、7 天和全部历史曲线；曲线平滑，线条从蓝渐变至紫。记录持续保留，重启沿用历史；休眠或退出期间不伪造采样。
- 全部取消时仍保留一个可点击图标，随时恢复显示项。
- 指标采样与磁盘历史均在本机运行。

## 手动磁盘清理

打开面板只按需检查四处固定缓存，清单有效期五分钟。尚未检查项目时，空结果会提示「点击快扫内置盘」。关闭面板会取消未完成的检查。后台不会定时执行快扫或 Mole。状态栏每两秒读取剩余块数，可能影响一位小数的显示值时重新查询系统可回收空间，最迟每 30 秒复核一次。展开面板、记录历史和计算清理前后差值仍使用系统即时读数。

面板检查只考虑闲置超过 30 天的以下文件。保留普通下载、个人文稿、应用数据、源码和其他未识别内容。

| 来源 | 允许范围 | 影响 |
| --- | --- | --- |
| Homebrew | downloads 目录中带摘要的 bottle 压缩包 | 安装时可能重新下载 |
| npm | _logs 下符合时间戳格式的调试日志 | 不再能查阅这些旧日志 |
| CoreSimulator | 日志根目录中已轮转的旧日志 | 不再能查阅这些旧日志 |
| Go | go-build 哈希分片中符合格式的编译缓存 | 下次可能重新编译 |

**快速清理**　不依赖 Mole。只在用户点击后，在后台线程核验上述固定目录及内置盘的 Flutter 测试缓存、Python 字节码和 Ruff 索引。优先显示占用最大的分类。点分类只展开明细，跨分类保留逐文件选择。返回全部分类可「重新快扫」。短时间内再次点主按钮会复用有效快扫结果，深扫结果只在 ⓘ 里复看。

快扫设 8 秒工作预算。固定目录最多读取 32,768 条记录，项目根最多 32 处，项目遍历队列最多 1,800 个目录。按具体路径分批检查 Git 和文件占用，跳过整目录测量、DEX 和 Gradle 归档分析。达到预算仅展示已核实的部分结果，未通过占用核查的文件不能选。详见 [Mole 源码调研与实现取舍](docs/MOLE-RESEARCH.md)。

**外接盘清理**　点 ⓘ 或「快速清理」，切换到「外接盘」，点左下角「扫描外接盘」。这项检查独立运行，不启动 Mole，不重扫内置盘，也不轮询外盘。只检查配置的外接项目缓存和已核实的 Gradle 资源压缩归档。逐个勾选、核对所选并再次确认。仅允许同一卷的文件一起确认。外接盘断开、卷身份改变或文件在用时跳过。切回内置盘保留原检查时间，切换标签清空勾选。

外接盘清单顶部用锁标记原路径挂载的 Codex 可视化资料（`~/.codex/visualizations`）、文稿（`~/Documents/Codex`）和生成图片（`~/.codex/generated_images`）。仅对实际挂载的独立 APFS 卷读取各自用量，含卷元数据，不累计为可清理空间。原路径及其子目录不进入删除清单，断盘或未挂载时同样保护。日常面板不轮询资料卷。

「设置」里的每日维护可对可视化资料和文稿中的完全相同截图做 APFS 去重，保留各自路径。生成图片目录不参加自动维护。维护跳过断盘后留下的只读挂载点和子目录内其他宗卷。开启前请查看下方维护范围，该选项也会处理其他开发缓存。

**Mole 深度扫描**　从 ⓘ 或快扫结果点「Mole 深扫内置盘」。默认预览限制 Mole 读取 /Volumes，跳过外接项目根和外接 Gradle 归档。需要时切换到「外接盘」，点「同时扫描两盘」重新检查，两盘分开核对。仅深扫运行本机 Homebrew 安装的 Mole 1.67.x。关闭详情、收起面板或点「停止扫描」可取消，本轮 Mole 进程限时 150 秒。预览失败后可重试或回到快速检查。

StatPeek 在限制写入、网络和管理员权限的独立进程中调用 Mole 的 clean 模块，固定使用 `--dry-run`。本轮临时报告单独保存，结束后移除，保留原有 `clean-list.txt`。隔离下进程可见性受限，Mole 可能保留更多应用缓存。版本不兼容、隔离不可用或结果解析失败时，停止深度检查，不会改为直接清理。

除面板检查的四类外，仅在本轮 Mole 候选覆盖指定文件或其固定目录时，补查 Homebrew bottle 清单、npm 预编译下载、tnpm 调试日志和 pnpm 公开源的包索引。它们同样需要闲置超过 30 天。重新构建或安装可能需要重新编译或联网，旧日志无法恢复。目录提示和其他候选仅作参考，不计入可清理大小。确认只处理列出的文件，不执行 Mole 全量清理。

**分盘复核**　内置盘与外接盘分别列出可选大小，按实际文件所在卷统计。可重建缓存与需复核的旧日志、编译中间文件均默认不选。切盘、关闭或刷新清空勾选，每次只确认一个卷。清单有效期五分钟。只读项显示保留原因，父目录包含子项，不相加。项目占用改用逐目录检查，避免把 Mole 的跨盘抽样估计当成可释放容量。

**外接盘 Gradle**　内置盘深扫检查本地 Gradle 目录。主动选择双盘扫描后，另支持指向外接卷真实 .gradle 目录的单层绝对链接。对 build-cache-1 内的独立归档只读核对文件名、缓存键、任务类型和归档条目，不解包到磁盘。仅支持核验通过的 Android 资源压缩任务。含证书、签名或符号的归档、转换目录、下载依赖、共享索引、锁文件和未知任务均保留。确认后重查链接目标、卷、目录、保护规则和文件身份，缓存锁被占用时跳过。下次构建可能需要重新压缩资源。

快扫和深扫根据 `~/.config/mole/purge_paths` 在主目录下指定的一级项目根和 `.codex/worktrees` 内向下查两层定位仓库。配置文件不存在时只尝试 `~/Developer`、`~/Projects` 和 `~/Code`，显式空配置关闭项目发现。仅手动双盘深扫还会读取配置中的本机外接卷项目根。对仓库中的 `app`、`flutter`、`apps/<子项目>` 和 `cross-platform/flutter/apps/<子项目>`，额外检查已跟踪 pubspec.yaml 且有 lib 与 test 目录的 Flutter 子工程，只识别 `build/test_cache/build` 下固定格式的测试内核。保留应用内核、构建标记与其他中间产物。只在非重定向的 Git 仓库内补查 Flutter 测试缓存、具有对应源文件的 Python 字节码、Ruff 数字索引和限定路径的 Android DEX。项目缓存必须已被 Git 忽略，索引及 HEAD 中均没有该文件。无关的未提交改动不阻止独立缓存入选。Android DEX 仍要求工作区已跟踪内容无改动。Flutter、Python、Ruff 和已验证的 Gradle 独立缓存需至少 24 小时未修改，检查内容本身可能更新访问时间，因此按内容和属性变化时间判断，并单独检查进程占用。确认时重查。无法核验 Git 或检测到占用时保留。APK、App、源码、签名、dSYM、交付目录和依赖不加入清单。项目候选最多 128 个，深扫的补充统计设置时间与数量上限，不递归清空目录。设置菜单末尾显示 ZY Apps 署名和公开版本，点击左侧标识打开官网。

若存在 `~/.config/mole/whitelist`，面板检查继续排除受保护路径。**保护名单内 · 可重建** 只在手动扫描中列出。快扫与深扫都核验 Flutter 测试内核、时间戳与源码大小匹配的 Python 字节码和带缓存标记的 Ruff 项目索引。保护名单里的 Go 构建动作索引和 Gradle 资源压缩缓存只在深扫核验。仅支持已识别的路径、文件名和格式，不放行 DEX、下载包或日志。勾选后点「核对所选」，最后点「放行并清理」才会永久删除。放行仅限本轮已选文件，不修改保护名单，不影响每日维护。匹配的规则发生变化时跳过，名单读取出错时停止清理。

仅处理当前用户、同一设备上的单链接普通文件。除上方核验过的 Gradle 入口外，跳过目录重定向。跳过占用及身份或时间变化的文件。每轮最多检查 512 个候选，超出时标明仅部分可查。实际净变化还会受其他程序读写、共享数据块及系统可回收空间估算影响。

## 每日开发缓存维护

在面板右上角打开「设置」，勾选「每天 04:30 清理开发缓存」。新安装默认关闭。首次开启立即检查。之后仅在 StatPeek 运行时按本机时间执行，错过 04:30 会在下次打开或唤醒时补做一次。完成后到下一个 04:30 前不会重复扫描。退出后不会被系统重新唤起，清理中退出会等待当次操作完成。无需运行 Codex。此功能独立于开机启动、手动磁盘和内存清理。需要本机 Xcode 工具链和 APFS。

| 对象 | 自动处理范围 |
| --- | --- |
| 模拟器壁纸 | 仅已关机、未占用且可处理快照独占空间超过 1 GiB 的单台设备。在临时快照目录中合并内容完全相同的数据块。 |
| 真机安装缓存 | 同一设备、应用标识和签名团队，最新构建号更高、版本未回退且新旧包均通过签名验证。保留新版，跳过未静置满 24 小时的旧缓存、占用和变化中的文件。 |
| Instruments | 仅系统临时目录下格式匹配、闲置超过 7 天的跟踪文件。保留 .trace 报告。 |
| Codex 截图 | 在 `~/.codex/visualizations` 和 `~/Documents/Codex` 各自目录内检查静置超过 24 小时且不小于 256 KiB 的 PNG、JPEG 和 WebP。用 APFS 写时复制去重，保留路径，修改一份不会影响其他副本。 |

可在「设置」查看上次运行日志，路径为 `~/Library/Logs/StatPeek-cache-care.log`。未授权的目录会跳过，其他检查继续。取消勾选即可停止后续自动检查。若日志提示访问受限，请核对「隐私与安全性」中 StatPeek 的文件夹授权。macOS 27.3 及以上优先按 [Apple 的文件夹授权说明](https://support.apple.com/en-us/149699) 选择所需目录。真机旧安装缓存位于 `~/Library/Containers/com.apple.CoreDevice.CoreDeviceService/Data/Library/Caches/AppInstallationBinaryDeltas`，文稿截图位于 `~/Documents/Codex`。如果只授权部分文件夹，系统会在「文件与文件夹」中显示授权结果。

完全磁盘访问权限覆盖整个应用以及它启动的工具。开启前请确认信任本机安装。重签名后请复核系统授权。

运行 `/usr/bin/python3 -I -B -S Maintenance/test_cache_care.py` 可验证隔离样例与脚本摘要。安装后用 `~/Applications/StatPeek.app/Contents/MacOS/StatPeek --check-cache-care` 进行只读检查。终端和菜单栏应用的权限可能不同，请以实际运行日志为准。

## 构建与运行

需要 macOS 13+ 和支持 Swift 6 的 Xcode。本次验证环境为 Apple Silicon、Xcode 27.1。

1. 打开 `StatPeek.xcodeproj`。
2. 选择 `StatPeek` Scheme、`My Mac`。
3. 按 Run，在屏幕顶部状态栏查看指标。

项目提供本机 ad hoc 签名设置，便于源码构建。正式分发前应配置自己的签名及公证；公开仓库不等于已完成应用商店发布。

```sh
xcodebuild -project StatPeek.xcodeproj -scheme StatPeek -configuration Release -destination 'platform=macOS' test
xcodebuild -project StatPeek.xcodeproj -scheme StatPeek -configuration Release -destination 'platform=macOS' build
```

构建保持 Xcode 配置的 Derived Data 位置。用 `xcodebuild -showBuildSettings` 查看 `TARGET_BUILD_DIR`，将验证通过的 Release `.app` 安装到个人应用目录 `~/Applications/StatPeek.app`。每次更新均停止旧版、替换该固定副本并后台启动新版，核对唯一运行进程及版本后清理本次旧副本和构建重复 App；用户设置和磁盘历史保留。工程交付约定见 [AGENTS.md](AGENTS.md)。

项目已包含生成后的 Xcode 工程。只有修改 `project.yml` 时才需要 [XcodeGen](https://github.com/yonaskolb/XcodeGen)：

```sh
xcodegen generate
```

## 应用信息

| 字段 | 内容 |
| --- | --- |
| Product / Target / Scheme | StatPeek |
| Bundle identifier | com.zyapps.StatPeek |
| Version / Build | 0.3.9 / 50 |
| Category | Utilities |
| Minimum macOS | 13.0 |
| App icon | 10 个标准 macOS AppIcon 资源尺寸 |
| Dock / Main window | 无 |

最初原型的 `local.StatPeek` 偏好会迁移到当前标识；已有新标识下的选择不会被覆盖。

## 指标口径

- **磁盘**：用户主目录所在卷的可用容量，按 1000 进位（1G = 10 亿字节）。与访达一样计入系统预计可回收的空间，系统无法提供有效估计时显示空闲空间。采样时间和取整精度会影响末位。切换统计方式时保留原始历史，重新建立比较基准。
- **CPU**：Mach 系统 ticks 的两次差值，总体为 0–100%，不是单个进程的百分比。
- **内存**：估算活动监视器中「已使用内存」占「物理内存」的比例。排除空闲页及文件支持页，重叠的预读页只扣一次。此百分比与内存压力图含义不同。
- **GPU**：驱动提供的 `IOAccelerator / PerformanceStatistics / Device Utilization %`；多 GPU 取可读设备的最高值。字段缺失时浮层显示「不可用」，状态栏显示 `—`。该字段的跨驱动稳定性没有保证。

首次 CPU 采样需要建立基线，短暂显示 `…`。macOS 13 和 Intel 实机尚未单独验收。

规格与验收标准见 [SPEC.md](docs/SPEC.md)，验证记录见 [VALIDATION.md](docs/VALIDATION.md)，图标设计及生成提示见 [icon-design.md](docs/icon-design.md)。

## 不操作桌面输入的布局验证

```sh
python3 scripts/verify-layout.py --output work/verification/layout-new-run
```

默认布局检查需要独立扩展屏。脚本沿用 Xcode 配置的构建位置，在扩展屏创建不获取焦点、不接收鼠标事件的独立窗口，以临时偏好和临时数据库检查浅/深色、四档可用高度及顶部/中段/底部，并执行 1,000 次切换：交错 250 次失活、1,000 次重复动作与 1,000 次旧鼠标事件，检查每次切换及关闭后无延迟重开。NSEvent 仅作为进程内数据交给生产处理入口，不投递到系统事件队列；只截取自己的测试窗口，不操作鼠标或键盘。输出目录必须为新目录，截图使用合成数据和隔离的 4.2 MB 日志。见 [状态栏点击验收记录](docs/status-toggle-acceptance.json)；早期结果见 [浮层开关验收记录](docs/presentation-acceptance.json) 和 [独立布局验收记录](docs/independent-layout-acceptance.json)。

颜色选择器的独立生命周期检查：

```sh
python3 scripts/verify-layout.py --color-picker --output work/verification/color-new-run
```

四项各运行选色关闭、取消关闭、重开选色三阶段。打开实际系统 Popover，通过系统颜色模型触发真实颜色回调；最后阶段交错失活再处理关闭动作，并重复派发同一点击，确认不会重开。不向桌面发送输入、不切换前台应用。当前证据见 [状态栏点击验收记录](docs/status-toggle-acceptance.json)，此前记录见 [颜色浮层验收记录](docs/color-lifecycle-acceptance.json)。

原生状态栏按钮的独立窗口回归：

```sh
python3 scripts/verify-layout.py --status-gesture --output work/verification/status-gesture-new-run
```

在自己的非激活测试窗口中驱动真正的 NSStatusBarButton 类，检查 500 次手势、每次只有一个动作、失活交错不闪回，以及动作没有当前事件或转发另一事件时的关闭意图。释放事件只进入本测试进程自己的队列，不进入系统输入队列；这不等同于物理点击用户桌面的状态栏。最新对比及验证边界见 [纯色点与关闭修复](docs/evidence/status-dot-20261026/comparison.html)。

分层 Esc 与外部关闭检查：

```sh
python3 scripts/verify-layout.py --layered-dismissal --output work/verification/escape-new-run
```

对四项分别验证主面板取消命令、颜色子窗口的 Esc 处理入口，以及外部点击处理入口：第一次 Esc 只收回颜色选择器，第二次关闭主浮层；外部关闭一次收回两层。12 个流程保存 20 个截图状态，并验证重开、保存与不抢焦点。测试直接调用生产处理入口，不发送物理键盘或桌面鼠标事件，见 [分层关闭验收记录](docs/layered-dismissal-acceptance.json)。
