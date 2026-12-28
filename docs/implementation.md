# 已实现功能与开发入口

这里记录当前源码的行为。发布包的版本和实机验证范围见 [README](../README.md)，术语见 [GLOSSARY](../GLOSSARY.md)。修改某项功能时，一起更新对应的行为、实现入口和验证方法。历史计划和实机记录保留当时的结论。

## 先分清硬盘和卷

**“我的卷”只包含用户单独添加并保存目标挂载点的卷。** 离线后仍保留配置。“外置硬盘”按 macOS 当前识别的外置物理盘展示，包括没有挂载配置或没有可识别卷的盘。接入、浏览、刷新和打开文件夹都不会添加配置。

例如，一个硬盘柜中有两块盘，第一块有两个卷，第二块有一个卷。只给其中一个卷配置了目标挂载点时，外置硬盘计两块，我的卷计一个。卸载该卷不会影响相邻卷。推出第一块盘会请求卸载它的两个卷，第二块盘继续保留。

| 要改的行为 | 本文入口 | 首先查看 |
| --- | --- | --- |
| 添加卷、编辑路径、移除配置、迁移 | [挂载配置](#挂载配置) | [DiskManager](../Sources/Services/DiskManager.swift) |
| 侧栏、返回、热插拔和刷新 | [窗口和刷新](#窗口和刷新) | [ContentView](../Sources/Views/ContentView.swift) |
| 多柜、端口、长型号、空间用量、健康读数 | [外置硬盘](#外置硬盘) | [ExternalDriveOverview](../Sources/Views/ExternalDriveOverview.swift) |
| 卷归属、添加或跳转、Finder | [包含的卷与打开目录](#包含的卷与打开目录) | [DriveVolumes](../Sources/Services/DriveVolumes.swift) |
| 单卷挂载到系统默认位置 | [系统默认挂载](#系统默认挂载) | [DefaultVolumeMount](../Sources/Services/DefaultVolumeMount.swift) |
| 整盘推出、推出后刷新、重新接入 | [整盘推出](#整盘推出) | [DriveEjection](../Sources/Services/DriveEjection.swift) |
| 手动和批量操作、结果核实 | [挂载与卸载](#挂载与卸载) | [VolumeOperation](../Sources/Models/VolumeOperation.swift) |
| 管理员授权、助手和驱动 | [授权与驱动](#授权与驱动) | [PermissionSetup](../Sources/Services/PermissionSetup.swift) |
| 登录项、后台任务、通知 | [登录后自动挂载](#登录后自动挂载) | [LoginTask](../Sources/Services/LoginTask.swift) |
| 设置页版本、标签和自动发布 | [版本与发布](#版本与发布) | [版本解析](../scripts/version.sh) |
| 回归范围、打包与实机记录 | [如何验证](#如何验证) | [测试目录](../Tests) |

## 挂载配置

[UMTApp](../Sources/UMTApp.swift) 先调用 [ConfigurationUpgrade](../Sources/Services/ConfigurationUpgrade.swift)，再进入窗口或登录任务。旧目录 `~/.SimpleNTFS/` 和旧文件 `ntfs-disks.conf` 可迁移到 `~/.umt/volumes.conf`。已有新文件时优先使用，不合并。新目录与旧配置冲突时停止并提示。

- [AddDiskSheet](../Sources/Views/AddDiskSheet.swift) 支持扫描选择和手填卷 UUID。配置以卷 UUID 为键，行内第一个冒号分隔 UUID 和目标路径。加载取首条有效配置。编辑合并同 UUID 的条目，移除会删除全部匹配条目。
- [DiskManager](../Sources/Services/DiskManager.swift) 写入成功后更新列表。编辑目标不会移动实际挂载点。移除配置不会卸载卷、删除卷内文件或撤销已有授权。
- 新增和编辑在写入前按授权规则检查解析后的单个目标，避免主目录本身、过长路径或控制字符导致整份配置无法授权。旧配置仍按原规则读取，方便就地修正。授权时另行核对全部目标及重复项。
- [DiskInfo](../Sources/Models/DiskInfo.swift) 分开保存目标路径、实际路径和查询状态。明确离线、确认未挂载、状态未确认各有含义。上次确认的信息可供参考，不能用来执行操作。

对应 `ConfigurationTests`、`ConfigurationCompatibilityTests`、`ConfigurationUpgradeTests`、`UnconfirmedStateTests`。

## 窗口和刷新

[DriveNavigation](../Sources/Models/DriveNavigation.swift) 管理总览、硬盘详情、卷详情。侧栏切换会重建返回路径，详情互跳可返回。硬盘消失或移除配置后清理无效页面。设置页由 [ContentView](../Sources/Views/ContentView.swift) 单独控制。

硬盘详情、卷详情和设置页共用工具栏的返回按钮。箭头周围 44 × 44 点的区域都可点击。验收时分别从总览和卷详情进入硬盘详情，点击箭头旁的留白应回到来源页，点击标题应留在当前页。

**点击范围**　[ButtonHitArea](../Sources/Views/ButtonHitArea.swift) 在按钮标签内部设置内边距、最小高度和矩形点击区域。工具栏的“推出”和“刷新”高至少 44 点，行内操作如“打开”和“编辑”高至少 28 点。自绘操作在同一区域显示浅色悬停底色，禁用时不高亮。原生带边框按钮和开关保留系统反馈。通知关闭、复制卷 UUID、登录异常提示和硬盘卡片右上角操作也有独立点击区域。卡片的详情按钮用 `DriveTileHitArea` 排除右上角操作区，按钮禁用或替换成进度圈时也不会穿透。登录开关保持独立。macOS 13 及以上的菜单用按钮样式覆盖整个标签，macOS 12 保留系统无边框菜单和原生箭头。

验收时在模拟窗口中分别点图标、图文间隙、文字和上下留白。检查“推出”只出现确认框，“刷新”只刷新，两个操作之间的空隙均不触发。移入和移出操作区，核对高亮范围、禁用状态和相邻操作。点卡片右上角的推出、单卷挂载和多卷菜单（包括边缘和忙碌时）不能进入详情，点卷行的“打开”不能触发相邻操作。添加卷表单须点“重新扫描”和“手动输入 UUID”的图文间隙。辅助功能直接激活按钮不能代替这些坐标检查。

| 触发 | 读取与更新 | 约束 |
| --- | --- | --- |
| 打开窗口 | 各窗口启动 [ExternalDriveStore](../Sources/Services/ExternalDriveStore.swift)，共享 DiskManager 读取配置和卷状态 | 进入外置页才按需读健康信息 |
| 接入、断开、挂载点变化 | Disk Arbitration 事件合并后重扫物理清单 | 连接变化使旧的操作资格失效，不自动挂载或重试卷查询 |
| “我的卷”刷新 | `loadConfig` 重读配置和实际状态，合并并发请求，按配置版本和连接变化丢弃过期结果 | 读取配置失败需提示，不能视为空配置 |
| “外置硬盘”刷新 | 重新扫描、按需核实状态有变化的已配置卷、更新健康读数 | 各窗口共享最新物理清单。较新的成功扫描可恢复其他窗口的错误页，较早扫描的失败不会清空它。超时任务结束且已有更新的成功清单后，后续设备事件可再次触发扫描。全部卷未挂载时跳过该盘健康读取。卷查询超时或命令退出未确认时，等待后在“我的卷”手动核实 |
| 设置页刷新 | 重查授权和登录设置 | 不触发登录任务 |

[ExternalDrive](../Sources/Models/ExternalDrive.swift) 用整盘 IOMedia 注册 ID 区分本次连接。设备名如 `disk7` 可被其他盘复用。只有成功的物理清单扫描更新共享连接记录，按扫描开始时间拒绝旧窗口的过期结果。单盘健康读数不会重新提交连接清单。卷归属和可操作状态分别由外置清单和 [VolumeQuery](../Sources/Services/VolumeQuery.swift) 核实，后者解析 `diskutil` 的 plist，并追溯 APFS 物理存储。

同一连接的可读清单少了一个卷，或卷身份、挂载状态、路径或读写性与已确认的卷信息冲突时，立即撤销旧操作资格，等独立卷查询核实。清单读取失败不能据此断定卷已移除。重叠的旧查询不能覆盖较新的冲突。后续查询失败时保留最近一次核实结果用于拦截过期扫描，不用它恢复操作资格。独立查询确认卷已离线时，旧清单里同 UUID 的挂载信息失效，不能据此推出或打开。挂载和推出后的失效范围限于目标盘，保留其他盘的更新。编辑目标挂载点时也按当前卷信息显示实际位置。新开窗口、添加配置或批量收尾时，自动刷新不会重新查询已超时或命令退出未确认的卷。操作时或超时后保存相同 UUID 的新配置也会保留超时保护。自动查询其他卷时避免通过回退枚举再次访问仍连接的超时盘。共享清单确认移除硬盘后，各窗口同步移除它的健康读取超时提示。同盘各卷分别解除超时保护，一个卷的失败不会覆盖相邻卷的新核实结果。此时身份明确且已单独核实的未挂载卷可以使用系统默认挂载，整盘推出仍需等待其他卷核实。用户独立刷新并确认卷状态后，历史命令的退出记录仍保留用于诊断，不再限制后续按需核实。

卷查询超时或命令退出未确认时，同一进程按卷 UUID 保留停查原因。移除配置后重新添加，或从其他窗口重新加载同一 UUID，沿用新配置的目标，不恢复旧设备信息，也不会自动重试。手动刷新确认状态或离线后解除保护。移除配置后，其他卷自动刷新如需回退枚举，每次发命令前都检查最新物理清单。只有停查后的完整清单可排除该卷时才继续，身份不明时保留直接查询的失败提示。

回退中若普通清单、APFS 清单或设备详情报告停查 UUID，立即停止后续命令。仅有设备名时，可能需一次详情查询才能确认身份。中止枚举保留已有的查询结果和冲突证据，不把未执行的命令当作查询失败。

对应 `ExternalDriveTests`、`RefreshTests`、`RefreshRaceTests`、`OverlappingRefreshTests`、`VolumeQueryTests`、`QueryCommandTests`、`UnconfirmedStateTests`、`OperationCommandTests`。

## 外置硬盘

[ExternalDriveQuery](../Sources/Services/ExternalDriveQuery.swift) 从 IOKit 筛选系统报告为外置、有容量的整盘，排除虚拟设备和磁盘映像。硬件 RAID 只暴露一个设备时，界面也只能展示这一块。

- **分组**　有硬盘柜特征的 USB 集线器，或同一 USB 桥下的多块盘，可以成组。普通集线器不足以证明是硬盘柜。无法归组的设备显示在“直连硬盘”。同名柜用设备名辅助区分。
- **端口**　只有端口表完整、编号连续且占用情况与检测到的盘一一对应时，才显示端口位置和“未检测到设备”。其余情况只列实盘。USB 端口不能证明物理盘位编号、总数或空闲情况。
- **显示**　[总览](../Sources/Views/ExternalDriveOverview.swift) 初次展示单柜展开、多柜收起，支持逐柜或全部展开与收起。型号按卡片宽度排成一至两行，悬停和[详情](../Sources/Views/ExternalDriveDetail.swift)保留完整名称。柜内硬盘可从详情定位回总览。
- **空间用量**　柜内和直连硬盘的卡片与详情均显示已用容量、占整盘容量的百分比和用量条。[DriveVolumes](../Sources/Services/DriveVolumes.swift) 在扫描时复用系统挂载表缓存，无需添加挂载配置或额外访问卷目录。读数可能滞后于实际写入。[ExternalDrive](../Sources/Models/ExternalDrive.swift) 汇总可见卷的已用空间，同一 APFS 容器的相同读数只计一次。部分卷未挂载、读数缺失或相互冲突时不显示整盘比例。用量变化不影响挂载和推出前的身份核对。
- **健康**　[DriveHealth](../Sources/Services/DriveHealth.swift) 经原生 ATA 或 NVMe 接口读取设备支持的字段，不开启 SMART 或发起自检。设备警告或机械盘报告待处理扇区时显示“需关注”。不支持或无法确认时显示“健康未知”。温度、通电、扇区和读写量按设备提供的有效数据展示。
- **查看指标**　有设备报告或详细读数时，硬盘详情显示“S.M.A.R.T. 指标”。点击标题、行内空白或右侧箭头均可展开和收起。展开只显示已有读数，不触发硬盘查询。警告在收起时仍可见。
- **时限**　同一进程同时只允许一次健康查询。同步驱动调用可能超过界面等待时限，迟到结果丢弃，阻塞期间不叠加查询。正常重扫按连接复用读数，手动刷新可重新读取。

对应 `ExternalDriveTests`、`DriveVolumesTests`、`DriveHealthTests`。用模拟设备在最窄窗口检查四列卡片和直连硬盘，核对长型号、用量和健康提示均可读，进入详情后用量一致。未挂载或用量未确认时不应显示为 0%。

## 包含的卷与打开目录

[DriveVolumes](../Sources/Services/DriveVolumes.swift) 沿服务树查找整盘文件系统、分区和合成 APFS 卷，结合 Disk Arbitration 和内核挂载表判断实际状态。清单读取失败与确认没有卷分别显示。可挂载的 EFI、恢复分区、APFS 系统等辅助卷保留在整盘成员中，`visibleVolumes` 仅用于展示。

- 清单完整且 UUID 唯一时，已配置卷可跳到卷详情。未添加的支持格式可进入添加流程，重新扫描并核对预选卷，由用户保存目标。预选时合并普通清单、APFS 清单和设备详情中的身份信息。重复 UUID 或归属不明时不自动关联，仍可手动选择。
- [我的卷详情](../Sources/Views/VolumeDetail.swift) 和[硬盘详情](../Sources/Views/ExternalDriveDetail.swift) 共用 `MountedFolder`。前者核对配置卷的 UUID、设备和所属连接，后者可直接打开未配置的已挂载卷。只读卷也可打开。
- 点击时检查整盘和目标卷两个 IOMedia 注册 ID 仍存在，使用 `MNT_NOWAIT` 核对内核挂载表中设备与实际路径，再交给 Finder。路径改变、状态失效或连接更换时停止，不回退到目标目录或上次挂载点。

每份完整物理清单只建立一次卷 UUID 归属索引，供连接变化核对和详情跳转复用。隐藏卷参与判重，同盘重复也不关联。扫描窗口直接采用核对后的清单，其余窗口通过共享更新接收，避免发起窗口重复发布同一次扫描。

对应 `DriveVolumesTests`、`ExternalDriveTests`。

## 系统默认挂载

总览的“挂载”只在整盘未挂载且有可选卷时显示。一个可见卷直接操作，多个可选卷按名称和设备号选择。“包含的卷”里每个已确认未挂载的可见卷都可以单独操作，其他卷保持原状。系统已移除的设备、隐藏分区和挂载状态不明的卷没有这个入口。

[DiskManager.mountDefault](../Sources/Services/DiskManager.swift) 核对最新清单并协调卷锁。[DefaultVolumeMount](../Sources/Services/DefaultVolumeMount.swift) 重读物理盘及卷的 IOMedia 身份与挂载状态，只向所选卷发送一次普通 `DADiskMount`，路径传 `nil`，由 macOS 选择。不调用受限助手，不修改目标目录或新增配置。系统返回后复查同一卷的实际路径和读写标志，NTFS 可能只读。旧清单失效后重新扫描，超时不自动重试。

对应 `DefaultVolumeMountTests`。

## 整盘推出

总览卡片和详情工具栏都由 ContentView 确认盘名、设备和整盘影响范围。[DiskManager.eject](../Sources/Services/DiskManager.swift) 检查配置读取结果、整盘成员和操作状态，给受影响的已配置卷取得 `VolumeClaim`，与登录和手动操作互斥。[DriveEjection](../Sources/Services/DriveEjection.swift) 以当前用户调用 Disk Arbitration，每步复核原物理连接。发出卸载前重读成员清单、卷身份和当前挂载表，确认与用户确认时一致且至少一个卷仍在挂载。只有普通整盘卸载成功才请求推出。不强制、不自动重试，不改配置。

总览、详情和操作校验共用 [ExternalDrive](../Sources/Models/ExternalDrive.swift) 的 `mountState`。应用首次启动、自动重扫和手动刷新都按当前卷清单判定，不记录或恢复已推出的设备列表。

| 当前观测 | 界面及后续处理 |
| --- | --- |
| 至少一个卷已挂载，包括隐藏的辅助卷 | 显示“推出”。确认时重查连接和卷清单，状态变化后拒绝旧请求 |
| 已识别的卷全部未挂载 | 显示“未挂载”，隐藏推出入口，仍可查看卷。该状态不能证明整盘推出成功 |
| 卷清单不可读、没有可识别的卷或没有确认已挂载且部分状态不明 | 显示“挂载状态未确认”，隐藏推出入口 |
| 推出结束或中途失败 | 只提示本次操作结果，使旧清单失效，重扫确定盘是否仍在和各卷状态。旧窗口、迟到结果不得恢复旧操作 |
| 推出超时 | 不能据此拔盘。没有配置卷的盘需手动刷新并确认卷清单非空且各卷挂载状态可读，已配置卷超时则等待后在“我的卷”核实 |

对应 `DriveEjectionTests`、`RefreshRaceTests`、`ExternalDriveTests`。

## 挂载与卸载

- [DiskManager](../Sources/Services/DiskManager.swift) 的 `performOperation`、`performBatch` 只处理已配置卷。批量菜单只列出有可操作卷的动作。批量固定起始范围，串行执行，每次复查资格，失败后继续处理其他卷，最后刷新可纠正先前的成功结果。
- 容量查询要求 `df` 返回的设备与卷设备完全一致。路径已回落到其他文件系统或来源不明时，卷状态未确认，不采用该容量。重新挂载先核实当前卷、原位置、后续挂载授权和目标，再普通卸载。挂载前重新检查。第二步失败会核实实际状态，不自动回滚。手动和登录挂载区分卸载命令返回与卷实际未挂载，核实前不宣称卸载成功。
- [CommandRunner](../Sources/Services/CommandRunner.swift) 分开处理超时、进程退出未确认和输出不完整。[VolumeOperation](../Sources/Models/VolumeOperation.swift) 定义限时核实和结果判断。命令返回后核对同一卷的实际挂载点或卸载状态，核实期间不重复执行挂载或轮询容量。
- 从“我的卷”新发起的 NTFS 挂载还要确认系统报告可写。位置已确认但只读或可写性未知时报告失败，仍可普通卸载。窗口提示与卷详情中的上次结果分开保存。

对应 `OperationTests`、`OperationCommandTests`、`BatchOperationTests`、`ManualSafetyTests`、`CommandRunnerTests`、`NTFSVerificationTests`。

## 授权与驱动

[设置与权限](../Sources/Views/SettingsView.swift) 通过 [PermissionSetup](../Sources/Services/PermissionSetup.swift) 申请管理员批准整份挂载配置，包括离线卷。空配置、无效行、重复 UUID 或等价目标会阻止授权。新增卷或改变目标后需要重新批准。撤销会移除专用规则、助手、策略和托管驱动副本，保留配置和实际挂载状态。系统隐私权限另行管理。侧栏按当前权限配置提示，历史授权失败在设置页单独列出。

[MountPolicy](../Sources/Services/MountPolicy.swift) 定义非交互请求和策略。[受限助手](../Helper/UMTHelper.swift) 通过 [RestrictedOperation](../Sources/Services/RestrictedOperation.swift) 独立核对用户、卷 UUID、唯一外置来源、设备、格式、授权目标和当前状态。挂载前检查目录身份、权限和占用。目标规则与支持格式见 [README](../README.md#支持范围)。

[NTFSInstallation](../Sources/Services/NTFSInstallation.swift) 核验并准备独立的驱动副本，管理员批准后安装。[NTFSDriver](../Sources/Services/NTFSDriver.swift) 检查脚本和 macFUSE 依赖。设置页后台核对四个托管文件的类型、可读性和程序执行权限，拒绝软链接和空文件。这里只报告文件检查结果，挂载前另行核实能否启动。Homebrew 更新不会替换已安装副本。处理驱动、授权和实机操作前先看 [NTFS 验收与注意事项](ntfs-acceptance.md)。

对应 `PermissionsTests`、`PermissionSetupTests`、`MountPolicyTests`、`RestrictedOperationTests`、`CapabilityTests`、`NTFSInstallationTests`。

## 登录后自动挂载

[LoginItem](../Sources/Services/LoginItem.swift) 管理登录项。macOS 12 或本地临时签名版使用用户 LaunchAgent，macOS 13 及以上的证书签名版新注册用 SMAppService，保留已有用户项。默认关闭，开启后从下一次登录生效。开关表示用户选择，注册、加载和待批准状态来自当前系统查询。无法确认旧项或当前项时保留文件并停止注册或自动运行。注册报错时复查实际加载状态，仅在进程已退出、服务确定未加载且文件仍属于本次创建时清理。已安装的登录项须符合 umt 模板和文件权限要求，注销前后核对系统状态和原文件身份。同名的自定义文件保留，即使多次关闭也不会当作 umt 的配置。请求通知权限后重新读取授权结果。

[LoginTask](../Sources/Services/LoginTask.swift) 控制每次登录只运行一轮。[LoginVolumeDiscovery](../Sources/Services/LoginVolumeDiscovery.swift) 等待 5 秒，首次清单限时 15 秒，之后只限时复查已发现但未就绪的设备。[LoginMounts](../Sources/Services/LoginMounts.swift) 只处理已配置且来源确认的外置卷。已在目标的卷保持原样，包括只读 NTFS。明确内置或离线的卷跳过，冲突或状态不明时报告原因。

首次扫描检查全部候选卷。单卷预检和卸载后复查仍使用完整清单核对卷 UUID、目标冲突和已占用的路径，只对当前卷比较实际位置、检查目标目录，避免反复打开其他卷的目标目录。执行前仍独立复核目标并按需创建目录。

手动操作与登录任务共用卷锁，手动处理过的卷退出本轮。关闭开关后，完成已开始的卷及核实，停止后续卷。[LoginNotifications](../Sources/Services/LoginNotifications.swift) 每轮最多发一条异常汇总。同一卷挂载成功后又出现多次异常时，首次报告该卷时列出已核实的位置，后续按顺序保留每条异常，避免重复显示同一次挂载。未送达时保留最新一条，下次手动打开补显一次。

对应 `LoginTaskTests`、`LoginVolumeDiscoveryTests`、`LoginSourcePathTests`、`LoginMountTests`、`LoginCoordinationTests`、`LoginNotificationTests`。

## 版本与发布

[build.sh](../build.sh) 在创建产物前，从仓库根目录调用 [版本解析脚本](../scripts/version.sh)。普通构建取当前提交前七位和工作区修改状态。只有显式传入 `UMT_RELEASE_TAG` 才按发布标签解析，空值或格式错误会终止构建。格式和版本对照见 [README](../README.md#版本与发布)。

[设置与权限](../Sources/Views/SettingsView.swift) 使用编译时生成的 `BuildInfo.swift` 中的 `Constants.appVersion`。同一展示版本写入应用的 `Info.plist` 键 `UMTDisplayVersion`，系统版本和构建号分别写入 `CFBundleShortVersionString` 和 `CFBundleVersion`。

[DMG 工作流](../.github/workflows/dmg.yml) 核对三项版本、签名、许可证和镜像。PR、推送到 `master` 和手动运行生成开发包。发布包必须从新推送的 `umt-v` 标签重新构建，即使源码相同也不能用 PR 的开发包代替。只有发布作业可写入仓库。它重新计算 DMG 校验和，确认标签仍指向构建提交且该提交已合入 `master`，再按标签创建预发布或正式发布。

单独运行 [`./Tests/version.sh`](../Tests/version.sh) 在临时 Git 仓库中检查开发版、标签边界和非法输入。验证应用时，按下方说明隔离输出，分别不传标签、传入 `UMT_RELEASE_TAG=umt-v0.4.0-preview.3` 和 `UMT_RELEASE_TAG=umt-v0.4.0`，回读上面三项版本即可，无需推送标签。

## 如何验证

1. 按上文选择测试名。例如 `./test.sh DefaultVolumeMountTests DriveEjectionTests ExternalDriveTests DriveVolumesTests RefreshRaceTests`。完整模拟回归执行 `./test.sh`。具体选项见 [自动化测试](../README.md#自动化测试)。
2. [test.sh](../test.sh) 为每组测试独立生成可执行文件，使用 `-whole-module-optimization -Onone` 一次编译该组的模型、服务、工具和测试入口，减少重复解析并保留调试断言。改动 SwiftUI、应用入口或助手时，另按 [构建说明](../README.md#构建) 运行 [build.sh](../build.sh)。用独立的 `UMT_BUILD_DIR` 和 `UMT_APP_DIR` 可避免覆盖日常使用的应用。
3. 核对界面时用模拟设备检查单柜、多柜、直连、长型号与窄窗口。两个“打开”入口都要覆盖路径变化和设备替换。默认挂载覆盖单卷、多卷选择、部分已挂载、设备号复用和返回成功却未读到路径。推出要覆盖操作前后、外部卸载、自动重扫、手动刷新、切换窗口、重新挂载和重新接入。单独彻底退出并重启进程，在没有历史记录的情况下检查总览、详情、相邻硬盘和已配置卷。
4. 真实磁盘验收单独记录版本、范围和未验证项。先审代码和模拟测试，再确认允许的实机操作。数据盘上不要压测或循环重试。已记录的证据见 [登录验收](login-acceptance.md) 和 [NTFS 验收](ntfs-acceptance.md)。

[架构修改计划](architecture-plan.md) 记录历史方案，旧配置路径、授权方式和当时测试数量只适用于对应阶段。
