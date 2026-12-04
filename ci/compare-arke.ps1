# 和 Arke（https://github.com/Koimsurai/Arke，Rust + GPUI 的 Windows 文件管理器）在同一台 CI 机器上对比。
#
# 两边用的是同一套命令行（Arke 的 `--bench list|startup --bench-out`，zfe 照着实现了一份），
# 同一个 10 万项文件夹（由 Arke 自己的 `--bench list` 生成，和它的 perf.yml 一样），
# 两个程序交替运行（每轮顺序对调），先各跑一次热身不计，再取中位数。
#
# - list（无窗口）：枚举 + 排序 10 万项（按名称、文件夹在前），以及进程峰值内存。
# - startup（打开窗口）：两边各自报告的“第一帧”“第一次完整列出”，以及用墙上时间算的
#   “从进程创建到第一次完整列出”（两边口径完全一致：脚本拿进程创建时间，程序报告 *_unix_ms）。
#   除了 10 万项文件夹，还在真实的 C:\Windows\System32 上跑一遍（几千项、各种真图标）。
# - scroll（打开窗口）：列出 10 万项后每帧往下滚 40 行直到底部。帧间隔的 p50 / p95 / p99 / 最大、
#   超过 33 ms 的帧数（两边都自己报告，格式相同），以及每帧 CPU 时间（Arke 用它自己的
#   ARKE_FRAME_LOG，zfe 报告 frame_cpu；都是“开始画这一帧到画完交给 GPU 之前”）。
# - scroll-grid（打开窗口）：2000 张图片的文件夹，大图标，每帧滚 2 排，边滚边出缩略图。
# - index（无窗口）：给本机所有本地磁盘从头建整盘文件名索引，用时、条目数、建完后的内存。
#   注意两边的做法：zfe 直接读 NTFS 的 MFT；Arke 没装它的可选搜索服务时是逐个文件夹遍历
#   （装了服务才读 MFT），报告里照实写出它这次用的是哪种。
# - 静态：exe 大小。
#
#   compare-arke.ps1 -Zfe zig-out\bin\zfe.exe [-Runs 5]
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Zfe,
    [int] $Runs = 5
)

$ErrorActionPreference = 'Stop'
$temp = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$summary = if ($env:GITHUB_STEP_SUMMARY) { $env:GITHUB_STEP_SUMMARY } else { Join-Path $temp 'summary.md' }
$folder = Join-Path $temp 'perf-100k'
$env:ARKE_NO_FOLDER_HANDLER = '1'
$Zfe = (Resolve-Path $Zfe).Path

# ---- 下载 Arke 最新发布版，并用发布里附带的 .sha256 校验
$headers = @{ 'User-Agent' = 'zfe-ci' }
if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "Bearer $env:GITHUB_TOKEN" }
$rel = Invoke-RestMethod -Headers $headers -Uri 'https://api.github.com/repos/Koimsurai/Arke/releases/latest'
$ver = $rel.tag_name -replace '^v', ''
$exeAsset = $rel.assets | Where-Object { $_.name -eq "arke-$ver.exe" } | Select-Object -First 1
$shaAsset = $rel.assets | Where-Object { $_.name -eq "arke-$ver.exe.sha256" } | Select-Object -First 1
if (-not $exeAsset) { throw "发布 $($rel.tag_name) 里没有 arke-$ver.exe" }
$arkeDir = Join-Path $temp 'arke'
New-Item -ItemType Directory -Force $arkeDir | Out-Null
$Arke = Join-Path $arkeDir "arke-$ver.exe"
Invoke-WebRequest -Headers @{ 'User-Agent' = 'zfe-ci' } -Uri $exeAsset.browser_download_url -OutFile $Arke
$actual = (Get-FileHash $Arke -Algorithm SHA256).Hash.ToLower()
if ($shaAsset) {
    # .sha256 以二进制流下发，.Content 会是字节数组：先存成文件再按文本读
    $shaFile = Join-Path $arkeDir 'arke.sha256'
    Invoke-WebRequest -Headers @{ 'User-Agent' = 'zfe-ci' } -Uri $shaAsset.browser_download_url -OutFile $shaFile
    $expected = (Get-Content -Raw $shaFile).Trim().Split()[0].ToLower()
    if ($expected -ne $actual) { throw "arke-$ver.exe 的 SHA-256 不符：$actual ≠ $expected" }
    "Arke $ver，SHA-256 与发布一致：$actual"
} else {
    "Arke $ver，发布里没有 .sha256，实际 SHA-256：$actual"
}

