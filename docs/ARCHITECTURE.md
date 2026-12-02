# 架构与 API 取舍

原则：**慢的 Windows API 换掉，好用的复用**。每个决定都写明理由和出处；没有查到依据的地方明确标为“待测”。

## 系统 API：替换了什么、复用了什么

| 需求 | 系统资源管理器 / 常见做法 | zfe 的做法 | 理由 |
|---|---|---|---|
| 列目录 | Shell 命名空间（`IShellFolder::EnumObjects` → 属性系统），或 `FindFirstFileW`/`FindNextFileW` | **替换**：`NtOpenFile` + `NtQueryDirectoryFile(FileFullDirectoryInformation)`，64 KiB 缓冲区 | 一次系统调用拿回几百个条目，直接解析内核缓冲区；不经过 `WIN32_FIND_DATAW` 的逐条拷贝；不查 8.3 短文件名 |
| 路径解析 | Win32 路径层（`RtlDosPathNameToNtPathName_U`，MAX_PATH 限制） | **替换**：自己把规范化路径转成 `\??\C:\...` NT 路径 | 少一层解析，没有 260 字符限制 |
| 文件名字符串 | 常见做法是转成 UTF-8 / 每条一个堆分配 | 保持 UTF-16，全部放进一个连续池 | 内核给的是 UTF-16，DirectWrite 吃的也是 UTF-16：全程零转码、零逐条分配 |
| 绘制 | 系统列表视图（comctl32 ListView，GDI） | **替换**：Direct2D `HwndRenderTarget` + DirectWrite | GPU 合成、按 DPI 缩放的矢量绘制、子像素文本；配合虚拟列表，每帧只画可见的几十行 |
| 深浅色 | — | **复用** DWM：`DWMWA_USE_IMMERSIVE_DARK_MODE`、`DWMWA_CAPTION_COLOR`；系统模式读 `AppsUseLightTheme` | 标题栏只有 DWM 能画；客户区自己画两套配色，`WM_SETTINGCHANGE` 时切换 |
| 图标 | `SHGetFileInfo` / 系统图像列表 / 图标覆盖层处理程序（同步、会加载第三方 Shell 扩展） | 用，但只在一个后台 STA 线程里调用，按扩展名缓存，UI 线程只查表 | 图标提取和 Shell 扩展是资源管理器卡顿的常见来源；放到后台并按扩展名去重后，UI 永远不等它（实测见 zfe-bench 第 7 节） |
| 打开文件 | — | **复用** `ShellExecuteW` | 文件关联、“打开方式”等只有 Shell 知道，而且只在用户主动打开时调用一次，没有性能问题 |
| 时间显示 | — | **复用** `FileTimeToSystemTime` + `SystemTimeToTzSpecificLocalTime` | 正确处理历史日期的夏令时；只对可见行调用 |
| 窗口与消息循环 | — | **复用** user32 | 没有更快的替代，也不是瓶颈 |

### 为什么是 FileFullDirectoryInformation

- MS 文档（FINDEX_INFO_LEVELS）：`FindExInfoBasic` “does not query the short file name, improving overall enumeration speed”。
  我们直接选不含短文件名的信息类，效果相同。
- 它包含显示需要的全部字段（创建/写入时间、EndOfFile、属性）。对重解析点，`EaSize` 里是重解析 tag，
  以后可以区分符号链接、目录联接和 OneDrive 占位符。
- 结构体布局对照了 Zig 自带的 `ddk/ntifs.h`，并在 `src/core/dirinfo.zig` 里用 comptime 断言逐字段核对偏移量。
- 结束条件：`STATUS_NO_MORE_FILES`；成功但 `IoStatusBlock.Information == 0` 表示缓冲区放不下一个条目（文档原文），按结束处理。

参考：
- <https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntifs/nf-ntifs-ntquerydirectoryfile>
- <https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntifs/ns-ntifs-_file_full_dir_information>
- <https://learn.microsoft.com/en-us/windows/win32/api/minwinbase/ne-minwinbase-findex_info_levels>
- Zig 标准库 `lib/std/Io/Threaded.zig` 的 `dirOpenDirWindows` / `dirReadWindows`（同样基于 NtCreateFile + NtQueryDirectoryFile）

