# ===== 注册校园网自动登录与 Wi-Fi 优先级切换计划任务 =====
# 任务 1:CampusAutoLogin-NetEvent      —— 仅监听 DX-WLAN 与 GD-WLAN 连接事件，零黑窗触发
# 任务 2:CampusAutoLogin-Logon         —— 开机登录桌面 & 锁屏解锁触发，兜底切网与登录
# 任务 3:CampusAutoLogin-PriorityWatch —— 每分钟静默巡检(仅在 GD-WLAN 或断网时扫描 DX-WLAN / 手机热点;连着热点或 DX 时直接秒退)
$ErrorActionPreference = "Stop"

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$LoginScript = Join-Path $ScriptDir "auto_login.ps1"
$HiddenLauncher = Join-Path $ScriptDir "run_hidden.vbs"
$ConfigScript = Join-Path $ScriptDir "config.ps1"

$NetEventTask = "CampusAutoLogin-NetEvent"
$LogonTask = "CampusAutoLogin-Logon"
$WatchTask = "CampusAutoLogin-PriorityWatch"

if (-not (Test-Path $LoginScript)) {
    Write-Host "找不到 auto_login.ps1: $LoginScript" -ForegroundColor Red
    exit 1
}
if (-not (Test-Path $HiddenLauncher)) {
    Write-Host "找不到 run_hidden.vbs: $HiddenLauncher" -ForegroundColor Red
    exit 1
}

$WlanSsid = "DX-WLAN"
$HotspotSsid = ""
$FallbackSsid = "GD-WLAN"
$EnableAutoPriority = $true
if (Test-Path $ConfigScript) {
    . $ConfigScript
}

$PriorityList = @($WlanSsid, $HotspotSsid, $FallbackSsid) |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
    Select-Object -Unique

# --- 0. 同步设置 Windows 原生 Wi-Fi 配置文件优先级与 autoSwitch ---
try {
    $ifaceName = "WLAN"
    foreach ($line in (& netsh.exe wlan show interfaces 2>$null)) {
        if ($line -match "^\s*(?:Name|名称)\s*:\s*(.+)$") {
            $ifaceName = $Matches[1].Trim()
            break
        }
    }

    $savedProfiles = @()
    foreach ($line in (& netsh.exe wlan show profiles 2>$null)) {
        if ($line -match "^\s*(?:All User Profile|Current User Profile|所有用户配置文件|当前用户配置文件)\s*:\s*(.+)$") {
            $savedProfiles += $Matches[1].Trim()
        }
    }

    $prio = 1
    foreach ($ssid in $PriorityList) {
        $matchedProfile = $savedProfiles | Where-Object { [string]::Equals($_, $ssid, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
        if ($matchedProfile) {
            & netsh.exe wlan set profileorder name="$matchedProfile" interface="$ifaceName" priority=$prio 2>$null | Out-Null
            & netsh.exe wlan set profileparameter name="$matchedProfile" connectionmode=auto 2>$null | Out-Null

            # 仅保底网络(如 GD-WLAN)开启 autoSwitch=yes；DX-WLAN 与手机热点保持 autoSwitch=no 防止系统自动切走
            $autoSw = if ([string]::Equals($matchedProfile, $FallbackSsid, [System.StringComparison]::OrdinalIgnoreCase)) { "yes" } else { "no" }
            & netsh.exe wlan set profileparameter name="$matchedProfile" autoSwitch=$autoSw 2>$null | Out-Null
            Write-Host "已同步系统 Wi-Fi [$matchedProfile] -> 优先级 $prio, autoSwitch=$autoSw" -ForegroundColor Cyan
            $prio++
        } else {
            Write-Host "提示: 本机尚未保存 [$ssid] 的 Wi-Fi 配置，跳过系统优先级设置" -ForegroundColor Yellow
        }
    }
} catch {
    Write-Host "警告: 同步系统 Wi-Fi 优先级时出现非致命异常: $($_.Exception.Message)" -ForegroundColor Yellow
}

# 清理旧版及当前任务
Unregister-ScheduledTask -TaskName "CampusAutoLogin" -Confirm:$false -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName $NetEventTask -Confirm:$false -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName $LogonTask -Confirm:$false -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName $WatchTask -Confirm:$false -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName "CampusAutoLogin-Boot" -Confirm:$false -ErrorAction SilentlyContinue

# --- 任务 1:网络连接事件(仅监听 DX-WLAN 与 GD-WLAN，排除手机热点与加速器虚拟网卡)---
$eventSsids = @($WlanSsid, $FallbackSsid) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
if ($eventSsids.Count -gt 0) {
    $conds = ($eventSsids | ForEach-Object { "Data[@Name='Description']='$_'" }) -join " or "
    $xpathSelect = "*[System[EventID=10000]] and *[EventData[$conds]]"
} else {
    $xpathSelect = "*[System[EventID=10000]]"
}
$subscriptionXml = "<QueryList><Query Id=`"0`" Path=`"Microsoft-Windows-NetworkProfile/Operational`"><Select>$xpathSelect</Select></Query></QueryList>"

$action1 = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$HiddenLauncher`""
$trigger1 = New-CimInstance -CimClass `
    (Get-CimClass -ClassName MSFT_TaskEventTrigger -Namespace Root/Microsoft/Windows/TaskScheduler) `
    -ClientOnly -Property @{
        Enabled = $true
        Subscription = $subscriptionXml
        Delay = 'PT2S'
    }
$settings1 = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 5) `
    -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $NetEventTask -Action $action1 -Trigger $trigger1 -Settings $settings1 | Out-Null

# --- 任务 2:登录桌面 + 锁屏解锁触发(零黑窗兜底切网与登录)---
$action2 = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$HiddenLauncher`" -WaitNetwork"
$triggerLogon = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$triggerUnlock = New-CimInstance -CimClass `
    (Get-CimClass -ClassName MSFT_TaskSessionStateChangeTrigger -Namespace Root/Microsoft/Windows/TaskScheduler) `
    -ClientOnly -Property @{
        Enabled = $true
        StateChange = [uint32]8
        UserId = "$env:USERDOMAIN\$env:USERNAME"
        Delay = 'PT2S'
    }
$settings2 = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 2) `
    -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $LogonTask -Action $action2 -Trigger @($triggerLogon, $triggerUnlock) -Settings $settings2 | Out-Null

# --- 任务 3:1 分钟轻量巡检(仅在 GD-WLAN 或断网时扫描 DX-WLAN / 手机热点;连着热点或 DX 时秒退)---
$action3 = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$HiddenLauncher`" -PeriodicCheck"
$triggerWatch = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 1)
$settings3 = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $WatchTask -Action $action3 -Trigger $triggerWatch -Settings $settings3 | Out-Null

Write-Host "计划任务注册成功:" -ForegroundColor Green
Get-ScheduledTask -TaskName $NetEventTask, $LogonTask, $WatchTask | Format-Table TaskName, State -AutoSize
