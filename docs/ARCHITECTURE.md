# 架构与 API 取舍

原则：**慢的 Windows API 换掉，好用的复用**。每个决定都写明理由和出处；没有查到依据的地方明确标为“待测”。

## 系统 API：替换了什么、复用了什么

| 需求 | 系统资源管理器 / 常见做法 | zfe 的做法 | 理由 |
|---|---|---|---|
| 列目录 | Shell 命名空间（`IShellFolder::EnumObjects` → 属性系统），或 `FindFirstFileW`/`FindNextFileW` | **替换**：`NtOpenFile` + `NtQueryDirectoryFile(FileFullDirectoryInformation)`，64 KiB 缓冲区 | 一次系统调用拿回几百个条目，直接解析内核缓冲区；不经过 `WIN32_FIND_DATAW` 的逐条拷贝；不查 8.3 短文件名 |
| 路径解析 | Win32 路径层（`RtlDosPathNameToNtPathName_U`，MAX_PATH 限制） | **替换**：自己把规范化路径转成 `\??\C:\...` NT 路径 | 少一层解析，没有 260 字符限制 |
| 文件名字符串 | 常见做法是转成 UTF-8 / 每条一个堆分配 | 保持 UTF-16，全部放进一个连续池 | 内核给的是 UTF-16，DirectWrite 吃的也是 UTF-16：全程零转码、零逐条分配 |
| 绘制 | 系统列表视图（comctl32 ListView，GDI） | **替换**：Direct2D `HwndRenderTarget` + DirectWrite | GPU 合成、按 DPI 缩放的矢量绘制、子像素文本；配合虚拟列表，每帧只画可见的几十行 |
| 图标 | `SHGetFileInfo` / 系统图像列表 / 图标覆盖层处理程序（同步、会加载第三方 Shell 扩展） | 第一版不用，用简单图形区分文件夹/文件/链接 | 图标提取和 Shell 扩展是资源管理器卡顿的常见来源；之后改为后台按扩展名缓存 |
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

## 后续计划（按收益排序）

1. **目录监视**：`ReadDirectoryChangesExW`（`ReadDirectoryNotifyExtendedInformation`，Windows 10 1709+）
   带回大小和时间，增量更新列表，不用重新扫描。
2. **超大目录流式显示**：扫描线程每批结果先投递，界面边扫边显示。
3. **全盘索引 / 秒搜**：NTFS 上用 `FSCTL_ENUM_USN_DATA` 遍历 MFT 建索引，`FSCTL_READ_USN_JOURNAL` 增量更新
   （需要管理员权限，需另行确认权限方案）。
4. **图标**：后台线程按扩展名提取并缓存，UI 先画占位。
5. 地址栏编辑、多选、复制/移动/删除（文件操作考虑复用 `IFileOperation` 以获得系统一致的冲突处理和撤销）。
6. 帧延迟：`HwndRenderTarget` 换成 DXGI flip-model 交换链 + `ID2D1DeviceContext`（待测量后决定）。
