<#
    Windows 更新一键开关
    ============================================================
    完全对应视频里的 gpedit.msc 三步操作，直接写注册表实现：
    不改系统文件、不用第三方工具，想禁用就禁用，想恢复就恢复。

    对应关系：
    ① 计算机配置 > 管理模板 > Windows 组件 > Windows 更新 > 管理最终用户体验
       “删除使用所有 Windows 更新功能的访问权限” = 已启用
       HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate
            SetDisableUXWUAccess = 1
    ② 同一位置下的“旧策略 / 旧版 Windows 更新策略”
       “不要在‘关闭 Windows’对话框中显示‘安装更新并关机’” = 已启用
       ...\WindowsUpdate\AU\NoAUShutdownOption = 1
    ③ 同一位置下的“允许自动更新立即安装” = 已禁用
       ...\WindowsUpdate\AU\AutoInstallMinorUpdates = 0

    恢复 = 把以上三项改回“未配置”（删除对应注册表值）。
    家庭版没有 gpedit.msc 也能用，因为这里直接写注册表。
    ============================================================
    用法：双击同目录下的 .bat 文件即可（会自动申请管理员权限）。
         命令行参数：-Disable  -DisablePro  -Restore  -Status
#>

[CmdletBinding()]
param(
    [switch]$Disable,
    [switch]$DisablePro,
    [switch]$Restore,
    [switch]$Status
)

$ErrorActionPreference = 'SilentlyContinue'

$WU   = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
$WUAU = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
$WAAS = 'HKLM:\SYSTEM\CurrentControlSet\Services\WaaSMedicSvc'

# ---------------- 基础函数 ----------------

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p  = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Set-RegDword {
    param([string]$Path, [string]$Name, [int]$Value)
    if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
    New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType DWord -Force | Out-Null
}

function Get-RegDword {
    param([string]$Path, [string]$Name)
    $item = Get-ItemProperty -Path $Path -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $item) { return $null }
    return $item.$Name
}

function Remove-RegValue {
    param([string]$Path, [string]$Name)
    if (Test-Path $Path) { Remove-ItemProperty -Path $Path -Name $Name -Force -ErrorAction SilentlyContinue }
}

function Format-State {
    param($Value, $BlockedValue, [string]$BlockedText, [string]$NormalText)
    if ($null -eq $Value) { return "未配置（$NormalText）" }
    if ($Value -eq $BlockedValue) { return "已设置（$BlockedText）" }
    return "值 = $Value"
}

# ---------------- 三个动作 ----------------

function Invoke-DisableCore {
    Write-Host ''
    Write-Host '  [1/3] 屏蔽“所有 Windows 更新功能”的访问权限 ...' -ForegroundColor Gray
    Set-RegDword $WU   'SetDisableUXWUAccess'    1

    Write-Host '  [2/3] 隐藏“更新并关机”选项 ...' -ForegroundColor Gray
    Set-RegDword $WUAU 'NoAUShutdownOption'      1

    Write-Host '  [3/3] 禁止自动更新立即安装 ...' -ForegroundColor Gray
    Set-RegDword $WUAU 'AutoInstallMinorUpdates' 0

    # 让更新服务重新读取策略（很多机器要重启才完全生效）
    Restart-Service -Name wuauserv -Force -ErrorAction SilentlyContinue
}

function Invoke-DisablePro {
    Invoke-DisableCore

    Write-Host '  [加强] 关闭自动更新（配置自动更新 = 已禁用）...' -ForegroundColor Gray
    Set-RegDword $WUAU 'NoAutoUpdate' 1

    Write-Host '  [加强] 停用 Windows 更新相关服务 ...' -ForegroundColor Gray
    foreach ($svc in @('wuauserv', 'UsoSvc')) {
        Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue
        Set-Service  -Name $svc -StartupType Disabled -ErrorAction SilentlyContinue
    }
    # WaaSMedicSvc 受保护，停不掉，只能改启动类型（重启后生效）
    Set-RegDword $WAAS 'Start' 4

    Write-Host '  [加强] 禁用 UpdateOrchestrator 计划任务 ...' -ForegroundColor Gray
    Get-ScheduledTask -TaskPath '\Microsoft\Windows\UpdateOrchestrator\*' -ErrorAction SilentlyContinue |
        Disable-ScheduledTask -ErrorAction SilentlyContinue | Out-Null
}

function Invoke-Restore {
    Write-Host ''
    Write-Host '  [1/3] 清除“访问权限”限制 ...' -ForegroundColor Gray
    Remove-RegValue $WU   'SetDisableUXWUAccess'

    Write-Host '  [2/3] 清除“更新并关机”限制 ...' -ForegroundColor Gray
    Remove-RegValue $WUAU 'NoAUShutdownOption'

    Write-Host '  [3/3] 清除“立即安装”限制 ...' -ForegroundColor Gray
    Remove-RegValue $WUAU 'AutoInstallMinorUpdates'

    # 顺带清理加强项，保证恢复到系统默认
    Remove-RegValue $WUAU 'NoAutoUpdate'

    Set-Service -Name 'wuauserv' -StartupType Manual    -ErrorAction SilentlyContinue
    Set-Service -Name 'UsoSvc'   -StartupType Automatic -ErrorAction SilentlyContinue
    Set-RegDword $WAAS 'Start' 3

    Get-ScheduledTask -TaskPath '\Microsoft\Windows\UpdateOrchestrator\*' -ErrorAction SilentlyContinue |
        Enable-ScheduledTask -ErrorAction SilentlyContinue | Out-Null

    # AU 键下已无任何策略值时，删掉空键（等价于整组“未配置”）
    $auKey = Get-Item $WUAU -ErrorAction SilentlyContinue
    if ($null -ne $auKey -and $auKey.Property.Count -eq 0) {
        Remove-Item $WUAU -Force -ErrorAction SilentlyContinue
    }

    Start-Service -Name wuauserv -ErrorAction SilentlyContinue
}

