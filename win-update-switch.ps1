<#
    Windows 更新一键开关 v2.1
    ============================================================
    完全对应组策略 gpedit.msc 三步操作，直接读写官方策略注册表：
    不删系统文件、不改 TrustedInstaller 权限、不用第三方工具，
    避免“删坏了恢复不了”，支持一键禁用/恢复与弹框确认重启。

    对应关系：
    ① 计算机配置 > 管理模板 > Windows 组件 > Windows 更新 > 管理最终用户体验
       “删除使用所有 Windows 更新功能的访问权限” = 已启用
       HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate
            SetDisableUXWUAccess = 1
    ② Windows 更新 > 旧策略
       “不要在‘关闭 Windows’对话框中显示‘安装更新并关机’” = 已启用
       ...\WindowsUpdate\AU\NoAUShutdownOption = 1
    ③ 同上级菜单
       “允许自动更新立即安装” = 已禁用
       ...\WindowsUpdate\AU\AutoInstallMinorUpdates = 0

    恢复 = 优先按禁用前备份精确恢复策略值、服务和计划任务；无备份时仅清除本工具策略值。
    家庭版没有 gpedit.msc 也能正常使用。
    ============================================================
    用法：双击同目录下的 Windows-Update-Switch.bat 即可（自动申请管理员权限）。
          命令行参数：-Disable  -DisablePro  -Restore  -Status  -NoRestartPrompt
#>

[CmdletBinding()]
param(
    [switch]$Disable,
    [switch]$DisablePro,
    [switch]$Restore,
    [switch]$Status,
    [switch]$NoRestartPrompt
)

$ErrorActionPreference = 'Continue'

$WU       = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
$WUAU     = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
$WAAS     = 'HKLM:\SYSTEM\CurrentControlSet\Services\WaaSMedicSvc'
$TASKPATH = '\Microsoft\Windows\UpdateOrchestrator\*'

# ---------------- 基础工具函数 ----------------

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p  = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Set-RegDword {
    param([string]$Path, [string]$Name, [int]$Value)
    try {
        if (-not (Test-Path $Path)) {
            New-Item -Path $Path -Force -ErrorAction Stop | Out-Null
        }
        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType DWord -Force -ErrorAction Stop | Out-Null
        return $true
    }
    catch {
        Write-Host "    [提示] 写入 $Path\$Name 失败：$($_.Exception.Message)" -ForegroundColor DarkYellow
        return $false
    }
}

function Get-RegDword {
    param([string]$Path, [string]$Name)
    try {
        if (-not (Test-Path $Path)) { return $null }
        $item = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $item) { return $null }
        return $item.$Name
    }
    catch {
        return $null
    }
}

function Remove-RegValue {
    param([string]$Path, [string]$Name)
    try {
        if (-not (Test-Path $Path)) { return $true }
        $exists = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
        if ($null -ne $exists) {
            Remove-ItemProperty -Path $Path -Name $Name -Force -ErrorAction Stop
        }
        return $true
    }
    catch {
        Write-Host "    [提示] 删除 $Path\$Name 失败：$($_.Exception.Message)" -ForegroundColor DarkYellow
        return $false
    }
}

function Remove-EmptyKey {
    param([string]$Path)
    try {
        if (-not (Test-Path $Path)) { return }
        $key = Get-Item -Path $Path -ErrorAction Stop
        if ($key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0) {
            Remove-Item -Path $Path -Force -ErrorAction Stop
        }
    }
    catch {
        # 忽略空键清理失败
    }
}

function Format-State {
    param($Value, $BlockedValue, [string]$BlockedText, [string]$NormalText)
    if ($null -eq $Value) { return "未配置（$NormalText）" }
    if ($Value -eq $BlockedValue) { return "已设置（$BlockedText）" }
    return "自定义值 = $Value"
}

function Format-StartValue {
    param($Value)
    switch ($Value) {
        2 { return 'Automatic (2)' }
        3 { return 'Manual (3)' }
        4 { return 'Disabled (4)' }
        $null { return '未知/不可读' }
        default { return "值 = $Value" }
    }
}

