# 和 Arke（https://github.com/Koimsurai/Arke，Rust + GPUI 的 Windows 文件管理器）在同一台 CI 机器上对比。
#
# 两边用的是同一套命令行（Arke 的 `--bench list|startup --bench-out`，zfe 照着实现了一份），
# 同一个 10 万项文件夹（由 Arke 自己的 `--bench list` 生成，和它的 perf.yml 一样），
# 两个程序交替运行（每轮顺序对调），先各跑一次热身不计，再取中位数。
#
# - list（无窗口）：枚举 + 排序 10 万项（按名称、文件夹在前），以及进程峰值内存。
# - startup（打开窗口）：两边各自报告的“第一帧”“第一次完整列出”，以及用墙上时间算的
#   “从进程创建到第一次完整列出”（两边口径完全一致：脚本拿进程创建时间，程序报告 *_unix_ms）。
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
            if ($line -match '^([a-z_]+): (-?[0-9.]+)$') { $values[$Matches[1]] = [double] $Matches[2] }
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

function Invoke-Window([string] $exe) {
    $out = Join-Path $temp ('win-' + [guid]::NewGuid() + '.txt')
    $argv = @($folder, '--bench', 'startup', '--bench-out', $out)
    if ($exe -eq $Arke) { $argv += '--no-resident' }
    $p = Start-Process -FilePath $exe -ArgumentList $argv -PassThru
    $startUnix = ([DateTimeOffset]$p.StartTime).ToUnixTimeMilliseconds()
    $peak = 0
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not $p.WaitForExit(30)) {
        try { $p.Refresh(); $peak = [math]::Max($peak, $p.PeakWorkingSet64) } catch { }
        if ($clock.Elapsed.TotalSeconds -gt 60) { $p.Kill(); break }
    }
    $r = Read-Report $out
    Remove-Item $out -ErrorAction SilentlyContinue
    if (-not $r.ContainsKey('first_listing_ms')) { return @{} }
    if ($peak -gt 0) { $r['peak_mb'] = $peak / 1MB }
    if ($r.ContainsKey('first_listing_unix_ms')) { $r['launch_to_listing_ms'] = $r['first_listing_unix_ms'] - $startUnix }
    if ($r.ContainsKey('first_frame_unix_ms')) { $r['launch_to_frame_ms'] = $r['first_frame_unix_ms'] - $startUnix }
    return $r
}

function Measure-Pair([scriptblock] $run) {
    $samples = @{ zfe = @{}; arke = @{} }
    $null = & $run $Zfe
    $null = & $run $Arke
    for ($i = 0; $i -lt $Runs; $i++) {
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
        $zs = if ($null -eq $z) { '没测到' } else { '{0:N1} {1}' -f $z, $unit }
        $as = if ($null -eq $a) { '没测到' } else { '{0:N1} {1}' -f $a, $unit }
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
    , @('launch_to_frame_ms', '进程创建 → 第一帧', 'ms')
    , @('launch_to_listing_ms', '进程创建 → 完整列出', 'ms')
    , @('first_listing_ms', '程序自报：完整列出', 'ms')
    , @('list_total_ms', '程序内：枚举 + 排序', 'ms')
    , @('peak_mb', '峰值内存', 'MB')
)
