<#
    Windows 更新一键开关 v2.3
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

function Get-RegistryValueSnapshot {
    param([string]$Path, [string]$Name)
    $sub = $Path -replace '^HKLM:\\',''
    $base = $null
    try {
        $base = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($sub, $false)
        if ($null -eq $base -or $base.GetValueNames() -notcontains $Name) {
            return [pscustomobject]@{ Path=$Path; Name=$Name; Exists=$false; Kind=$null; Value=$null }
        }
        return [pscustomobject]@{
            Path=$Path; Name=$Name; Exists=$true
            Kind=[string]$base.GetValueKind($Name)
            Value=$base.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        }
    }
    finally { if ($null -ne $base) { $base.Dispose() } }
}

function Test-RegistrySnapshot {
    param($Expected)
    $actual = Get-RegistryValueSnapshot -Path $Expected.Path -Name $Expected.Name
    if ([bool]$actual.Exists -ne [bool]$Expected.Exists) { return $false }
    if (-not $Expected.Exists) { return $true }
    if ([string]$actual.Kind -ne [string]$Expected.Kind) { return $false }
    return ((ConvertTo-Json -InputObject $actual.Value -Compress -Depth 6) -ceq
            (ConvertTo-Json -InputObject $Expected.Value -Compress -Depth 6))
}

function Save-OriginalState {
    # 已有备份必须保留，绝不覆盖第一次操作前的基准状态。
    if (Test-Path -LiteralPath $StateFile) {
        try {
            $existing = Get-Content -LiteralPath $StateFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($existing.Version -notin @(1,2)) { throw '已有备份版本不受支持。' }
            if (@($existing.Registry).Count -lt 5 -or @($existing.Services).Count -lt 1) { throw '已有备份内容不完整。' }
            if ($existing.Version -ge 2 -and (-not $existing.BackupComplete -or @($existing.Registry).Count -ne 5 -or @($existing.Services).Count -ne 2 -or @($existing.Tasks).Count -ne [int]$existing.TaskCount)) { throw '已有备份未通过完整性标记或项目数量核验。' }
            Write-Host '    已检测到原始状态备份，将继续使用首次操作前的基准状态。' -ForegroundColor DarkGray
            return $true
        }
        catch {
            Write-Host "    [错误] 已存在的状态备份无法验证，拒绝继续修改：$($_.Exception.Message)" -ForegroundColor Red
            return $false
        }
    }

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
            $registry += Get-RegistryValueSnapshot -Path $entry.Path -Name $entry.Name
        }
        if ($registry.Count -ne $regItems.Count) { throw '注册表备份项目数量不完整。' }

        $services = @()
        foreach ($name in @('wuauserv','UsoSvc')) {
            $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
            if ($null -ne $svc) {
                $services += [pscustomobject]@{ Name=$name; Exists=$true; StartType=[string]$svc.StartType; Status=[string]$svc.Status }
            } else {
                # 不存在也明确记录，避免把“读取失败”误当作不存在。
                $services += [pscustomobject]@{ Name=$name; Exists=$false; StartType=$null; Status=$null }
            }
        }
        if ($services.Count -ne 2) { throw '服务备份项目数量不完整。' }

        # 计划任务枚举失败必须中止；不能用空数组伪装成成功备份。
        $taskList = @(Get-ScheduledTask -TaskPath $TASKPATH -ErrorAction Stop)
        $tasks = @()
        foreach ($task in $taskList) {
            if ($null -eq $task.Settings) { throw "无法读取计划任务设置：$($task.TaskPath)$($task.TaskName)" }
            $tasks += [pscustomobject]@{
                TaskPath=[string]$task.TaskPath
                TaskName=[string]$task.TaskName
                Enabled=[bool]$task.Settings.Enabled
            }
        }

        $state = [pscustomobject]@{
            Version=2; BackupComplete=$true; Created=(Get-Date).ToString('o')
            Registry=$registry; Services=$services; Tasks=$tasks
            RegistryCount=$registry.Count; ServiceCount=$services.Count; TaskCount=$tasks.Count
        }
        $json = $state | ConvertTo-Json -Depth 10
        $tmp = $StateFile + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        try {
            [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($true)))
            # 写入后重新读取并核对结构，验证成功才正式落盘。
            $check = Get-Content -LiteralPath $tmp -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($check.Version -ne 2 -or -not $check.BackupComplete -or
                @($check.Registry).Count -ne $regItems.Count -or
                @($check.Services).Count -ne 2 -or
                @($check.Tasks).Count -ne $tasks.Count) {
                throw '备份文件写入后的完整性检查失败。'
            }
            [System.IO.File]::Move($tmp, $StateFile)
        }
        finally {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        }
        Write-Host "    原始状态备份完成：注册表 $($registry.Count) 项、服务 $($services.Count) 项、计划任务 $($tasks.Count) 项。" -ForegroundColor DarkGray
        return $true
    }
    catch {
        Write-Host "    [错误] 原始状态未能完整备份，已中止所有修改：$($_.Exception.Message)" -ForegroundColor Red
        return $false
    }
}