## 用到的 Zig 特性

- **comptime 特化排序**：`entries.List.sort` 用 `inline else` 把运行时的 (排序列, 方向) 分派到 8 个编译期生成的比较函数，
  热循环里没有“按哪一列”的分支。
- **MultiArrayList（按列存储）**：按大小排序时只扫 `size` 一列，缓存友好。
- **packed struct 直接映射内核位域**：`FILE.ATTRIBUTE`、`ACCESS_MASK` 等用标准库的 packed struct，零成本、类型安全。
- **显式分配器**：所有分配都传 `Allocator`；单元测试用 `std.testing.checkAllAllocationFailures` 注入 OOM，验证没有泄漏。
- **错误联合**：NTSTATUS 被映射成明确的错误集，在状态栏显示，不会静默失败。
- **comptime COM 调用**（`src/platform/win/com.zig`）：Zig 0.17 已移除 `@cImport`，这里不翻译 C 头文件，
  而是按头文件里 C 版 Vtbl 的成员顺序标注槽位号，编译成一次间接调用。
- **comptime 生成查找表**：自然排序的大小写折叠表在编译期生成。
- **编译期版本锁**：`build.zig` 顶部的 `comptime` 块，版本不对直接 `@compileError`。

## 线程模型

- UI 线程：消息循环 + 绘制，**不做磁盘 I/O**。
- 每次导航启动一个扫描线程，扫描和首次排序都在后台完成，结果通过 `PostMessageW` 投回 UI 线程。
- generation 计数器（原子变量）：用户切走后旧扫描在下一批 64 KiB 之前自行中止，过期结果直接丢弃。

## 已知差异

- 自然排序：对 ASCII 和 Latin-1 做大小写折叠，其余字符按码元比较。Windows 的 `StrCmpLogicalW` 使用完整的区域排序规则，
  对中文等字符的顺序可能不同。选择更快、确定的规则；需要的话可以换成 `CompareStringEx(SORT_DIGITSASNUMBERS)` 做对比测试。
- 隐藏文件：显示但用灰色，系统资源管理器默认不显示。

## 参考的开源项目

看了源码（浅克隆后对照文件），只借鉴做法，不复制代码（Explorer++ 是 GPL-3.0，Open Salamander 是 GPL-2.0+，zfe 不引入 GPL 代码）。

