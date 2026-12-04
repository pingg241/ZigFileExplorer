# zfe：用 Zig 写的高性能 Windows 文件资源管理器

目标：打开任何目录都“瞬间”出结果，滚动百万级条目不卡。做法是绕开系统资源管理器里慢的那一层
（Shell 命名空间、逐条 FindNextFileW、GDI、同步图标提取），只在真正好用的地方复用 Windows API。
具体取舍和依据见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)；和 Windows 11 资源管理器逐项对照的功能清单见 [docs/PARITY.md](docs/PARITY.md)。

## 版本锁定

| 项目 | 锁定方式 |
|---|---|
| Zig 编译器 | **0.17.1**（2026-11 的最新稳定版）。`build.zig.zon` 的 `minimum_zig_version`、`.zigversion`，以及 `build.zig` 里的 comptime 检查：版本不*完全*等于 0.17.1 就直接编译失败 |
| 第三方依赖 | 无。只用 Zig 标准库和 Windows 自带 DLL（ntdll、kernel32、user32、shell32、ole32、d2d1、dwrite） |

Zig 1.0 之前每个次版本都有破坏性变更（例如 0.17 移除了 `@cImport`，并用 `@fromBackingInt` 取代了已弃用的 `@enumFromInt`），
所以锁的是精确版本而不是“最低版本”。

## 构建

```sh
# 安装 Zig 0.17.1：https://ziglang.org/download/ （或 pip install ziglang==0.17.1）
zig build                          # 默认交叉编译 x86_64-windows，产物 zig-out/bin/zfe.exe
zig build -Doptimize=ReleaseFast   # 发布版
zig build -Dtarget=aarch64-windows # ARM64 Windows
zig build test                     # 核心模块单元测试（任何主机都能跑），并检查 Windows 代码能编译
zig build run -- D:\               # 在 Windows 上直接运行，可带起始目录
```

在 Linux/macOS 上 `zig build` 也直接产出 Windows 可执行文件，不需要 MSVC 或 Windows SDK。
最低系统要求：Windows 10 1703（用到每显示器 DPI 感知 v2）。

## 目前能做什么

- **打开文件夹**：原生 NT API 枚举（后台线程、可中途取消），详细信息视图（名称、修改日期、类型、大小，右键列标题可加创建日期、访问日期、属性，以及尺寸、时长、作者、标题、标记这些 Shell 属性列（图片尺寸、音视频时长常见格式自己读文件头，其他走属性系统，后台线程读，基准第 30 节）；拖分隔线调列宽，双击分隔线调到合适宽度，列设置记在注册表里；类型名和资源管理器一样，每种扩展名只问一次系统，基准第 16 节），点任意列标题排序（自然排序，文件夹在前）；
  **文件夹大小**：本机固定磁盘上打开文件夹后，后台多线程算出每个子文件夹的总大小显示在“大小”列（资源管理器要逐个开属性看），按大小排序时文件夹也按大小排，命令面板可关（基准第 17 节）
- **文件操作**：多选、复制 / 剪切 / 粘贴（并行复制、同盘移动）、删除到回收站、永久删除（并行 + POSIX 删除语义）、
  同名冲突对话框（替换 / 跳过 / 保留两者 / 让我决定每个文件）、粘贴回原文件夹起“- 副本”名字、右下角进度卡片（速度、剩余时间、暂停、取消，展开看速度曲线）、
  重命名和批量重命名、新建文件夹、撤销 / 重做（删到回收站的能还原）、
  拖放（拖到别的程序或文件夹，从别处拖进来；放到文件夹行上就放进那个文件夹；按住右键拖，松开时弹出复制 / 移动 / 创建快捷方式菜单）、
  普通右键优先显示常用命令；选「显示更多选项」或按住 Shift 点右键可打开完整 Shell 菜单和第三方扩展；目录变化自动刷新；
  空白处右键有查看 / 排序方式 / 分组依据 / 刷新和系统的“新建”子菜单（文本文档、快捷方式等，新建后直接重命名）