function Prompt-Restart {
    param([string]$ActionLabel = '操作已完成')

    if ($NoRestartPrompt) { return }

    $title   = 'Windows 更新一键开关 - 重启确认'
    $message = "$ActionLabel。`n`n重启计算机后设置将完全生效。是否立即重启？`n`n（点击[否]可稍后手动重启）"

    $wantRestart = $false
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $owner = New-Object System.Windows.Forms.Form
        $owner.TopMost = $true
        $owner.ShowInTaskbar = $false
        $owner.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $owner.WindowState = [System.Windows.Forms.FormWindowState]::Minimized
        $owner.Show()
        $owner.Activate()

        $result = [System.Windows.Forms.MessageBox]::Show(
            $owner,
            $message,
            $title,
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2
        )
        $owner.Dispose()
        $wantRestart = ($result -eq [System.Windows.Forms.DialogResult]::Yes)
    }
    catch {
        # 极少数精简环境无 WinForms 时回退为命令行确认
        Write-Host ''
        $ans = Read-Host '  是否立即重启计算机？输入 Y 确认，其他键取消'
        $wantRestart = ($ans -match '^[Yy]$')
    }

    if ($wantRestart) {
        Write-Host ''
        Write-Host '  正在安排重启（5 秒后执行；如需紧急取消可运行 shutdown /a）...' -ForegroundColor Yellow
        & shutdown.exe /r /t 5 /c '正在重启以应用 Windows 更新策略设置...' | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Start-Sleep -Seconds 2
            exit 0
        }
        else {
            Write-Host '  [警告] 自动重启命令失败，请手动重启计算机。' -ForegroundColor Red
        }
    }
    else {
        Write-Host ''
        Write-Host '  已取消立即重启，请记得在方便时手动重启以完全生效。' -ForegroundColor Gray
    }
}


# ---------------- 原始状态备份（用于精确恢复） ----------------
$StateDir  = Join-Path $env:ProgramData 'WindowsUpdateSwitch'
$StateFile = Join-Path $StateDir 'original-state.json'

