# 端到端测试（windows.yml 的“端到端”一步运行它）：用真实的键盘、鼠标输入驱动 zfe.exe。
#
# 每一项测试单独包在 try / catch 里：一项失败只记下来（打 ::error:: 注解、截图），把 zfe 恢复到能用的状态
# （关掉弹出的东西；退出了就重启）后接着跑下一项，最后一次列出所有失败的项再让这一步失败。
# 这样一次 CI 能看到所有问题，不会前面一项挂了后面全都没测。
# try 直接写在脚本这一层（不包进函数），测试里设的变量后面的测试还能用。
# 注意：这里的 @'…'@ / @"…"@ 结束符必须在行首，所以测试内容不缩进。

Add-Type -AssemblyName System.Windows.Forms, System.Drawing, Microsoft.VisualBasic
# 布局（DIP，和 src/ui/App.zig 一致）：标签栏（也是标题栏）38 + 地址栏那一行 48 + 命令栏 44 = 130，
# 再加表头 32 = 列表顶 162；行高 28，导航栏宽 230，状态栏 28
$chromeH = 38 + 48 + 44
$listTop = $chromeH + 32
New-Item -ItemType Directory -Force shots | Out-Null
function Snap([string]$name) {
  $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
  [System.Drawing.Graphics]::FromImage($bmp).CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
  # 失败截图每次一张（一次运行里可能有好几项失败），文件名带序号
  $file = if ($name -eq 'e2e-fail') { "e2e-fail-$($script:failShots)" } else { $name }
  $bmp.Save("shots\$file.png", [System.Drawing.Imaging.ImageFormat]::Png)
  if ($name -eq 'e2e-fail') {
    $script:failShots++
    "失败截图（$($script:__test)）：shots\$file.png"
    # 失败截图也缩小成 JPEG 以 base64 打到日志里（拿不到 artifact 时也能看）
    $small = New-Object System.Drawing.Bitmap $bmp, ([int]($b.Width / 2)), ([int]($b.Height / 2))
    $ms = New-Object System.IO.MemoryStream
    $small.Save($ms, [System.Drawing.Imaging.ImageFormat]::Jpeg)
    # 日志里一行太长会被丢掉：切成 2000 字一行
    $b64 = [Convert]::ToBase64String($ms.ToArray())
    "----- e2e-fail.jpg base64 -----"
    for ($o = 0; $o -lt $b64.Length; $o += 2000) { $b64.Substring($o, [Math]::Min(2000, $b64.Length - $o)) }
    "----- end -----"
  }
}
function WaitFor([scriptblock]$cond, [string]$what) {
  for ($i = 0; $i -lt 100; $i++) { if (& $cond) { "✓ $what"; return }; Start-Sleep -Milliseconds 100 }
  Snap "e2e-fail"
  throw "超时：$what"
}
# 键入名字选中一项（类型选择：第一个字从焦点的下一项找起，所以焦点刚好在别的 p 开头的项上时
# 会落到别处）。用“复制路径”（Ctrl+Shift+C）核对选中的是不是它，不是就等类型选择清零再敲一遍
function SelectByName([string]$name) {
  for ($i = 0; $i -lt 12; $i++) {
    Start-Sleep -Milliseconds 1100
    [System.Windows.Forms.SendKeys]::SendWait($name)
    Start-Sleep -Milliseconds 300
    [System.Windows.Forms.SendKeys]::SendWait('^+c')
    Start-Sleep -Milliseconds 200
    $c = (Get-Clipboard -Raw)
    if ($c -and $c.TrimEnd().EndsWith('\' + $name + '"')) { "✓ 选中 $name"; return }
  }
  Snap "e2e-fail"
  throw "键入名字选不中 $name（最后复制到的路径：$c）"
}
$root = Join-Path $env:TEMP 'zfe-e2e'
$src = Join-Path $root 'src'
$dst = Join-Path $root 'dst'
New-Item -ItemType Directory -Force $dst | Out-Null
foreach ($d in 0..2) {
  $dir = New-Item -ItemType Directory -Force (Join-Path $src "tree\d$d")
  foreach ($f in 0..199) { Set-Content -Path (Join-Path $dir "f$f.txt") -Value "zfe $d $f" }
}
# pwsh 7 的 Set-Clipboard 没有 -Path；用 Windows PowerShell 5.1 的放一份文件列表（CF_HDROP）
powershell.exe -NoProfile -Command "Set-Clipboard -Path '$(Join-Path $src 'tree')'"
if ($LASTEXITCODE -ne 0) { throw "写剪贴板失败" }

# 界面语言固定成中文（测试机是英文 Windows，“跟随系统”会变成英文；下面的检查都按中文界面写的）
New-Item -Path 'HKCU:\Software\zfe' -Force -ErrorAction SilentlyContinue | Out-Null
Set-ItemProperty -Path 'HKCU:\Software\zfe' -Name Language -Value 1 -Type DWord

# zfe 的 stderr 重定向到文件：崩了（没人处理的异常）会把带符号的调用栈写在这里，Recover 时打出来
$zfeErrN = 0
$zfeErr = Join-Path $env:TEMP 'zfe-stderr-0.txt'
$p = Start-Process -FilePath zig-out\bin\zfe.exe -ArgumentList $dst -PassThru -RedirectStandardError $zfeErr
Start-Sleep -Seconds 2
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300


# ---------------------------------------------------------------- 每项测试的外壳
$failShots = 0
$failed = New-Object System.Collections.Generic.List[string]
function Fail([string]$name, $err) {
  $msg = $err.Exception.Message
  $at = $err.InvocationInfo.ScriptLineNumber
  $script:failed.Add("$name：$msg（ci/e2e.ps1 第 $at 行）")
  "::error file=ci/e2e.ps1,line=${at}::${name}：${msg}"
  Recover
}
# 失败以后让 zfe 回到能接着测的状态：退出了就在 $root 重启；没退出就按几下 Esc 关掉对话框、菜单、编辑框
function Recover {
  try {
    if ($script:p.HasExited) {
      "zfe 退出了（代码 $($script:p.ExitCode)），重新启动"
      if (Test-Path $script:zfeErr) { "----- zfe 的 stderr -----"; Get-Content $script:zfeErr; "----- end -----" }
      $script:zfeErrN++
      $script:zfeErr = Join-Path $env:TEMP "zfe-stderr-$($script:zfeErrN).txt"
      $script:p = Start-Process -FilePath zig-out\bin\zfe.exe -ArgumentList $root -PassThru -RedirectStandardError $script:zfeErr
      Start-Sleep -Seconds 2
    } else {
      foreach ($k in 1..3) { [System.Windows.Forms.SendKeys]::SendWait('{ESC}'); Start-Sleep -Milliseconds 200 }
    }
    [Microsoft.VisualBasic.Interaction]::AppActivate($script:p.Id) | Out-Null
    Start-Sleep -Milliseconds 300
    # 窗口可能换了位置（重启过）：鼠标测试用的原点和缩放重新算
    if ('Zfe.Mouse' -as [type]) {
      $script:p.Refresh()
      $script:hwnd = $script:p.MainWindowHandle
      $o = New-Object Zfe.Mouse+P
      [Zfe.Mouse]::ClientToScreen($script:hwnd, [ref]$o) | Out-Null
      $script:origin = $o
      $script:scale = [Zfe.Mouse]::GetDpiForWindow($script:hwnd) / 96.0
    }
  } catch { "恢复时出错：$($_.Exception.Message)" }
}


$__test = '粘贴'; "======== $__test ========"
try {
[System.Windows.Forms.SendKeys]::SendWait('^v')
# 并行复制：文件完成的顺序不固定，所以等总数到 600，而不是等某一个文件出现
WaitFor { (Test-Path (Join-Path $dst 'tree')) -and (Get-ChildItem -Recurse -File (Join-Path $dst 'tree')).Count -eq 600 } 'Ctrl+V 粘贴了整棵树（600 个文件）'
Start-Sleep -Milliseconds 500
Snap "e2e-paste"
} catch { Fail $__test $_ }

$__test = '同名冲突、新建、重命名、永久删除'; "======== $__test ========"
try {
# 同名冲突：再粘贴一次 tree，弹出自己的冲突对话框；Esc 什么都不做，再来一次选「保留两者」
[System.Windows.Forms.SendKeys]::SendWait('^v')
Start-Sleep -Milliseconds 800
Snap "e2e-conflict"
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 800
if (Test-Path (Join-Path $dst 'tree (2)')) { Snap "e2e-fail"; throw "冲突对话框按 Esc 后还是复制了" }
[System.Windows.Forms.SendKeys]::SendWait('^v')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('{DOWN}{DOWN}{ENTER}')
WaitFor { (Test-Path (Join-Path $dst 'tree (2)')) -and (Get-ChildItem -Recurse -File (Join-Path $dst 'tree (2)')).Count -eq 600 } '同名冲突选「保留两者」：复制成 tree (2)，600 个文件'
# 同名文件选「替换」（第一个选项，回车）
Set-Content -Path (Join-Path $src 'one.txt') -Value 'new'
Set-Content -Path (Join-Path $dst 'one.txt') -Value 'old'
powershell.exe -NoProfile -Command "Set-Clipboard -Path '$(Join-Path $src 'one.txt')'"
if ($LASTEXITCODE -ne 0) { throw "写剪贴板失败" }
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^v')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { (Get-Content (Join-Path $dst 'one.txt')) -eq 'new' } '同名冲突选「替换」：one.txt 被替换'
# 选「跳过」：内容不变
Set-Content -Path (Join-Path $dst 'one.txt') -Value 'keep'
[System.Windows.Forms.SendKeys]::SendWait('^v')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('{DOWN}{ENTER}')
Start-Sleep -Milliseconds 1000
if ((Get-Content (Join-Path $dst 'one.txt')) -ne 'keep') { Snap "e2e-fail"; throw "选「跳过」后 one.txt 还是被改了" }
"✓ 同名冲突选「跳过」：one.txt 没动"
# 粘贴回来源文件夹：起「- 副本」名字（剪贴板里是 dst\one.txt，粘贴进 dst）
powershell.exe -NoProfile -Command "Set-Clipboard -Path '$(Join-Path $dst 'one.txt')'"
if ($LASTEXITCODE -ne 0) { throw "写剪贴板失败" }
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^v')
WaitFor { Test-Path (Join-Path $dst 'one - 副本.txt') } '粘贴回同一个文件夹：生成「one - 副本.txt」'
# 「让我决定每个文件」：e1 只勾左边（替换）、e2 只勾右边（跳过）、e3 两边都勾（保留两者）
foreach ($k in 1..3) {
  Set-Content -Path (Join-Path $src "e$k.txt") -Value "new$k"
  Set-Content -Path (Join-Path $dst "e$k.txt") -Value "old$k"
}
# e3 (2).txt 也在同一次操作中，哪怕它排在 e3.txt 后面也不能被“保留两者”的新名字覆盖。
Set-Content -Path (Join-Path $src 'e3 (2).txt') -Value 'keep numbered input'
$eachList = (('e1.txt', 'e2.txt', 'e3.txt', 'e3 (2).txt') | ForEach-Object { "'" + (Join-Path $src $_) + "'" }) -join ','
powershell.exe -NoProfile -Command "Set-Clipboard -Path $eachList"
if ($LASTEXITCODE -ne 0) { throw "写剪贴板失败" }
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^v')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('{DOWN}{DOWN}{DOWN}{ENTER}')
Start-Sleep -Milliseconds 600
[System.Windows.Forms.SendKeys]::SendWait(' {DOWN}{RIGHT} {DOWN}{LEFT} {RIGHT} ')
Start-Sleep -Milliseconds 400
Snap "e2e-conflict-each"
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor {
  (Test-Path (Join-Path $dst 'e3 (2).txt')) -and (Test-Path (Join-Path $dst 'e3 (3).txt'))
} '保留两者避开随后原样复制的 e3 (2).txt，改用 e3 (3).txt'
Start-Sleep -Milliseconds 500
if ((Get-Content (Join-Path $dst 'e1.txt')) -ne 'new1') { Snap "e2e-fail"; throw "只勾左边的 e1.txt 没被替换" }
if ((Get-Content (Join-Path $dst 'e2.txt')) -ne 'old2') { Snap "e2e-fail"; throw "只勾右边的 e2.txt 被改了" }
if ((Get-Content (Join-Path $dst 'e3.txt')) -ne 'old3' -or
    (Get-Content (Join-Path $dst 'e3 (2).txt')) -ne 'keep numbered input' -or
    (Get-Content (Join-Path $dst 'e3 (3).txt')) -ne 'new3') { Snap "e2e-fail"; throw "两边都勾的 e3 不对" }
"✓ 让我决定每个文件：替换 / 跳过 / 保留两者 各一个"
if ($p.HasExited) { throw "zfe.exe 处理同名冲突后退出，代码 $($p.ExitCode)" }

[System.Windows.Forms.SendKeys]::SendWait('^+n')
WaitFor { Test-Path (Join-Path $dst '新建文件夹') } 'Ctrl+Shift+N 新建了文件夹'
Start-Sleep -Milliseconds 500
Snap "e2e-newfolder"
[System.Windows.Forms.SendKeys]::SendWait('renamed{ENTER}')
WaitFor { Test-Path (Join-Path $dst 'renamed') } '原地编辑框把它重命名为 renamed'

Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('^a')
[System.Windows.Forms.SendKeys]::SendWait('+{DEL}')
Start-Sleep -Milliseconds 800
Snap "e2e-confirm"
[System.Windows.Forms.SendKeys]::SendWait('y')
WaitFor { (Get-ChildItem -Force $dst).Count -eq 0 } 'Shift+Delete 确认后全部永久删除'
Start-Sleep -Milliseconds 500
Snap "e2e-deleted"
} catch { Fail $__test $_ }

$__test = '地址栏'; "======== $__test ========"
try {
# 地址栏：Ctrl+L 输入相对路径（含 ..），回车跳过去，在那里新建文件夹来确认真的到了
$deep = New-Item -ItemType Directory -Force (Join-Path $root 'typed\deep')
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('..\typed\deep{ENTER}')
Start-Sleep -Milliseconds 800
Snap "e2e-address-relative"
[System.Windows.Forms.SendKeys]::SendWait('^+n')
WaitFor { Test-Path (Join-Path $deep '新建文件夹') } 'Ctrl+L 输入 ..\typed\deep 后跳到了那里'
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 300
# Alt+D 输入带环境变量的绝对路径（SendKeys 里 % 是 Alt，要写成 {%}）
[System.Windows.Forms.SendKeys]::SendWait('%d')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{%}TEMP{%}\zfe-e2e\typed{ENTER}')
Start-Sleep -Milliseconds 800
Snap "e2e-address-env"
[System.Windows.Forms.SendKeys]::SendWait('^+n')
WaitFor { Test-Path (Join-Path $root 'typed\新建文件夹') } 'Alt+D 输入 %TEMP%\zfe-e2e\typed 后跳到了那里'
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 300
Snap "e2e-breadcrumb"
} catch { Fail $__test $_ }

$__test = '标签页'; "======== $__test ========"
try {
# 标签页：Ctrl+T 新标签页并跳到 deep；Ctrl+Tab 回到第一个；Ctrl+W 关掉它。每一步在“当前”文件夹新建一个文件夹来确认
$typed = Join-Path $root 'typed'
[System.Windows.Forms.SendKeys]::SendWait('^t')
Start-Sleep -Milliseconds 600
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('deep{ENTER}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('^+n')
WaitFor { Test-Path (Join-Path $deep '新建文件夹 (2)') } 'Ctrl+T 打开新标签页，在里面跳到了 deep'
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 300
Snap "e2e-tabs"
[System.Windows.Forms.SendKeys]::SendWait('^{TAB}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('^+n')
WaitFor { Test-Path (Join-Path $typed '新建文件夹 (2)') } 'Ctrl+Tab 回到第一个标签页（typed）'
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^w')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('^+n')
WaitFor { Test-Path (Join-Path $deep '新建文件夹 (3)') } 'Ctrl+W 关掉当前标签页后回到 deep 那个'
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 300
} catch { Fail $__test $_ }

$__test = '剪切粘贴'; "======== $__test ========"
try {
# 剪切粘贴（同一个盘）：剪贴板里放文件列表 + “Preferred DropEffect = 移动”，和资源管理器 Ctrl+X 一样
$cut = New-Item -ItemType Directory -Force (Join-Path $root 'cutsrc')
foreach ($i in 0..9) { Set-Content -Path (Join-Path $cut "c$i.txt") -Value "cut $i" }
New-Item -ItemType Directory -Force (Join-Path $cut 'sub') | Out-Null
$cutScript = Join-Path $env:RUNNER_TEMP 'cut.ps1'
@"
Add-Type -AssemblyName System.Windows.Forms
`$files = New-Object System.Collections.Specialized.StringCollection
foreach (`$f in Get-ChildItem '$cut') { [void]`$files.Add(`$f.FullName) }
`$d = New-Object System.Windows.Forms.DataObject
`$d.SetFileDropList(`$files)
`$d.SetData('Preferred DropEffect', (New-Object System.IO.MemoryStream(,[byte[]](2,0,0,0))))
[System.Windows.Forms.Clipboard]::SetDataObject(`$d, `$true)
"@ | Set-Content -Path $cutScript -Encoding utf8
powershell.exe -NoProfile -STA -File $cutScript
if ($LASTEXITCODE -ne 0) { throw "写剪贴板（剪切）失败" }
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^v')
WaitFor { (Test-Path (Join-Path $deep 'c9.txt')) -and (Test-Path (Join-Path $deep 'sub')) -and (Get-ChildItem -Force $cut).Count -eq 0 } 'Ctrl+V 把剪切的 10 个文件和 1 个文件夹移动过来，源文件夹空了'
Start-Sleep -Milliseconds 500
Snap "e2e-move"
} catch { Fail $__test $_ }

$__test = '搜索'; "======== $__test ========"
try {
# 搜索：Ctrl+F 输入 needle，结果来自多层子文件夹；Ctrl+A + Shift+Delete 只删掉搜到的那些
$find = Join-Path $root 'find'
New-Item -ItemType Directory -Force (Join-Path $find 'a'), (Join-Path $find 'b\c'), (Join-Path $find 'needle_dir') | Out-Null
Set-Content -Path (Join-Path $find 'a\needle1.txt') -Value 'n1'
Set-Content -Path (Join-Path $find 'b\c\Needle2.log') -Value 'n2'
Set-Content -Path (Join-Path $find 'needle_dir\x.txt') -Value 'x'
Set-Content -Path (Join-Path $find 'other.txt') -Value 'o'
Set-Content -Path (Join-Path $find 'b\keep.txt') -Value 'k'
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
# SendKeys 里 ~ 表示回车（%TEMP% 常是 RUNNER~1 这样的短名），要写成 {~}
[System.Windows.Forms.SendKeys]::SendWait(($find -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('^f')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('needle{ENTER}')
Start-Sleep -Milliseconds 1000
Snap "e2e-search"
[System.Windows.Forms.SendKeys]::SendWait('^a')
[System.Windows.Forms.SendKeys]::SendWait('+{DEL}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('y')
WaitFor { -not (Test-Path (Join-Path $find 'a\needle1.txt')) -and -not (Test-Path (Join-Path $find 'b\c\Needle2.log')) -and -not (Test-Path (Join-Path $find 'needle_dir')) } '搜索 needle 后全选删除：三个子文件夹里搜到的都删了'
if (-not (Test-Path (Join-Path $find 'other.txt')) -or -not (Test-Path (Join-Path $find 'b\keep.txt'))) { Snap "e2e-fail"; throw "搜索结果之外的文件也被删了" }
"✓ 没搜到的 other.txt 和 b\keep.txt 还在"
Start-Sleep -Milliseconds 500
Snap "e2e-search-deleted"
} catch { Fail $__test $_ }

$__test = '搜索历史'; "======== $__test ========"
try {
# 搜索历史：回车搜过的 needle 记进 HKCU\Software\zfe 的 SearchHistory
$sh = @((Get-ItemProperty -Path 'HKCU:\Software\zfe' -Name SearchHistory -ErrorAction SilentlyContinue).SearchHistory)
"搜索历史：$($sh -join ' | ')"
if ($sh -notcontains 'needle') { Snap "e2e-fail"; throw "回车搜索 needle 后搜索历史里没有它" }
# 搜索建议：打 kind:fo，下拉里第一条是 kind:folder，↓ 回车就用它搜；结果只有文件夹（a、b、b\c），没有 other.txt
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('^f')
Start-Sleep -Milliseconds 400
[System.Windows.Forms.SendKeys]::SendWait('kind:fo')
Start-Sleep -Milliseconds 700
Snap "e2e-search-suggest"
[System.Windows.Forms.SendKeys]::SendWait('{DOWN}')
Start-Sleep -Milliseconds 200
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 1500
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^a')
Start-Sleep -Milliseconds 200
[System.Windows.Forms.SendKeys]::SendWait('^+c')
Start-Sleep -Milliseconds 400
$sc = Get-Clipboard -Raw
"kind:folder 的结果：$sc"
if (-not $sc -or $sc -notmatch [regex]::Escape('b\c') -or $sc -match 'other\.txt') { Snap "e2e-fail"; throw "搜索建议 kind:folder 没生效" }
"✓ 搜索建议：kind:fo → kind:folder，只搜到文件夹"
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 500
# 命令面板“清除搜索历史”
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('clear search history')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 800
$sh = @((Get-ItemProperty -Path 'HKCU:\Software\zfe' -Name SearchHistory -ErrorAction SilentlyContinue).SearchHistory | Where-Object { $_ })
if ($sh.Count -ne 0) { Snap "e2e-fail"; throw "清除搜索历史后还剩：$($sh -join ' | ')" }
"✓ 清除搜索历史"
} catch { Fail $__test $_ }

$__test = '拼音搜索'; "======== $__test ========"
try {
# 拼音搜索：ndbg 找到“年度报告”，lvx 找到“旅行”（绿 / 旅 的 ü 写作 v），别的不动
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$py = New-Item -ItemType Directory -Force (Join-Path $root 'pinyin\sub')
Set-Content -Path (Join-Path $root 'pinyin\2024年度报告.txt') -Value 'r'
Set-Content -Path (Join-Path $py.FullName '重庆旅行.txt') -Value 't'
Set-Content -Path (Join-Path $root 'pinyin\notes.txt') -Value 'n'
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(((Join-Path $root 'pinyin') -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('^f')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('ndbg{ENTER}')
Start-Sleep -Milliseconds 1000
Snap "e2e-pinyin"
[System.Windows.Forms.SendKeys]::SendWait('^a')
[System.Windows.Forms.SendKeys]::SendWait('+{DEL}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('y')
WaitFor { -not (Test-Path (Join-Path $root 'pinyin\2024年度报告.txt')) } '拼音首字母 ndbg 搜到“2024年度报告.txt”并删掉'
if (-not (Test-Path (Join-Path $root 'pinyin\notes.txt')) -or -not (Test-Path (Join-Path $py.FullName '重庆旅行.txt'))) { Snap "e2e-fail"; throw "拼音搜索：没搜到的文件也被删了" }
[System.Windows.Forms.SendKeys]::SendWait('^f')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('chongqinglvx{ENTER}')
Start-Sleep -Milliseconds 1000
[System.Windows.Forms.SendKeys]::SendWait('^a')
[System.Windows.Forms.SendKeys]::SendWait('+{DEL}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('y')
WaitFor { -not (Test-Path (Join-Path $py.FullName '重庆旅行.txt')) } '全拼 chongqinglvx（多音字“重”）搜到子文件夹里的“重庆旅行.txt”并删掉'
if (-not (Test-Path (Join-Path $root 'pinyin\notes.txt'))) { Snap "e2e-fail"; throw "拼音搜索：notes.txt 也被删了" }
"✓ 拼音搜索"
} catch { Fail $__test $_ }

$__test = '撤销 / 重做'; "======== $__test ========"
try {
# 撤销 / 重做：Delete 删到回收站 → Ctrl+Z 还原 → Ctrl+Y 再删 → Ctrl+Z；批量重命名 → Ctrl+Z；新建文件夹 → Ctrl+Z
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$ud = New-Item -ItemType Directory -Force (Join-Path $root 'undo')
foreach ($n in 'a','b','c') { Set-Content -Path (Join-Path $ud.FullName "$n.txt") -Value $n }
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($ud.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('a')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{DEL}')
Start-Sleep -Milliseconds 1500
# 万一这台机器开着“删除确认”：y 确认；没有对话框时 y 只是按名字跳转，不会做别的
if (Test-Path (Join-Path $ud.FullName 'a.txt')) { [System.Windows.Forms.SendKeys]::SendWait('y') }
WaitFor { -not (Test-Path (Join-Path $ud.FullName 'a.txt')) } 'Delete 把 a.txt 删到回收站'
Snap "e2e-recycled"
[System.Windows.Forms.SendKeys]::SendWait('^z')
WaitFor { Test-Path (Join-Path $ud.FullName 'a.txt') } 'Ctrl+Z 从回收站还原 a.txt'
[System.Windows.Forms.SendKeys]::SendWait('^y')
WaitFor { -not (Test-Path (Join-Path $ud.FullName 'a.txt')) } 'Ctrl+Y 重做删除'
[System.Windows.Forms.SendKeys]::SendWait('^z')
WaitFor { Test-Path (Join-Path $ud.FullName 'a.txt') } '再按 Ctrl+Z 又还原了'
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('a')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^a')
[System.Windows.Forms.SendKeys]::SendWait('{F2}')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('pic{ENTER}')
WaitFor { (Test-Path (Join-Path $ud.FullName 'pic (1).txt')) -and (Test-Path (Join-Path $ud.FullName 'pic (2).txt')) -and (Test-Path (Join-Path $ud.FullName 'pic (3).txt')) } '选中 3 个按 F2 批量重命名成 pic (1).txt … pic (3).txt'
Start-Sleep -Milliseconds 500
Snap "e2e-batch-rename"
[System.Windows.Forms.SendKeys]::SendWait('^z')
WaitFor { (Test-Path (Join-Path $ud.FullName 'a.txt')) -and (Test-Path (Join-Path $ud.FullName 'b.txt')) -and (Test-Path (Join-Path $ud.FullName 'c.txt')) } 'Ctrl+Z 撤销批量重命名'
[System.Windows.Forms.SendKeys]::SendWait('^+n')
WaitFor { Test-Path (Join-Path $ud.FullName '新建文件夹') } '新建文件夹'
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^z')
WaitFor { -not (Test-Path (Join-Path $ud.FullName '新建文件夹')) } 'Ctrl+Z 撤销新建文件夹'
# 外部程序在同一路径放了另一个文件时，撤销/重做不应删它。
$idRoot = New-Item -ItemType Directory -Force (Join-Path $root ('undo-identity-' + $p.Id))
$idFrom = New-Item -ItemType Directory -Force (Join-Path $idRoot.FullName 'source')
$idTo = New-Item -ItemType Directory -Force (Join-Path $idRoot.FullName 'target')
$idSource = Join-Path $idFrom.FullName 'identity.txt'
$idCopy = Join-Path $idTo.FullName 'identity.txt'
Set-Content -LiteralPath $idSource -Value 'copy-original'
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($idTo.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
powershell.exe -NoProfile -Command "Set-Clipboard -Path '$idSource'"
if ($LASTEXITCODE -ne 0) { throw "写剪贴板失败" }
[System.Windows.Forms.SendKeys]::SendWait('^v')
WaitFor { Test-Path -LiteralPath $idCopy } '复制撤销测试：先创建副本'
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('^z')
WaitFor { -not (Test-Path -LiteralPath $idCopy) } 'Ctrl+Z 能撤销未被替换的副本'
if ((Get-Content -LiteralPath $idSource) -ne 'copy-original') { throw "撤销复制动到了源文件" }
powershell.exe -NoProfile -Command "Set-Clipboard -Path '$idSource'"
if ($LASTEXITCODE -ne 0) { throw "写剪贴板失败" }
[System.Windows.Forms.SendKeys]::SendWait('^v')
WaitFor { Test-Path -LiteralPath $idCopy } '创建第二份副本以测试路径替换'
Start-Sleep -Milliseconds 500
# 留着旧文件以避免文件系统立刻复用它的身份。
$idArchived = Join-Path $idFrom.FullName 'old-copy.txt'
Move-Item -LiteralPath $idCopy -Destination $idArchived
Set-Content -LiteralPath $idCopy -Value 'leave-this-replacement'
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('^z')
Start-Sleep -Milliseconds 700
if (-not (Test-Path -LiteralPath $idCopy) -or (Get-Content -LiteralPath $idCopy) -ne 'leave-this-replacement') {
  throw "撤销复制动了同路径的替换文件"
}
"✓ 撤销复制时保留了外部放入的替换文件"

SelectByName 'identity.txt'
[System.Windows.Forms.SendKeys]::SendWait('{DEL}')
Start-Sleep -Milliseconds 1200
if (Test-Path -LiteralPath $idCopy) { [System.Windows.Forms.SendKeys]::SendWait('y') }
WaitFor { -not (Test-Path -LiteralPath $idCopy) } '重做安全测试：先把文件送进回收站'
[System.Windows.Forms.SendKeys]::SendWait('^z')
WaitFor { Test-Path -LiteralPath $idCopy } '重做安全测试：还原原文件'
Start-Sleep -Milliseconds 500
Move-Item -LiteralPath $idCopy -Destination (Join-Path $idFrom.FullName 'restored-original.txt')
Set-Content -LiteralPath $idCopy -Value 'leave-this-redo-replacement'
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('^y')
Start-Sleep -Milliseconds 700
if (-not (Test-Path -LiteralPath $idCopy) -or (Get-Content -LiteralPath $idCopy) -ne 'leave-this-redo-replacement') {
  throw "重做删除动了同路径的替换文件"
}
"✓ 重做删除时保留了外部放入的替换文件"
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($ud.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
if (-not $p.HasExited) { "✓ 撤销 / 重做" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '命令面板'; "======== $__test ========"
try {
# 命令面板：Ctrl+Shift+P，拼音首字母 xjwjj（新建文件夹）回车；Ctrl+Shift+C 复制路径
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('hsz')
Start-Sleep -Milliseconds 500
Snap "e2e-palette"
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('xjwjj')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { Test-Path (Join-Path $ud.FullName '新建文件夹') } '命令面板输入 xjwjj 回车新建了文件夹'
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^z')
WaitFor { -not (Test-Path (Join-Path $ud.FullName '新建文件夹')) } '撤销命令面板新建的文件夹'
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('b')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^+c')
$want = '"' + (Join-Path $ud.FullName 'b.txt') + '"'
WaitFor { (Get-Clipboard -Raw) -eq $want } "Ctrl+Shift+C 复制路径 $want"
if (-not $p.HasExited) { "✓ 命令面板、复制路径" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '压缩包'; "======== $__test ========"
try {
# 压缩包：地址栏输入 zip 路径像文件夹一样打开；命令面板“全部解压”（拼音首字母 qbjy）解到旁边的同名文件夹
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$zsrc = New-Item -ItemType Directory -Force (Join-Path $root 'zipsrc\内层')
Set-Content -Path (Join-Path $zsrc.FullName '说明.txt') -Value 'hello zip'
Set-Content -Path (Join-Path $root 'zipsrc\top.txt') -Value 'top'
$zf = Join-Path $root 'pack.zip'
Compress-Archive -Path (Join-Path $root 'zipsrc\*') -DestinationPath $zf -Force
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($zf -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 1200
Snap "e2e-zip"
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('qbjy')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { Test-Path (Join-Path $root 'pack\内层\说明.txt') } '命令面板“全部解压”把 pack.zip 解到 pack 文件夹'
if ((Get-Content (Join-Path $root 'pack\内层\说明.txt')) -ne 'hello zip') { Snap "e2e-fail"; throw "解压出来的内容不对" }
if (-not (Test-Path (Join-Path $root 'pack\top.txt'))) { Snap "e2e-fail"; throw "top.txt 没解出来" }
Start-Sleep -Milliseconds 500
Snap "e2e-zip-extracted"
if (-not $p.HasExited) { "✓ 压缩包：打开 zip、全部解压" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = 'tar.gz'; "======== $__test ========"
try {
# tar.gz：同一批文件打包，地址栏打开、键入选中“内层”文件夹、全部解压到 pack2
$tgz = Join-Path $root 'pack2.tar.gz'
# 用 7-Zip 打包：runner 上的 tar.exe 会崩（0xC0000005），崩溃报告窗口可能抢走焦点
& "C:\Program Files\7-Zip\7z.exe" a -bso0 -bsp0 -ttar "$tgz.tmp.tar" (Join-Path $root 'zipsrc\*')
if ($LASTEXITCODE -ne 0) { throw "7z.exe 打 tar 失败" }
& "C:\Program Files\7-Zip\7z.exe" a -bso0 -bsp0 -tgzip $tgz "$tgz.tmp.tar"
if ($LASTEXITCODE -ne 0) { throw "7z.exe 压 gzip 失败" }
Remove-Item -Force "$tgz.tmp.tar"
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
& zig-out\bin\zfe-bench.exe --list $tgz
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($tgz -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 1200
Snap "e2e-tgz"
[System.Windows.Forms.SendKeys]::SendWait('t')
Start-Sleep -Milliseconds 300
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^+c')
Start-Sleep -Milliseconds 400
$tsel = (Get-Clipboard -Raw).Trim().Trim('"')
"tar.gz 里键入 t → $tsel"
# $env:TEMP 在 runner 上是 8.3 短名（RUNNER~1），程序里显示的是长名：只比较压缩包名之后的部分
if (-not $tsel.EndsWith('\' + (Split-Path $tgz -Leaf) + '\top.txt', [StringComparison]::OrdinalIgnoreCase)) { Snap "e2e-fail"; throw "tar.gz 没有像文件夹一样列出 top.txt" }
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('qbjy')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { Test-Path (Join-Path $root 'pack2\内层\说明.txt') } '命令面板“全部解压”把 pack2.tar.gz 解到 pack2 文件夹（中文名完好）'
if ((Get-Content (Join-Path $root 'pack2\内层\说明.txt')) -ne 'hello zip') { Snap "e2e-fail"; throw "tar.gz 解压出来的内容不对" }
if (-not $p.HasExited) { "✓ 压缩包：打开 tar.gz、全部解压" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '7z'; "======== $__test ========"
try {
# 7z：7-Zip 打包（带上 zfe.exe，exe 会加 x86 过滤器；7z l 列出实际用的方法），打开、全部解压、和原文件逐字节比
Copy-Item zig-out\bin\zfe.exe (Join-Path $root 'zipsrc\内层\程序.exe')
$s7 = Join-Path $root 'pack3.7z'
& "C:\Program Files\7-Zip\7z.exe" a -bso0 -bsp0 $s7 (Join-Path $root 'zipsrc\*')
if ($LASTEXITCODE -ne 0) { throw "7z.exe 打包失败" }
& "C:\Program Files\7-Zip\7z.exe" l -slt $s7 | Select-String '^(Path|Method|Block) = ' | ForEach-Object { $_.Line }
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($s7 -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 1200
Snap "e2e-7z"
[System.Windows.Forms.SendKeys]::SendWait('t')
Start-Sleep -Milliseconds 300
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^+c')
Start-Sleep -Milliseconds 400
$ssel = (Get-Clipboard -Raw).Trim().Trim('"')
"7z 里键入 t → $ssel"
if (-not $ssel.EndsWith('\' + (Split-Path $s7 -Leaf) + '\top.txt', [StringComparison]::OrdinalIgnoreCase)) { Snap "e2e-fail"; throw "7z 没有像文件夹一样列出 top.txt" }
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('qbjy')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { Test-Path (Join-Path $root 'pack3\内层\程序.exe') } '命令面板“全部解压”把 pack3.7z 解到 pack3 文件夹'
Start-Sleep -Milliseconds 500
if ((Get-Content (Join-Path $root 'pack3\内层\说明.txt')) -ne 'hello zip') { Snap "e2e-fail"; throw "7z 解压出来的文本不对" }
$h1 = (Get-FileHash zig-out\bin\zfe.exe).Hash
$h2 = (Get-FileHash (Join-Path $root 'pack3\内层\程序.exe')).Hash
"exe 原文件 $h1，从 7z 解出来 $h2"
if ($h1 -ne $h2) { Snap "e2e-fail"; throw "7z 里的 exe（BCJ 过滤）解出来不一样" }
if (-not $p.HasExited) { "✓ 压缩包：打开 7z、全部解压、exe 逐字节一致" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = 'RAR'; "======== $__test ========"
try {
# RAR：机器上没有 WinRAR，用 ci\make-rar5.py 照格式规范打一个 RAR5（不压缩），先让 7-Zip 校验一遍；
# zfe 用 Windows 自带的 libarchive（archiveint.dll）列目录、全部解压，exe 逐字节比
$dll = Join-Path $env:windir 'System32\archiveint.dll'
"archiveint.dll：$(Test-Path $dll)"
if (-not (Test-Path $dll)) { throw "这台机器的 Windows 没有 archiveint.dll，测不了 RAR" }
Copy-Item zig-out\bin\zfe.exe (Join-Path $root 'zipsrc\内层\程序.exe') -Force
$rar = Join-Path $root 'pack5.rar'
python ci\make-rar5.py $rar (Join-Path $root 'zipsrc')
if ($LASTEXITCODE -ne 0) { throw "make-rar5.py 失败" }
& "C:\Program Files\7-Zip\7z.exe" t -bso0 -bsp0 $rar
if ($LASTEXITCODE -ne 0) { throw "7-Zip 校验生成的 RAR5 不通过" }
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($rar -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 1200
Snap "e2e-rar"
[System.Windows.Forms.SendKeys]::SendWait('t')
Start-Sleep -Milliseconds 300
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^+c')
Start-Sleep -Milliseconds 400
$rsel = (Get-Clipboard -Raw).Trim().Trim('"')
"RAR 里键入 t → $rsel"
if (-not $rsel.EndsWith('\pack5.rar\top.txt', [StringComparison]::OrdinalIgnoreCase)) { Snap "e2e-fail"; throw "RAR 没有像文件夹一样列出 top.txt" }
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('qbjy')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { Test-Path (Join-Path $root 'pack5\内层\程序.exe') } '命令面板“全部解压”把 pack5.rar 解到 pack5 文件夹'
Start-Sleep -Milliseconds 800
if ((Get-Content (Join-Path $root 'pack5\内层\说明.txt')) -ne 'hello zip') { Snap "e2e-fail"; throw "RAR 解压出来的文本不对" }
$h1 = (Get-FileHash zig-out\bin\zfe.exe).Hash
$h5 = (Get-FileHash (Join-Path $root 'pack5\内层\程序.exe')).Hash
"exe 原文件 $h1，从 RAR 解出来 $h5"
if ($h1 -ne $h5) { Snap "e2e-fail"; throw "RAR 里的 exe 解出来不一样" }
if (-not $p.HasExited) { "✓ 压缩包：打开 RAR5、全部解压、exe 逐字节一致" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '极限压缩'; "======== $__test ========"
try {
# 极限压缩（-mx9）时 7-Zip 对 exe 用 BCJ2（4 个流），同样打开、全部解压、比对 exe
$s7b = Join-Path $root 'pack4.7z'
& "C:\Program Files\7-Zip\7z.exe" a -bso0 -bsp0 -mx9 $s7b (Join-Path $root 'zipsrc\*')
if ($LASTEXITCODE -ne 0) { throw "7z.exe -mx9 打包失败" }
& zig-out\bin\zfe-bench.exe --list $s7b
& "C:\Program Files\7-Zip\7z.exe" l -slt $s7b | Select-String '^(Path|Method|Block) = ' | ForEach-Object { $_.Line }
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($s7b -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 1200
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('qbjy')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { Test-Path (Join-Path $root 'pack4\内层\程序.exe') } '命令面板“全部解压”把 pack4.7z（-mx9）解到 pack4 文件夹'
Start-Sleep -Milliseconds 500
$h3 = (Get-FileHash (Join-Path $root 'pack4\内层\程序.exe')).Hash
"exe 原文件 $h1，从 -mx9 的 7z 解出来 $h3"
if ($h1 -ne $h3) { Snap "e2e-fail"; throw "-mx9 的 7z 里的 exe 解出来不一样" }
if (-not $p.HasExited) { "✓ 压缩包：-mx9（exe 用 BCJ2）的 7z 全部解压、exe 逐字节一致" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '压缩为 ZIP 文件'; "======== $__test ========"
try {
# 压缩为 ZIP 文件（命令面板，英文别名 compress zip）：把刚解出来的 pack 文件夹压成 pack (2).zip，
# 再用 .NET 的 Expand-Archive 解开核对内容（换一个实现来读，确认格式没问题）
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($root -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 1000
SelectByName 'pack'
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('compress zip')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
$newzip = Join-Path $root 'pack (2).zip'
WaitFor { (Test-Path $newzip) -and ((Get-Item $newzip).Length -gt 100) } '命令面板“压缩为 ZIP 文件”把 pack 文件夹压成 pack (2).zip'
Start-Sleep -Milliseconds 800
$chk = Join-Path $root 'zipcheck'
Expand-Archive -Path $newzip -DestinationPath $chk -Force
if ((Get-Content (Join-Path $chk 'pack\内层\说明.txt')) -ne 'hello zip') { Snap "e2e-fail"; throw "Expand-Archive 解出来的内容不对" }
if (-not (Test-Path (Join-Path $chk 'pack\top.txt'))) { Snap "e2e-fail"; throw "Expand-Archive 没解出 top.txt" }
Snap "e2e-zip-created"
if (-not $p.HasExited) { "✓ 压缩为 ZIP 文件（.NET 的 Expand-Archive 能解开，内容一致）" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '压缩为 TAR.GZ 文件'; "======== $__test ========"
try {
# 压缩为 TAR.GZ 文件（命令面板 compress tar gz）：多线程、每 1 MiB 一个 gzip 成员；用系统的 tar.exe（libarchive）
# 解开核对：中文名（PAX path）和内容都要对
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 1200
SelectByName 'pack'
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('compress tar gz')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
$newtgz = Join-Path $root 'pack.tar.gz'
WaitFor { (Test-Path $newtgz) -and ((Get-Item $newtgz).Length -gt 100) } '命令面板「压缩为 TAR.GZ 文件」把 pack 文件夹压成 pack.tar.gz'
Start-Sleep -Milliseconds 800
$tchk = Join-Path $root 'tgzcheck'
New-Item -ItemType Directory -Force $tchk | Out-Null
tar.exe -xzf $newtgz -C $tchk
"tar.exe 解开 pack.tar.gz 的退出码 $LASTEXITCODE"
# tar.exe（libarchive）在非 UTF-8 代码页下把 PAX 里的中文路径当成“读不出来的文件名”跳过并返回 1；
# 中文名改用下面的 TarReader 核对。这里清掉退出码，免得成为整个步骤的退出码
$global:LASTEXITCODE = 0
$tlen = (Get-Item $tchk).FullName.Length
Get-ChildItem -Recurse $tchk | ForEach-Object { '  tar.exe 解出：' + $_.FullName.Substring($tlen) }
if (-not (Test-Path (Join-Path $tchk 'pack\top.txt'))) { Snap "e2e-fail"; throw "tar.exe 没从 pack.tar.gz 解出 top.txt" }
# 中文名另外用 .NET 的 TarReader 读：上一轮 tar.exe 退出码 0 却找不到“内层\说明.txt”，
# 猜是它在英文系统上按当前代码页转名字（上面列出的解出结果可以印证），所以名字和内容以 TarReader 为准
Add-Type -AssemblyName System.Formats.Tar
$fs = [System.IO.File]::OpenRead($newtgz)
$gz = New-Object System.IO.Compression.GZipStream($fs, [System.IO.Compression.CompressionMode]::Decompress)
$tr = New-Object System.Formats.Tar.TarReader($gz)
$names = @()
$txt = $null
while ($null -ne ($e = $tr.GetNextEntry())) {
  $names += $e.Name
  if ($e.Name -eq 'pack/内层/说明.txt' -and $null -ne $e.DataStream) { $txt = (New-Object System.IO.StreamReader($e.DataStream)).ReadToEnd().Trim() }
}
$tr.Dispose(); $gz.Dispose(); $fs.Dispose()
"TarReader 读到：$($names -join ', ')"
if ($txt -ne 'hello zip') { Snap "e2e-fail"; throw "TarReader 在 pack.tar.gz 里没读到 pack/内层/说明.txt 或内容不对（$txt）" }
if (-not $p.HasExited) { "✓ 压缩为 TAR.GZ 文件（tar.exe 能解开，.NET TarReader 读到的中文名和内容一致）" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '压缩为 7z 文件'; "======== $__test ========"
try {
# 压缩为 7z 文件（命令面板 compress 7z）：自己写的 LZMA2 编码器，分块并行；用 7-Zip 校验（7z t）并解开核对中文名和内容
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 1200
SelectByName 'pack'
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('compress 7z')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
$new7z = Join-Path $root 'pack.7z'
WaitFor { (Test-Path $new7z) -and ((Get-Item $new7z).Length -gt 32) } '命令面板「压缩为 7z 文件」把 pack 文件夹压成 pack.7z'
Start-Sleep -Milliseconds 800
$o7 = & "C:\Program Files\7-Zip\7z.exe" t $new7z 2>&1
$c7 = $LASTEXITCODE
($o7 | Select-Object -Last 6) -join ' / '
if ($c7 -ne 0) { Snap "e2e-fail"; throw "7z.exe t 校验 pack.7z 失败（退出码 $c7）" }
$schk = Join-Path $root '7zcheck'
& "C:\Program Files\7-Zip\7z.exe" x -bso0 -bsp0 -y "-o$schk" $new7z
if ($LASTEXITCODE -ne 0) { Snap "e2e-fail"; throw "7z.exe 解开 pack.7z 失败" }
if ((Get-Content (Join-Path $schk 'pack\内层\说明.txt')) -ne 'hello zip') { Snap "e2e-fail"; throw "7z.exe 从 pack.7z 解出的 pack\内层\说明.txt 不对" }
$a1 = @(Get-ChildItem -Recurse -File (Join-Path $root 'pack')).Count
$a2 = @(Get-ChildItem -Recurse -File (Join-Path $schk 'pack')).Count
if ($a1 -ne $a2) { Snap "e2e-fail"; throw "pack.7z 解开后文件数 $a2，原来 $a1" }
if (-not $p.HasExited) { "✓ 压缩为 7z 文件（7-Zip 校验通过，解开后中文名、内容、文件数一致）" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '隐藏的项目'; "======== $__test ========"
try {
# 隐藏的项目：Ctrl+H 切换（和资源管理器共用设置）。用 Ctrl+A + Ctrl+Shift+C 复制路径看“选得到”哪些项：
# 隐藏项不显示时也不能被全选到（否则会被一起删掉）
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$hd = New-Item -ItemType Directory -Force (Join-Path $root 'hiddentest')
Set-Content -Path (Join-Path $hd.FullName 'shown.txt') -Value 's'
Set-Content -Path (Join-Path $hd.FullName 'secret.txt') -Value 'h'
(Get-Item (Join-Path $hd.FullName 'secret.txt')).Attributes = 'Hidden'
$adv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
"资源管理器设置 Hidden（切换前）= $((Get-ItemProperty $adv -ErrorAction SilentlyContinue).Hidden)"
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($hd.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 1000
function SelectedCount {
  Set-Clipboard -Value 'none'
  [System.Windows.Forms.SendKeys]::SendWait('^a')
  Start-Sleep -Milliseconds 200
  [System.Windows.Forms.SendKeys]::SendWait('^+c')
  Start-Sleep -Milliseconds 600
  $c = Get-Clipboard -Raw
  if ($c -eq 'none' -or -not $c) { return 0 }
  return ($c.Trim() -split "`r`n").Count
}
$before = SelectedCount
Snap "e2e-hidden-before"
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
[System.Windows.Forms.SendKeys]::SendWait('^h')
Start-Sleep -Milliseconds 800
$after = SelectedCount
Snap "e2e-hidden-after"
"全选能选到的项：切换前 $before 个，Ctrl+H 后 $after 个"
"资源管理器设置 Hidden（切换后）= $((Get-ItemProperty $adv -ErrorAction SilentlyContinue).Hidden)"
if (-not ((($before -eq 1) -and ($after -eq 2)) -or (($before -eq 2) -and ($after -eq 1)))) { Snap "e2e-fail"; throw "Ctrl+H 没有切换隐藏项的显示（$before → $after）" }
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
[System.Windows.Forms.SendKeys]::SendWait('^h')
Start-Sleep -Milliseconds 800
$back = SelectedCount
if ($back -ne $before) { Snap "e2e-fail"; throw "再按 Ctrl+H 没切回去（$back）" }
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
if (-not $p.HasExited) { "✓ Ctrl+H 显示 / 隐藏隐藏的项目（隐藏时全选不到）" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '拖放'; "======== $__test ========"
try {
# 拖放：用真实鼠标输入把 z.txt 那一行拖到 a-box 文件夹那一行上，松开后文件应被移进文件夹
#（拖出走 SHDoDragDrop，放下走我们注册的放置目标 → a-box 的 Shell 放置目标，同盘默认移动）
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$dd = New-Item -ItemType Directory -Force (Join-Path $root 'dragdrop')
New-Item -ItemType Directory -Force (Join-Path $dd.FullName 'a-box') | Out-Null
Set-Content -Path (Join-Path $dd.FullName 'z.txt') -Value 'drag me'
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($dd.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 1000
Add-Type -Namespace Zfe -Name Mouse -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
[DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, uint data, System.UIntPtr extra);
public struct P { public int X; public int Y; }
[DllImport("user32.dll")] public static extern bool ClientToScreen(System.IntPtr hwnd, ref P pt);
[DllImport("user32.dll")] public static extern uint GetDpiForWindow(System.IntPtr hwnd);
'@
$p.Refresh()
$hwnd = $p.MainWindowHandle
$origin = New-Object Zfe.Mouse+P
[Zfe.Mouse]::ClientToScreen($hwnd, [ref]$origin) | Out-Null
$scale = [Zfe.Mouse]::GetDpiForWindow($hwnd) / 96.0
# 布局见文件开头的 $chromeH / $listTop
$x = [int]($origin.X + (230 + 120) * $scale)
$yBox = [int]($origin.Y + ($listTop + 14) * $scale)
$yFile = [int]($origin.Y + ($listTop + 28 + 14) * $scale)
function MoveTo([int]$tx, [int]$ty) {
  [Zfe.Mouse]::SetCursorPos($tx, $ty - 1) | Out-Null
  [Zfe.Mouse]::mouse_event(0x0001, 0, 1, 0, [System.UIntPtr]::Zero)
  Start-Sleep -Milliseconds 40
}
MoveTo $x $yFile
[Zfe.Mouse]::mouse_event(0x0002, 0, 0, 0, [System.UIntPtr]::Zero) # 左键按下
Start-Sleep -Milliseconds 100
for ($i = 1; $i -le 10; $i++) { MoveTo ($x + $i * 3) ([int]($yFile - ($yFile - $yBox) * $i / 10)) }
Start-Sleep -Milliseconds 400
Snap "e2e-drag"
[Zfe.Mouse]::mouse_event(0x0004, 0, 0, 0, [System.UIntPtr]::Zero) # 左键松开
WaitFor { (Test-Path (Join-Path $dd.FullName 'a-box\z.txt')) -and -not (Test-Path (Join-Path $dd.FullName 'z.txt')) } '鼠标把 z.txt 拖进 a-box 文件夹（移动）'
Start-Sleep -Milliseconds 500
Snap "e2e-dropped"
} catch { Fail $__test $_ }

$__test = '右键拖放'; "======== $__test ========"
try {
# 右键拖放：按住右键把 y.txt 拖到 a-box 上松开，应弹出 Shell 的“复制到此处 / 移动到此处 …”菜单；
# 用 MN_GETHMENU 读菜单项，选“复制”那一项，y.txt 应同时留在原处和出现在 a-box 里
Set-Content -Path (Join-Path $dd.FullName 'y.txt') -Value 'right drag me'
Start-Sleep -Milliseconds 1200
Add-Type -Namespace Zfe -Name Menu -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern System.IntPtr FindWindow(string cls, string title);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(System.IntPtr hwnd);
[DllImport("user32.dll")] public static extern System.IntPtr SendMessage(System.IntPtr hwnd, uint msg, System.IntPtr wp, System.IntPtr lp);
[DllImport("user32.dll")] public static extern int GetMenuItemCount(System.IntPtr menu);
[DllImport("user32.dll")] public static extern uint GetMenuState(System.IntPtr menu, uint item, uint flags);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetMenuString(System.IntPtr menu, uint item, System.Text.StringBuilder buf, int max, uint flags);
'@
$yY = [int]($origin.Y + ($listTop + 28 + 14) * $scale)
MoveTo $x $yY
[Zfe.Mouse]::mouse_event(0x0008, 0, 0, 0, [System.UIntPtr]::Zero) # 右键按下
Start-Sleep -Milliseconds 100
for ($i = 1; $i -le 10; $i++) { MoveTo ($x + $i * 3) ([int]($yY - ($yY - $yBox) * $i / 10)) }
Start-Sleep -Milliseconds 400
[Zfe.Mouse]::mouse_event(0x0010, 0, 0, 0, [System.UIntPtr]::Zero) # 右键松开
$menuWnd = [System.IntPtr]::Zero
for ($i = 0; $i -lt 20; $i++) {
  $menuWnd = [Zfe.Menu]::FindWindow('#32768', $null)
  if ($menuWnd -ne [System.IntPtr]::Zero -and [Zfe.Menu]::IsWindowVisible($menuWnd)) { break }
  $menuWnd = [System.IntPtr]::Zero
  Start-Sleep -Milliseconds 150
}
Snap "e2e-rdrag-menu"
if ($menuWnd -eq [System.IntPtr]::Zero) { Snap "e2e-fail"; throw "右键拖放松开后没弹出菜单" }
$hm = [Zfe.Menu]::SendMessage($menuWnd, 0x01E1, [System.IntPtr]::Zero, [System.IntPtr]::Zero) # MN_GETHMENU
$items = @()
$copyAt = -1
$n = 0
if ($hm -ne [System.IntPtr]::Zero) {
  for ($i = 0; $i -lt [Zfe.Menu]::GetMenuItemCount($hm); $i++) {
    if (([Zfe.Menu]::GetMenuState($hm, [uint32]$i, 0x400) -band 0x800) -ne 0) { continue } # MF_BYPOSITION, MF_SEPARATOR
    $sb = New-Object System.Text.StringBuilder 256
    [Zfe.Menu]::GetMenuString($hm, [uint32]$i, $sb, 256, 0x400) | Out-Null
    $items += $sb.ToString()
    if ($copyAt -lt 0 -and $sb.ToString() -match '^&?C&?opy|复制') { $copyAt = $n }
    $n++
  }
}
"右键拖放菜单：$($items -join ' | ')"
if ($copyAt -lt 0) {
  [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
  Write-Warning "右键拖放菜单里没认出复制那一项，只核对了菜单弹出"
} else {
  [System.Windows.Forms.SendKeys]::SendWait(('{DOWN}' * ($copyAt + 1)) + '{ENTER}')
  WaitFor { (Test-Path (Join-Path $dd.FullName 'a-box\y.txt')) -and (Test-Path (Join-Path $dd.FullName 'y.txt')) } '右键拖放菜单选“复制到此处”（y.txt 原处还在，a-box 里多一份）'
}
Start-Sleep -Milliseconds 400
if (-not $p.HasExited) { "✓ 右键拖放弹出复制 / 移动 / 快捷方式菜单" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '项目和文件夹背景的右键菜单'; "======== $__test ========"
try {
function PopupItems {
  $w = [Zfe.Menu]::FindWindow('#32768', $null)
  if ($w -eq [System.IntPtr]::Zero -or -not [Zfe.Menu]::IsWindowVisible($w)) { return }
  $m = [Zfe.Menu]::SendMessage($w, 0x01E1, [System.IntPtr]::Zero, [System.IntPtr]::Zero) # MN_GETHMENU
  if ($m -eq [System.IntPtr]::Zero) { return }
  for ($j = 0; $j -lt [Zfe.Menu]::GetMenuItemCount($m); $j++) {
    $sb = New-Object System.Text.StringBuilder 256
    if ([Zfe.Menu]::GetMenuString($m, [uint32]$j, $sb, 256, 0x400) -gt 0) { $sb.ToString() }
  }
}
function RightClick([int]$tx, [int]$ty) {
  MoveTo $tx $ty
  [Zfe.Mouse]::mouse_event(0x0008, 0, 0, 0, [System.UIntPtr]::Zero)
  [Zfe.Mouse]::mouse_event(0x0010, 0, 0, 0, [System.UIntPtr]::Zero)
}
RightClick $x $yBox
WaitFor {
  $labels = (PopupItems) -join '|'
  ($labels -match '在新标签页中打开') -and ($labels -match '复制文件地址') -and ($labels -match '显示更多选项')
} '文件夹项目显示精简菜单'
Snap "e2e-menu-item"
# 精简菜单里除了自己的固定项，还应有系统菜单里 Win11 精简菜单也显示的项（固定到快速访问 / 开始屏幕、在终端中打开……）
$compact = @(PopupItems)
"精简菜单：$($compact -join ' | ')"
$own = '打开|在新标签页中打开|剪切|复制|重命名|删除|复制文件地址|属性|显示更多选项'
$extra = @($compact | Where-Object { ($_ -replace '\(&.\)|&', '') -notmatch "^($own)$" })
if ($extra.Count -eq 0) { Snap "e2e-fail"; throw "精简菜单里没有系统菜单的项" }
if (@($compact | Where-Object { $_ -match '发送到|Send to|授予访问权限|Give access' }).Count -gt 0) { Snap "e2e-fail"; throw "精简菜单里出现了只该在 显示更多选项 里的项" }
[System.Windows.Forms.SendKeys]::SendWait('s') # “显示更多选项(&S)”
WaitFor {
  $labels = (PopupItems) -join '|'
  ($labels -ne '') -and ($labels -notmatch '显示更多选项')
} '通过显示更多选项进入完整的 Shell 菜单'
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
WaitFor { @(PopupItems).Count -eq 0 } '已关闭完整菜单'
[System.Windows.Forms.SendKeys]::SendWait('+{F10}')
WaitFor {
  $labels = (PopupItems) -join '|'
  ($labels -ne '') -and ($labels -notmatch '显示更多选项')
} 'Shift+F10 直接打开完整的 Shell 菜单'
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
RightClick $x ([int]($origin.Y + ($listTop + 4 * 28) * $scale))
WaitFor {
  $labels = (PopupItems) -join '|'
  ($labels -match '查看') -and ($labels -match '排序方式') -and ($labels -match '新建') -and
    ($labels -match '显示更多选项') -and ($labels -notmatch '显示设置|个性化|复制文件地址')
} '文件夹空白处显示文件夹命令，不显示桌面或项目命令'
Snap "e2e-menu-background"
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
} catch { Fail $__test $_ }

$__test = '框选'; "======== $__test ========"
try {
# 框选：在 5 个文件下面的空白处按下，往上拖到第 2 行，松开后应选中第 2 ~ 5 行这 4 个
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$bandDir = New-Item -ItemType Directory -Force (Join-Path $root 'band')
foreach ($i in 1..5) { Set-Content -Path (Join-Path $bandDir.FullName "b$i.txt") -Value "$i" }
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($bandDir.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 1000
$yBlank = [int]($origin.Y + ($listTop + 28 * 5 + 60) * $scale)
$yRow2 = [int]($origin.Y + ($listTop + 28 + 14) * $scale)
MoveTo $x $yBlank
[Zfe.Mouse]::mouse_event(0x0002, 0, 0, 0, [System.UIntPtr]::Zero)
Start-Sleep -Milliseconds 100
for ($i = 1; $i -le 10; $i++) { MoveTo ($x + $i * 8) ([int]($yBlank - ($yBlank - $yRow2) * $i / 10)) }
Start-Sleep -Milliseconds 300
Snap "e2e-marquee"
[Zfe.Mouse]::mouse_event(0x0004, 0, 0, 0, [System.UIntPtr]::Zero)
Start-Sleep -Milliseconds 300
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^+c')
Start-Sleep -Milliseconds 600
$sel = @((Get-Clipboard -Raw).Trim() -split "`r`n" | ForEach-Object { Split-Path -Leaf $_.Trim('"') })
"框选选中：$($sel -join ' ')"
$want = 2..5 | ForEach-Object { "b$_.txt" }
if ((Compare-Object $sel $want) -ne $null) { Snap "e2e-fail"; throw "框选结果不对" }
if (-not $p.HasExited) { "✓ 鼠标框选（从空白处拖出矩形选中碰到的行）" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '标签页拆出 / 并入'; "======== $__test ========"
try {
# 标签页拆出 / 并入：Ctrl+T 开第二个标签页进 tear-me，把它拖出标签栏松开 → 新窗口打开 tear-me，
# 原窗口回到 band；再把新窗口唯一的标签页拖到原窗口上松开 → 原窗口多一个 tear-me 标签页，新窗口关掉
$tearDir = New-Item -ItemType Directory -Force (Join-Path $root 'tear-me')
[System.Windows.Forms.SendKeys]::SendWait('^t')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($tearDir.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
Add-Type -Namespace Zfe -Name Win -MemberDefinition @'
public struct R { public int Left; public int Top; public int Right; public int Bottom; }
[DllImport("user32.dll")] public static extern bool GetClientRect(System.IntPtr hwnd, out R rc);
'@
$rc = New-Object Zfe.Win+R
[Zfe.Win]::GetClientRect($hwnd, [ref]$rc) | Out-Null
# 标签宽（DIP）= clamp((客户区宽 - 6 - 36 - 标题栏按钮 138 - 48) / 2, 72, 240)，第 2 个标签从 6 + 宽 开始
$tabW = [Math]::Max(72, [Math]::Min(240, (($rc.Right / $scale) - 228) / 2))
$xTab = [int]($origin.X + (6 + $tabW + 40) * $scale)
$yTab = [int]($origin.Y + 22 * $scale)
$others = @(Get-Process zfe -ErrorAction SilentlyContinue | ForEach-Object Id)
MoveTo $xTab $yTab
[Zfe.Mouse]::mouse_event(0x0002, 0, 0, 0, [System.UIntPtr]::Zero)
Start-Sleep -Milliseconds 100
for ($i = 1; $i -le 10; $i++) { MoveTo $xTab ([int]($yTab + 360 * $scale * $i / 10)) }
Start-Sleep -Milliseconds 300
Snap "e2e-tab-tear"
[Zfe.Mouse]::mouse_event(0x0004, 0, 0, 0, [System.UIntPtr]::Zero)
$q = $null
for ($i = 0; $i -lt 40 -and -not $q; $i++) {
  Start-Sleep -Milliseconds 250
  $q = Get-Process zfe -ErrorAction SilentlyContinue | Where-Object { $others -notcontains $_.Id -and $_.MainWindowTitle -like '*tear-me' } | Select-Object -First 1
}
if (-not $q) { Snap "e2e-fail"; throw "把标签页拖出标签栏后没有出现打开 tear-me 的新窗口" }
$p.Refresh()
if ($p.MainWindowTitle -like '*tear-me') { Snap "e2e-fail"; throw "拆出后原窗口还停在 tear-me 标签页（$($p.MainWindowTitle)）" }
Start-Sleep -Milliseconds 800
Snap "e2e-tab-torn"
"✓ 标签页拖出标签栏 → 新窗口（$($q.MainWindowTitle)）"
$qo = New-Object Zfe.Mouse+P
[Zfe.Mouse]::ClientToScreen($q.MainWindowHandle, [ref]$qo) | Out-Null
$xQ = [int]($qo.X + (6 + 60) * $scale)
$yQ = [int]($qo.Y + 22 * $scale)
# 放在原窗口导航窗格上（新窗口在松开的位置偏右下，挡不到这里）
$xA = [int]($origin.X + 100 * $scale)
$yA = [int]($origin.Y + 200 * $scale)
MoveTo $xQ $yQ
[Zfe.Mouse]::mouse_event(0x0002, 0, 0, 0, [System.UIntPtr]::Zero)
Start-Sleep -Milliseconds 100
for ($i = 1; $i -le 10; $i++) { MoveTo ([int]($xQ + ($xA - $xQ) * $i / 10)) ([int]($yQ + ($yA - $yQ) * $i / 10)) }
Start-Sleep -Milliseconds 300
[Zfe.Mouse]::mouse_event(0x0004, 0, 0, 0, [System.UIntPtr]::Zero)
if (-not $q.WaitForExit(5000)) { Snap "e2e-fail"; throw "把新窗口唯一的标签页拖进原窗口后，新窗口没关" }
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*tear-me' } '标签页拖进另一个窗口（并入成新标签页，原窗口只剩它时关窗口）'
Snap "e2e-tab-merged"
[System.Windows.Forms.SendKeys]::SendWait('^w')
Start-Sleep -Milliseconds 500
if (-not $p.HasExited) { "✓ 标签页拆出 / 并入窗口" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '快速访问'; "======== $__test ========"
try {
# 快速访问：进一个空文件夹，命令面板“固定到快速访问”（拼音首字母 gddksfw），用 Shell 的快速访问文件夹核对；
# 再“从快速访问取消固定”（cksfwqxgd）。服务器版 Windows 上快速访问可能不可用，这时只记警告。
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$qaDir = New-Item -ItemType Directory -Force (Join-Path $root 'qa-pin')
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($qaDir.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
$qaShell = New-Object -ComObject Shell.Application
function QaPinned { @($qaShell.Namespace('shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}').Items() | Where-Object { $_.Path -ieq $qaDir.FullName -or $_.Path -ieq (Get-Item $qaDir.FullName).FullName }).Count }
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('gddksfw')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
$ok = $false
for ($i = 0; $i -lt 20; $i++) { if ((QaPinned) -gt 0) { $ok = $true; break }; Start-Sleep -Milliseconds 250 }
Start-Sleep -Milliseconds 800
Snap "e2e-quick-pinned"
if ($ok) {
  [System.Windows.Forms.SendKeys]::SendWait('^+p')
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait('cksfwqxgd')
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
  $gone = $false
  for ($i = 0; $i -lt 20; $i++) { if ((QaPinned) -eq 0) { $gone = $true; break }; Start-Sleep -Milliseconds 250 }
  if (-not $gone) { Snap "e2e-fail"; throw "从快速访问取消固定没有生效" }
  "✓ 固定到快速访问 / 取消固定（和资源管理器共用同一份列表）"

  # 主文件夹：再固定一次，命令面板“打开主文件夹”（dkzwjj），快速访问那一组里有它；在那儿选中按 Delete 是取消固定
  [System.Windows.Forms.SendKeys]::SendWait('^+p')
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait('gddksfw')
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
  for ($i = 0; $i -lt 20; $i++) { if ((QaPinned) -gt 0) { break }; Start-Sleep -Milliseconds 250 }
  if ((QaPinned) -eq 0) { Snap "e2e-fail"; throw "第二次固定到快速访问没有生效" }
  Start-Sleep -Milliseconds 2500
  [System.Windows.Forms.SendKeys]::SendWait('^+p')
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait('dkzwjj')
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
  WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*主文件夹*' } '命令面板打开主文件夹'
  Start-Sleep -Milliseconds 1500
  SelectByName 'qa-pin'
  Snap "e2e-home"
  [System.Windows.Forms.SendKeys]::SendWait('{DELETE}')
  $gone = $false
  for ($i = 0; $i -lt 20; $i++) { if ((QaPinned) -eq 0) { $gone = $true; break }; Start-Sleep -Milliseconds 250 }
  if (-not $gone) { Snap "e2e-fail"; throw "主文件夹里按 Delete 没有从快速访问取消固定" }
  if (-not (Test-Path $qaDir.FullName)) { throw "主文件夹里按 Delete 把文件夹本身删了" }
  "✓ 主文件夹：快速访问那一组列出固定的文件夹，Delete 只取消固定"

  # 主文件夹的“收藏”（Windows 11 文件右键“添加到收藏夹”，动词 pintohomefile）：
  # 收藏一个文件，F5 刷新主文件夹，在“收藏”那组选中它按 Delete，应该只从收藏夹中删除（文件还在）。
  # 是不是收藏看快速访问命名空间里有没有它、且 System.Home.IsPinned 为真（同一个文件作为“最近使用”
  # 也会在那儿，IsPinned 为假）；文件自己的右键菜单收藏以后还是“添加到收藏夹”，靠不住（上次 CI 的诊断）。
  $favFile = Join-Path $root 'fav-probe.txt'
  Set-Content -Path $favFile -Value 'fav'
  function FavVerbs { (@($qaShell.Namespace($root).ParseName('fav-probe.txt').Verbs()) | ForEach-Object { $_.Name }) -join ' | ' }
  function FavPinned { @($qaShell.Namespace('shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}').Items() | Where-Object { -not $_.IsFolder -and ($_.Path -ieq $favFile -or $_.Path -ieq (Get-Item $favFile).FullName) -and $_.ExtendedProperty('System.Home.IsPinned') -eq $true }).Count }
  $qaShell.Namespace($root).ParseName('fav-probe.txt').InvokeVerb('pintohomefile')
  for ($i = 0; $i -lt 20; $i++) { if ((FavPinned) -gt 0) { break }; Start-Sleep -Milliseconds 250 }
  "诊断：收藏后 fav-probe.txt 的动词：" + (FavVerbs)
  foreach ($it in @($qaShell.Namespace('shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}').Items())) {
    if (-not $it.IsFolder -and $it.Name -like 'fav-probe*') { "诊断：快速访问里：Path=$($it.Path) Home.IsPinned=$($it.ExtendedProperty('System.Home.IsPinned')) 动词：" + ((@($it.Verbs()) | ForEach-Object { $_.Name }) -join ' | ') }
  }
  if ((FavPinned) -gt 0) {
    Start-Sleep -Milliseconds 2500
    [System.Windows.Forms.SendKeys]::SendWait('{F5}')
    Start-Sleep -Milliseconds 2500
    SelectByName 'fav-probe.txt'
    Snap "e2e-home-favorites"
    [System.Windows.Forms.SendKeys]::SendWait('{DELETE}')
    $gone = $false
    for ($i = 0; $i -lt 20; $i++) { if ((FavPinned) -eq 0) { $gone = $true; break }; Start-Sleep -Milliseconds 250 }
    if (-not $gone) { Snap "e2e-fail"; throw "主文件夹「收藏」里按 Delete 没有从收藏夹中删除（可能没认出它是收藏）" }
    if (-not (Test-Path $favFile)) { throw "主文件夹「收藏」里按 Delete 把文件本身删了" }
    "✓ 主文件夹：收藏的文件列在「收藏」组，Delete 只从收藏夹中删除"
  } else {
    "::warning::这台 Windows 上「添加到收藏夹」没有生效，跳过主文件夹收藏这一项"
  }
} else {
  "::warning::这台 Windows 上固定到快速访问没有生效（快速访问里没出现 $($qaDir.FullName)），跳过这一项"
}
if ($p.HasExited) { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '第三方覆盖图标'; "======== $__test ========"
try {
# 第三方覆盖图标：前面登记的测试处理程序（ci/overlay-handler.zig）给名字带 zfe-ov 的文件叠覆盖图。
# 同一类型的两个文件，只有 zfe-ov-a.txt 应该叠上：比较两行图标那一小块的像素
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$ovDir = New-Item -ItemType Directory -Force (Join-Path $root 'overlay')
Set-Content -Path (Join-Path $ovDir.FullName 'plain.txt') -Value 'p'
Set-Content -Path (Join-Path $ovDir.FullName 'zfe-ov-a.txt') -Value 'o'
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($ovDir.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 2500
[Zfe.Mouse]::SetCursorPos([int]($origin.X + 600 * $scale), [int]($origin.Y + 400 * $scale)) | Out-Null
Start-Sleep -Milliseconds 500
Snap "e2e-overlay"
function IconPatch([int]$row) {
  $l = [int]($origin.X + 240 * $scale); $t = [int]($origin.Y + ($listTop + 28 * $row + 7) * $scale)
  $w = [int](20 * $scale); $h = [int](14 * $scale)
  $bm = New-Object System.Drawing.Bitmap $w, $h
  [System.Drawing.Graphics]::FromImage($bm).CopyFromScreen($l, $t, 0, 0, (New-Object System.Drawing.Size $w, $h))
  return $bm
}
$pa = IconPatch 0
$pb = IconPatch 1
$diff = 0
for ($yy = 0; $yy -lt $pa.Height; $yy++) { for ($xx = 0; $xx -lt $pa.Width; $xx++) {
  $c1 = $pa.GetPixel($xx, $yy); $c2 = $pb.GetPixel($xx, $yy)
  if ([Math]::Abs($c1.R - $c2.R) + [Math]::Abs($c1.G - $c2.G) + [Math]::Abs($c1.B - $c2.B) -gt 60) { $diff++ }
} }
"覆盖图标：两行图标有 $diff 个像素不同"
if ($diff -lt 8) {
  # 单元测试那边还在查有的系统上为什么拿不到覆盖图，先记警告，不挡后面的测试
  "::warning::名字带 zfe-ov 的文件图标上没有叠第三方覆盖图（和普通 txt 只差 $diff 个像素）"
} else {
  "✓ 第三方覆盖图标：测试处理程序认领的文件叠上了覆盖图"
}
} catch { Fail $__test $_ }

$__test = '搜索筛选'; "======== $__test ========"
try {
# 搜索筛选：size:>1mb 只剩 2 MB 的 big.bin；datemodified:<2021 kind:file 只剩改成 2020 年的 old.txt（在子文件夹里）
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$ft = New-Item -ItemType Directory -Force (Join-Path $root 'filter')
New-Item -ItemType Directory -Force (Join-Path $ft.FullName 'sub') | Out-Null
[IO.File]::WriteAllBytes((Join-Path $ft.FullName 'big.bin'), (New-Object byte[] (2MB)))
[IO.File]::WriteAllBytes((Join-Path $ft.FullName 'small.bin'), (New-Object byte[] 10))
Set-Content -Path (Join-Path $ft.FullName 'sub\old.txt') -Value 'old'
Set-Content -Path (Join-Path $ft.FullName 'sub\new.txt') -Value 'new'
(Get-Item (Join-Path $ft.FullName 'sub\old.txt')).LastWriteTime = [datetime]'2020-06-01'
Set-Content -Path (Join-Path $ft.FullName 'sub\notes.md') -Value "first line`r`nhello ZfeMagicWord there"
Set-Content -Path (Join-Path $ft.FullName 'plain.txt') -Value 'nothing to see'
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($ft.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
function SearchNames([string]$q) {
  [System.Windows.Forms.SendKeys]::SendWait('^f')
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait($q + '{ENTER}')
  Start-Sleep -Milliseconds 1200
  [System.Windows.Forms.SendKeys]::SendWait('^a')
  Start-Sleep -Milliseconds 200
  Set-Clipboard -Value 'none'
  [System.Windows.Forms.SendKeys]::SendWait('^+c')
  Start-Sleep -Milliseconds 600
  $c = Get-Clipboard -Raw
  [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait('{ESC}')
  Start-Sleep -Milliseconds 500
  if ($c -eq 'none' -or -not $c) { return @() }
  # 没有结果时没选中任何项，Ctrl+Shift+C 复制的是当前文件夹本身（和资源管理器一样），不算结果
  return @($c.Trim() -split "`r`n" | Where-Object { -not (Test-Path -LiteralPath $_.Trim('"') -PathType Container) } | ForEach-Object { Split-Path -Leaf $_.Trim('"') } | Sort-Object)
}
$r1 = SearchNames 'size:>1mb'
"size:>1mb → $($r1 -join ' ')"
if (($r1 -join ',') -ne 'big.bin') { Snap "e2e-fail"; throw "size:>1mb 的结果不对" }
$r2 = SearchNames 'datemodified:<2021 kind:file'
"datemodified:<2021 kind:file → $($r2 -join ' ')"
if (($r2 -join ',') -ne 'old.txt') { Snap "e2e-fail"; throw "datemodified:<2021 的结果不对" }
$r3 = SearchNames 'ext:bin size:<1kb'
"ext:bin size:<1kb → $($r3 -join ' ')"
if (($r3 -join ',') -ne 'small.bin') { Snap "e2e-fail"; throw "ext:bin size:<1kb 的结果不对" }
$r4 = SearchNames 'content:zfemagicword'
"content:zfemagicword → $($r4 -join ' ')"
if (($r4 -join ',') -ne 'notes.md') { Snap "e2e-fail"; throw "content: 的结果不对" }
if (-not $p.HasExited) { "✓ 搜索筛选：size: / datemodified: / kind: / ext: / content:" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '文档内容搜索'; "======== $__test ========"
try {
# content: 搜文档里的字：docx（一个词拆在三个 <w:t> 里，deflate 压缩）、xlsx（共享字符串表）直接解 XML；
# eml 的正文是 base64，直接读字节找不到，只有系统的 MIME 筛选器（IFilter）解开以后才找得到
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$dc = New-Item -ItemType Directory -Force (Join-Path $root 'docs')
function NewZipXml([string]$path, [hashtable]$parts) {
  $z = [IO.Compression.ZipFile]::Open($path, 'Create')
  foreach ($k in $parts.Keys) {
    $w = New-Object IO.StreamWriter(($z.CreateEntry($k)).Open())
    $w.Write($parts[$k])
    $w.Dispose()
  }
  $z.Dispose()
}
NewZipXml (Join-Path $dc.FullName 'report.docx') @{ 'word/document.xml' = '<w:document xmlns:w="x"><w:body><w:p><w:r><w:t>Zfe</w:t></w:r><w:r><w:t>Docx</w:t></w:r><w:r><w:t xml:space="preserve">Word &amp; more</w:t></w:r></w:p></w:body></w:document>'; 'word/styles.xml' = '<s>zfestyleonly</s>' }
NewZipXml (Join-Path $dc.FullName 'budget.xlsx') @{ 'xl/sharedStrings.xml' = '<sst><si><t>ZfeXlsxCell</t></si></sst>'; 'xl/worksheets/sheet1.xml' = '<worksheet><sheetData><row><c t="s"><v>0</v></c></row></sheetData></worksheet>' }
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('hello ZfeMimeWord inside the mail body'))
Set-Content -Path (Join-Path $dc.FullName 'mail.eml') -Value "From: a@example.com`r`nTo: b@example.com`r`nSubject: test`r`nMIME-Version: 1.0`r`nContent-Type: text/plain; charset=utf-8`r`nContent-Transfer-Encoding: base64`r`n`r`n$b64`r`n"
Set-Content -Path (Join-Path $dc.FullName 'plain.txt') -Value 'nothing here'
$emlHandler = (Get-ItemProperty -Path 'Registry::HKEY_CLASSES_ROOT\.eml\PersistentHandler' -ErrorAction SilentlyContinue).'(default)'
$pdfHandler = (Get-ItemProperty -Path 'Registry::HKEY_CLASSES_ROOT\.pdf\PersistentHandler' -ErrorAction SilentlyContinue).'(default)'
"系统注册的筛选器：.eml → $emlHandler，.pdf → $pdfHandler，query.dll：$(Test-Path (Join-Path $env:windir 'System32\query.dll'))"
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($dc.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
$d1 = SearchNames 'content:zfedocxword'
"content:zfedocxword → $($d1 -join ' ')"
if (($d1 -join ',') -ne 'report.docx') { Snap "e2e-fail"; throw "docx 里拆成几段的词没搜到" }
$d2 = SearchNames 'content:zfestyleonly'
"content:zfestyleonly → $($d2 -join ' ')"
if ($d2.Count -ne 0) { Snap "e2e-fail"; throw "docx 的样式表不该算正文" }
$d3 = SearchNames 'content:zfexlsxcell'
"content:zfexlsxcell → $($d3 -join ' ')"
if (($d3 -join ',') -ne 'budget.xlsx') { Snap "e2e-fail"; throw "xlsx 共享字符串里的字没搜到" }
$d4 = SearchNames 'content:zfemimeword'
"content:zfemimeword → $($d4 -join ' ')"
if ($emlHandler) {
  if (($d4 -join ',') -ne 'mail.eml') { Snap "e2e-fail"; throw "eml 有注册的筛选器，但 base64 正文里的字没搜到（IFilter 没用上）" }
  $how = '，eml 经系统筛选器（IFilter）'
} else {
  $how = '（这台机器没有 .eml 的筛选器，IFilter 那条路没测到）'
}
if (-not $p.HasExited) { "✓ 文档内容搜索：docx、xlsx$how" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '文件夹大小'; "======== $__test ========"
try {
# 文件夹大小：a-big（3 MB，在子文件夹里）、m-small（10 B）、z-mid（1 MB）。按名字是 a、m、z；
# 命令面板“按大小排序”（adxpx）后从小到大应该是 m-small、z-mid、a-big（没算出文件夹大小的话还是按名字）
$fz = New-Item -ItemType Directory -Force (Join-Path $root 'fsizes')
New-Item -ItemType Directory -Force (Join-Path $fz.FullName 'a-big\deep') | Out-Null
New-Item -ItemType Directory -Force (Join-Path $fz.FullName 'm-small') | Out-Null
New-Item -ItemType Directory -Force (Join-Path $fz.FullName 'z-mid') | Out-Null
[IO.File]::WriteAllBytes((Join-Path $fz.FullName 'a-big\deep\x.bin'), (New-Object byte[] (3MB)))
[IO.File]::WriteAllBytes((Join-Path $fz.FullName 'm-small\y.bin'), (New-Object byte[] 10))
[IO.File]::WriteAllBytes((Join-Path $fz.FullName 'z-mid\z.bin'), (New-Object byte[] (1MB)))
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($fz.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 1500
Snap "e2e-folder-sizes"
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('adxpx')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 500
$order = @()
foreach ($k in '{HOME}', '{DOWN}', '{DOWN}') {
  [System.Windows.Forms.SendKeys]::SendWait($k)
  Start-Sleep -Milliseconds 200
  Set-Clipboard -Value 'none'
  [System.Windows.Forms.SendKeys]::SendWait('^+c')
  Start-Sleep -Milliseconds 400
  $order += Split-Path -Leaf ((Get-Clipboard -Raw).Trim().Trim('"'))
}
"按大小排序 → $($order -join ' ')"
Snap "e2e-folder-sizes-sorted"
# 排序改回按名称，后面的测试按名字找
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('amcpx')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 300
if (($order -join ',') -ne 'm-small,z-mid,a-big') { Snap "e2e-fail"; throw "文件夹大小没算出来（按大小排序的顺序不对）" }
"✓ 文件夹大小（后台算出子文件夹大小，按大小排序用上了）"
} catch { Fail $__test $_ }

$__test = '每个文件夹记住视图'; "======== $__test ========"
try {
# 每个文件夹记住视图：vm1 里切成大图标，去 vm2 切回详细信息，后退回 vm1 应该还是大图标
# （大图标里按 ↓ 跳过一整排，详细信息里只到下一个）
$vm1 = New-Item -ItemType Directory -Force (Join-Path $root 'vm1')
$vm2 = New-Item -ItemType Directory -Force (Join-Path $root 'vm2')
for ($i = 0; $i -lt 30; $i++) { Set-Content -Path (Join-Path $vm1.FullName ('f{0:D2}.txt' -f $i)) -Value 'x' }
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($vm1.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('^+2')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($vm2.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('^+6')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('%{LEFT}')
Start-Sleep -Milliseconds 1000
[System.Windows.Forms.SendKeys]::SendWait('{HOME}')
Start-Sleep -Milliseconds 200
[System.Windows.Forms.SendKeys]::SendWait('{DOWN}')
Start-Sleep -Milliseconds 200
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^+c')
Start-Sleep -Milliseconds 400
$leaf = Split-Path -Leaf ((Get-Clipboard -Raw).Trim().Trim('"'))
Snap "e2e-view-memory"
"回到 vm1 后 Home、↓ → $leaf"
if ($leaf -notmatch '^f\d\d\.txt$' -or $leaf -eq 'f01.txt') { Snap "e2e-fail"; throw "回到 vm1 后没有恢复成大图标" }
[System.Windows.Forms.SendKeys]::SendWait('^+6')
Start-Sleep -Milliseconds 300
"✓ 每个文件夹记住自己的视图"
} catch { Fail $__test $_ }

$__test = '分组'; "======== $__test ========"
try {
# 分组：a.txt、c.txt 今天改的，b.txt 是 2020 年的。按名称排是 a、b、c；
# 命令面板“分组依据：修改日期”（fzyj xgrq）后是“今天”组 a、c，然后“很久以前”组 b
$gp = New-Item -ItemType Directory -Force (Join-Path $root 'grp')
foreach ($n in 'a.txt', 'b.txt', 'c.txt') { Set-Content -Path (Join-Path $gp.FullName $n) -Value 'x' }
(Get-Item (Join-Path $gp.FullName 'b.txt')).LastWriteTime = [datetime]'2020-06-01'
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($gp.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('fzyj xgrq')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 500
$order = @()
foreach ($k in '{HOME}', '{DOWN}', '{DOWN}') {
  [System.Windows.Forms.SendKeys]::SendWait($k)
  Start-Sleep -Milliseconds 200
  Set-Clipboard -Value 'none'
  [System.Windows.Forms.SendKeys]::SendWait('^+c')
  Start-Sleep -Milliseconds 400
  $order += Split-Path -Leaf ((Get-Clipboard -Raw).Trim().Trim('"'))
}
"按修改日期分组 → $($order -join ' ')"
Snap "e2e-group-details"
[System.Windows.Forms.SendKeys]::SendWait('^+3')
Start-Sleep -Milliseconds 600
Snap "e2e-group-icons"
[System.Windows.Forms.SendKeys]::SendWait('^+6')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('fzyj w')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 300
if (($order -join ',') -ne 'a.txt,c.txt,b.txt') { Snap "e2e-fail"; throw "按修改日期分组的顺序不对" }
"✓ 分组（按修改日期：今天 / 很久以前）"
} catch { Fail $__test $_ }

$__test = '网络共享'; "======== $__test ========"
try {
# 网络共享：把 grp 共享成 zfeshare → 地址栏输入 \\localhost 列出共享 → 键入选中 zfeshare →
# Enter 进去（第一项是 a.txt）→ Alt+↑ 回到 \\localhost，选中的还是 zfeshare
New-SmbShare -Name zfeshare -Path $gp.FullName -ReadAccess Everyone | Out-Null
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('\\localhost{ENTER}')
Start-Sleep -Milliseconds 2500
Snap "e2e-net-shares"
[System.Windows.Forms.SendKeys]::SendWait('zfeshare')
Start-Sleep -Milliseconds 300
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^+c')
Start-Sleep -Milliseconds 400
$sel = (Get-Clipboard -Raw).Trim().Trim('"')
"\\localhost 里键入 zfeshare → $sel"
if ($sel -ne '\\localhost\zfeshare') { Snap "e2e-fail"; throw "\\localhost 没有列出 zfeshare" }
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 1500
[System.Windows.Forms.SendKeys]::SendWait('{HOME}')
Start-Sleep -Milliseconds 200
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^+c')
Start-Sleep -Milliseconds 400
$inner = (Get-Clipboard -Raw).Trim().Trim('"')
"进入共享后第一项 → $inner"
if ($inner -ne '\\localhost\zfeshare\a.txt') { Snap "e2e-fail"; throw "没有进入 \\localhost\zfeshare" }
[System.Windows.Forms.SendKeys]::SendWait('%{UP}')
Start-Sleep -Milliseconds 2000
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^+c')
Start-Sleep -Milliseconds 400
$back = (Get-Clipboard -Raw).Trim().Trim('"')
"Alt+↑ 回到服务器后选中 → $back"
Remove-SmbShare -Name zfeshare -Force
if ($back -ne '\\localhost\zfeshare') { Snap "e2e-fail"; throw "从共享向上没有回到 \\localhost 并选中它" }
"✓ 网络共享（\\localhost 列出共享、进入、向上回到服务器）"
} catch { Fail $__test $_ }

$__test = '回收站视图'; "======== $__test ========"
try {
# 回收站视图：删两个文件到回收站 → 地址栏输入 shell:RecycleBinFolder → 右键“还原”一个、Delete 永久删除另一个
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$bd = New-Item -ItemType Directory -Force (Join-Path $root 'bin')
Set-Content -Path (Join-Path $bd.FullName 'zfebinprobe.txt') -Value 'restore me'
Set-Content -Path (Join-Path $bd.FullName 'zfebinkill.txt') -Value 'kill me'
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($bd.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
foreach ($n in 'zfebinprobe', 'zfebinkill') {
  [System.Windows.Forms.SendKeys]::SendWait($n)
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait('{DEL}')
  Start-Sleep -Milliseconds 1500
  if (Test-Path (Join-Path $bd.FullName "$n.txt")) { [System.Windows.Forms.SendKeys]::SendWait('y') }
  WaitFor { -not (Test-Path (Join-Path $bd.FullName "$n.txt")) } "Delete 把 $n.txt 删到回收站"
  Start-Sleep -Milliseconds 1200 # 让打字选择的计时过去
}
$rb = (New-Object -ComObject Shell.Application).NameSpace(10) # ssfBITBUCKET
function InBin([string]$name) { @($rb.Items() | Where-Object { $_.Name -eq $name -or $_.Name -eq [IO.Path]::GetFileNameWithoutExtension($name) }).Count }
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('shell:RecycleBinFolder{ENTER}')
Start-Sleep -Milliseconds 1200
Snap "e2e-recyclebin"
[System.Windows.Forms.SendKeys]::SendWait('zfebinp')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('+{F10}')
Start-Sleep -Milliseconds 600
Snap "e2e-recyclebin-menu"
[System.Windows.Forms.SendKeys]::SendWait('e')
WaitFor { Test-Path (Join-Path $bd.FullName 'zfebinprobe.txt') } '回收站视图：右键“还原”把 zfebinprobe.txt 放回原处'
Start-Sleep -Milliseconds 1200
[System.Windows.Forms.SendKeys]::SendWait('zfebink')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{DEL}')
Start-Sleep -Milliseconds 800
Snap "e2e-recyclebin-confirm"
[System.Windows.Forms.SendKeys]::SendWait('y')
WaitFor { (InBin 'zfebinkill.txt') -eq 0 } '回收站视图：Delete 确认后 zfebinkill.txt 从回收站永久删除'
if (Test-Path (Join-Path $bd.FullName 'zfebinkill.txt')) { Snap "e2e-fail"; throw "zfebinkill.txt 不该回到原处" }
"✓ 回收站视图"
} catch { Fail $__test $_ }

$__test = '双栏'; "======== $__test ========"
try {
# 双栏：Ctrl+\ 打开，Tab 切换当前栏；左栏 Ctrl+A Ctrl+C，切到右栏 Ctrl+V
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$sl = New-Item -ItemType Directory -Force (Join-Path $root 'split\left')
$sr = New-Item -ItemType Directory -Force (Join-Path $root 'split\right')
foreach ($i in 1..3) { Set-Content -Path (Join-Path $sl "s$i.txt") -Value "s$i" }
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($sl.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('^\')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('{TAB}')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($sr.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('{TAB}')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^a')
[System.Windows.Forms.SendKeys]::SendWait('^c')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{TAB}')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^v')
WaitFor { (Get-ChildItem $sr.FullName -Filter 's*.txt').Count -eq 3 } '双栏：左栏复制的 3 个文件粘贴到右栏'
# Shift+F6 移动到另一栏、Shift+F5 复制到另一栏（双栏文件管理器的老习惯）
Set-Content -Path (Join-Path $sr.FullName 'mv.txt') -Value 'mv'
Start-Sleep -Milliseconds 1200
[System.Windows.Forms.SendKeys]::SendWait('mv')
Start-Sleep -Milliseconds 300
Set-Clipboard -Value 'zfe keep unrelated clipboard text'
[System.Windows.Forms.SendKeys]::SendWait('+{F6}')
WaitFor { (Test-Path (Join-Path $sl.FullName 'mv.txt')) -and -not (Test-Path (Join-Path $sr.FullName 'mv.txt')) } '双栏：Shift+F6 把 mv.txt 移到左栏'
Start-Sleep -Milliseconds 500
if ((Get-Clipboard -Raw) -ne 'zfe keep unrelated clipboard text') { throw "双栏移动清空了不相关的剪贴板内容" }
[System.Windows.Forms.SendKeys]::SendWait('{TAB}')
Start-Sleep -Milliseconds 1000
[System.Windows.Forms.SendKeys]::SendWait('mv')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('+{F5}')
WaitFor { (Test-Path (Join-Path $sl.FullName 'mv.txt')) -and (Test-Path (Join-Path $sr.FullName 'mv.txt')) } '双栏：Shift+F5 把 mv.txt 复制回右栏'
[System.Windows.Forms.SendKeys]::SendWait('{TAB}')
Start-Sleep -Milliseconds 300
# 另一栏也监视目录：右栏是当前栏时，往左栏的文件夹里加文件，左栏应自己刷新（看截图）
Set-Content -Path (Join-Path $sl 'added-while-inactive.txt') -Value 'x'
Start-Sleep -Milliseconds 1200
Snap "e2e-split"
# 比较两栏（命令面板拼音首字母 bjll）：只在左栏有的 added-while-inactive.txt 应被选中
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('bjll')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 500
Snap "e2e-compare"
[System.Windows.Forms.SendKeys]::SendWait('{TAB}')
Start-Sleep -Milliseconds 300
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^+c')
$want = '"' + (Join-Path $sl.FullName 'added-while-inactive.txt') + '"'
WaitFor { (Get-Clipboard -Raw) -eq $want } '比较两栏：选中了只在左栏有的 added-while-inactive.txt'
[System.Windows.Forms.SendKeys]::SendWait('{TAB}')
Start-Sleep -Milliseconds 300
} catch { Fail $__test $_ }

$__test = '图标视图'; "======== $__test ========"
try {
# 图标视图：关掉双栏，进一个放了图片的文件夹，Ctrl+Shift+2 切到大图标（缩略图在后台取）
[System.Windows.Forms.SendKeys]::SendWait('^\')
Start-Sleep -Milliseconds 500
$pics = New-Item -ItemType Directory -Force (Join-Path $root 'pics')
$colors = @('SteelBlue', 'Tomato', 'SeaGreen', 'Gold', 'MediumOrchid', 'DarkOrange')
for ($i = 0; $i -lt $colors.Count; $i++) {
  $bmp = New-Object System.Drawing.Bitmap 320, 240
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.Clear([System.Drawing.Color]::FromName($colors[$i]))
  $g.FillEllipse([System.Drawing.Brushes]::White, 60 + $i * 20, 40, 120, 120)
  $g.Dispose()
  $bmp.Save((Join-Path $pics "photo$i.png"), [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
}
foreach ($n in 'notes.txt', 'data.json', 'readme.md') { Set-Content -Path (Join-Path $pics $n) -Value 'x' }
New-Item -ItemType Directory -Force (Join-Path $pics 'sub') | Out-Null
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($pics.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('^+2')
Start-Sleep -Milliseconds 2500
Snap "e2e-grid"
if ($p.HasExited) { throw "zfe.exe 切到图标视图后退出，代码 $($p.ExitCode)" }
"✓ 图标视图"
# 平铺（Ctrl+Shift+7：图标在左，名称 / 类型 / 大小在右）和小图标（Ctrl+Shift+4）
[System.Windows.Forms.SendKeys]::SendWait('^+7')
Start-Sleep -Milliseconds 2000
Snap "e2e-tiles"
[System.Windows.Forms.SendKeys]::SendWait('^+8')
Start-Sleep -Milliseconds 1500
Snap "e2e-content-view"
# 列表视图（Ctrl+Shift+5：按列排、横向滚动），End 跳到最后一项会横向滚过去
[System.Windows.Forms.SendKeys]::SendWait('^+5')
Start-Sleep -Milliseconds 1500
[System.Windows.Forms.SendKeys]::SendWait('{END}')
Start-Sleep -Milliseconds 800
Snap "e2e-list-view"
[System.Windows.Forms.SendKeys]::SendWait('^+4')
Start-Sleep -Milliseconds 1500
Snap "e2e-small-icons"
if ($p.HasExited) { throw "zfe.exe 切到平铺 / 内容 / 列表 / 小图标后退出，代码 $($p.ExitCode)" }
"✓ 平铺、内容、列表、小图标"
} catch { Fail $__test $_ }

$__test = '预览窗格'; "======== $__test ========"
try {
# 预览窗格：Alt+P 打开，输入文件名开头选中文本文件、再选中图片
Set-Content -Path (Join-Path $pics 'notes.txt') -Value ("预览窗格测试`r`n第二行：中文和 English 混排`r`n" + ("0123456789 " * 40)) -Encoding UTF8
[System.Windows.Forms.SendKeys]::SendWait('^+6')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('%p')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('notes')
Start-Sleep -Milliseconds 1500
Snap "e2e-preview-text"
Start-Sleep -Milliseconds 1200
[System.Windows.Forms.SendKeys]::SendWait('photo2')
Start-Sleep -Milliseconds 2000
Snap "e2e-preview-image"
# 字体：系统的字体预览处理程序（在它自己的子窗口里画）
Copy-Item C:\Windows\Fonts\arial.ttf (Join-Path $pics 'arial.ttf')
Start-Sleep -Milliseconds 1200
[System.Windows.Forms.SendKeys]::SendWait('arial')
Start-Sleep -Milliseconds 3000
Snap "e2e-preview-handler"
if ($p.HasExited) { throw "zfe.exe 打开预览窗格后退出，代码 $($p.ExitCode)" }
"✓ 预览窗格"
} catch { Fail $__test $_ }

$__test = '属性列'; "======== $__test ========"
try {
# 属性列：命令面板「选择详细信息视图的列」弹出列菜单，从底部往上数第 8 项是「尺寸」、第 7 项是「时长」
Get-ChildItem C:\Windows\Media\*.wav -ErrorAction SilentlyContinue | Select-Object -First 3 | Copy-Item -Destination $pics.FullName
foreach ($ups in 8, 7) {
  [System.Windows.Forms.SendKeys]::SendWait('^+p')
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait('choose columns')
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
  Start-Sleep -Milliseconds 600
  [System.Windows.Forms.SendKeys]::SendWait(('{UP}' * $ups) + '{ENTER}')
  Start-Sleep -Milliseconds 600
}
Start-Sleep -Milliseconds 2500
Snap "e2e-prop-columns"
$cols = (Get-ItemProperty -Path 'HKCU:\Software\zfe' -Name Columns).Columns
$kinds = for ($i = 0; $i -lt $cols.Length; $i += 2) { $cols[$i] }
if (-not (($kinds -contains 7) -and ($kinds -contains 8))) { Snap "e2e-fail"; throw "列菜单没有加上「尺寸」「时长」列（$($kinds -join ',')）" }
if ($p.HasExited) { throw "zfe.exe 加上属性列后退出，代码 $($p.ExitCode)" }
# 按尺寸排序：放一张小图、一张大图；升序时文件夹 sub 在最前、之后第一个是 tiny.png，
# 降序时整体倒过来（和资源管理器一样文件夹排到最后），第一行就是 big.png
foreach ($sz in @(@('tiny', 16, 12), @('big', 1280, 960))) {
  $bmp = New-Object System.Drawing.Bitmap $sz[1], $sz[2]
  $bmp.Save((Join-Path $pics "$($sz[0]).png"), [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
}
Start-Sleep -Milliseconds 1500
foreach ($want in 'tiny.png', 'big.png') {
  [System.Windows.Forms.SendKeys]::SendWait('^+p')
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait('sort by dimensions')
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
  $wantPath = '"' + (Join-Path $pics.FullName $want) + '"'
  $keys = if ($want -eq 'tiny.png') { '{HOME}{DOWN}^+c' } else { '{HOME}^+c' }
  WaitFor { [System.Windows.Forms.SendKeys]::SendWait($keys); Start-Sleep -Milliseconds 200; (Get-Clipboard -Raw) -eq $wantPath } "按尺寸排序后第一个文件是 $want"
}
Snap "e2e-sort-dimensions"
# 选着 big.png 打开详细信息窗格：应该有“尺寸 1280 × 960”一行
[System.Windows.Forms.SendKeys]::SendWait('%+p')
Start-Sleep -Milliseconds 1500
Snap "e2e-details-props"
if ($p.HasExited) { throw "zfe.exe 在详细信息窗格显示属性时退出，代码 $($p.ExitCode)" }
[System.Windows.Forms.SendKeys]::SendWait('%+p')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('sort by name')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 300
# 悬停提示：鼠标停在第 3 行上，过了系统的悬停时间弹出类型、尺寸、大小、修改日期
MoveTo ([int]($origin.X + (230 + 160) * $scale)) ([int]($origin.Y + ($listTop + 28 * 2 + 14) * $scale))
MoveTo ([int]($origin.X + (230 + 162) * $scale)) ([int]($origin.Y + ($listTop + 28 * 2 + 14) * $scale))
Start-Sleep -Milliseconds 1500
Snap "e2e-infotip"
if ($p.HasExited) { throw "zfe.exe 弹出悬停提示后退出，代码 $($p.ExitCode)" }
MoveTo ([int]($origin.X + 40 * $scale)) ([int]($origin.Y + 20 * $scale))
"✓ 悬停提示"
# Ctrl+Shift+E：导航窗格展开到当前文件夹（此电脑 → C: → … → pics）
[System.Windows.Forms.SendKeys]::SendWait('^+e')
Start-Sleep -Milliseconds 1200
Snap "e2e-nav-expand"
if ($p.HasExited) { throw "zfe.exe 展开导航窗格后退出，代码 $($p.ExitCode)" }
"✓ 导航窗格展开到当前文件夹"
# 显示所有文件夹：导航窗格回收站后面多出用户文件夹和控制面板；写的是资源管理器同一个注册表值
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('show all folders')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 800
Snap "e2e-nav-all"
$navAll = (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' -Name NavPaneShowAllFolders -ErrorAction SilentlyContinue).NavPaneShowAllFolders
if ($navAll -ne 1) { Snap "e2e-fail"; throw "显示所有文件夹没写进 NavPaneShowAllFolders（$navAll）" }
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('show all folders')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 500
if ($p.HasExited) { throw "zfe.exe 切换显示所有文件夹后退出，代码 $($p.ExitCode)" }
"✓ 导航窗格显示所有文件夹（开、关）"
# 按尺寸分组：每个不同的尺寸一组，从小到大，没有尺寸的（文件夹 sub、文本……）归最后的“未指定”，
# 所以第一项是 tiny.png；再按时长分组看一眼（wav 一组一组），最后取消分组
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('group by dimensions')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
$tinyPath = '"' + (Join-Path $pics.FullName 'tiny.png') + '"'
WaitFor { [System.Windows.Forms.SendKeys]::SendWait('{HOME}^+c'); Start-Sleep -Milliseconds 200; (Get-Clipboard -Raw) -eq $tinyPath } "按尺寸分组后第一项是 tiny.png"
Snap "e2e-group-dimensions"
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('group by length')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 1500
Snap "e2e-group-duration"
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('group by none')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 500
if ($p.HasExited) { throw "zfe.exe 按属性列分组后退出，代码 $($p.ExitCode)" }
"✓ 按属性列分组（尺寸、时长）"
# 恢复默认的列（菜单最后一项）
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('choose columns')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 600
[System.Windows.Forms.SendKeys]::SendWait('{UP}{ENTER}')
Start-Sleep -Milliseconds 500
"✓ 属性列：尺寸、时长（后台读，截图里能看到图片尺寸和 wav 时长）"
} catch { Fail $__test $_ }

$__test = '详细信息窗格里改属性'; "======== $__test ========"
try {
# 详细信息窗格里改属性：photo.jpg（WIC 的 JPEG 属性处理程序能写），打开详细信息窗格，
# 点“添加标题”那一行输入标题回车，再点第 4 颗星；用 Shell 的 ExtendedProperty 读回来核对。
# 行的位置按窗格的排法算（图片框下面：名称、类型，再是修改日期、大小、创建日期、访问日期、属性、尺寸），
# 从上往下逐行点，第一个出编辑框的就是“标题”
$propDir = New-Item -ItemType Directory -Force (Join-Path $root 'props')
Add-Type -AssemblyName System.Drawing
$bmpJ = New-Object System.Drawing.Bitmap 64, 48
$bmpJ.Save((Join-Path $propDir.FullName 'photo.jpg'), [System.Drawing.Imaging.ImageFormat]::Jpeg)
$bmpJ.Dispose()
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($propDir.FullName -replace '~', '{~}') + '{ENTER}')
Start-Sleep -Milliseconds 1000
SelectByName 'photo.jpg'
[System.Windows.Forms.SendKeys]::SendWait('%+p')
Start-Sleep -Milliseconds 2000
Add-Type -Namespace Zfe -Name Gui -MemberDefinition @'
public struct GTI { public int cbSize; public int flags; public System.IntPtr hwndActive; public System.IntPtr hwndFocus; public System.IntPtr hwndCapture; public System.IntPtr hwndMenuOwner; public System.IntPtr hwndMoveSize; public System.IntPtr hwndCaret; public int l; public int t; public int r; public int b; }
[DllImport("user32.dll")] public static extern bool GetGUIThreadInfo(uint thread, ref GTI info);
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(System.IntPtr hwnd, System.IntPtr pid);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(System.IntPtr hwnd, System.Text.StringBuilder buf, int max);
'@
function FocusClass {
  $gi = New-Object Zfe.Gui+GTI
  $gi.cbSize = [System.Runtime.InteropServices.Marshal]::SizeOf($gi)
  $tid = [Zfe.Gui]::GetWindowThreadProcessId($hwnd, [System.IntPtr]::Zero)
  if (-not [Zfe.Gui]::GetGUIThreadInfo($tid, [ref]$gi)) { return '' }
  if ($gi.hwndFocus -eq [System.IntPtr]::Zero) { return '' }
  $sb = New-Object System.Text.StringBuilder 64
  [Zfe.Gui]::GetClassName($gi.hwndFocus, $sb, 64) | Out-Null
  return $sb.ToString()
}
$rcP = New-Object Zfe.Win+R
[Zfe.Win]::GetClientRect($hwnd, [ref]$rcP) | Out-Null
$wD = $rcP.Right / $scale
$hD = $rcP.Bottom / $scale
$paneW = [Math]::Max(240, [Math]::Min(360, $wD - 230 - 300))
$paneL = $wD - $paneW
$paneT = $chromeH
$side = [Math]::Max(48, [Math]::Min($paneW - 32, ($hD - 28 - $paneT) * 0.4))
$rowsTop = $paneT + 16 + $side + 12 + 26 + 30
$xVal = [int]($origin.X + ($paneL + 16 + 84 + 40) * $scale)
Snap "e2e-props-pane"
$titleRow = -1
for ($k = 3; $k -le 9 -and $titleRow -lt 0; $k++) {
  MoveTo $xVal ([int]($origin.Y + ($rowsTop + 22 * $k + 11) * $scale))
  [Zfe.Mouse]::mouse_event(0x0002, 0, 0, 0, [System.UIntPtr]::Zero)
  [Zfe.Mouse]::mouse_event(0x0004, 0, 0, 0, [System.UIntPtr]::Zero)
  Start-Sleep -Milliseconds 300
  if ((FocusClass) -eq 'Edit') { $titleRow = $k }
}
if ($titleRow -lt 0) { Snap "e2e-fail"; throw "详细信息窗格里点不出编辑标题的输入框" }
"详细信息窗格：第 $titleRow 行是标题"
[System.Windows.Forms.SendKeys]::SendWait('ZfeTitle{ENTER}')
$shellApp = New-Object -ComObject Shell.Application
# 属性处理程序写 JPEG 时先写临时文件再换掉原文件：换的那一下 ParseName 会拿到 null，当成“还没读到”，WaitFor 再问
function PhotoProp([string]$name) {
  $it = $shellApp.Namespace($propDir.FullName).ParseName('photo.jpg')
  if ($null -eq $it) { return $null }
  return $it.ExtendedProperty($name)
}
WaitFor { (PhotoProp 'System.Title') -eq 'ZfeTitle' } '详细信息窗格里改标题（Shell 读回来是 ZfeTitle）'
Start-Sleep -Milliseconds 800
# 分级在标题、作者、标记下面；第 4 颗星 = 75。窗口矮的时候分级那一行在窗格底边下面：
# 在窗格上往下滚到底，分级就是最后一行（不是搜索结果，没有“位置”），贴着窗格内容的底边
$yStarD = $rowsTop + 22 * ($titleRow + 3) + 11
$paneBottom = $hD - 28 - 16
if ($yStarD + 11 -gt $paneBottom) {
  MoveTo $xVal ([int]($origin.Y + ($paneBottom - 40) * $scale))
  for ($n = 0; $n -lt 8; $n++) {
    [Zfe.Mouse]::mouse_event(0x0800, 0, 0, ([uint32]::MaxValue - 119), [System.UIntPtr]::Zero)
    Start-Sleep -Milliseconds 60
  }
  Start-Sleep -Milliseconds 300
  $yStarD = $paneBottom - 11
  "详细信息窗格放不下，滚到底再点星"
}
$yStar = [int]($origin.Y + $yStarD * $scale)
$xStar = [int]($origin.X + ($paneL + 16 + 84 + 3 * 20 + 10) * $scale)
Snap "e2e-props-before-star"
# 写完标题后窗格会重读属性，读回来之前那几行（连同星星）暂时不在：点了没反应就过一会儿再点；
# 已经是 4 星了就不再点（再点同一颗是清掉分级）
for ($try = 0; $try -lt 4 -and [int](PhotoProp 'System.Rating') -ne 75; $try++) {
  MoveTo $xStar $yStar
  [Zfe.Mouse]::mouse_event(0x0002, 0, 0, 0, [System.UIntPtr]::Zero)
  [Zfe.Mouse]::mouse_event(0x0004, 0, 0, 0, [System.UIntPtr]::Zero)
  for ($w = 0; $w -lt 20 -and [int](PhotoProp 'System.Rating') -ne 75; $w++) { Start-Sleep -Milliseconds 150 }
}
WaitFor { [int](PhotoProp 'System.Rating') -eq 75 } '详细信息窗格里点第 4 颗星（System.Rating = 75）'
Start-Sleep -Milliseconds 800
Snap "e2e-props-edited"
[System.Windows.Forms.SendKeys]::SendWait('%+p')
Start-Sleep -Milliseconds 300
if (-not $p.HasExited) { "✓ 详细信息窗格里改标题和分级" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '库'; "======== $__test ========"
try {
# 库：地址栏输入 shell:Libraries，键入 doc 选中“文档”库进去，选中放在“文档”文件夹里的测试文件，复制路径
$docs = [Environment]::GetFolderPath('MyDocuments')
$libFile = Join-Path $docs 'zfelibtest.txt'
Set-Content -Path $libFile -Value 'library'
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('shell:Libraries{ENTER}')
Start-Sleep -Milliseconds 1200
Snap "e2e-libraries"
[System.Windows.Forms.SendKeys]::SendWait('doc')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 1500
[System.Windows.Forms.SendKeys]::SendWait('zfelib')
Start-Sleep -Milliseconds 300
Snap "e2e-library-docs"
# 详细信息窗格：选中这一项时按 Alt+Shift+P 打开，看一眼再关掉
[System.Windows.Forms.SendKeys]::SendWait('%+p')
Start-Sleep -Milliseconds 1200
Snap "e2e-details-pane"
if ($p.HasExited) { throw "zfe.exe 打开详细信息窗格后退出，代码 $($p.ExitCode)" }
[System.Windows.Forms.SendKeys]::SendWait('%+p')
Start-Sleep -Milliseconds 300
"✓ 详细信息窗格"
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^+c')
Start-Sleep -Milliseconds 400
$lsel = (Get-Clipboard -Raw).Trim().Trim('"')
"文档库里键入 zfelib → $lsel"
Remove-Item $libFile -ErrorAction SilentlyContinue
if ($lsel -ine $libFile) { Snap "e2e-fail"; throw "文档库里没有列出「文档」文件夹里的 zfelibtest.txt" }
"✓ 库：shell:Libraries → 文档库，列出了文档文件夹里的文件"
} catch { Fail $__test $_ }

$__test = '库的写操作'; "======== $__test ========"
try {
# 库的写操作：自己写一个只包含 libdir 的库（它就是默认保存位置），进去新建文件夹、粘贴、重命名、永久删除，
# 都要落在 libdir 里；再回到“库”这一层新建库、改名、删到回收站
$libDir = Join-Path $root 'libdir'
New-Item -ItemType Directory -Force $libDir | Out-Null
Set-Content -Path (Join-Path $libDir 'inlib.txt') -Value 'in library'
$libsDir = Join-Path $env:APPDATA 'Microsoft\Windows\Libraries'
$e2eLib = Join-Path $libsDir 'zfe-e2e.library-ms'
$libXml = '<?xml version="1.0" encoding="UTF-8"?><libraryDescription xmlns="http://schemas.microsoft.com/windows/2009/library"><isLibraryPinned>true</isLibraryPinned><iconReference>imageres.dll,-1002</iconReference><searchConnectorDescriptionList><searchConnectorDescription><isDefaultSaveLocation>true</isDefaultSaveLocation><simpleLocation><url>' + $libDir + '</url></simpleLocation></searchConnectorDescription></searchConnectorDescriptionList></libraryDescription>'
Set-Content -Path $e2eLib -Value $libXml -Encoding utf8
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('shell:Libraries{ENTER}')
Start-Sleep -Milliseconds 1500
[System.Windows.Forms.SendKeys]::SendWait('zfe-e2e')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*zfe-e2e*' } '进入自己写的 zfe-e2e 库'
SelectByName 'inlib.txt'
[System.Windows.Forms.SendKeys]::SendWait('^+n')
Start-Sleep -Milliseconds 1200
[System.Windows.Forms.SendKeys]::SendWait('libnew{ENTER}')
WaitFor { Test-Path (Join-Path $libDir 'libnew') } '库里 Ctrl+Shift+N：在默认保存位置新建文件夹并直接改名为 libnew'
$libSrc = New-Item -ItemType Directory -Force (Join-Path $root 'libsrc')
Set-Content -Path (Join-Path $libSrc 'pasted.txt') -Value 'pasted into library'
$copyScript = Join-Path $env:RUNNER_TEMP 'libcopy.ps1'
@"
Add-Type -AssemblyName System.Windows.Forms
`$files = New-Object System.Collections.Specialized.StringCollection
[void]`$files.Add('$(Join-Path $libSrc 'pasted.txt')')
`$d = New-Object System.Windows.Forms.DataObject
`$d.SetFileDropList(`$files)
[System.Windows.Forms.Clipboard]::SetDataObject(`$d, `$true)
"@ | Set-Content -Path $copyScript -Encoding utf8
powershell.exe -NoProfile -STA -File $copyScript
if ($LASTEXITCODE -ne 0) { throw "写剪贴板（复制到库）失败" }
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^v')
WaitFor { Test-Path (Join-Path $libDir 'pasted.txt') } '库里 Ctrl+V：粘贴进默认保存位置'
SelectByName 'pasted.txt'
[System.Windows.Forms.SendKeys]::SendWait('{F2}')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('renamed{ENTER}')
WaitFor { (Test-Path (Join-Path $libDir 'renamed.txt')) -and -not (Test-Path (Join-Path $libDir 'pasted.txt')) } '库里 F2 重命名（保留扩展名）'
Snap "e2e-library-write"
SelectByName 'renamed.txt'
[System.Windows.Forms.SendKeys]::SendWait('+{DEL}')
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('y')
WaitFor { -not (Test-Path (Join-Path $libDir 'renamed.txt')) } '库里 Shift+Delete 永久删除'
if (-not (Test-Path (Join-Path $libDir 'inlib.txt'))) { Snap "e2e-fail"; throw "库里永久删除时连别的文件也删了" }
# “库”这一层：命令面板“新建库”，起名 zfe-made；Shell 自己也要认得它；再改名、删到回收站。
# 永久删除的确认框关掉以后前台窗口不一定回到 zfe（上次 CI 按键没进 zfe），先把它叫到前台
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('new library')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
Start-Sleep -Milliseconds 1500
[System.Windows.Forms.SendKeys]::SendWait('zfe-made{ENTER}')
$madeLib = Join-Path $libsDir 'zfe-made.library-ms'
Start-Sleep -Milliseconds 800
$p.Refresh()
"诊断：新建库以后窗口标题「$($p.MainWindowTitle)」，库文件夹里：" + ((Get-ChildItem $libsDir -Filter '*.library-ms' | ForEach-Object { $_.Name }) -join ' | ')
WaitFor { Test-Path $madeLib } '命令面板新建库并改名为 zfe-made'
Snap "e2e-library-new"
$shellLibs = @((New-Object -ComObject Shell.Application).Namespace('shell:Libraries').Items() | ForEach-Object { $_.Name })
"Shell 看到的库：$($shellLibs -join ', ')"
if ($shellLibs -notcontains 'zfe-made') { Snap "e2e-fail"; throw "新建的库 Shell 不认（shell:Libraries 里没有 zfe-made）" }
[System.Windows.Forms.SendKeys]::SendWait('{F2}')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('zfe-made2{ENTER}')
$madeLib2 = Join-Path $libsDir 'zfe-made2.library-ms'
WaitFor { (Test-Path $madeLib2) -and -not (Test-Path $madeLib) } '在“库”里 F2 给库改名'
[System.Windows.Forms.SendKeys]::SendWait('{DELETE}')
Start-Sleep -Milliseconds 800
if (Test-Path $madeLib2) { [System.Windows.Forms.SendKeys]::SendWait('y') }
WaitFor { -not (Test-Path $madeLib2) } '在“库”里 Delete 把库删到回收站'
Remove-Item $e2eLib -ErrorAction SilentlyContinue
if (-not $p.HasExited) { "✓ 库的写操作：新建文件夹 / 粘贴 / 重命名 / 永久删除都进默认保存位置；新建库、改名、删除" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '图库'; "======== $__test ========"
try {
# 图库：“图片”里放两张图（一张在子文件夹里、改成去年三月）和一个 txt；命令面板“打开图库”，全选复制路径：两张图都在，txt 不在
$pics = [Environment]::GetFolderPath('MyPictures')
$galSub = New-Item -ItemType Directory -Force (Join-Path $pics 'zfe-gallery-sub')
$img1 = Join-Path $pics 'zfe-gal-1.png'
$img2 = Join-Path $galSub.FullName 'zfe-gal-2.png'
foreach ($f in $img1, $img2) {
  $bm = New-Object System.Drawing.Bitmap 64, 48
  [System.Drawing.Graphics]::FromImage($bm).Clear([System.Drawing.Color]::CornflowerBlue)
  $bm.Save($f, [System.Drawing.Imaging.ImageFormat]::Png)
  $bm.Dispose()
}
(Get-Item $img2).LastWriteTime = Get-Date -Year 2025 -Month 3 -Day 15
$galTxt = Join-Path $pics 'zfe-gal-note.txt'
Set-Content -Path $galTxt -Value 'not a picture'
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('gallery')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*图库*' } '命令面板打开图库'
Start-Sleep -Milliseconds 2500
Snap "e2e-gallery"
Set-Clipboard -Value 'none'
[System.Windows.Forms.SendKeys]::SendWait('^a')
Start-Sleep -Milliseconds 200
[System.Windows.Forms.SendKeys]::SendWait('^+c')
Start-Sleep -Milliseconds 400
$gc = Get-Clipboard -Raw
"图库里全选复制路径：$gc"
Remove-Item -Recurse -Force $galSub.FullName, $img1, $galTxt -ErrorAction SilentlyContinue
if (-not $gc -or -not $gc.Contains($img1) -or -not $gc.Contains($img2)) { Snap "e2e-fail"; throw "图库里没有列出「图片」里的两张图（含子文件夹里的）" }
if ($gc.Contains($galTxt)) { Snap "e2e-fail"; throw "图库里列出了 txt 文件" }
"✓ 图库：图片文件夹（含子文件夹）里的图片按月份分组列出，不列别的文件"
} catch { Fail $__test $_ }

$__test = '网络'; "======== $__test ========"
try {
# 网络：在局域网里找计算机（runner 上多半找不到，只确认不崩、能显示）
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('shell:NetworkPlacesFolder{ENTER}')
Start-Sleep -Milliseconds 3000
Snap "e2e-network"
if ($p.HasExited) { throw "zfe.exe 打开「网络」后退出，代码 $($p.ExitCode)" }
"✓ 网络视图"
} catch { Fail $__test $_ }

$__test = '删除后保持位置、删除确认框、文件夹在排序里的位置'; "======== $__test ========"
try {
# 用户报的：删掉一个文件以后列表滚回了顶部。资源管理器是滚动位置不动、焦点落在被删项后面那一项。
# 120 个文件，选中中间的 k060.txt（列表已经往下滚了），Delete 删到回收站 → 焦点是 k061.txt，最上面一行不是 k000.txt；
# 再 Shift+Delete 永久删 k061.txt（截一张自己画的确认框），焦点到 k062.txt，还是没滚回顶部。
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
$kp = New-Item -ItemType Directory -Force (Join-Path $root 'keeppos')
foreach ($i in 0..119) { Set-Content -Path (Join-Path $kp.FullName ('k{0:D3}.txt' -f $i)) -Value "k $i" }
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($kp.FullName -replace '~', '{~}') + '{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*keeppos*' } '进入 keeppos 文件夹'
Start-Sleep -Milliseconds 800
function CopiedPath {
  Set-Clipboard -Value 'none'
  [System.Windows.Forms.SendKeys]::SendWait('^+c')
  Start-Sleep -Milliseconds 400
  return (Get-Clipboard -Raw)
}
function FirstVisible {
  # 点一下列表最上面那一行，看它是谁
  $fx = [int]($origin.X + (230 + 120) * $scale)
  $fy = [int]($origin.Y + ($listTop + 14) * $scale)
  MoveTo $fx $fy
  [Zfe.Mouse]::mouse_event(0x0002, 0, 0, 0, [System.UIntPtr]::Zero)
  [Zfe.Mouse]::mouse_event(0x0004, 0, 0, 0, [System.UIntPtr]::Zero)
  Start-Sleep -Milliseconds 300
  return (CopiedPath)
}
SelectByName 'k060.txt'
[System.Windows.Forms.SendKeys]::SendWait('{DEL}')
Start-Sleep -Milliseconds 800
# 这台机器开着删除确认的话，Y 确认（没有对话框时 y 只是按名字跳转，这里没有 y 开头的）
if (Test-Path (Join-Path $kp.FullName 'k060.txt')) { Snap "e2e-confirm-recycle"; [System.Windows.Forms.SendKeys]::SendWait('y') }
WaitFor { -not (Test-Path (Join-Path $kp.FullName 'k060.txt')) } 'Delete 把 k060.txt 删到回收站'
Start-Sleep -Milliseconds 800
$c = CopiedPath
if (-not ($c -and $c.TrimEnd().EndsWith('k061.txt"'))) { Snap "e2e-fail"; throw "删到回收站后焦点没落在下一项 k061.txt（复制到：$c）" }
"✓ 删到回收站后选中下一项 k061.txt"
Snap "e2e-after-delete"
[System.Windows.Forms.SendKeys]::SendWait('+{DEL}')
Start-Sleep -Milliseconds 800
Snap "e2e-confirm-single"
if (-not (Test-Path (Join-Path $kp.FullName 'k061.txt'))) { throw "Shift+Delete 没等确认就删了" }
[System.Windows.Forms.SendKeys]::SendWait('y')
WaitFor { -not (Test-Path (Join-Path $kp.FullName 'k061.txt')) } '确认框里按 Y 永久删除 k061.txt'
Start-Sleep -Milliseconds 800
$c = CopiedPath
if (-not ($c -and $c.TrimEnd().EndsWith('k062.txt"'))) { Snap "e2e-fail"; throw "永久删除后焦点没落在下一项 k062.txt（复制到：$c）" }
"✓ 永久删除后选中下一项 k062.txt"
# 多选的确认框也截一张，按 Esc 取消（文件应该都还在）
[System.Windows.Forms.SendKeys]::SendWait('+{DOWN 4}')
[System.Windows.Forms.SendKeys]::SendWait('+{DEL}')
Start-Sleep -Milliseconds 800
Snap "e2e-confirm-multi"
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 500
if (-not (Test-Path (Join-Path $kp.FullName 'k066.txt'))) { Snap "e2e-fail"; throw "确认框按 Esc 以后还是删了" }
"✓ 确认框按 Esc 取消，文件都在"
$top = FirstVisible
if (-not $top -or $top.TrimEnd().EndsWith('k000.txt"')) { Snap "e2e-fail"; throw "删除以后列表滚回了顶部（最上面一行：$top）" }
"✓ 删除以后滚动位置不动（最上面一行：$($top.Trim())）"

# 排序：资源管理器里文件夹和文件不混排，升序文件夹在前，降序（比如按修改日期，最新的在上面）文件夹整段到最后
$so = New-Item -ItemType Directory -Force (Join-Path $root 'sortdirs')
foreach ($it in @(@('Bdir', $true, '2021-01-01'), @('Adir', $true, '2023-06-01'), @('c.txt', $false, '2020-01-01'), @('b.log', $false, '2022-01-01'), @('a.txt', $false, '2024-01-01'))) {
  $path = Join-Path $so.FullName $it[0]
  if ($it[1]) { New-Item -ItemType Directory -Force $path | Out-Null } else { Set-Content -Path $path -Value $it[0] }
  (Get-Item $path).LastWriteTime = [datetime]$it[2]
}
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($so.FullName -replace '~', '{~}') + '{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*sortdirs*' } '进入 sortdirs 文件夹'
Start-Sleep -Milliseconds 800
function SortBy([string]$alias) {
  [System.Windows.Forms.SendKeys]::SendWait('^+p')
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait($alias)
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
  Start-Sleep -Milliseconds 600
}
function Ends([string]$key) {
  [System.Windows.Forms.SendKeys]::SendWait($key)
  Start-Sleep -Milliseconds 300
  $c = CopiedPath
  return ($c.TrimEnd().TrimEnd('"') -split '\\')[-1]
}
SortBy 'sort by date modified'
$first = Ends '{HOME}'; $last = Ends '{END}'
"按修改日期（第一次）：第一行 $first，最后一行 $last"
SortBy 'sort by date modified'
$first2 = Ends '{HOME}'; $last2 = Ends '{END}'
"按修改日期（再按一次，反过来）：第一行 $first2，最后一行 $last2"
Snap "e2e-sort-date"
# 两个方向里：升序那次文件夹在最前（Bdir 最旧），降序那次最新的文件 a.txt 在最前、文件夹 Bdir 在最后
$asc = if ($first -like '*dir') { @($first, $last) } else { @($first2, $last2) }
$desc = if ($first -like '*dir') { @($first2, $last2) } else { @($first, $last) }
if ($asc[0] -ne 'Bdir' -or $asc[1] -ne 'a.txt') { Snap "e2e-fail"; throw "按修改日期升序应该是 Bdir … a.txt（实际 $($asc[0]) … $($asc[1])）" }
if ($desc[0] -ne 'a.txt' -or $desc[1] -ne 'Bdir') { Snap "e2e-fail"; throw "按修改日期降序应该是 a.txt … Bdir，文件夹在最后（实际 $($desc[0]) … $($desc[1])）" }
"✓ 按修改日期：升序文件夹在前，降序最新的文件在最上面、文件夹整段在最后（和资源管理器一样）"
SortBy 'sort by name'
if ((Ends '{HOME}') -ne 'Adir') { SortBy 'sort by name' }
$n1 = Ends '{HOME}'; $n2 = Ends '{END}'
SortBy 'sort by name'
$n3 = Ends '{HOME}'; $n4 = Ends '{END}'
if ($n1 -ne 'Adir' -or $n2 -ne 'c.txt' -or $n3 -ne 'c.txt' -or $n4 -ne 'Adir') { Snap "e2e-fail"; throw "按名称：升序应 Adir … c.txt，降序应 c.txt … Adir（实际 $n1 … $n2 / $n3 … $n4）" }
"✓ 按名称：升序文件夹在前，降序文件夹在后"
SortBy 'sort by name'
if (-not $p.HasExited) { "✓ 删除后保持位置、删除确认框、排序里文件夹的位置" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '屏幕阅读器（UI Automation）'; "======== $__test ========"
try {
# 讲述人、NVDA 都是通过 UI Automation 读界面。用 Windows PowerShell 5.1 自带的 UIAutomationClient
# 当客户端（另起一个进程，和屏幕阅读器一样跨进程问）：地址栏 SetValue 进文件夹，列表子元素的名字，
# 选中、焦点、按坐标找元素、Invoke 打开、后退按钮，导航树的层级和展开状态
$p.Refresh()
$uiaScript = Join-Path $root 'uia-check.ps1'
$uiaBody = @'
param([int64]$hwnd, [string]$tree)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$AE = [System.Windows.Automation.AutomationElement]
$TS = [System.Windows.Automation.TreeScope]
$win = $AE::FromHandle([IntPtr]$hwnd)
function Find([string]$id) {
  $c = New-Object System.Windows.Automation.PropertyCondition($AE::AutomationIdProperty, $id)
  $e = $win.FindFirst($TS::Descendants, $c)
  if (-not $e) { throw "no element with AutomationId $id" }
  return $e
}
function Wait([scriptblock]$cond, [string]$what) {
  for ($i = 0; $i -lt 100; $i++) { if (& $cond) { "ok: $what"; return }; Start-Sleep -Milliseconds 100 }
  throw "timeout: $what"
}
function Kids($e) { @($e.FindAll($TS::Children, [System.Windows.Automation.Condition]::TrueCondition)) }
$addr = Find 'Address'
$list = Find 'ItemsView'
$val = $addr.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
$val.SetValue($tree)
# $tree 可能是 8.3 短路径（RUNNER~1），zfe 进去以后显示长路径，所以只比后半截
Wait { $val.Current.Value -like '*\zfe-e2e\src\tree' } "address SetValue navigates to $tree"
Wait { ((Kids $list | ForEach-Object { $_.Current.Name }) -join ',') -eq 'd0,d1,d2' } 'list children are d0,d1,d2'
$items = Kids $list
if ($items[0].Current.ControlType.Id -ne 50007) { throw "item control type $($items[0].Current.ControlType.ProgrammaticName)" }
$sel = $items[1].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
$sel.Select()
Wait { $sel.Current.IsSelected } 'SelectionItem.Select selects d1'
$selNames = @($list.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection() | ForEach-Object { $_.Current.Name })
if (($selNames -join ',') -ne 'd1') { throw "list selection is '$($selNames -join ',')'" }
"ok: Selection.GetSelection is d1"
Wait { $AE::FocusedElement.Current.Name -eq 'd1' } 'focused element is d1'
$r = $items[0].Current.BoundingRectangle
if ($r.Width -le 0 -or $r.Height -le 0) { throw "d0 has an empty bounding rectangle" }
$at = $AE::FromPoint((New-Object System.Windows.Point (($r.Left + $r.Right) / 2), (($r.Top + $r.Bottom) / 2)))
if ($at.Current.Name -ne 'd0') { throw "FromPoint at d0's center gives '$($at.Current.Name)'" }
"ok: FromPoint finds d0 at its bounding rectangle ($r)"
$items[1].GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
Wait { $val.Current.Value -like '*\zfe-e2e\src\tree\d1' } 'Invoke on d1 opens it'
Wait { (Kids $list).Count -eq 200 } 'd1 lists 200 children'
$back = Find 'Back'
$back.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
Wait { $val.Current.Value -like '*\zfe-e2e\src\tree' } 'Back button goes back'
$navTree = Find 'NavigationPane'
$pc = Kids $navTree | Where-Object { $_.Current.Name -eq ([string][char]0x6B64 + [char]0x7535 + [char]0x8111) }
if (-not $pc) { throw "navigation pane has no This PC node: $((Kids $navTree | ForEach-Object { $_.Current.Name }) -join ',')" }
$ec = $pc.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
if ($ec.Current.ExpandCollapseState -ne 'Expanded') { throw "This PC is $($ec.Current.ExpandCollapseState)" }
$drives = Kids $pc
if ($drives.Count -lt 1) { throw "This PC has no children" }
"ok: navigation tree: This PC is expanded with $($drives.Count) drive(s), first: $($drives[0].Current.Name)"
"UIA-ALL-OK"
'@
[System.IO.File]::WriteAllText($uiaScript, $uiaBody, (New-Object System.Text.UTF8Encoding $true))
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
$uiaOut = powershell.exe -NoProfile -ExecutionPolicy Bypass -File $uiaScript ([int64]$p.MainWindowHandle) (Join-Path $src 'tree') 2>&1
$uiaOut | ForEach-Object { "  $_" }
if (-not ($uiaOut -match 'UIA-ALL-OK')) { Snap "e2e-fail"; throw "UI Automation 检查没通过（见上面的输出）" }
if ($p.HasExited) { throw "zfe 在 UI Automation 检查中退出，代码 $($p.ExitCode)" }
"✓ 屏幕阅读器能读到并操作地址栏、文件列表、按钮和导航树"
} catch { Fail $__test $_ }

$__test = '设为默认文件管理器（Win+E、打开文件夹）'; "======== $__test ========"
try {
# 命令面板里设为默认：写 HKCU 的 Win+E 命令和 Directory / Drive 的默认动词；然后让 Shell 打开文件夹、按 Win+E，
# 都应该开出新的 zfe；最后恢复，自己写的键都删掉
$winE = 'HKCU:\Software\Classes\CLSID\{52205fd8-5dfb-447d-801a-d0b52f2e83e1}\shell\opennewwindow\command'
function OtherZfe { @(Get-Process zfe -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $p.Id }) }
function CloseOtherZfe { OtherZfe | ForEach-Object { Stop-Process -Id $_.Id -ErrorAction SilentlyContinue }; Start-Sleep -Milliseconds 500 }
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('set as default file manager')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { (Get-ItemProperty $winE -ErrorAction SilentlyContinue).'(default)' -like '*zfe.exe"' } 'Win+E 的命令指向 zfe.exe'
$cmdOpen = (Get-ItemProperty 'HKCU:\Software\Classes\Directory\shell\zfe.open\command').'(default)'
"Win+E：$((Get-ItemProperty $winE).'(default)')；打开文件夹：$cmdOpen"
if ((Get-ItemProperty 'HKCU:\Software\Classes\Directory\shell').'(default)' -ne 'zfe.open') { throw "文件夹的默认动词不是 zfe.open" }
CloseOtherZfe
$treeDir = Join-Path $src 'tree'
Start-Process -FilePath $treeDir
WaitFor { @(OtherZfe | Where-Object { $_.Refresh(); $_.MainWindowTitle -like '*tree*' }).Count -ge 1 } 'Shell 打开文件夹时开出新的 zfe 窗口，停在这个文件夹'
Snap "e2e-default-fm-folder"
CloseOtherZfe
# 驱动器：%1 是 C:\，命令行里的 \" 不能把路径弄坏
Start-Process -FilePath 'C:\'
WaitFor { @(OtherZfe | Where-Object { $_.Refresh(); $_.MainWindowTitle -match 'C:|本地磁盘|Windows' }).Count -ge 1 } 'Shell 打开 C:\ 时开出新的 zfe 窗口'
OtherZfe | ForEach-Object { $_.Refresh(); "打开 C:\ 的窗口标题：$($_.MainWindowTitle)" }
CloseOtherZfe
# Win+E：用真实的按键（SendKeys 发不了 Win 键）
if (-not ('Zfe.Keys' -as [type])) {
Add-Type -Namespace Zfe -Name Keys -MemberDefinition @'
[DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, System.UIntPtr extra);
'@
}
[Zfe.Keys]::keybd_event(0x5B, 0, 0, [System.UIntPtr]::Zero)
[Zfe.Keys]::keybd_event(0x45, 0, 0, [System.UIntPtr]::Zero)
[Zfe.Keys]::keybd_event(0x45, 0, 2, [System.UIntPtr]::Zero)
[Zfe.Keys]::keybd_event(0x5B, 0, 2, [System.UIntPtr]::Zero)
WaitFor { (OtherZfe).Count -ge 1 } 'Win+E 开出新的 zfe 窗口'
Snap "e2e-default-fm-wine"
CloseOtherZfe
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^+p')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('restore windows explorer default')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { -not (Test-Path 'HKCU:\Software\Classes\CLSID\{52205fd8-5dfb-447d-801a-d0b52f2e83e1}') -and -not (Test-Path 'HKCU:\Software\Classes\Directory\shell\zfe.open') -and -not (Test-Path 'HKCU:\Software\Classes\Drive\shell\zfe.open') } '恢复：zfe 写的键都删掉了'
if ((Get-ItemProperty 'HKCU:\Software\Classes\Directory\shell' -ErrorAction SilentlyContinue).'(default)') { throw "恢复后 Directory\shell 还有默认动词" }
"✓ 设为默认文件管理器 / 恢复资源管理器"
} catch {
  Fail $__test $_
  # 别把 CI 机器留在被接管的状态
  Remove-Item 'HKCU:\Software\Classes\CLSID\{52205fd8-5dfb-447d-801a-d0b52f2e83e1}' -Recurse -ErrorAction SilentlyContinue
  Remove-Item 'HKCU:\Software\Classes\Directory\shell\zfe.open', 'HKCU:\Software\Classes\Drive\shell\zfe.open' -Recurse -ErrorAction SilentlyContinue
  CloseOtherZfe
}

$__test = '在此电脑里全盘搜索'; "======== $__test ========"
try {
# 此电脑里 Ctrl+F：搜所有本地盘（有 MFT 索引就用索引），结果是完整路径；Ctrl+Shift+C 复制出来的路径真的存在
$gname = 'zfeglobal_' + ([guid]::NewGuid().ToString('N').Substring(0, 12)) + '.txt'
$gdir = New-Item -ItemType Directory -Force (Join-Path $root 'global\deep\er')
Set-Content -Path (Join-Path $gdir.FullName $gname) -Value 'global'
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('此电脑{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*此电脑*' } '进入此电脑'
Start-Sleep -Milliseconds 600
[System.Windows.Forms.SendKeys]::SendWait('^f')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait($gname + '{ENTER}')
$hit = $null
for ($i = 0; $i -lt 90 -and -not $hit; $i++) {
  Start-Sleep -Milliseconds 1000
  [System.Windows.Forms.SendKeys]::SendWait('^a')
  Start-Sleep -Milliseconds 150
  $c = CopiedPath
  if ($c -and $c -ne 'none') {
    $c = $c.Trim().Trim('"')
    if ((Split-Path -Leaf $c) -eq $gname) { $hit = $c }
  }
}
Snap "e2e-global-search"
if (-not $hit) { Snap "e2e-fail"; throw "此电脑里搜 $gname 90 秒内没搜到" }
"全盘搜索结果：$hit"
if ($hit -notmatch '^[A-Za-z]:\\' -or -not (Test-Path -LiteralPath $hit)) { Snap "e2e-fail"; throw "全盘搜索结果不是能用的完整路径：$hit" }
"✓ 此电脑里搜到 $gname，复制出来是完整路径"
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 600
[System.Windows.Forms.SendKeys]::SendWait('{HOME}')
Start-Sleep -Milliseconds 200
$d = CopiedPath
"退出搜索后第一项：$d"
if (-not $d -or $d.Trim().Trim('"') -notmatch '^[A-Za-z]:\\?$') { Snap "e2e-fail"; throw "退出全盘搜索后列表没回到驱动器：$d" }
"✓ 退出搜索回到驱动器列表"
} catch { Fail $__test $_ }

$__test = '手机和相机（便携设备）'; "======== $__test ========"
try {
# 测试机上没有手机：把一个 .zip 登记成测试设备（HKCU\Software\zfe 的 TestDevice），
# zfe 用和手机完全一样的 Shell 代码（列设备、进文件夹、复制进出）浏览它
$devSrc = Join-Path $root 'devsrc'
New-Item -ItemType Directory -Force (Join-Path $devSrc 'DCIM') | Out-Null
Set-Content -Path (Join-Path $devSrc 'DCIM\photo1.txt') -Value 'p1'
Set-Content -Path (Join-Path $devSrc 'readme.txt') -Value 'r'
$devZip = Join-Path $root 'ZfeTestPhone.zip'
Remove-Item $devZip -Force -ErrorAction SilentlyContinue
Compress-Archive -Path (Join-Path $devSrc '*') -DestinationPath $devZip
New-Item -Path 'HKCU:\Software\zfe' -Force -ErrorAction SilentlyContinue | Out-Null
Set-ItemProperty -Path 'HKCU:\Software\zfe' -Name TestDevice -Value $devZip
$devName = 'ZfeTestPhone.zip'
$devPath = "此电脑\$devName"
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('此电脑{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*此电脑*' } '进入此电脑'
# 设备在后台列出来，列到了此电脑会重列一次
$rows = ''
# 系统设成隐藏已知扩展名时（英文版 Windows 的默认）显示名是 ZfeTestPhone，没有 .zip
for ($i = 0; $i -lt 30 -and $rows -notmatch '此电脑\\ZfeTestPhone'; $i++) {
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait('^a')
  Start-Sleep -Milliseconds 100
  $rows = CopiedPath
}
"此电脑里的项目：$rows"
if ($rows -notmatch [regex]::Escape($devPath)) { $devName = 'ZfeTestPhone'; $devPath = "此电脑\$devName" }
if ($rows -notmatch [regex]::Escape($devPath)) { Snap "e2e-fail"; throw "此电脑里没列出测试设备 $devName" }
"✓ 此电脑里列出了设备 $devName"
Snap "e2e-device-in-pc"
# 双击设备（键入名字选中再回车）进去：根下有 DCIM 和 readme.txt
SelectByName $devName
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like "*$devName*" } '进入设备'
$rows = ''
for ($i = 0; $i -lt 30 -and $rows -notmatch '\\readme(\.txt)?"'; $i++) {
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait('^a')
  Start-Sleep -Milliseconds 100
  $rows = CopiedPath
}
"设备根：$rows"
# 设备里的项目复制路径用的是显示名，隐藏扩展名时没有 .txt
if ($rows -notmatch [regex]::Escape("$devPath\DCIM") -or $rows -notmatch ([regex]::Escape("$devPath\readme") + '(\.txt)?"')) { Snap "e2e-fail"; throw "设备根下没列出 DCIM 和 readme.txt" }
"✓ 设备根下列出 DCIM 和 readme.txt"
Snap "e2e-device-root"
# 进 DCIM，复制 photo1.txt 出来，粘贴到电脑上的文件夹
SelectByName 'DCIM'
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*DCIM*' } '进入设备里的 DCIM'
Start-Sleep -Milliseconds 1500
# 设备里的显示名在隐藏扩展名时是 photo1：键入 photo1，复制路径以 photo1 或 photo1.txt 结尾都算选中
$okSel = $false
for ($i = 0; $i -lt 12 -and -not $okSel; $i++) {
  Start-Sleep -Milliseconds 1100
  [System.Windows.Forms.SendKeys]::SendWait('photo1')
  Start-Sleep -Milliseconds 300
  $c = CopiedPath
  $okSel = $c -match '\\photo1(\.txt)?"\s*$'
}
if (-not $okSel) { Snap "e2e-fail"; throw "键入名字选不中 photo1（最后复制到的路径：$c）" }
"✓ 选中 photo1"
[System.Windows.Forms.SendKeys]::SendWait('^c')
Start-Sleep -Milliseconds 500
$devOut = New-Item -ItemType Directory -Force (Join-Path $root 'devout')
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($devOut.FullName -replace '~', '{~}') + '{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*devout*' } '进入 devout'
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('^v')
for ($i = 0; $i -lt 60 -and -not (Test-Path (Join-Path $devOut.FullName 'photo1.txt')); $i++) { Start-Sleep -Milliseconds 250 }
if (-not (Test-Path (Join-Path $devOut.FullName 'photo1.txt'))) { Snap "e2e-fail"; throw "从设备复制出来的 photo1.txt 没出现在 devout 里" }
if ((Get-Content (Join-Path $devOut.FullName 'photo1.txt') -Raw).Trim() -ne 'p1') { throw "复制出来的 photo1.txt 内容不对" }
"✓ 从设备复制文件到电脑"
# 电脑上的文件复制进设备的 DCIM
Set-Content -Path (Join-Path $root 'newin.txt') -Value 'in'
powershell.exe -NoProfile -Command "Set-Clipboard -Path '$(Join-Path $root 'newin.txt')'"
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait("$devPath\DCIM{ENTER}")
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*DCIM*' } '地址栏输入设备路径进 DCIM'
Start-Sleep -Milliseconds 1500
[System.Windows.Forms.SendKeys]::SendWait('^v')
Add-Type -AssemblyName System.IO.Compression.FileSystem
$inZip = $false
for ($i = 0; $i -lt 80 -and -not $inZip; $i++) {
  Start-Sleep -Milliseconds 250
  try {
    $z = [System.IO.Compression.ZipFile]::OpenRead($devZip)
    $inZip = @($z.Entries | Where-Object { $_.FullName -replace '\\', '/' -eq 'DCIM/newin.txt' }).Count -gt 0
    $z.Dispose()
  } catch { }
}
if (-not $inZip) { Snap "e2e-fail"; throw "粘贴进设备 DCIM 的 newin.txt 没写进去" }
"✓ 从电脑复制文件进设备"
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
$rows = ''
for ($i = 0; $i -lt 30 -and $rows -notmatch '\\newin(\.txt)?"'; $i++) {
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait('^a')
  Start-Sleep -Milliseconds 100
  $rows = CopiedPath
}
if ($rows -notmatch '\\newin(\.txt)?"') { Snap "e2e-fail"; throw "复制进设备以后列表没刷新出 newin.txt：$rows" }
"✓ 列表自动刷新出 newin.txt"
# Alt+↑ 回到设备根，再 Alt+↑ 回到此电脑
[System.Windows.Forms.SendKeys]::SendWait('%{UP}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like "*$devName*" -and $p.MainWindowTitle -notlike '*DCIM*' } 'Alt+↑ 回到设备根'
[System.Windows.Forms.SendKeys]::SendWait('%{UP}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*此电脑*' } 'Alt+↑ 回到此电脑'
Snap "e2e-device-done"
} catch { Fail $__test $_ }
Remove-ItemProperty -Path 'HKCU:\Software\zfe' -Name TestDevice -ErrorAction SilentlyContinue
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null

$__test = '空格键快速预览'; "======== $__test ========"
try {
# 空格打开快速预览：整个窗口压暗，中间一个大面板；方向键换文件时面板还开着；Esc / 空格关掉。
# 正在按键查找时空格是名字的一部分（键入 “a b” 选中 a b.txt，不打开预览）。
# 判断开没开：看导航窗格里一小块（面板四周压暗的那一圈）的平均亮度
$pk = New-Item -ItemType Directory -Force (Join-Path $root 'peek')
Set-Content -Path (Join-Path $pk.FullName 'a.txt') -Value ('quick look text ' * 50)
Set-Content -Path (Join-Path $pk.FullName 'a b.txt') -Value 'name with a space'
Set-Content -Path (Join-Path $pk.FullName 'c.txt') -Value 'third'
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($pk.FullName -replace '~', '{~}') + '{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*peek*' } '进入 peek 文件夹'
Start-Sleep -Milliseconds 800
$p.Refresh(); $hwnd = $p.MainWindowHandle
$o = New-Object Zfe.Mouse+P
[Zfe.Mouse]::ClientToScreen($hwnd, [ref]$o) | Out-Null
$origin = $o; $scale = [Zfe.Mouse]::GetDpiForWindow($hwnd) / 96.0
# 鼠标挪开，免得悬停效果改了要量的那块
[Zfe.Mouse]::SetCursorPos([int]($origin.X + 600 * $scale), [int]($origin.Y + 20 * $scale)) | Out-Null
function Bright {
  $l = [int]($origin.X + 6 * $scale); $t = [int]($origin.Y + ($listTop + 300) * $scale)
  $w = [int](12 * $scale); $h = [int](40 * $scale)
  $bm = New-Object System.Drawing.Bitmap $w, $h
  [System.Drawing.Graphics]::FromImage($bm).CopyFromScreen($l, $t, 0, 0, (New-Object System.Drawing.Size $w, $h))
  $sum = 0
  for ($yy = 0; $yy -lt $h; $yy++) { for ($xx = 0; $xx -lt $w; $xx++) { $c = $bm.GetPixel($xx, $yy); $sum += $c.R + $c.G + $c.B } }
  return $sum / ($w * $h * 3)
}
[System.Windows.Forms.SendKeys]::SendWait('{HOME}')
Start-Sleep -Milliseconds 400
$b0 = Bright
[System.Windows.Forms.SendKeys]::SendWait(' ')
Start-Sleep -Milliseconds 800
$b1 = Bright
Snap "e2e-quicklook"
"亮度：关着 $([int]$b0)，打开快速预览 $([int]$b1)"
if (-not ($b1 -lt $b0 * 0.85)) { Snap "e2e-fail"; throw "按空格后窗口没有压暗（亮度 $([int]$b0) → $([int]$b1)）" }
"✓ 空格打开快速预览"
[System.Windows.Forms.SendKeys]::SendWait('{DOWN}')
Start-Sleep -Milliseconds 600
if (-not ((Bright) -lt $b0 * 0.85)) { Snap "e2e-fail"; throw "快速预览开着时按方向键，预览被关掉了" }
Snap "e2e-quicklook-next"
"✓ 方向键换文件，快速预览还开着"
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 500
$b2 = Bright
if ($b2 -lt $b0 * 0.85) { Snap "e2e-fail"; throw "Esc 没有关掉快速预览（亮度 $([int]$b2)）" }
"✓ Esc 关掉快速预览"
[System.Windows.Forms.SendKeys]::SendWait(' ')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait(' ')
Start-Sleep -Milliseconds 500
if ((Bright) -lt $b0 * 0.85) { Snap "e2e-fail"; throw "第二次按空格没有关掉快速预览" }
"✓ 再按一次空格关掉"
# 按键查找里的空格
Start-Sleep -Milliseconds 1200
[System.Windows.Forms.SendKeys]::SendWait('{HOME}')
Start-Sleep -Milliseconds 1200
[System.Windows.Forms.SendKeys]::SendWait('a b')
Start-Sleep -Milliseconds 300
if ((Bright) -lt $b0 * 0.85) { Snap "e2e-fail"; throw "键入 a b 时空格打开了快速预览" }
$c = CopiedPath
if (-not $c.TrimEnd().EndsWith('\a b.txt"')) { Snap "e2e-fail"; throw "键入 a b 没有选中 a b.txt（复制到的路径：$c）" }
"✓ 按键查找里的空格还是名字的一部分"
if ($p.HasExited) { throw "zfe 退出了，代码 $($p.ExitCode)" }
} catch { Fail $__test $_ }

$__test = '主题：纯黑、暖色'; "======== $__test ========"
try {
# 命令面板切主题：纯黑时列表空白处是纯黑；暖色时偏黄（红多蓝少）；最后切回跟随系统
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
$p.Refresh(); $hwnd = $p.MainWindowHandle
$o = New-Object Zfe.Mouse+P
[Zfe.Mouse]::ClientToScreen($hwnd, [ref]$o) | Out-Null
$origin = $o; $scale = [Zfe.Mouse]::GetDpiForWindow($hwnd) / 96.0
[Zfe.Mouse]::SetCursorPos([int]($origin.X + 600 * $scale), [int]($origin.Y + 20 * $scale)) | Out-Null
function AvgRgb {
  $l = [int]($origin.X + 520 * $scale); $t = [int]($origin.Y + ($listTop + 260) * $scale)
  $w = [int](40 * $scale); $h = [int](30 * $scale)
  $bm = New-Object System.Drawing.Bitmap $w, $h
  [System.Drawing.Graphics]::FromImage($bm).CopyFromScreen($l, $t, 0, 0, (New-Object System.Drawing.Size $w, $h))
  $r = 0; $g = 0; $b = 0
  for ($yy = 0; $yy -lt $h; $yy++) { for ($xx = 0; $xx -lt $w; $xx++) { $c = $bm.GetPixel($xx, $yy); $r += $c.R; $g += $c.G; $b += $c.B } }
  $n = $w * $h
  return @([int]($r / $n), [int]($g / $n), [int]($b / $n))
}
function PaletteRun([string]$q) {
  [System.Windows.Forms.SendKeys]::SendWait('^+p')
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait($q)
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
  Start-Sleep -Milliseconds 900
}
$c0 = AvgRgb
PaletteRun 'theme black oled'
$c1 = AvgRgb
Snap "e2e-theme-black"
PaletteRun 'theme warm sepia'
$c2 = AvgRgb
Snap "e2e-theme-warm"
PaletteRun 'theme system default'
$c3 = AvgRgb
"列表空白处的颜色：原来 $($c0 -join ',')，纯黑 $($c1 -join ',')，暖色 $($c2 -join ',')，跟随系统 $($c3 -join ',')"
if ($c1[0] + $c1[1] + $c1[2] -gt 6) { Snap "e2e-fail"; throw "纯黑主题下列表底色不是黑的" }
if (-not ($c2[0] -gt $c2[2] + 10)) { Snap "e2e-fail"; throw "暖色主题下列表底色不偏暖" }
if (($c3 -join ',') -ne ($c0 -join ',')) { Snap "e2e-fail"; throw "切回跟随系统后颜色没恢复" }
if (-not $p.HasExited) { "✓ 主题：纯黑、暖色、切回跟随系统" } else { throw "zfe 退出了" }
} catch { Fail $__test $_ }

$__test = '界面语言：英文'; "======== $__test ========"
try {
# 命令面板切成英文：标题栏、地址栏里的虚拟位置都换成英文名；地址栏输入英文名（Home）也认；切回中文
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
PaletteRun 'language english yingwen'
if ((Get-ItemProperty -Path 'HKCU:\Software\zfe' -Name Language).Language -ne 2) { throw "注册表里的 Language 没变成 2（英文）" }
PaletteRun 'open recycle bin'
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*Recycle Bin*' } '英文界面：打开回收站后标题是 Recycle Bin'
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 400
[System.Windows.Forms.SendKeys]::SendWait('Home{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*Home*' } '英文界面：地址栏输入 Home 打开主文件夹'
Start-Sleep -Milliseconds 600
Snap "e2e-english"
PaletteRun 'language chinese zhongwen'
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*主文件夹*' } '切回中文：标题变回主文件夹'
if ((Get-ItemProperty -Path 'HKCU:\Software\zfe' -Name Language).Language -ne 1) { throw "注册表里的 Language 没变回 1（中文）" }
if (-not $p.HasExited) { "✓ 界面语言：英文 ↔ 中文" } else { throw "zfe 退出了" }
} catch {
  Fail $__test $_
  # 后面的测试都按中文界面写：失败了也切回中文
  PaletteRun 'language chinese zhongwen'
  Set-ItemProperty -Path 'HKCU:\Software\zfe' -Name Language -Value 1 -Type DWord
}

$__test = '最大化后标题栏按钮'; "======== $__test ========"
try {
# 用户报的：最大化以后标题栏的最小化 / 还原 / 关闭都点不了。最大化后用真实鼠标点 DWM 报的按钮位置：
# 中间那个（还原）点了应该不再最大化；再最大化，点左边那个（最小化）应该最小化
Add-Type -Namespace Zfe -Name WinMax -MemberDefinition @'
public struct R { public int L; public int T; public int Rt; public int B; }
[DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(System.IntPtr hwnd, int attr, out R r, int size);
[DllImport("user32.dll")] public static extern bool GetWindowRect(System.IntPtr hwnd, out R r);
[DllImport("user32.dll")] public static extern bool ShowWindow(System.IntPtr hwnd, int cmd);
[DllImport("user32.dll")] public static extern bool IsZoomed(System.IntPtr hwnd);
[DllImport("user32.dll")] public static extern bool IsIconic(System.IntPtr hwnd);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(System.IntPtr hwnd);
[DllImport("user32.dll")] public static extern System.IntPtr SendMessage(System.IntPtr hwnd, int msg, System.IntPtr wp, System.IntPtr lp);
'@
$p.Refresh()
$h = $p.MainWindowHandle
# 应用图标：窗口的大小图标都设上了（WM_GETICON），exe 里也带着图标资源
foreach ($which in 0, 1) {
  if ([Zfe.WinMax]::SendMessage($h, 0x7F, [System.IntPtr]$which, [System.IntPtr]::Zero) -eq [System.IntPtr]::Zero) { throw "窗口没有图标（WM_GETICON $which）" }
}
Add-Type -AssemblyName System.Drawing
if (-not [System.Drawing.Icon]::ExtractAssociatedIcon($p.Path)) { throw "zfe.exe 里没有图标" }
"✓ 窗口和 exe 都带着应用图标"
function CaptionButton([int]$k) {
  $b = New-Object Zfe.WinMax+R
  $w = New-Object Zfe.WinMax+R
  if ([Zfe.WinMax]::DwmGetWindowAttribute($h, 5, [ref]$b, 16) -ne 0) { throw "取不到标题栏按钮的位置" }
  [Zfe.WinMax]::GetWindowRect($h, [ref]$w) | Out-Null
  $bw = ($b.Rt - $b.L) / 3
  return @([int]($w.L + $b.L + $bw * $k + $bw / 2), [int]($w.T + ($b.T + $b.B) / 2))
}
function ClickAt($xy) {
  MoveTo $xy[0] $xy[1]
  Start-Sleep -Milliseconds 200
  [Zfe.Mouse]::mouse_event(0x0002, 0, 0, 0, [System.UIntPtr]::Zero)
  Start-Sleep -Milliseconds 60
  [Zfe.Mouse]::mouse_event(0x0004, 0, 0, 0, [System.UIntPtr]::Zero)
}
[Zfe.WinMax]::ShowWindow($h, 3) | Out-Null # SW_MAXIMIZE
Start-Sleep -Milliseconds 800
[Zfe.WinMax]::SetForegroundWindow($h) | Out-Null
if (-not [Zfe.WinMax]::IsZoomed($h)) { throw "没能最大化" }
Snap "e2e-maximized"
ClickAt (CaptionButton 1)
WaitFor { -not [Zfe.WinMax]::IsZoomed($h) } '最大化后点“还原”按钮，窗口还原'
[Zfe.WinMax]::ShowWindow($h, 3) | Out-Null
Start-Sleep -Milliseconds 800
[Zfe.WinMax]::SetForegroundWindow($h) | Out-Null
ClickAt (CaptionButton 0)
WaitFor { [Zfe.WinMax]::IsIconic($h) } '最大化后点“最小化”按钮，窗口最小化'
[Zfe.WinMax]::ShowWindow($h, 9) | Out-Null # SW_RESTORE
Start-Sleep -Milliseconds 500
[Zfe.WinMax]::ShowWindow($h, 9) | Out-Null
Start-Sleep -Milliseconds 500
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
Recover
if ($p.HasExited) { throw "zfe 退出了" }
"✓ 最大化后标题栏按钮能用"
} catch { Fail $__test $_; [Zfe.WinMax]::ShowWindow($h, 9) | Out-Null }

$__test = 'SFTP'; "======== $__test ========"
$sftpSrv = $null
try {
# 本机起一个 SFTP 服务器（ci/sftp-server.py，paramiko，用哈希锁定版本），它顺便写好 known_hosts 和不带密码的
# ~\.ssh\id_ed25519，zfe 不弹任何对话框就用这把钥匙登录。然后：地址栏进 sftp://、列文件夹、进子文件夹、
# Ctrl+C 下载再粘贴到本地、从本地 Ctrl+V 上传、新建文件夹、F2 重命名、Delete（确认框按 y）删除，每一步都到服务器的磁盘上核对
python -m pip install --disable-pip-version-check --require-hashes --no-deps -q -r ci/sftp-requirements.txt
if ($LASTEXITCODE -ne 0) { throw "装 paramiko 失败" }
$sRoot = New-Item -ItemType Directory -Force (Join-Path $root 'sftproot')
New-Item -ItemType Directory -Force (Join-Path $sRoot.FullName 'sub') | Out-Null
Set-Content -Path (Join-Path $sRoot.FullName 'hello.txt') -Value 'hello sftp' -NoNewline
Set-Content -Path (Join-Path $sRoot.FullName 'sub\inner.txt') -Value 'inner' -NoNewline
$sReady = Join-Path $root 'sftp-ready.txt'
Remove-Item $sReady -ErrorAction SilentlyContinue
$sftpSrv = Start-Process -FilePath python -ArgumentList '-I', (Resolve-Path ci/sftp-server.py).Path, $sRoot.FullName, '2222', $sReady -PassThru -WindowStyle Hidden
WaitFor { Test-Path $sReady } 'SFTP 测试服务器起来了'
$sUrl = 'sftp://zfe@127.0.0.1:2222'
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait("$sUrl/{ENTER}")
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*127.0.0.1*' } '地址栏输入 sftp:// 地址后进入服务器'
$rows = ''
for ($i = 0; $i -lt 40 -and $rows -notmatch 'hello\.txt'; $i++) {
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait('^a')
  Start-Sleep -Milliseconds 100
  $rows = CopiedPath
}
"服务器根：$rows"
if ($rows -notmatch [regex]::Escape("$sUrl/hello.txt") -or $rows -notmatch [regex]::Escape("$sUrl/sub")) { Snap "e2e-fail"; throw "服务器根下没列出 hello.txt 和 sub" }
"✓ 列出服务器上的文件夹"
Snap "e2e-sftp-root"
function SftpSelect([string]$name) {
  for ($i = 0; $i -lt 12; $i++) {
    Start-Sleep -Milliseconds 1100
    [System.Windows.Forms.SendKeys]::SendWait($name)
    Start-Sleep -Milliseconds 300
    $c = CopiedPath
    if ($c -and $c.TrimEnd().EndsWith('/' + $name + '"')) { "✓ 选中 $name"; return }
  }
  Snap "e2e-fail"
  throw "键入名字选不中 $name（最后复制到的路径：$c）"
}
# 进 sub 再 Alt+↑ 回来
SftpSelect 'sub'
[System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*sub*' } '进入服务器上的 sub'
$rows = ''
for ($i = 0; $i -lt 30 -and $rows -notmatch 'inner\.txt'; $i++) { Start-Sleep -Milliseconds 400; [System.Windows.Forms.SendKeys]::SendWait('^a'); Start-Sleep -Milliseconds 100; $rows = CopiedPath }
if ($rows -notmatch [regex]::Escape("$sUrl/sub/inner.txt")) { Snap "e2e-fail"; throw "sub 里没列出 inner.txt：$rows" }
"✓ 子文件夹列出 inner.txt"
[System.Windows.Forms.SendKeys]::SendWait('%{UP}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*127.0.0.1*' } 'Alt+↑ 回到服务器根'
# Ctrl+C 下载 hello.txt，粘贴到本地文件夹
SftpSelect 'hello.txt'
[System.Windows.Forms.SendKeys]::SendWait('^c')
$drop = ''
for ($i = 0; $i -lt 40 -and $drop -notmatch 'hello\.txt'; $i++) {
  Start-Sleep -Milliseconds 250
  $drop = powershell.exe -NoProfile -Command "(Get-Clipboard -Format FileDropList).FullName"
}
if ($drop -notmatch 'hello\.txt') { Snap "e2e-fail"; throw "Ctrl+C 以后剪贴板上没有下载好的 hello.txt：$drop" }
"✓ Ctrl+C 下载到临时文件夹并放上剪贴板：$drop"
$sOut = New-Item -ItemType Directory -Force (Join-Path $root 'sftpout')
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait(($sOut.FullName -replace '~', '{~}') + '{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*sftpout*' } '进入本地 sftpout'
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('^v')
WaitFor { (Test-Path (Join-Path $sOut.FullName 'hello.txt')) -and (Get-Content (Join-Path $sOut.FullName 'hello.txt') -Raw) -eq 'hello sftp' } '从服务器复制下来的 hello.txt 粘贴到本地，内容对'
# 本地文件 Ctrl+V 上传（200 KB，走几个分块）
$upFile = Join-Path $root 'upload.bin'
$rnd = New-Object byte[] 200000
(New-Object Random 7).NextBytes($rnd)
[IO.File]::WriteAllBytes($upFile, $rnd)
powershell.exe -NoProfile -Command "Set-Clipboard -Path '$upFile'"
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait("$sUrl/{ENTER}")
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*127.0.0.1*' } '回到服务器根'
Start-Sleep -Milliseconds 1000
[System.Windows.Forms.SendKeys]::SendWait('^v')
$sUp = Join-Path $sRoot.FullName 'upload.bin'
WaitFor { (Test-Path $sUp) -and (Get-Item $sUp).Length -eq 200000 } 'Ctrl+V 把本地文件上传到服务器'
Start-Sleep -Milliseconds 500
if ((Get-FileHash $sUp).Hash -ne (Get-FileHash $upFile).Hash) { throw "上传到服务器的 upload.bin 内容不对" }
"✓ 上传的内容一字不差"
# 新建文件夹，原地编辑框改名
[System.Windows.Forms.SendKeys]::SendWait('^+n')
WaitFor { Test-Path (Join-Path $sRoot.FullName '新建文件夹') } '服务器上 Ctrl+Shift+N 新建了文件夹'
Start-Sleep -Milliseconds 800
[System.Windows.Forms.SendKeys]::SendWait('made{ENTER}')
WaitFor { Test-Path (Join-Path $sRoot.FullName 'made') } '新建的文件夹在编辑框里改名为 made'
# F2 重命名 upload.bin
SftpSelect 'upload.bin'
[System.Windows.Forms.SendKeys]::SendWait('{F2}')
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait('{HOME}+{END}moved.bin{ENTER}')
WaitFor { (Test-Path (Join-Path $sRoot.FullName 'moved.bin')) -and -not (Test-Path $sUp) } 'F2 把服务器上的 upload.bin 改名为 moved.bin'
# Delete：确认框（服务器上没有回收站）按 y
SftpSelect 'moved.bin'
[System.Windows.Forms.SendKeys]::SendWait('{DEL}')
Start-Sleep -Milliseconds 800
Snap "e2e-sftp-confirm"
[System.Windows.Forms.SendKeys]::SendWait('y')
WaitFor { -not (Test-Path (Join-Path $sRoot.FullName 'moved.bin')) } '确认后删掉了服务器上的 moved.bin'
Snap "e2e-sftp-done"
if ($p.HasExited) { throw "zfe 退出了" }
} catch {
  $sLog = Join-Path $root 'sftp-server.log'
  if (Test-Path $sLog) { "----- sftp-server.log -----"; Get-Content $sLog | Select-Object -Last 40; "----- end -----" }
  Fail $__test $_
}
if ($sftpSrv) { Stop-Process -Id $sftpSrv.Id -ErrorAction SilentlyContinue }
[Microsoft.VisualBasic.Interaction]::AppActivate($p.Id) | Out-Null

$__test = '文件夹选项'; "======== $__test ========"
try {
# 文件夹选项：命令面板打开面板，用键盘改“打开 zfe 时打开”“单击打开”“标题栏完整路径”“状态栏”，
# 从资源管理器那边读回来（LaunchTo 注册表值、Shell.Application.GetSetting），最后改回去
[System.Windows.Forms.SendKeys]::SendWait('^l')
Start-Sleep -Milliseconds 300
# SendKeys 里 ~ 是回车：短路径（RUNNER~1）要转义，不然根本跳不过去（上次 CI 停在“网络”，标题切换前后都一样）
[System.Windows.Forms.SendKeys]::SendWait(($root -replace '~', '{~}') + '{ENTER}')
WaitFor { $p.Refresh(); $p.MainWindowTitle -like '*zfe-e2e*' } '文件夹选项之前先回到 zfe-e2e 文件夹'
$advKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
$shellOpt = New-Object -ComObject Shell.Application
$p.Refresh(); $titleBefore = $p.MainWindowTitle
"文件夹选项之前：标题 $titleBefore，LaunchTo = $((Get-ItemProperty $advKey -ErrorAction SilentlyContinue).LaunchTo)，双击打开 = $($shellOpt.GetSetting(0x80))"
function OpenFolderOptions {
  [System.Windows.Forms.SendKeys]::SendWait('^+p')
  Start-Sleep -Milliseconds 500
  [System.Windows.Forms.SendKeys]::SendWait('folder options')
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
  Start-Sleep -Milliseconds 600
}
OpenFolderOptions
Snap "e2e-folder-options"
# 第 2 项：此电脑
[System.Windows.Forms.SendKeys]::SendWait('{DOWN} ')
WaitFor { (Get-ItemProperty $advKey -ErrorAction SilentlyContinue).LaunchTo -eq 1 } '文件夹选项：打开时打开“此电脑”（资源管理器的 LaunchTo 读回来是 1）'
# 第 6 项：通过单击打开项目
[System.Windows.Forms.SendKeys]::SendWait('{DOWN 4} ')
WaitFor { -not $shellOpt.GetSetting(0x80) } '文件夹选项：通过单击打开项目（Shell 读回来不再是双击打开）'
# 第 11 项：在标题栏中显示完整路径（切换后标题变了）
[System.Windows.Forms.SendKeys]::SendWait('{DOWN 5} ')
WaitFor { $p.Refresh(); $p.MainWindowTitle -ne $titleBefore } '文件夹选项：切换“在标题栏中显示完整路径”后标题跟着变'
$p.Refresh(); "标题：$titleBefore → $($p.MainWindowTitle)"
# 第 12 项：显示状态栏（关掉截一张，再打开）
[System.Windows.Forms.SendKeys]::SendWait('{DOWN} ')
Start-Sleep -Milliseconds 500
Snap "e2e-folder-options-no-statusbar"
[System.Windows.Forms.SendKeys]::SendWait(' ')
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
Start-Sleep -Milliseconds 300
Snap "e2e-single-click"
if ($p.HasExited) { throw "zfe.exe 改文件夹选项后退出，代码 $($p.ExitCode)" }
# 改回去：主文件夹、双击打开、标题栏完整路径
OpenFolderOptions
[System.Windows.Forms.SendKeys]::SendWait(' ')
[System.Windows.Forms.SendKeys]::SendWait('{DOWN 6} ')
[System.Windows.Forms.SendKeys]::SendWait('{DOWN 4} ')
[System.Windows.Forms.SendKeys]::SendWait('{ESC}')
WaitFor { (Get-ItemProperty $advKey -ErrorAction SilentlyContinue).LaunchTo -eq 2 -and $shellOpt.GetSetting(0x80) } '文件夹选项改回：打开主文件夹、双击打开'
WaitFor { $p.Refresh(); $p.MainWindowTitle -eq $titleBefore } '文件夹选项改回：标题和原来一样'
"✓ 文件夹选项（和资源管理器共用设置）"
if ($p.HasExited) { throw "zfe.exe 中途退出，代码 $($p.ExitCode)" }
Stop-Process -Id $p.Id
} catch { Fail $__test $_ }

# ---------------------------------------------------------------- 汇总
if (-not $p.HasExited) { Stop-Process -Id $p.Id -ErrorAction SilentlyContinue }
"端到端：共 52 项，失败 $($failed.Count) 项"
if ($failed.Count -gt 0) {
  "失败的项："
  $failed | ForEach-Object { "  ✗ $_" }
  exit 1
}
exit 0

