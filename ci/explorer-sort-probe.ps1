# 核实真正的资源管理器怎么排：文件夹和文件混不混、降序时文件夹在哪。
# 打开一个资源管理器窗口，用 Shell 的 ShellFolderView.SortColumns 依次设成各列的升序 / 降序，
# 再用 UI 自动化按显示顺序读出列表里的项目名，打到日志里（zfe 的排序规则照这个对齐）。
# 只打印，不判定成败。

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
# 不放 TEMP：Runner 上的 TEMP 是 8.3 短路径（RUNNER~1），和 Shell 报的长路径对不上
$dir = Join-Path $env:USERPROFILE 'zfe-sort-probe'
Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $dir | Out-Null
# 两个文件夹、三个文件：修改日期、大小、类型各不相同，文件夹的日期夹在文件中间
$items = @(
  @{ n = 'Bdir'; dir = $true; t = '2021-01-01' },
  @{ n = 'Adir'; dir = $true; t = '2023-06-01' },
  @{ n = 'c.txt'; size = 10; t = '2020-01-01' },
  @{ n = 'b.log'; size = 5000; t = '2022-01-01' },
  @{ n = 'a.txt'; size = 300; t = '2024-01-01' }
)
foreach ($it in $items) {
  $path = Join-Path $dir $it.n
  if ($it.dir) { New-Item -ItemType Directory $path | Out-Null } else { Set-Content -Path $path -Value ('x' * $it.size) -NoNewline }
  (Get-Item $path).LastWriteTime = [datetime]$it.t
}

$shell = New-Object -ComObject Shell.Application
Start-Process explorer.exe $dir
$win = $null
for ($i = 0; $i -lt 100 -and -not $win; $i++) {
  Start-Sleep -Milliseconds 200
  # 按文件夹名认（路径写法可能不同：长短路径、大小写）
  $win = @($shell.Windows() | Where-Object { try { $_.Document.Folder.Self.Name -eq 'zfe-sort-probe' } catch { $false } })[0]
}
if (-not $win) {
  "没找到资源管理器窗口，跳过。现有的 Shell 窗口："
  foreach ($w in $shell.Windows()) { try { "  $($w.FullName) | $($w.LocationName) | $($w.Document.Folder.Self.Path)" } catch { "  （读不出）" } }
  exit 0
}
$view = $win.Document
try { $view.CurrentViewMode = 4 } catch { "切换详细信息视图失败：$($_.Exception.Message)" } # FVM_DETAILS
try { $view.GroupBy = 'System.Null' } catch { "取消分组失败：$($_.Exception.Message)" }

function ReadOrder {
  $root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$win.HWND)
  $cond = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ControlTypeProperty), ([System.Windows.Automation.ControlType]::ListItem)
  $names = foreach ($e in $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) { $e.Current.Name }
  # 导航窗格里也有列表项：只留我们建的那五个名字
  ($names | Where-Object { $_ -in @('Bdir', 'Adir', 'c.txt', 'b.log', 'a.txt', 'c', 'b', 'a') }) -join ', '
}

foreach ($col in 'System.ItemNameDisplay', 'System.DateModified', 'System.Size', 'System.ItemTypeText') {
  foreach ($sign in '', '-') {
    $spec = "prop:$sign$col;"
    try { $view.SortColumns = $spec } catch { "$spec 设不上：$($_.Exception.Message)"; continue }
    Start-Sleep -Milliseconds 800
    "资源管理器 $spec → $(ReadOrder)（读回 SortColumns = $($view.SortColumns)）"
  }
}
$win.Quit()
Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
