# zfe：用 Zig 写的高性能 Windows 文件资源管理器

目标：打开任何目录都“瞬间”出结果，滚动百万级条目不卡。做法是绕开系统资源管理器里慢的那一层
（Shell 命名空间、逐条 FindNextFileW、GDI、同步图标提取），只在真正好用的地方复用 Windows API。
具体取舍和依据见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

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

## 目前能做什么（第一个里程碑）

- 原生 NT API 枚举目录（后台线程、可中途取消），状态栏显示本次读取用时
- Direct2D + DirectWrite 绘制的虚拟列表：只画可见行，长文件名省略号截断，彩色 emoji 文件名
- 自然排序（`file2` 在 `file10` 前面），按名称 / 修改日期 / 大小排序，文件夹始终在前
- “此电脑”驱动器列表；双击或回车打开（文件交给系统文件关联）
- Windows 11 风格外观：跟随系统深色/浅色、标题栏与工具栏同色、圆角悬停与选中、细滚动条（可拖动）、平滑滚动；
  CI 每次都会在真实 Windows 上截一张浅色和一张深色的图（Actions 运行页的 screenshots 附件）

| 操作 | 按键 |
|---|---|
| 移动选择 | ↑ ↓ PgUp PgDn Home End，或直接输入文件名开头几个字 |
| 打开 | Enter / 双击 |
| 上一级 | Backspace / Alt+↑ |
| 后退 / 前进 | Alt+← / Alt+→，鼠标侧键，工具栏按钮 |
| 刷新 | F5 |
| 排序 | 点列标题，再点一次反向 |

## 目录结构

```
build.zig / build.zig.zon / .zigversion   构建与版本锁定
src/main.zig                               入口
src/core/        与平台无关的核心（可在 Linux 上测试）
  entries.zig      按列存储的目录条目 + comptime 特化的排序
  natural.zig      UTF-16 自然排序比较
  dirinfo.zig      解析 NtQueryDirectoryFile 返回的缓冲区
  path.zig         Win32 路径 ⇄ NT 路径
  format.zig       大小 / 日期格式化（只为可见行生成，不分配内存）
  filetype.zig     按扩展名分类（编译期 StaticStringMap），给图标着色
src/platform/win/  Windows 绑定（全部对照 Zig 自带的 mingw-w64 头文件核对过）
  dirscan.zig      NtOpenFile + NtQueryDirectoryFile
  com.zig          comptime 的 COM vtable 调用
  d2d.zig dwrite.zig win32.zig
src/ui/
  App.zig          窗口、输入、绘制
  theme.zig        浅色 / 深色配色和 DWM 标题栏设置
  loader.zig       后台扫描线程
```