- **导航**：面包屑地址栏（可输入路径）、左侧导航树、标签页、后退 / 前进 / 上一级、新窗口；
  导航窗格显示快速访问里固定的文件夹，“固定到快速访问”/“取消固定”和资源管理器共用同一份列表（后台读，不拖慢启动）
- **云盘**：OneDrive、Dropbox 这类同步文件夹按它们在注册表里的登记显示在导航窗格最上面（和资源管理器读同一份，基准第 25 节）；进到云盘里自动加“状态”列：云 = 仅联机可用，空心绿勾 = 在此设备上可用，实心绿勾 = 始终保留在此设备上（从目录枚举的属性里直接读，不另外查）
- **最近使用的文件**：导航窗格最上面一项，按使用时间从新到旧列出系统记下的最近打开的文件和文件夹，同一个文件只留一条；目标路径、大小、属性都直接从快捷方式里读（自己按 MS-SHLLINK 规范解析，不逐个访问目标，目标在断开的网络盘上也不卡），和系统 IShellLink 的对比见基准第 26 节；右键可以打开文件所在的位置、从最近使用中删除（只删记录）
- **图库**：导航窗格“主文件夹”下面，“图片”库里所有照片和视频（含子文件夹）合在一起，新的在前、按月份分组、大图标
- **库**：导航窗格最下面的“库”展开就是文档、图片、音乐、视频等库，点进去把库里所有文件夹的内容合在一起列出（名称旁边显示所在文件夹）；库的定义自己从 .library-ms 读，和系统 IShellLibrary 的结果、速度对比见基准第 27 节。库里新建、粘贴、拖进来的东西进库的默认保存位置；“库”这一层可以新建库、改名、删除，“管理库”打开系统的对话框
- **网络**：导航窗格的“网络”在局域网里找计算机：自己发 WS-Discovery 探测（Windows 的“网络发现”用的同一个协议），等 2 秒收回复，名字反查；双击进去就是那台计算机的共享（和系统“网络”文件夹的对比见基准第 28 节）
- **此电脑**：驱动器显示成“卷标 (C:)”，平铺视图有容量条（用掉超过 90% 变红）和“X 可用，共 Y”，详细信息视图有“可用空间”“总大小”两列；卷标和容量在后台线程里取，断开的网络盘不卡界面（基准第 23 节和系统 API 对比）
- **WSL**：当前用户注册了发行版时，侧栏显示可展开的「Linux」。选发行版即可浏览它的文件，地址栏也接受 `\\wsl.localhost` 和 `\\wsl$`。仅列出发行版不会启动 WSL。
- **标签页**：Ctrl+T / Ctrl+W / Ctrl+Tab、中键关闭、拖动换位置；右键菜单有复制标签页、在新窗口中打开、
  关闭其他 / 右侧的标签页、重新打开关闭的标签页（Ctrl+Shift+T，记最近 20 个）
- **网络共享**：地址栏输入 `\\服务器` 列出它上面的共享文件夹（后台线程调 NetShareEnum，服务器不在线不卡界面，基准第 19 节和 Shell 对比），
  双击进去；在 `\\服务器\共享` 按“上一级”回到服务器并选中刚才的共享；地址栏的 `\\服务器` 单独一段可点；
  C$、ADMIN$ 这类管理共享当隐藏项（显示隐藏项时才看到）；命令面板“映射网络驱动器”/“断开网络驱动器的连接”打开系统对话框