function Show-Status {
    $v1 = Get-RegDword $WU   'SetDisableUXWUAccess'
    $v2 = Get-RegDword $WUAU 'NoAUShutdownOption'
    $v3 = Get-RegDword $WUAU 'AutoInstallMinorUpdates'
    $v4 = Get-RegDword $WUAU 'NoAutoUpdate'
    $s1 = (Get-Service -Name 'wuauserv' -ErrorAction SilentlyContinue).StartType
    $s2 = (Get-Service -Name 'UsoSvc'   -ErrorAction SilentlyContinue).StartType

    Write-Host ''
    Write-Host '  ---------- 当前状态 ----------' -ForegroundColor Cyan
    Write-Host ('  ① 屏蔽更新功能      : ' + (Format-State $v1 1 '已禁用更新' '更新正常'))
    Write-Host ('  ② 隐藏更新并关机    : ' + (Format-State $v2 1 '已隐藏' '正常显示'))
    Write-Host ('  ③ 允许立即安装      : ' + (Format-State $v3 0 '已禁止' '系统默认'))
    Write-Host ('  ④ 自动更新(加强项)  : ' + (Format-State $v4 1 '已关闭' '未设置'))
    Write-Host ('  wuauserv 启动类型   : ' + $s1 + '    UsoSvc 启动类型 : ' + $s2)
    Write-Host '  ------------------------------' -ForegroundColor Cyan
}

# ---------------- 提权 ----------------

if (-not (Test-IsAdmin)) {
    Write-Host '  需要管理员权限，正在申请提权，请在弹窗中点“是”...' -ForegroundColor Yellow
    $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'))
    if ($Disable)    { $argv += '-Disable' }
    if ($DisablePro) { $argv += '-DisablePro' }
    if ($Restore)    { $argv += '-Restore' }
    if ($Status)     { $argv += '-Status' }
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argv
    exit
}

$Host.UI.RawUI.WindowTitle = 'Windows 更新一键开关'

# ---------------- 命令行参数直通 ----------------

if ($Disable) {
    Invoke-DisableCore
    Show-Status
    Write-Host ''
    Write-Host '  完成：已禁用更新。建议重启一次让策略完全生效。' -ForegroundColor Green
    exit
}
if ($DisablePro) {
    Invoke-DisablePro
    Show-Status
    Write-Host ''
    Write-Host '  完成：已禁用更新（加强版）。请重启一次。' -ForegroundColor Green
    exit
}
if ($Restore) {
    Invoke-Restore
    Show-Status
    Write-Host ''
    Write-Host '  完成：已恢复更新。请重启一次，然后到“设置 > Windows 更新”手动检查更新。' -ForegroundColor Green
    exit
}
if ($Status) {
    Show-Status
    exit
}

# ---------------- 交互菜单 ----------------

while ($true) {
    Clear-Host
    Write-Host ''
    Write-Host '  ╔══════════════════════════════════════════════╗' -ForegroundColor Cyan
    Write-Host '  ║          Windows 更新一键开关  v1.0          ║' -ForegroundColor Cyan
    Write-Host '  ╚══════════════════════════════════════════════╝' -ForegroundColor Cyan
    Write-Host ''
    Write-Host '    1. 禁用 Windows 更新（组策略三项，对应视频做法）' -ForegroundColor White
    Write-Host '    2. 禁用 Windows 更新（加强版：连服务、计划任务一起关）' -ForegroundColor White
    Write-Host '    3. 恢复 Windows 更新（三项改回“未配置”）' -ForegroundColor White
    Write-Host '    4. 查看当前状态' -ForegroundColor White
    Write-Host '    5. 退出' -ForegroundColor White
    Write-Host ''

    $choice = Read-Host '  请输入序号并回车'
    Write-Host ''

    switch ($choice) {
        '1' {
            Invoke-DisableCore
            Show-Status
            Write-Host ''
            Write-Host '  已禁用更新。建议重启一次让策略完全生效。' -ForegroundColor Green
            Read-Host '  按回车返回菜单'
        }
        '2' {
            Invoke-DisablePro
            Show-Status
            Write-Host ''
            Write-Host '  已禁用更新（加强版）。请重启一次。' -ForegroundColor Green
            Read-Host '  按回车返回菜单'
        }
        '3' {
            Invoke-Restore
            Show-Status
            Write-Host ''
            Write-Host '  已恢复更新。请重启一次，再到“设置 > Windows 更新”检查。' -ForegroundColor Green
            Read-Host '  按回车返回菜单'
        }
        '4' {
            Show-Status
            Read-Host '  按回车返回菜单'
        }
        '5' { exit }
        default {
            Write-Host '  请输入 1 - 5 之间的序号。' -ForegroundColor Yellow
            Start-Sleep -Seconds 1
        }
    }
}