function Save-OriginalState {
    if (Test-Path -LiteralPath $StateFile) { return $true }
    try {
        New-Item -ItemType Directory -Path $StateDir -Force -ErrorAction Stop | Out-Null
        $regItems = @(
            @{ Path = $WU;   Name = 'SetDisableUXWUAccess' },
            @{ Path = $WUAU; Name = 'NoAUShutdownOption' },
            @{ Path = $WUAU; Name = 'AutoInstallMinorUpdates' },
            @{ Path = $WUAU; Name = 'NoAutoUpdate' },
            @{ Path = $WAAS; Name = 'Start' }
        )
        $registry = @()
        foreach ($entry in $regItems) {
            $base = $null
            try {
                $sub = $entry.Path -replace '^HKLM:\\',''
                $base = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($sub, $false)
                $exists = ($null -ne $base -and $base.GetValueNames() -contains $entry.Name)
                $kind = $null; $value = $null
                if ($exists) {
                    $kind = [string]$base.GetValueKind($entry.Name)
                    $value = $base.GetValue($entry.Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                }
                $registry += [pscustomobject]@{ Path=$entry.Path; Name=$entry.Name; Exists=$exists; Kind=$kind; Value=$value }
            }
            finally { if ($null -ne $base) { $base.Dispose() } }
        }
        $services = @()
        foreach ($name in @('wuauserv','UsoSvc')) {
            $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
            if ($null -ne $svc) {
                $services += [pscustomobject]@{ Name=$name; StartType=[string]$svc.StartType; Status=[string]$svc.Status }
            }
        }
        $tasks = @()
        try {
            foreach ($task in @(Get-ScheduledTask -TaskPath $TASKPATH -ErrorAction Stop)) {
                $tasks += [pscustomobject]@{ TaskPath=$task.TaskPath; TaskName=$task.TaskName; Enabled=[bool]$task.Settings.Enabled }
            }
        } catch {
            Write-Host "    [提示] 无法读取计划任务状态；本次不会更改无法备份的任务：$($_.Exception.Message)" -ForegroundColor DarkYellow
        }
        $state = [pscustomobject]@{ Version=1; Created=(Get-Date).ToString('o'); Registry=$registry; Services=$services; Tasks=$tasks }
        $json = $state | ConvertTo-Json -Depth 8
        $tmp = $StateFile + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        try {
            [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($true)))
            if (Test-Path -LiteralPath $StateFile) { [System.IO.File]::Replace($tmp, $StateFile, $null) }
            else { [System.IO.File]::Move($tmp, $StateFile) }
        } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
        return $true
    }
    catch {
        Write-Host "    [错误] 无法保存原始配置，已中止修改以避免无法恢复：$($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}

function Restore-OriginalState {
    if (-not (Test-Path -LiteralPath $StateFile)) {
        Write-Host '    [警告] 没有找到本工具的原始状态备份。仅清除本工具的策略值，不擅自修改服务和计划任务。' -ForegroundColor Yellow
        $ok = $true
        if (-not (Remove-RegValue $WU 'SetDisableUXWUAccess')) { $ok=$false }
        foreach ($name in @('NoAUShutdownOption','AutoInstallMinorUpdates','NoAutoUpdate')) {
            if (-not (Remove-RegValue $WUAU $name)) { $ok=$false }
        }
        Remove-EmptyKey $WUAU; Remove-EmptyKey $WU
        return $ok
    }
    try {
        $state = Get-Content -LiteralPath $StateFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($state.Version -ne 1) { throw '不支持的状态备份版本。' }
        $ok = $true
        foreach ($item in @($state.Registry)) {
            try {
                if ($item.Exists) {
                    if (-not (Test-Path -LiteralPath $item.Path)) { New-Item -Path $item.Path -Force -ErrorAction Stop | Out-Null }
                    New-ItemProperty -LiteralPath $item.Path -Name $item.Name -Value $item.Value -PropertyType $item.Kind -Force -ErrorAction Stop | Out-Null
                } else {
                    if (-not (Remove-RegValue $item.Path $item.Name)) { $ok=$false }
                }
            } catch { Write-Host "    [提示] 恢复注册表 $($item.Path)\$($item.Name) 失败：$($_.Exception.Message)" -ForegroundColor DarkYellow; $ok=$false }
        }
        foreach ($item in @($state.Services)) {
            try {
                $start = switch ($item.StartType) { 'Automatic' {'Automatic'} 'Manual' {'Manual'} 'Disabled' {'Disabled'} default {$null} }
                if ($null -ne $start) { Set-Service -Name $item.Name -StartupType $start -ErrorAction Stop }
                if ($item.Status -eq 'Running') { Start-Service -Name $item.Name -ErrorAction Stop }
                elseif ($item.Status -eq 'Stopped') { Stop-Service -Name $item.Name -Force -ErrorAction Stop }
            } catch { Write-Host "    [提示] 恢复服务 $($item.Name) 失败：$($_.Exception.Message)" -ForegroundColor DarkYellow; $ok=$false }
        }
        foreach ($item in @($state.Tasks)) {
            try {
                $task = Get-ScheduledTask -TaskName $item.TaskName -TaskPath $item.TaskPath -ErrorAction Stop
                if ($item.Enabled) { Enable-ScheduledTask -InputObject $task -ErrorAction Stop | Out-Null }
                else { Disable-ScheduledTask -InputObject $task -ErrorAction Stop | Out-Null }
            } catch { Write-Host "    [提示] 恢复计划任务 $($item.TaskPath)$($item.TaskName) 失败：$($_.Exception.Message)" -ForegroundColor DarkYellow; $ok=$false }
        }
        if ($ok) {
            Remove-Item -LiteralPath $StateFile -Force -ErrorAction Stop
            Remove-EmptyKey $WUAU; Remove-EmptyKey $WU
            Write-Host '    已按操作前备份恢复注册表、服务和计划任务状态。' -ForegroundColor Green
        } else {
            Write-Host '    [警告] 部分项目恢复失败，备份文件已保留；修复权限后可再次执行恢复。' -ForegroundColor Yellow
        }
        return $ok
    }
    catch {
        Write-Host "    [错误] 读取或恢复状态备份失败：$($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}

# ---------------- 核心动作 ----------------

function Invoke-DisableCore {
    if (-not (Save-OriginalState)) { return $false }
    $ok = $true
    Write-Host ''
    Write-Host '  [1/3] 限制“所有 Windows 更新功能”的访问入口 ...' -ForegroundColor Gray
    if (-not (Set-RegDword $WU   'SetDisableUXWUAccess'    1)) { $ok = $false }

    Write-Host '  [2/3] 隐藏“安装更新并关机”选项 ...' -ForegroundColor Gray
    if (-not (Set-RegDword $WUAU 'NoAUShutdownOption'      1)) { $ok = $false }

    Write-Host '  [3/3] 设置自动更新立即安装策略 ...' -ForegroundColor Gray
    Write-Host '    注意：此模式主要限制更新入口和部分安装选项，不保证停止后台自动更新。' -ForegroundColor Yellow
    if (-not (Set-RegDword $WUAU 'AutoInstallMinorUpdates' 0)) { $ok = $false }

    # 仅在服务未禁用时尝试重启，让策略尽快重新加载
    $wuSvc = Get-Service -Name 'wuauserv' -ErrorAction SilentlyContinue
    if ($null -ne $wuSvc -and $wuSvc.StartType -ne 'Disabled') {
        Restart-Service -Name 'wuauserv' -Force -ErrorAction SilentlyContinue
    }

    return $ok
}

function Invoke-DisablePro {
    $ok = Invoke-DisableCore
    if (-not $ok) { return $false }

    Write-Host '  [加强 1/3] 关闭自动更新策略 (NoAutoUpdate = 1) ...' -ForegroundColor Gray
    if (-not (Set-RegDword $WUAU 'NoAutoUpdate' 1)) { $ok = $false }

    Write-Host '  [加强 2/3] 停用 Windows 更新相关服务 ...' -ForegroundColor Gray
    foreach ($svc in @('wuauserv', 'UsoSvc')) {
        try {
            Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue
            Set-Service  -Name $svc -StartupType Disabled -ErrorAction Stop
        }
        catch {
            Write-Host "    [提示] 服务 $svc 设置为禁用失败：$($_.Exception.Message)" -ForegroundColor DarkYellow
            $ok = $false
        }
    }

    # WaaSMedicSvc 受系统保护，普通管理员可能无权修改，失败时友好提示不强改权限
    if (-not (Set-RegDword $WAAS 'Start' 4)) {
        Write-Host '    [说明] WaaSMedicSvc 受系统保护或无法修改，已跳过此项。' -ForegroundColor DarkGray
        $ok = $false
    }

    Write-Host '  [加强 3/3] 禁用 UpdateOrchestrator 计划任务 ...' -ForegroundColor Gray
    $tasks = @()
    try { $tasks = @(Get-ScheduledTask -TaskPath $TASKPATH -ErrorAction Stop) }
    catch { Write-Host "    [提示] 无法枚举 UpdateOrchestrator 任务：$($_.Exception.Message)" -ForegroundColor DarkYellow; $ok = $false }
    $disabledCount = 0
    foreach ($t in $tasks) {
        try {
            Disable-ScheduledTask -InputObject $t -ErrorAction Stop | Out-Null
            $disabledCount++
        }
        catch {
            Write-Host "    [提示] 禁用任务 $($t.TaskPath)$($t.TaskName) 失败：$($_.Exception.Message)" -ForegroundColor DarkYellow
            $ok = $false
        }
    }
    Write-Host "    已处理任务：$disabledCount / $($tasks.Count)" -ForegroundColor DarkGray

    return $ok
}

function Invoke-Restore {
    Write-Host ''
    Write-Host '  正在恢复操作前的 Windows 更新配置 ...' -ForegroundColor Gray
    return (Restore-OriginalState)
}

function Show-Status {
    $v1 = Get-RegDword $WU   'SetDisableUXWUAccess'
    $v2 = Get-RegDword $WUAU 'NoAUShutdownOption'
    $v3 = Get-RegDword $WUAU 'AutoInstallMinorUpdates'
    $v4 = Get-RegDword $WUAU 'NoAutoUpdate'
    $wStart = Get-RegDword $WAAS 'Start'

    $s1 = (Get-Service -Name 'wuauserv' -ErrorAction SilentlyContinue).StartType
    $s2 = (Get-Service -Name 'UsoSvc'   -ErrorAction SilentlyContinue).StartType
    if (-not $s1) { $s1 = '未知' }
    if (-not $s2) { $s2 = '未知' }

    $tasks = @(Get-ScheduledTask -TaskPath $TASKPATH -ErrorAction SilentlyContinue)
    $disabledTasks = @($tasks | Where-Object { $_.State -eq 'Disabled' }).Count

    Write-Host ''
    Write-Host '  ----------------- 当前状态 -----------------' -ForegroundColor Cyan
    Write-Host ('  ① 屏蔽更新功能       : ' + (Format-State $v1 1 '已禁用更新' '更新正常'))
    Write-Host ('  ② 隐藏更新并关机     : ' + (Format-State $v2 1 '已隐藏' '正常显示'))
    Write-Host ('  ③ 允许立即安装       : ' + (Format-State $v3 0 '已禁止' '系统默认'))
    Write-Host ('  ④ 自动更新(加强项)   : ' + (Format-State $v4 1 '已关闭' '未设置'))
    Write-Host ('  服务 wuauserv        : ' + $s1)
    Write-Host ('  服务 UsoSvc          : ' + $s2)
    Write-Host ('  服务 WaaSMedicSvc    : ' + (Format-StartValue $wStart))
    Write-Host ('  UpdateOrchestrator   : ' + "$disabledTasks / $($tasks.Count) 个任务已禁用")
    Write-Host '  --------------------------------------------' -ForegroundColor Cyan
}

# 命令行模式互斥校验，避免同时传入多个操作参数时静默执行错误分支
$modeCount = 0
foreach ($flag in @([bool]$Disable,[bool]$DisablePro,[bool]$Restore,[bool]$Status)) { if ($flag) { $modeCount++ } }
if ($modeCount -gt 1) {
    Write-Host '错误：-Disable、-DisablePro、-Restore、-Status 只能指定一个。' -ForegroundColor Red
    exit 2
}

# ---------------- 自动提权 ----------------

if (-not (Test-IsAdmin)) {
    Write-Host '  需要管理员权限，正在申请提权，请在 UAC 弹窗中点“是”...' -ForegroundColor Yellow
    $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'))
    if ($Disable)         { $argv += '-Disable' }
    if ($DisablePro)      { $argv += '-DisablePro' }
    if ($Restore)         { $argv += '-Restore' }
    if ($Status)          { $argv += '-Status' }
    if ($NoRestartPrompt) { $argv += '-NoRestartPrompt' }

    try {
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argv -ErrorAction Stop
        exit 0
    }
    catch {
        Write-Host '  已取消管理员提权，或启动提权进程失败。脚本退出。' -ForegroundColor Red
        Start-Sleep -Seconds 2
        exit 1
    }
}

$Host.UI.RawUI.WindowTitle = 'Windows 更新一键开关 v2.1'

# ---------------- 命令行参数直通 ----------------

if ($Disable) {
    $ok = Invoke-DisableCore
    Show-Status
    $msg = if ($ok) { '已限制 Windows 更新入口（组策略三项；不等同于停止后台更新）' } else { '操作未完全成功（请查看上方错误提示）' }
    Write-Host "`n  完成：$msg。" -ForegroundColor $(if ($ok) { 'Green' } else { 'Yellow' })
    if ($ok) { Prompt-Restart -ActionLabel $msg }
    if (-not $ok) { exit 1 }
    exit 0
}
if ($DisablePro) {
    $ok = Invoke-DisablePro
    Show-Status
    $msg = if ($ok) { '已应用 Windows 更新加强限制（系统可能在维护后恢复部分组件）' } else { '加强限制未完全成功（请查看上方错误提示）' }
    Write-Host "`n  完成：$msg。" -ForegroundColor $(if ($ok) { 'Green' } else { 'Yellow' })
    if ($ok) { Prompt-Restart -ActionLabel $msg }
    if (-not $ok) { exit 1 }
    exit 0
}
if ($Restore) {
    $ok = Invoke-Restore
    Show-Status
    $msg = if ($ok) { '已恢复 Windows 更新至操作前状态' } else { '恢复未完全成功（备份已保留，请查看上方错误提示）' }
    Write-Host "`n  完成：$msg。" -ForegroundColor $(if ($ok) { 'Green' } else { 'Yellow' })
    if ($ok) { Prompt-Restart -ActionLabel $msg }
    if (-not $ok) { exit 1 }
    exit 0
}
if ($Status) {
    Show-Status
    exit 0
}

# ---------------- 交互菜单 ----------------

while ($true) {
    Clear-Host
    Write-Host ''
    Write-Host '  +----------------------------------------------+' -ForegroundColor Cyan
    Write-Host '  |         Windows 更新一键开关  v2.1           |' -ForegroundColor Cyan
    Write-Host '  |   仅修改官方组策略注册表 · 可随时安全恢复    |' -ForegroundColor Cyan
    Write-Host '  +----------------------------------------------+' -ForegroundColor Cyan
    Write-Host ''
    Write-Host '    1. 限制更新入口（组策略三项；不保证停止后台更新）' -ForegroundColor White
    Write-Host '    2. 加强限制（策略 + 服务 + 计划任务）' -ForegroundColor White
    Write-Host '    3. 恢复更新（还原到操作前状态）' -ForegroundColor White
    Write-Host '    4. 查看当前状态' -ForegroundColor White
    Write-Host '    5. 退出' -ForegroundColor White
    Write-Host ''

    $choice = Read-Host '  请输入序号并回车'
    Write-Host ''

    switch ($choice) {
        '1' {
            $ok = Invoke-DisableCore
            Show-Status
            $msg = if ($ok) { '已限制 Windows 更新入口（组策略三项；不等同于停止后台更新）' } else { '已执行禁用操作（部分项有提示）' }
            Write-Host "`n  $msg。" -ForegroundColor $(if ($ok) { 'Green' } else { 'Yellow' })
            if ($ok) { Prompt-Restart -ActionLabel $msg }
            Read-Host '  按回车返回菜单'
        }
        '2' {
            $ok = Invoke-DisablePro
            Show-Status
            $msg = if ($ok) { '已应用 Windows 更新加强限制（系统可能在维护后恢复部分组件）' } else { '加强限制未完全成功（请查看上方提示）' }
            Write-Host "`n  $msg。" -ForegroundColor $(if ($ok) { 'Green' } else { 'Yellow' })
            if ($ok) { Prompt-Restart -ActionLabel $msg }
            Read-Host '  按回车返回菜单'
        }
        '3' {
            $ok = Invoke-Restore
            Show-Status
            $msg = if ($ok) { '已恢复 Windows 更新至操作前状态' } else { '恢复未完全成功（备份已保留）' }
            Write-Host "`n  $msg。" -ForegroundColor $(if ($ok) { 'Green' } else { 'Yellow' })
            if ($ok) { Prompt-Restart -ActionLabel $msg }
            Read-Host '  按回车返回菜单'
        }
        '4' {
            Show-Status
            Write-Host ''
            Read-Host '  按回车返回菜单'
        }
        '5' { exit 0 }
        default {
            Write-Host '  请输入 1 - 5 之间的序号。' -ForegroundColor Yellow
            Start-Sleep -Seconds 1
        }
    }
}