- **压缩包**：双击 .zip、.7z、.tar、.tar.gz / .tgz、.tar.xz / .txz、.tar.zst / .tzst，或在地址栏输入 `…\a.zip\子文件夹` 像文件夹一样浏览
  （zip 映射文件、直接读中央目录，不解压；tar 系列解到内存后用 std.tar 解析：gzip 用自写 DEFLATE 解码器（zip 的 deflate 条目也用它，基准第 20 节和标准库对比），zstd 用 Zig 标准库，xz 用自写解码器（多个块并行解，LZMA2 里有字典重置点的也分段并行，
  校验 CRC32 / CRC64 / SHA-256，不认的过滤器退回标准库），基准第 20 节和系统的 tar.exe 对比、第 22 节和标准库的 xz 对比；
  7z 打开时只读头，解压时才用自写的 LZMA / LZMA2 解码器（照 LZMA 规范，测试和 liblzma 的输出逐字节对比）把用到的解压单元解到内存，
  几个单元并行解，支持 LZMA、LZMA2、Deflate、BCJ、BCJ2（-mx9 压 exe 时用的 4 流过滤器）、ARM64、Delta，校验每个文件的 CRC，基准第 21 节和 7-Zip 的 7z.exe 对比），
  双击文件解压到临时文件夹打开，右键“解压到…”/“全部解压”多线程解压到旁边的同名文件夹（基准第 14 节和系统的 zip 文件夹对比）；
  命令面板“压缩为 ZIP 文件”把选中项多线程 deflate 成一个 zip（UTF-8 文件名、保留修改时间，超过 4 GiB 自动用 ZIP64，基准第 15 节）；
  “压缩为 TAR / TAR.GZ 文件”分段并行打包（tar.gz 每 1 MiB 一个 gzip 成员，中文名写进 PAX，系统的 tar.exe 能解开，基准第 29 节）；
  “压缩为 7z 文件”用自写的 LZMA2 编码器，每 8 MiB 一块各自重置字典、多线程并行压（7-Zip 能校验能解开，基准第 31 节和 7z.exe 对比）
- **SFTP 服务器**：地址栏输入 `sftp://用户名@主机:端口/路径`（用户名、端口、路径可以不写）像本地文件夹一样浏览，Ctrl+C 下载、Ctrl+V 上传、新建文件夹、重命名、删除（服务器上没有回收站，会先确认）。SSH 是自写的（curve25519 密钥交换，ChaCha20-Poly1305 / AES-CTR 加密），主机密钥按 `~\.ssh\known_hosts` 核对，第一次连接弹窗给出指纹让你确认；登录依次试 ssh-agent、`~\.ssh\id_ed25519` / `id_ecdsa`、Windows 凭据里存过的密码，最后弹系统的密码框（可勾选保存）
- **命令面板**（Ctrl+Shift+P）：所有命令都能搜，拼音首字母也行（`xjwjj` → 新建文件夹）；复制路径、在终端中打开
- **删到回收站**：本地 NTFS 盘上自己写 `$I` 记录、把文件改名成 `$R`（和 Shell 在磁盘上做的完全一样，Shell 的回收站视图照常显示、能还原），
  比走 IFileOperation 快（基准第 13 节）；回收站设置成“直接删除”、超过容量、组策略、文件被占用等情况都交回 Shell 按它的规则处理
- **回收站**：导航栏或地址栏（`shell:RecycleBinFolder`）进入；自己读 `$Recycle.Bin`，显示原位置和删除日期，
  还原、永久删除、清空回收站；把文件拖到导航栏的“回收站”上就是删除到回收站（基准第 13 节）