function Restore-OriginalState {
    if (-not (Test-Path -LiteralPath $StateFile)) {
        Write-Host '    [错误] 找不到原始状态备份。为避免破坏用户原有配置，已拒绝自动清除策略或修改服务/计划任务。' -ForegroundColor Red
        return $false
    }

    try {
        $state = Get-Content -LiteralPath $StateFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($state.Version -notin @(1,2)) { throw '不支持的状态备份版本。' }
        if (@($state.Registry).Count -lt 5 -or @($state.Services).Count -lt 1) { throw '备份文件结构不完整。' }
        if ($state.Version -ge 2) {
            if (-not $state.BackupComplete -or
                @($state.Registry).Count -ne 5 -or @($state.Services).Count -ne 2 -or
                @($state.Registry).Count -ne [int]$state.RegistryCount -or
                @($state.Services).Count -ne [int]$state.ServiceCount -or
                @($state.Tasks).Count -ne [int]$state.TaskCount) {
                throw '备份完整性检查失败；文件已保留，未执行恢复。'
            }
        } else {
            Write-Host '    [提示] 正在兼容旧版 v1 备份；旧版未记录任务枚举完整性，恢复后将逐项核验已记录项目。' -ForegroundColor Yellow
        }

        $failed = 0
        foreach ($item in @($state.Registry)) {
            try {
                if ($item.Exists) {
                    if (-not (Test-Path -LiteralPath $item.Path)) { New-Item -Path $item.Path -Force -ErrorAction Stop | Out-Null }
                    New-ItemProperty -LiteralPath $item.Path -Name $item.Name -Value $item.Value -PropertyType ([string]$item.Kind) -Force -ErrorAction Stop | Out-Null
                } else {
                    if (-not (Remove-RegValue $item.Path $item.Name)) { throw '删除原本不存在的值失败。' }
                }
            } catch {
                $failed++
                Write-Host "    [失败] 恢复注册表 $($item.Path)\$($item.Name)：$($_.Exception.Message)" -ForegroundColor Red
            }
        }

        foreach ($item in @($state.Services)) {
            if ($item.PSObject.Properties.Name -contains 'Exists' -and -not $item.Exists) { continue }
            try {
                $svc = Get-Service -Name $item.Name -ErrorAction Stop
                $start = switch ([string]$item.StartType) {
                    'Automatic' {'Automatic'} 'Manual' {'Manual'} 'Disabled' {'Disabled'}
                    'Boot' {'Boot'} 'System' {'System'} default {$null}
                }
                if ($null -eq $start) { throw "不支持的服务启动类型：$($item.StartType)" }
                Set-Service -Name $item.Name -StartupType $start -ErrorAction Stop
                if ($item.Status -eq 'Running') {
                    if ($svc.Status -ne 'Running') { Start-Service -Name $item.Name -ErrorAction Stop }
                } elseif ($item.Status -eq 'Stopped') {
                    if ($svc.Status -ne 'Stopped') { Stop-Service -Name $item.Name -Force -ErrorAction Stop }
                } else { throw "不支持的服务运行状态：$($item.Status)" }
            } catch {
                $failed++
                Write-Host "    [失败] 恢复服务 $($item.Name)：$($_.Exception.Message)" -ForegroundColor Red
            }
        }

        foreach ($item in @($state.Tasks)) {
            try {
                $task = Get-ScheduledTask -TaskName $item.TaskName -TaskPath $item.TaskPath -ErrorAction Stop
                if ([bool]$task.Settings.Enabled -ne [bool]$item.Enabled) {
                    if ($item.Enabled) { Enable-ScheduledTask -InputObject $task -ErrorAction Stop | Out-Null }
                    else { Disable-ScheduledTask -InputObject $task -ErrorAction Stop | Out-Null }
                }
            } catch {
                $failed++
                Write-Host "    [失败] 恢复计划任务 $($item.TaskPath)$($item.TaskName)：$($_.Exception.Message)" -ForegroundColor Red
            }
        }

        # 第二阶段：重新读取系统实际状态，逐项与备份对照。
        foreach ($item in @($state.Registry)) {
            try { if (-not (Test-RegistrySnapshot $item)) { throw '实际值与备份不一致。' } }
            catch { $failed++; Write-Host "    [核验失败] 注册表 $($item.Path)\$($item.Name)：$($_.Exception.Message)" -ForegroundColor Red }
        }
        foreach ($item in @($state.Services)) {
            if ($item.PSObject.Properties.Name -contains 'Exists' -and -not $item.Exists) { continue }
            try {
                $svc = Get-Service -Name $item.Name -ErrorAction Stop
                if ([string]$svc.StartType -ne [string]$item.StartType -or [string]$svc.Status -ne [string]$item.Status) {
                    throw "期望 $($item.StartType)/$($item.Status)，实际 $($svc.StartType)/$($svc.Status)"
                }
            } catch { $failed++; Write-Host "    [核验失败] 服务 $($item.Name)：$($_.Exception.Message)" -ForegroundColor Red }
        }
        foreach ($item in @($state.Tasks)) {
            try {
                $task = Get-ScheduledTask -TaskName $item.TaskName -TaskPath $item.TaskPath -ErrorAction Stop
                if ([bool]$task.Settings.Enabled -ne [bool]$item.Enabled) { throw "期望 Enabled=$($item.Enabled)，实际 Enabled=$($task.Settings.Enabled)" }
            } catch { $failed++; Write-Host "    [核验失败] 计划任务 $($item.TaskPath)$($item.TaskName)：$($_.Exception.Message)" -ForegroundColor Red }
        }

        if ($failed -eq 0) {
            Remove-Item -LiteralPath $StateFile -Force -ErrorAction Stop
            Remove-EmptyKey $WUAU; Remove-EmptyKey $WU
            Write-Host '    [成功] 所有已备份项目均已恢复并通过逐项核验；原始备份已安全清理。' -ForegroundColor Green
            return $true
        }

        Write-Host "    [警告] 共 $failed 项恢复或核验失败。原始备份已保留，可修复权限/系统状态后再次执行恢复。" -ForegroundColor Yellow
        return $false
    }
    catch {
        Write-Host "    [错误] 读取或验证状态备份失败：$($_.Exception.Message)" -ForegroundColor Red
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

function Test-IsAccessDeniedError {
    param($ErrorRecord)
    $message = [string]$ErrorRecord.Exception.Message
    $typeName = [string]$ErrorRecord.Exception.GetType().FullName
    return (
        $typeName -match 'UnauthorizedAccessException|SecurityException' -or
        $message -match '(?i)access is denied|拒绝访问|0x80070005|access denied'
    )
}

function Invoke-DisablePro {
    # 先确保原始状态备份成功；Invoke-DisableCore 会在任何更改前完成此检查。
    $ok = Invoke-DisableCore
    if (-not $ok) {
        $script:DisableProMessage = '加强限制未执行完整：基础策略设置失败；原始备份已保留。'
        return $false
    }

    Write-Host '  [加强 1/3] 关闭自动更新策略 (NoAutoUpdate = 1) ...' -ForegroundColor Gray
    if (-not (Set-RegDword $WUAU 'NoAutoUpdate' 1)) { $ok = $false }

    Write-Host '  [加强 2/3] 停用 Windows 更新相关服务 ...' -ForegroundColor Gray
    foreach ($svcName in @('wuauserv', 'UsoSvc')) {
        try {
            $svc = Get-Service -Name $svcName -ErrorAction Stop
            if ($svc.Status -ne 'Stopped') {
                Stop-Service -Name $svcName -Force -ErrorAction Stop
                $svc = Get-Service -Name $svcName -ErrorAction Stop
            }
            if ([string]$svc.StartType -ne 'Disabled') {
                Set-Service -Name $svcName -StartupType Disabled -ErrorAction Stop
            }
            $check = Get-Service -Name $svcName -ErrorAction Stop
            if ([string]$check.StartType -ne 'Disabled' -or [string]$check.Status -ne 'Stopped') {
                throw "服务状态核验失败：$($check.StartType) / $($check.Status)"
            }
            Write-Host "    [成功] $svcName 已停止并设置为 Disabled。" -ForegroundColor DarkGray
        }
        catch {
            Write-Host "    [失败] 服务 $svcName 未能安全禁用：$($_.Exception.Message)" -ForegroundColor Red
            $ok = $false
        }
    }

    # 安全策略：不再修改 WaaSMedicSvc 的 Start 注册表值。
    # 该服务由 Windows 自我修复机制保护，强制禁用可能损害更新修复能力。
    Write-Host '    [安全跳过] WaaSMedicSvc 保持原样，不修改其受保护的启动配置。' -ForegroundColor DarkGray

    Write-Host '  [加强 3/3] 尝试禁用可由管理员正常管理的 UpdateOrchestrator 计划任务 ...' -ForegroundColor Gray
    $tasks = @()
    $taskEnumerationFailed = $false
    try {
        $tasks = @(Get-ScheduledTask -TaskPath $TASKPATH -ErrorAction Stop)
    }
    catch {
        $taskEnumerationFailed = $true
        Write-Host "    [跳过] 无法完整枚举 UpdateOrchestrator 任务，本轮不修改任何计划任务：$($_.Exception.Message)" -ForegroundColor Yellow
    }

    $disabledCount = 0
    $alreadyDisabledCount = 0
    $protectedCount = 0
    $otherFailedCount = 0

    if (-not $taskEnumerationFailed) {
        foreach ($taskItem in $tasks) {
            $taskLabel = "$($taskItem.TaskPath)$($taskItem.TaskName)"
            try {
                # 使用 Settings.Enabled 判断启用状态，避免 State 属性误判。
                if (-not [bool]$taskItem.Settings.Enabled) {
                    $alreadyDisabledCount++
                    continue
                }

                Disable-ScheduledTask -InputObject $taskItem -ErrorAction Stop | Out-Null
                $verifyTask = Get-ScheduledTask -TaskName $taskItem.TaskName -TaskPath $taskItem.TaskPath -ErrorAction Stop
                if (-not [bool]$verifyTask.Settings.Enabled) {
                    $disabledCount++
                } else {
                    throw '命令执行后复查仍显示任务处于启用状态。'
                }
            }
            catch {
                if (Test-IsAccessDeniedError $_) {
                    $protectedCount++
                    Write-Host "    [系统保护跳过] $taskLabel：Windows 拒绝访问，未尝试更改权限。" -ForegroundColor DarkYellow
                } else {
                    $otherFailedCount++
                    Write-Host "    [任务失败] $taskLabel：$($_.Exception.Message)" -ForegroundColor DarkYellow
                }
            }
        }
    }

    Write-Host ''
    Write-Host '    UpdateOrchestrator 处理统计：' -ForegroundColor Gray
    Write-Host "      本次成功禁用：$disabledCount 项" -ForegroundColor Gray
    Write-Host "      原本已禁用：$alreadyDisabledCount 项" -ForegroundColor Gray
    Write-Host "      系统保护跳过：$protectedCount 项" -ForegroundColor Yellow
    Write-Host "      其他失败：$otherFailedCount 项" -ForegroundColor $(if ($otherFailedCount -gt 0) { 'Yellow' } else { 'Gray' })
    if ($taskEnumerationFailed) {
        Write-Host '      任务枚举失败：本轮未修改计划任务。' -ForegroundColor Yellow
    }

    # 任务是可选的附加限制：受保护任务跳过不影响核心策略结果；
    # 但服务/策略失败仍返回失败。所有原始任务状态仍保留在备份中供恢复核验。
    if ($ok) {
        if ($protectedCount -gt 0 -or $otherFailedCount -gt 0 -or $taskEnumerationFailed) {
            $script:DisableProMessage = '加强限制核心项目已应用；部分 UpdateOrchestrator 任务因系统权限保护而跳过。原始备份保留，可执行恢复。'
        } else {
            $script:DisableProMessage = '加强限制核心项目已应用；计划任务处理完成。原始备份保留，可执行恢复。'
        }
    } else {
        $script:DisableProMessage = '加强限制未完全成功：策略或服务设置失败。原始备份保留，请检查提示后执行恢复。'
    }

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
    $disabledTasks = @($tasks | Where-Object { -not [bool]$_.Settings.Enabled }).Count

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
    if (Test-Path -LiteralPath $StateFile) { Write-Host '  原始状态备份         : 已保留（可执行恢复）' -ForegroundColor Green } else { Write-Host '  原始状态备份         : 当前无待恢复备份' -ForegroundColor DarkGray }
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

$Host.UI.RawUI.WindowTitle = 'Windows 更新一键开关 v2.3'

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
    $msg = $script:DisableProMessage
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
    Write-Host '  |         Windows 更新一键开关  v2.3           |' -ForegroundColor Cyan
    Write-Host '  |   仅修改可恢复项目 · 保留原始状态备份    |' -ForegroundColor Cyan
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
            $msg = $script:DisableProMessage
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