| 项目 | 列表 / 绘制 | 读目录 | 图标 | 目录监视 | 我们借鉴什么 |
|---|---|---|---|---|---|
| [Explorer++](https://github.com/derceg/explorerplusplus)（C++/Win32） | 系统 ListView（`LVS_REPORT \| LVS_EDITLABELS`），`LVN_GETDISPINFO` 按需取数据 | Shell 命名空间（`IShellFolder`、属性存储） | `LVN_GETDISPINFO` 里先给缓存图标或默认图标，再在后台 COM STA 线程 `SHGetFileInfo` 取真图标，按路径缓存，切目录时用 stop token 取消 | `SHChangeNotifyRegister` | 图标“先占位、后台取、缓存、可取消”的流程；右键菜单用 `IContextMenu`；改名用系统编辑框 |
| [Open Salamander](https://github.com/OpenSalamander/salamander)（C++/WinAPI，以快著称的双栏管理器） | **自绘**文件面板（`CFilesBox`，自己的标题行和滚动条，GDI 画到内存位图） | `FindFirstFile`/`FindNextFile` | 独立的图标读取线程（`IconThreadThreadFBody`）+ 图标缓存 `CIconCache`，先显示列表再补图标 | `FindFirstChangeNotification` | 证明“自绘列表 + 后台图标线程”是做快速文件管理器的成熟路线；zfe 用 Direct2D 替代 GDI |
| [yazi](https://github.com/sxyazi/yazi)（Rust，终端界面） | — | 全异步；大目录分块加载；后台预加载 | 预览分页预加载 | 只更新变化的文件 | 原子“票据”取消过期任务（zfe 的 generation 计数同理）；目录大小按需计算；合并多次重绘；自然排序重写后比 natord 快约 6 倍（[原文](https://yazi-rs.github.io/blog/why-is-yazi-fast)） |

结论：自绘不等于简陋。Salamander 的面板就是自绘的；它显得“老”是因为 GDI 和 2000 年代的配色，不是因为自绘。
zfe 列表继续自绘（性能和外观都由自己掌控），但**系统已经做得好、且自己重写容易出错的部分直接复用**（见下节）。

## 界面分层计划

| 层 | 做法 | 状态 |
|---|---|---|
| 窗口外壳 | DWM 深色标题栏、标题栏与工具栏同色、Win11 圆角 | ✅ |
| 工具栏 | 后退/前进/上一级/刷新：Segoe Fluent Icons（Win11）/ Segoe MDL2 Assets（Win10）字形，悬停/按下/禁用态 | ✅ |
| 地址栏 | 现在是只读路径；下一步做**面包屑**（每段可点、`›` 分隔、点空白处变成编辑框） | 计划 |
| 文件列表 | Direct2D 自绘虚拟列表；圆角悬停/选中 + 强调色竖条、失焦变灰；细滚动条可拖动；滚轮平滑滚动（按垂直同步出帧，不用定时器） | ✅ |
| 图标 | `src/ui/icons.zig`：后台 STA 线程用 `SHGetFileInfo(SHGFI_SYSICONINDEX)` 取系统图像列表序号，**按扩展名**缓存（`SHGFI_USEFILEATTRIBUTES`，不碰磁盘），只有 exe/lnk/ico 等和带只读/系统属性的文件夹（desktop.ini 自定义图标）才按文件取；同一序号的像素只取一次（黑底白底各画一次算出预乘 alpha），UI 线程按需建 D2D 位图。没取到之前画矢量占位——和 Explorer++/Salamander 同一思路 | 已实现 |
| 导航窗格 | 左侧：快速访问 + 此电脑（驱动器）+ 当前路径的文件夹树，同样自绘，展开时后台读子目录 | 计划 |
| 右键菜单 | **复用** Shell 的 `IContextMenu`（“打开方式”、压缩软件、Git 等第三方菜单项只有它能给） | 计划 |
| 拖放 | **复用** OLE `DoDragDrop` / `IDropTarget`，才能和系统资源管理器、其他程序互相拖 | 计划 |
| 改名 | **复用**系统 EDIT 控件覆盖在行上（输入法、撤销、无障碍都现成） | 计划 |
| 复制/移动/删除 | **复用** `IFileOperation`（冲突对话框、回收站、撤销与系统一致） | 计划 |
| 无障碍 | 自绘列表需要实现 UI Automation provider（`IRawElementProviderSimple`），让讲述人能读 | 计划 |
| 背景材质 | Mica 要求客户区透明；`HwndRenderTarget` 做不到，需要换成 DXGI flip-model 交换链 + DirectComposition（预乘 alpha）。和下面第 6 项一起做 | 计划 |

## 后续计划（按收益排序）

1. **目录监视**：`ReadDirectoryChangesExW`（`ReadDirectoryNotifyExtendedInformation`，Windows 10 1709+）
   带回大小和时间，增量更新列表，不用重新扫描。
2. **超大目录流式显示**：扫描线程每批结果先投递，界面边扫边显示。
3. **全盘索引 / 秒搜**：NTFS 上用 `FSCTL_ENUM_USN_DATA` 遍历 MFT 建索引，`FSCTL_READ_USN_JOURNAL` 增量更新
   （需要管理员权限，需另行确认权限方案）。
4. **图标与缩略图**：已完成。图标后台按扩展名缓存；图标视图的缩略图用 `IShellItemImageFactory::GetImage`（只取缩略图，同一扩展名接连 3 次取不到就改画按扩展名缓存的系统大图标），后台线程取、按字节数设上限。和每个文件都调用 GetImage 的对比见基准第 9 节。
5. 地址栏编辑、多选、复制/移动/删除（文件操作考虑复用 `IFileOperation` 以获得系统一致的冲突处理和撤销）。
6. 帧延迟：`HwndRenderTarget` 换成 DXGI flip-model 交换链 + `ID2D1DeviceContext`（待测量后决定）。