function Read-Report([string] $path) {
    $values = @{}
    if (Test-Path $path) {
        foreach ($line in Get-Content $path) {
            if ($line -match '^([a-z0-9_]+): (-?[0-9.]+)$') { $values[$Matches[1]] = [double] $Matches[2] }
        }
    }
    return $values
}

function Get-Median($samples) {
    if (-not $samples -or $samples.Count -eq 0) { return $null }
    $sorted = $samples | Sort-Object
    $mid = [int][math]::Floor($sorted.Count / 2)
    if ($sorted.Count % 2) { return $sorted[$mid] }
    return ($sorted[$mid - 1] + $sorted[$mid]) / 2
}

function Invoke-List([string] $exe) {
    $out = Join-Path $temp ('list-' + [guid]::NewGuid() + '.txt')
    $p = Start-Process -FilePath $exe -ArgumentList @($folder, '--bench', 'list', '--bench-out', $out) -PassThru -WindowStyle Hidden
    if (-not $p.WaitForExit(120000)) { $p.Kill() }
    $r = Read-Report $out
    Remove-Item $out -ErrorAction SilentlyContinue
    if (-not $r.ContainsKey('items')) { return @{} }
    if ($r.ContainsKey('peak_working_set_bytes')) { $r['peak_mb'] = $r['peak_working_set_bytes'] / 1MB }
    return $r
}