- **双栏**：两栏各自独立、都实时刷新；Shift+F5 / Shift+F6 把选中项复制 / 移动到另一栏；“比较两栏”选中两边不一样的项（只在一边、较新、大小不同）
- **搜索**：当前文件夹里递归搜文件名，支持多个词、通配符、引号，以及**拼音和拼音首字母**（`wdwj`、`wodewenjian`、
  `wode文件` 都能找到“我的文件”，多音字每个读音都算）。还能按属性筛选：`size:>10MB`、`size:1MB..5MB`、`datemodified:thisweek`、`modified:>2026-01-01`、`ext:jpg;png`、`kind:folder` / `picture` / `video` / `music` / `document`，键名也可以写中文（`大小:` `修改日期:` `扩展名:` `类型:`），和文件名关键词随意组合。`content:关键字`（或 `内容:`，有空格就加引号）搜文件内容：同一段文字按 UTF-8、UTF-16LE 和系统 ANSI 代码页（中文 Windows 上是 GBK）各找一遍，英文不分大小写，多线程分块读（块间重叠，跨块也能找到），跳过图片 / 视频 / 音频 / 压缩包 / 可执行文件和超过 256 MiB 的文件；和 Win32 常规写法的对比见基准第 18 节。以管理员运行时，本地 NTFS 卷在后台读 MFT 建整卷文件名索引，
  之后跟着 USN 日志更新，搜索直接在内存里多线程匹配（基准第 11 节）；没有管理员权限或不是 NTFS 时多线程 NT 枚举。
  点进搜索框下面列出最近搜过的（也读资源管理器的搜索历史），打字时筛选，并补全筛选关键词（`kind:p` → `kind:picture`）
- **视图**：详细信息 / 小图标 / 中等图标 / 大图标 / 超大图标 / 平铺（名称、类型、大小），每个文件夹记住自己的视图、排序和分组（和资源管理器一样）；**分组**（命令面板“分组依据”：名称 / 修改 / 创建 / 访问日期 / 类型 / 大小，以及尺寸、时长、作者等属性列）：组标题显示名字和个数，点组标题选中整组，详细信息和各种图标视图都分组；修改日期分成今天、昨天、本周早些时候、上周……很久以前（一周从哪天开始跟区域设置），大小档位直接读系统属性 System.Size 的分组定义（和资源管理器同一份、已本地化），名称按首字母（汉字按拼音首字母），排序之后一遍计数排序分组；图片、视频等在图标视图里显示缩略图（后台线程取，
  只取屏幕上看得见的，按扩展名记住哪些类型没有缩略图，不再白取）
- **预览窗格**（Alt+P）：文本自己读、自己判断编码（UTF-8 / UTF-16 / GBK 等），图片视频用缩略图，其余显示图标和文件信息；
  后台线程取，焦点停稳才去读；**详细信息窗格**（Alt+Shift+P）：缩略图、类型、日期、大小（带字节数）、属性，图片尺寸、音视频时长、标题、作者、标记，多选时汇总总大小和修改日期范围
- **项目复选框**、**压缩 / 加密文件名彩色显示**：和资源管理器共用同一个设置（SHELLSTATE），在哪边改两边都变
- **悬停提示**：鼠标在一项上停一会儿弹出类型、尺寸 / 时长、大小、修改日期（和资源管理器共用“显示提示信息”设置）
- **后退 / 前进按钮右键**：最近位置列表，一步跳到任一位置
- **系统图标**：后台按扩展名缓存
- Windows 11 风格外观：跟随系统深色 / 浅色、圆角悬停与选中、细滚动条、平滑滚动；
  CI 每次都在真实 Windows 上跑端到端测试并截图（Actions 运行页的 screenshots 附件）

