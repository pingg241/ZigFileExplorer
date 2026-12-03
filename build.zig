const std = @import("std");
const builtin = @import("builtin");

/// 唯一支持的编译器版本。和 build.zig.zon 的 minimum_zig_version、.zigversion 保持一致。
const required_zig = std.SemanticVersion{ .major = 0, .minor = 17, .patch = 1 };

comptime {
    // Zig 1.0 之前每个次版本都有破坏性变更，所以这里要求“精确”版本，而不是“最低”版本。
    const v = builtin.zig_version;
    if (v.major != required_zig.major or v.minor != required_zig.minor or
        v.patch != required_zig.patch or v.pre != null)
    {
        @compileError(std.fmt.comptimePrint(
            "zigfileexplorer 锁定 Zig {d}.{d}.{d}，当前是 {s}。请安装 {d}.{d}.{d}。",
            .{
                required_zig.major,         required_zig.minor, required_zig.patch,
                builtin.zig_version_string, required_zig.major, required_zig.minor,
                required_zig.patch,
            },
        ));
    }
}

pub fn build(b: *std.Build) void {
    // 这个程序只面向 Windows：在 Linux/macOS 上直接 `zig build` 也会交叉编译出 Windows 版。
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows },
    });
    const optimize = b.standardOptimizeOption(.{});

    if (target.result.os.tag != .windows) {
        std.debug.panic("zigfileexplorer 只支持 Windows 目标（-Dtarget=x86_64-windows 或 aarch64-windows）", .{});
    }

    // 与平台无关的核心（目录项存储、排序、路径、格式化、NT 目录缓冲区解析）。
    const core = b.createModule(.{
        .root_source_file = b.path("src/core/core.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "core", .module = core }},
    });

    // 应用图标（res/zfe.ico，tools/make_icon.py 生成）
    if (target.result.os.tag == .windows) exe_mod.addWin32ResourceFile(.{ .file = b.path("res/zfe.rc") });
    const exe = b.addExecutable(.{
        .name = "zfe",
        .root_module = exe_mod,
    });
    exe.subsystem = .windows; // GUI 程序，不弹控制台窗口
    b.installArtifact(exe);

    const run_step = b.step("run", "运行（仅在 Windows 主机上可用）");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    // 基准对比程序：自己的 NT 实现 vs Windows 自带的各种做法（CI 上每次都跑，结果写进 Job Summary）。
    const bench = b.addExecutable(.{
        .name = "zfe-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast, // 基准永远用优化构建
            .imports = &.{.{ .name = "core", .module = core }},
        }),
    });
    const bench_step = b.step("bench", "构建并运行基准对比（仅在 Windows 主机上可用）");
    const bench_install = b.addInstallArtifact(bench, .{});
    const bench_run = b.addRunArtifact(bench);
    bench_run.addPassthruArgs();
    bench_step.dependOn(&bench_install.step);
    bench_step.dependOn(&bench_run.step);
    b.getInstallStep().dependOn(&bench_install.step);

    // CI 专用的覆盖图标处理程序 DLL（ci/overlay-handler.zig），端到端测第三方覆盖图标；不进默认安装。
    const ov_dll = b.addLibrary(.{
        .name = "zfe-overlay-test",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("ci/overlay-handler.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
        }),
    });
    const ov_step = b.step("overlay-test", "构建 CI 用的覆盖图标处理程序 DLL");
    ov_step.dependOn(&b.addInstallArtifact(ov_dll, .{}).step);

    // 单元测试：核心模块是纯 Zig，在构建主机（包括 Linux CI）上直接跑。
    const host = b.graph.host;
    const core_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/core.zig"),
            .target = host,
            .optimize = optimize,
        }),
        // 用 LLVM 后端：crc32.zig 的 PCLMULQDQ 路径只在 LLVM 下编进去，测试要覆盖到它
        .use_llvm = true,
    });
    const test_step = b.step("test", "在构建主机上运行核心模块的单元测试");
    test_step.dependOn(&b.addRunArtifact(core_tests).step);

    // Windows 专用代码的单元测试（只编译不运行，除非主机就是 Windows）。
    const win_tests = b.addTest(.{ .root_module = exe_mod });
    if (host.result.os.tag == .windows) {
        test_step.dependOn(&b.addRunArtifact(win_tests).step);
    } else {
        test_step.dependOn(&win_tests.step);
    }
}