function Invoke-Window([string] $exe, [string] $dir = $folder, [string] $mode = 'startup') {
    $out = Join-Path $temp ('win-' + [guid]::NewGuid() + '.txt')
    $frames = Join-Path $temp ('frames-' + [guid]::NewGuid() + '.tsv')
    $argv = @($dir, '--bench', $mode, '--bench-out', $out)
    if ($exe -eq $Arke) {
        $argv += '--no-resident'
        if ($mode -ne 'startup') { $env:ARKE_FRAME_LOG = $frames }
    }
    try {
        $p = Start-Process -FilePath $exe -ArgumentList $argv -PassThru
        $startUnix = ([DateTimeOffset]$p.StartTime).ToUnixTimeMilliseconds()
        $peak = 0
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $limit = if ($mode -eq 'startup') { 60 } else { 240 }
        while (-not $p.WaitForExit(30)) {
            try { $p.Refresh(); $peak = [math]::Max($peak, $p.PeakWorkingSet64) } catch { }
            if ($clock.Elapsed.TotalSeconds -gt $limit) { $p.Kill(); break }
        }
    } finally {
        Remove-Item Env:ARKE_FRAME_LOG -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 300 # Arke 的帧日志由后台线程写
    $r = Read-Report $out
    $raw = if (Test-Path $out) { Get-Content -Raw $out } else { '' }
    Remove-Item $out -ErrorAction SilentlyContinue
    if ($peak -gt 0) { $r['peak_mb'] = $peak / 1MB }
    if ($mode -eq 'startup') {
        if (-not $r.ContainsKey('first_listing_ms')) { return @{} }
        if ($r.ContainsKey('first_listing_unix_ms')) { $r['launch_to_listing_ms'] = $r['first_listing_unix_ms'] - $startUnix }
        # Arke 在每帧渲染之前记“第一帧”（explorer/view.rs 的 before_render → on_frame）；zfe 的 first_frame 是 EndDraw 提交以后，
        # 所以同一时刻比要用 zfe 的 first_frame_start（WM_PAINT 进来）。Arke 没有 first_frame_start，就用它自己的 first_frame
        if ($r.ContainsKey('first_frame_unix_ms')) { $r['launch_to_frame_ms'] = $r['first_frame_unix_ms'] - $startUnix }
        if ($r.ContainsKey('first_frame_start_unix_ms')) { $r['launch_to_frame_start_ms'] = $r['first_frame_start_unix_ms'] - $startUnix }
        elseif ($r.ContainsKey('first_frame_unix_ms')) { $r['launch_to_frame_start_ms'] = $r['launch_to_frame_ms'] }
        return $r
    }
    if ($exe -ne $Arke) {
        # zfe 的诊断：滚完时窗口在不在前台、慢帧逐个（第几帧=间隔/CPU/EndDraw）
        foreach ($m in [regex]::Matches($raw, '(?m)^(foreground|slow_frames):.*$')) { Write-Host "zfe $mode $($m.Value)" }
    }
    # scroll / scroll-grid：两边都写 `scroll_frames: n=… avg=… p50=… p95=… p99=… max=…`
    if ($raw -match '(?m)^scroll_frames: n=(\d+) avg=([0-9.]+) p50=([0-9.]+) p95=([0-9.]+) p99=([0-9.]+) max=([0-9.]+)') {
        $n = [int]$Matches[1]
        $r['scroll_frame_count'] = $n
        $r['scroll_interval_p50_ms'] = [double]$Matches[3]
        $r['scroll_interval_p95_ms'] = [double]$Matches[4]
        $r['scroll_interval_p99_ms'] = [double]$Matches[5]
        $r['scroll_interval_max_ms'] = [double]$Matches[6]
    } else { Remove-Item $frames -ErrorAction SilentlyContinue; return @{} }
    if ($raw -match '(?m)^scroll_frames_over_33ms: (\d+)') { $r['scroll_over_33ms'] = [double]$Matches[1] }
    if ($exe -eq $Arke -and (Test-Path $frames)) {
        # 帧日志每帧一行（t_ms、interval_ms、cpu_ms），最后 n 行是滚动的那些帧
        $cpu = @(Get-Content $frames | Select-Object -Skip 1 | ForEach-Object { [double](($_ -split "`t")[2]) })
        if ($cpu.Count -ge $n -and $n -gt 0) {
            $sorted = @($cpu[($cpu.Count - $n)..($cpu.Count - 1)] | Sort-Object)
            $r['frame_cpu_ms'] = $sorted[[int][math]::Round(0.5 * ($sorted.Count - 1))]
            $r['frame_cpu_p90_ms'] = $sorted[[int][math]::Round(0.9 * ($sorted.Count - 1))]
        }
    }
    Remove-Item $frames -ErrorAction SilentlyContinue
    return $r
}

# `--bench index`：两边都先写人读的几行（items、time、memory、private），这里按那几行读，口径一样。
function Invoke-Index([string] $exe) {
    $out = Join-Path $temp ('index-' + [guid]::NewGuid() + '.txt')
    $p = Start-Process -FilePath $exe -ArgumentList @('--bench', 'index', '--bench-out', $out) -PassThru -WindowStyle Hidden
    if (-not $p.WaitForExit(900000)) { $p.Kill() }
    $raw = if (Test-Path $out) { Get-Content -Raw $out } else { '' }
    Remove-Item $out -ErrorAction SilentlyContinue
    $r = @{}
    if ($raw -match '(?m)^\s*items\s+([0-9,. ]+)\s*$') { $r['index_items'] = [double]($Matches[1] -replace '[^0-9]', '') }
    if ($raw -match '(?m)^\s*time\s+([0-9.]+) s') { $r['index_s'] = [double]$Matches[1] }
    if ($raw -match '(?m)^\s*memory\s+peak ([0-9]+) MB, after ([0-9]+) MB') { $r['index_peak_mb'] = [double]$Matches[1]; $r['index_after_mb'] = [double]$Matches[2] }
    if ($raw -match '(?m)^\s*private\s+peak ([0-9]+) MB, after ([0-9]+) MB') { $r['index_private_after_mb'] = [double]$Matches[2] }
    # zfe 另外报告的（Arke 没有）：索引文件大小、第一次搜索以后的工作集
    if ($raw -match '(?m)^index_file_bytes: ([0-9]+)') { $r['index_file_mb'] = [double]$Matches[1] / 1MB }
    if ($raw -match '(?m)^search_ms: ([0-9.]+)') { $r['index_search_ms'] = [double]$Matches[1] }
    if ($raw -match '(?m)^working_set_after_search_bytes: ([0-9]+)') { $r['index_ws_search_mb'] = [double]$Matches[1] / 1MB }
    if ($raw -match '(?m)^private_after_search_bytes: ([0-9]+)') { $r['index_private_search_mb'] = [double]$Matches[1] / 1MB }
    $script:indexRaw[$(if ($exe -eq $Arke) { 'arke' } else { 'zfe' })] = $raw
    return $r
}
$script:indexRaw = @{}

function Measure-Pair([scriptblock] $run, [int] $rounds = $Runs) {
    $samples = @{ zfe = @{}; arke = @{} }
    $null = & $run $Zfe
    $null = & $run $Arke
    for ($i = 0; $i -lt $rounds; $i++) {
        $order = if ($i % 2 -eq 0) { @('zfe', 'arke') } else { @('arke', 'zfe') }
        foreach ($side in $order) {
            $exe = if ($side -eq 'zfe') { $Zfe } else { $Arke }
            $r = & $run $exe
            foreach ($key in $r.Keys) {
                if (-not $samples[$side].ContainsKey($key)) { $samples[$side][$key] = [System.Collections.Generic.List[double]]::new() }
                $samples[$side][$key].Add($r[$key])
            }
        }
    }
    return $samples
}

function Add-Table([string] $title, $samples, $rows) {
    $lines = @("### $title", '', '| 指标 | zfe | Arke | zfe ÷ Arke |', '| --- | ---: | ---: | ---: |')
    foreach ($row in $rows) {
        $key, $label, $unit = $row
        $z = if ($samples.zfe.ContainsKey($key)) { Get-Median $samples.zfe[$key] } else { $null }
        $a = if ($samples.arke.ContainsKey($key)) { Get-Median $samples.arke[$key] } else { $null }
        $fmt = if ($unit -eq '项' -or $unit -eq '帧') { '{0:N0} {1}' } else { '{0:N1} {1}' }
        $zs = if ($null -eq $z) { '没测到' } else { $fmt -f $z, $unit }
        $as = if ($null -eq $a) { if ($label.StartsWith('zfe')) { '—' } else { '没测到' } } else { $fmt -f $a, $unit }
        $ratio = if ($null -ne $z -and $null -ne $a -and $a -gt 0) { '{0:N2}×' -f ($z / $a) } else { '' }
        $lines += "| $label | $zs | $as | $ratio |"
    }
    $lines += ''
    $lines | Write-Output
    Add-Content -Path $summary -Value $lines -Encoding utf8
}

Add-Content -Path $summary -Encoding utf8 -Value @(
    "## zfe 与 Arke $ver 对比", '',
    "同一台机器、同一个 10 万项文件夹，两个程序交替运行，各 $Runs 次取中位数（先各热身一次不计）。「zfe ÷ Arke」小于 1 表示 zfe 更快 / 更省。", '')

# 文件夹由 Arke 自己生成（和它的 perf.yml 一样），保证是它设计的测试数据
$made = Invoke-List $Arke
if (-not $made.ContainsKey('items') -or $made['items'] -lt 100000) { throw "Arke 的 --bench list 没有生成 10 万项文件夹" }

$list = Measure-Pair { param($exe) Invoke-List $exe }
Add-Table '打开 10 万项文件夹，无窗口（枚举 + 排序）' $list @(
    , @('list_enumerate_ms', '枚举', 'ms')
    , @('list_sort_ms', '排序', 'ms')
    , @('list_total_ms', '枚举 + 排序', 'ms')
    , @('peak_mb', '峰值内存', 'MB')
)

$window = Measure-Pair { param($exe) Invoke-Window $exe }
Add-Table '冷启动打开 10 万项文件夹（带窗口）' $window @(
    , @('launch_to_frame_start_ms', '进程创建 → 开始画第一帧（两边同一时刻）', 'ms')
    , @('launch_to_frame_ms', '进程创建 → 第一帧（zfe 是提交以后，Arke 是渲染以前）', 'ms')
    , @('launch_to_listing_ms', '进程创建 → 完整列出', 'ms')
    , @('first_listing_ms', '程序自报：完整列出', 'ms')
    , @('list_total_ms', '程序内：枚举 + 排序', 'ms')
    , @('peak_mb', '峰值内存', 'MB')
)

# ---- 真实文件夹：System32（几千项，各种真图标）
$sys32 = Join-Path $env:WINDIR 'System32'
$real = Measure-Pair { param($exe) Invoke-Window $exe $sys32 'startup' }
Add-Table "冷启动打开 $sys32（带窗口）" $real @(
    , @('launch_to_frame_start_ms', '进程创建 → 开始画第一帧（两边同一时刻）', 'ms')
    , @('launch_to_frame_ms', '进程创建 → 第一帧（zfe 是提交以后，Arke 是渲染以前）', 'ms')
    , @('launch_to_listing_ms', '进程创建 → 完整列出', 'ms')
    , @('peak_mb', '峰值内存', 'MB')
    , @('phase_process_to_main_ms', 'zfe 自己拆：进程创建 → main()', 'ms')
    , @('phase_settings_ms', 'zfe 自己拆：main() → 读完设置', 'ms')
    , @('phase_gfx_ms', 'zfe 自己拆：→ Direct2D / DirectWrite 初始化完', 'ms')
    , @('phase_navpane_ms', 'zfe 自己拆：→ 导航窗格（库、云盘、网络、WSL）', 'ms')
    , @('phase_window_ms', 'zfe 自己拆：→ 建好窗口', 'ms')
    , @('phase_framechanged_ms', 'zfe 自己拆：→ SetWindowPos（让自定义标题栏生效）', 'ms')
    , @('phase_show_ms', 'zfe 自己拆：→ 显示窗口（隐身、不激活）', 'ms')
    , @('phase_icons_ms', 'zfe 自己拆：→ 系统图标列表', 'ms')
    , @('phase_navigate_ms', 'zfe 自己拆：→ 开始加载文件夹', 'ms')
    , @('phase_droptarget_ms', 'zfe 自己拆：→ 注册拖放', 'ms')
    , @('phase_paint_target_ms', 'zfe 自己拆：→ 第一帧建好渲染目标', 'ms')
    , @('phase_paint_drawn_ms', 'zfe 自己拆：→ 第一帧画完', 'ms')
    , @('phase_paint_presented_ms', 'zfe 自己拆：→ 第一帧提交', 'ms')
    , @('phase_uncloak_ms', 'zfe 自己拆：→ 现身（第一帧之后）', 'ms')
    , @('phase_activate_ms', 'zfe 自己拆：→ 激活窗口（第一帧之后）', 'ms')
)

# 第一帧之前 zfe 的窗口过程处理各种消息花的时间（含嵌套消息和 DefWindowProc），按中位数从大到小取前 12 个
$msgNames = @{ '0001' = 'WM_CREATE'; '0003' = 'WM_MOVE'; '0005' = 'WM_SIZE'; '0006' = 'WM_ACTIVATE'; '0007' = 'WM_SETFOCUS'; '000f' = 'WM_PAINT'; '0014' = 'WM_ERASEBKGND'; '0018' = 'WM_SHOWWINDOW'; '001c' = 'WM_ACTIVATEAPP'; '0024' = 'WM_GETMINMAXINFO'; '0046' = 'WM_WINDOWPOSCHANGING'; '0047' = 'WM_WINDOWPOSCHANGED'; '007f' = 'WM_GETICON'; '0081' = 'WM_NCCREATE'; '0083' = 'WM_NCCALCSIZE'; '0085' = 'WM_NCPAINT'; '0086' = 'WM_NCACTIVATE'; '0281' = 'WM_IME_SETCONTEXT'; '0282' = 'WM_IME_NOTIFY'; '031f' = 'WM_DWMNCRENDERINGCHANGED' }
$msgRows = @()
$msgKeys = @($real.zfe.Keys | Where-Object { $_ -match '^msg_d\d+_[0-9a-f]+_ms$' } | Sort-Object { - (Get-Median $real.zfe[$_]) } | Select-Object -First 12)
foreach ($k in $msgKeys) {
    if ($k -match '^msg_d(\d+)_([0-9a-f]+)_ms$') {
        $nm = if ($msgNames.ContainsKey($Matches[2])) { $msgNames[$Matches[2]] } else { '0x' + $Matches[2] }
        $msgRows += , @($k, "zfe 第一帧前：$nm（嵌套第 $($Matches[1]) 层）", 'ms')
    }
}
if ($msgRows.Count -gt 0) { Add-Table "zfe 第一帧前各窗口消息的耗时（System32）" $real $msgRows }

# ---- 滚动 10 万项（详细信息视图，每帧 40 行）
$scroll = Measure-Pair { param($exe) Invoke-Window $exe $folder 'scroll' } 3
Add-Table '滚动 10 万项文件夹（详细信息视图，每帧 40 行，滚到底）' $scroll @(
    , @('scroll_frame_count', '滚动帧数', '帧')
    , @('scroll_interval_p50_ms', '帧间隔 p50', 'ms')
    , @('scroll_interval_p95_ms', '帧间隔 p95', 'ms')
    , @('scroll_interval_p99_ms', '帧间隔 p99', 'ms')
    , @('scroll_interval_max_ms', '最长一帧', 'ms')
    , @('scroll_over_33ms', '超过 33 ms 的帧', '帧')
    , @('frame_cpu_ms', '每帧 CPU 时间 p50', 'ms')
    , @('frame_cpu_p90_ms', '每帧 CPU 时间 p90', 'ms')
    , @('frame_text_ms', '其中文字（zfe 自己拆的）p50', 'ms')
    , @('frame_icon_ms', '其中图标（zfe 自己拆的）p50', 'ms')
    , @('text_layouts_built', '每帧新排版的文字（zfe）p50', '项')
    , @('frame_rows_ms', '其中整个文件列表（zfe）p50', 'ms')
    , @('frame_cells_ms', '其中各列内容：日期换算、类型名、大小（zfe）p50', 'ms')
    , @('frame_present_ms', 'EndDraw：提交和光栅化（zfe，不计入上面的 CPU 时间）p50', 'ms')
    , @('peak_mb', '峰值内存', 'MB')
)

# ---- 大图标滚动：2000 张图片，边滚边出缩略图
$pics = Join-Path $temp 'perf-pics'
if (-not (Test-Path (Join-Path $pics 'p1999.jpg'))) {
    Add-Type -AssemblyName System.Drawing
    New-Item -ItemType Directory -Force $pics | Out-Null
    $rnd = [Random]::new(42)
    for ($i = 0; $i -lt 2000; $i++) {
        $bmp = New-Object System.Drawing.Bitmap 640, 480
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.Clear([System.Drawing.Color]::FromArgb($rnd.Next(256), $rnd.Next(256), $rnd.Next(256)))
        for ($k = 0; $k -lt 6; $k++) {
            $brush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb($rnd.Next(256), $rnd.Next(256), $rnd.Next(256)))
            $g.FillEllipse($brush, $rnd.Next(600), $rnd.Next(440), 40 + $rnd.Next(200), 40 + $rnd.Next(200))
            $brush.Dispose()
        }
        $g.Dispose()
        $bmp.Save((Join-Path $pics ('p{0:D4}.jpg' -f $i)), [System.Drawing.Imaging.ImageFormat]::Jpeg)
        $bmp.Dispose()
    }
}
$grid = Measure-Pair { param($exe) Invoke-Window $exe $pics 'scroll-grid' } 3
Add-Table '大图标滚动 2000 张图片（每帧 2 排，边滚边出缩略图）' $grid @(
    , @('scroll_frame_count', '滚动帧数', '帧')
    , @('scroll_interval_p50_ms', '帧间隔 p50', 'ms')
    , @('scroll_interval_p95_ms', '帧间隔 p95', 'ms')
    , @('scroll_interval_p99_ms', '帧间隔 p99', 'ms')
    , @('scroll_interval_max_ms', '最长一帧', 'ms')
    , @('scroll_over_33ms', '超过 33 ms 的帧', '帧')
    , @('frame_cpu_ms', '每帧 CPU 时间 p50', 'ms')
    , @('frame_cpu_p90_ms', '每帧 CPU 时间 p90', 'ms')
    , @('frame_text_ms', '其中文字（zfe 自己拆的）p50', 'ms')
    , @('frame_icon_ms', '其中图标（zfe 自己拆的）p50', 'ms')
    , @('text_layouts_built', '每帧新排版的文字（zfe）p50', '项')
    , @('frame_rows_ms', '其中整个文件列表（zfe）p50', 'ms')
    , @('frame_cells_ms', '其中各列内容：日期换算、类型名、大小（zfe）p50', 'ms')
    , @('frame_present_ms', 'EndDraw：提交和光栅化（zfe，不计入上面的 CPU 时间）p50', 'ms')
    , @('peak_mb', '峰值内存', 'MB')
)