和系统 API、资源管理器的实测对比见 CI 的“基准对比”步骤输出；和 [Arke](https://github.com/Koimsurai/Arke) 的实测与功能对照见 [docs/ARKE.md](docs/ARKE.md)。

| 操作 | 按键 |
|---|---|
| 移动选择 | ↑ ↓ PgUp PgDn Home End，或直接输入文件名开头几个字 |
| 打开 | Enter / 双击 |
| 上一级 | Backspace / Alt+↑ |
| 后退 / 前进 | Alt+← / Alt+→，鼠标侧键，工具栏按钮 |
| 刷新 | F5 / Ctrl+R |
| 排序 | 点列标题，再点一次反向（属性列也行）；命令面板里也有“按名称 / 修改日期 / 类型 / 大小 / 创建日期 / 访问日期 / 属性 / 尺寸 / 时长排序” |
| 列 | 右键列标题选列（含尺寸、时长、作者、标题、标记）、“将所有列调整为合适的大小”；拖分隔线调宽，双击分隔线调到合适宽度 |
| 全选 / 复制 / 剪切 / 粘贴 | Ctrl+A / C / X / V |
| 框选 | 在空白处按住左键拖出矩形；按住 Ctrl 反选、Shift 并入；拖到上下边缘外自动滚动 |
| 删除 / 永久删除 | Delete / Shift+Delete |
| 重命名 / 新建文件夹 | F2（选中多项时批量重命名成“名字 (1)”“名字 (2)”……）/ Ctrl+Shift+N |
| 全屏 | F11 |
| 撤销 / 重做 | Ctrl+Z / Ctrl+Y：重命名、新建文件夹、移动、复制、删除到回收站（还原） |
| 属性 | Alt+Enter |
| 命令面板 | Ctrl+Shift+P：输入几个字（中文、拼音首字母或英文都行）找到任何命令，回车执行 |
| 复制路径 / 新窗口 | Ctrl+Shift+C（带引号，一行一个）/ Ctrl+N；命令面板里还有“在终端中打开” |
| 隐藏的项目 / 扩展名 | Ctrl+H 切换“显示隐藏的项目”；命令面板里还能切换“受保护的操作系统文件”“文件扩展名”。这几项和资源管理器共用同一份设置（SHGetSetSettings），两边改一处另一边也变。隐藏时全选、删除都碰不到看不见的项；回收站视图始终全部显示 |
| 主题 | 命令面板：跟随系统 / 浅色 / 深色（存在 HKCU\Software\zfe） |
| 回收站 | 右键“还原”；Delete 永久删除；右键空白处“清空回收站” |
| 地址栏 | Ctrl+L / Alt+D / F4 |
| 搜索 | Ctrl+F / Ctrl+E / F3，Esc 退出搜索 |
| 标签页 | Ctrl+T 新建，Ctrl+W 关闭，Ctrl+Tab 切换，中键在新标签页打开文件夹 |
| 双栏 | Ctrl+\ 或工具栏按钮开关，Tab 或点击切换当前栏；Shift+F5 复制到另一栏，Shift+F6 移动到另一栏（能自己做就走并行复制 / 同卷改名，有冲突用自己的对话框） |
| 预览窗格 | Alt+P 或工具栏按钮，左边缘拖动调整宽度；Alt+Shift+P 详细信息窗格 |
| 导航窗格 | Ctrl+Shift+E 展开到当前文件夹；命令面板“总是展开到打开的文件夹”（和资源管理器共用设置） |
| 视图 | Ctrl+Shift+1 超大图标，Ctrl+Shift+2 大图标，Ctrl+Shift+3 中等图标，Ctrl+Shift+4 小图标，Ctrl+Shift+5 列表，Ctrl+Shift+6 详细信息，Ctrl+Shift+7 平铺，Ctrl+Shift+8 内容，Ctrl+滚轮缩放 |

## 目录结构

```
build.zig / build.zig.zon / .zigversion   构建与版本锁定
src/main.zig                               入口
src/bench.zig                              和系统 API 的对比基准（zig build bench）
src/core/        与平台无关的核心（可在 Linux 上测试）
  entries.zig      按列存储的目录条目 + comptime 特化的排序
  natural.zig      UTF-16 自然排序比较
  search.zig       文件名匹配（多词、通配符、大小写折叠）
  searchfilter.zig 搜索里的属性筛选（size: datemodified: ext: kind: content:）
  contentmatch.zig 搜文件内容时在字节里找文字（UTF-8 / UTF-16LE / ANSI）
  groups.zig       分组：按组号计数排序，名称 / 修改日期 / 大小的分组规则，属性列按不同的值分组
  zip.zig          zip 中央目录解析、单个条目解压（store / deflate，CRC 校验，挡住 zip slip），以及写 zip 的头和结尾（含 ZIP64）
  inflate.zig      DEFLATE / gzip 解码：整块输出、64 位位缓冲、查表解码，多个 gzip 成员接着解
  crc32.zig        CRC32：有 PCLMULQDQ 就用折叠，没有就 slicing-by-16 查表
  tar.zig          tar 系列：按魔数认 gzip / xz / zstd，解开后 std.tar 列条目（偏移、大小、时间），挡住 `..`
  xz.zig           xz：从尾部倒着读流和索引，块并行解（LZMA2 + BCJ / ARM64 / Delta），CRC64 用 slicing-by-8
  lzma.zig         LZMA / LZMA2 解码，整块解到一块内存（输出就是字典，匹配直接 memcpy），按字典重置点分段并行
  sevenzip.zig     7z：读头（含压缩的头）、子流和 CRC 对应、编码器链（BCJ、BCJ2、ARM64、Delta 过滤器）
  lzmaenc.zig      LZMA2 编码：区间编码器、哈希链找匹配、xz 快速模式的选择规则，按块重置字典（能并行压也能并行解）
  sevenzipwrite.zig 写 7z 的头和签名头
  pinyin.zig       拼音匹配；pinyin.bin 由 tools/gen_pinyin.py 从 pypinyin 的数据生成（MIT，见 THIRD_PARTY.md）
  textsniff.zig    文本编码判断（预览窗格）
  compare.zig      比较两个文件夹（双栏“比较两栏”）
  searchhist.zig   搜索历史（读写）和建议（历史筛选、筛选关键词补全）
  library.zig      解析库的描述文件（.library-ms）
  wsd.zig          WS-Discovery 报文（拼 Probe、解析 ProbeMatches）
  lnk.zig          解析 .lnk 快捷方式（按 MS-SHLLINK 规范取目标路径、属性、大小）
  mediainfo.zig    读文件头取图片尺寸（PNG / GIF / BMP / WebP / JPEG）和音视频时长（WAV / FLAC / MP4 / MP3）
  index.zig        整卷文件名索引（按列存储、父文件夹链判断范围、多线程搜索、增量更新）
  ssh.zig          SSH 客户端协议：curve25519 密钥交换、主机签名校验（ed25519 / ECDSA / RSA）、ChaCha20-Poly1305 / AES-CTR、重新协商、各种登录方式
  sftp.zig         SFTP v3：列文件夹、多请求流水线上传下载、改名、删除、改修改时间；sftp:// 地址解析
  sshkey.zig       OpenSSH 私钥（含 bcrypt 加密的）、ssh-agent 报文、known_hosts 核对
  dirinfo.zig path.zig format.zig filetype.zig copyname.zig
src/platform/win/  Windows 绑定（全部对照 Zig 自带的 mingw-w64 头文件核对过）
  dirscan.zig      NtOpenFile + NtQueryDirectoryFile
  mft.zig          读 MFT 建索引（FSCTL_ENUM_USN_DATA），跟着 USN 日志更新（FSCTL_READ_USN_JOURNAL）
  recyclebin.zig   读 $Recycle.Bin 的 $I / $R，自己删到回收站、还原、永久删除
  recycle.zig      删到回收站（IFileOperation + 进度回调，撤销时还原）
  ziparchive.zig   把 zip / tar 映射进内存当文件夹列、多线程解压
  zipcreate.zig    新建 zip：多个线程各自压缩，按预留的偏移直接写进同一个文件
  tarcreate.zig    新建 tar / tar.gz：按段并行拼出 tar 流，tar.gz 每段一个 gzip 成员按顺序写
  sevenzipcreate.zig 新建 7z：文件内容接成一条流按块并行压 LZMA2，按顺序写、顺手算 CRC，最后写头
  foldersize.zig   文件夹大小：所有子文件夹的目录放进同一个任务栈多线程枚举，每个子文件夹算完就通知界面
  propgroups.zig   读系统属性 System.Size、System.Media.Duration 的分组档位（PSGetPropertyDescription）
  mediaprops.zig   属性列取值：尺寸、时长先自己读，其余走属性系统（IPropertyStore，基准第 30 节）
  netdiscover.zig  在局域网里找计算机（WS-Discovery 组播 + 反查名字，基准第 28 节）
  netshare.zig     列出服务器上的共享（NetShareEnum），映射 / 断开网络驱动器对话框
  volinfo.zig      卷标、总容量、可用空间（打开根目录一次查两次，基准第 23 节）
  cloudroots.zig   导航窗格的云盘（读云存储提供程序的注册表登记，基准第 25 节）
  libraries.zig    列出库和它们包含的文件夹（解析不了的才用 IShellLibrary，基准第 27 节）
  recent.zig       最近使用的文件（列“最近使用的项目”文件夹里的 .lnk，自己解析，解析不了才用 IShellLink，基准第 26 节）
  contentsearch.zig 搜文件内容：相对父目录句柄打开文件，256 KiB 分块读，跳过媒体 / 压缩包 / 可执行文件
  sftpconn.zig     SFTP 连接：TCP、Windows 凭据、主机密钥确认、登录顺序、连接池
  quickaccess.zig  快速访问（读 Shell 的快速访问文件夹，pintohome / unpinfromhome）
  dragdrop.zig     拖出（SHDoDragDrop）和放置目标（转给目标文件夹的 Shell 放置目标）
  fastdelete.zig fastcopy.zig search.zig watcher.zig shell.zig prevhost.zig
  com.zig d2d.zig dwrite.zig win32.zig nt.zig
src/ui/
  App.zig          窗口、输入、绘制
  binview.zig      回收站视图
  netview.zig      `\\服务器` 视图：后台取共享列表
  networkview.zig  “网络”视图：局域网里的计算机
  palette.zig      命令面板
  propcols.zig     Shell 属性列：后台线程读、按路径缓存
  infotip.zig      悬停提示（文件信息提示）
  zipview.zig      压缩包视图
  sftpview.zig     SFTP 视图：后台线程列文件夹、上传下载、改名删除
  settings.zig     显示设置（隐藏项、扩展名，与资源管理器共用）和主题
  undo.zig         撤销 / 重做
  marquee.zig      框选
  typename.zig     “类型”列的文字（按扩展名缓存）
  quickpins.zig    导航窗格的快速访问固定项
  groupview.zig    分组显示：组标题、按组布局、点组标题选中整组
  colfilter.zig    列标题的筛选下拉（按分组的各组勾选显示哪些项）
  columns.zig      详细信息视图的列：选列、拖动调宽、存注册表
  bgmenu.zig       空白处右键菜单（查看、排序、分组、系统“新建”子菜单）
  fullscreen.zig   F11 全屏
  drivesview.zig   此电脑：卷标、容量条、可用空间（后台线程取）
  cloudview.zig    云盘里的“状态”列
  recentview.zig   “最近使用的文件”视图
  searchsuggest.zig 搜索框下面的历史 / 建议下拉列表
  galleryview.zig  图库（图片库里的照片和视频，按月份分组）
  libview.zig      库视图（“库”和某个库里合并的内容）
  history.zig      后退 / 前进按钮的最近位置列表
  detailspane.zig  详细信息窗格
  transfer.zig     复制 / 移动的同名冲突对话框和进度卡片
  conflicteach.zig 冲突对话框的“让我决定每个文件”
  viewmem.zig      每个文件夹记住视图、排序和分组
  tabs.zig split.zig grid.zig preview.zig navpane.zig address.zig searchbox.zig icons.zig
  theme.zig loader.zig
```