# ---- 全盘文件名索引（从头建）
$index = Measure-Pair { param($exe) Invoke-Index $exe } 2
Add-Table '从头建全盘文件名索引（本机所有本地磁盘）' $index @(
    , @('index_items', '条目数', '项')
    , @('index_s', '用时', 's')
    , @('index_peak_mb', '峰值内存（工作集）', 'MB')
    , @('index_after_mb', '建完后内存（工作集）', 'MB')
    , @('index_private_after_mb', '建完后私有内存', 'MB')
    , @('index_file_mb', 'zfe：索引文件大小（映射着，页在系统文件缓存里）', 'MB')
    , @('index_search_ms', 'zfe：建完后第一次全盘搜 *.dll', 'ms')
    , @('index_ws_search_mb', 'zfe：第一次搜索以后的工作集', 'MB')
    , @('index_private_search_mb', 'zfe：第一次搜索以后的私有内存', 'MB')
)
$how = @('两边各自报告的做法（原样）：', '', '```')
foreach ($side in 'zfe', 'arke') {
    if ($script:indexRaw.ContainsKey($side)) { $how += ($script:indexRaw[$side] -split "`n" | Where-Object { $_ -match '^\s+\S+:\\|^==|^Arke|^error|search service|^\s+first search' }) }
}
$how += @('```', '')
$how | Write-Output
Add-Content -Path $summary -Value $how -Encoding utf8

# ---- 静态
$zs = (Get-Item $Zfe).Length / 1MB
$as = (Get-Item $Arke).Length / 1MB
$lines = @('### 程序本身', '', '| 指标 | zfe | Arke | zfe ÷ Arke |', '| --- | ---: | ---: | ---: |',
    ('| exe 大小（单文件、免安装） | {0:N1} MB | {1:N1} MB | {2:N2}× |' -f $zs, $as, ($zs / $as)), '')
$lines | Write-Output
Add-Content -Path $summary -Value $lines -Encoding utf8
