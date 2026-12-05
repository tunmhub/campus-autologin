# ===== 校园网自动登录与 Wi-Fi 优先级切换主脚本 =====
# 规则:
#   - 已连 DX-WLAN: 不切走，执行两轮在线检测与 Portal 自动登录
#   - 已连手机热点: 不切走、不主动扫描、不打断
#   - 已连 GD-WLAN: 自动扫描周围，优先切换至 DX-WLAN(并登录) > 手机热点
#   - 未连 Wi-Fi:   自动连接最高优先级可见网络 (DX-WLAN > 手机热点 > GD-WLAN)
#   - 其他 Wi-Fi:   不扫描、不切走、直接退出
param([switch]$WaitNetwork, [switch]$PeriodicCheck)
$ErrorActionPreference = "Continue"

# 强制统一控制台编码为 UTF-8，彻底消除 wscript.exe 隐藏窗口 (CP936) 下的输出乱码
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch {}

# 防止事件触发与定时巡检并发冲突；关键事件允许最多等待 8 秒，避免被刚启动的巡检误丢弃
$createdNew = $false
$mutex = New-Object System.Threading.Mutex($false, "Local\CampusAutoLoginMutex", [ref]$createdNew)
$hasLock = $false
try {
    $waitMs = if ($PeriodicCheck) { 0 } else { 8000 }
    try {
        $hasLock = $mutex.WaitOne($waitMs)
    } catch [System.Threading.AbandonedMutexException] {
        $hasLock = $true
    }
    if (-not $hasLock) {
        exit 0
    }

    $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    $LogDir = Join-Path $ScriptDir "logs"
    if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
    $LogFile = Join-Path $LogDir ("autologin_{0}.log" -f (Get-Date -Format "yyyyMMdd"))

    function Write-Log {
        param([string]$Level, [string]$Message)
        $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    }

    function Show-FailureNotification {
        param([string]$Title, [string]$Message)
        try {
            [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
            [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
            $escapedTitle = [System.Security.SecurityElement]::Escape($Title)
            $escapedMsg = [System.Security.SecurityElement]::Escape($Message)
            $xmlStr = "<toast><visual><binding template='ToastGeneric'><text>$escapedTitle</text><text>$escapedMsg</text></binding></visual></toast>"
            $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
            $xml.LoadXml($xmlStr)
            $toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
            $appId = "{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe"
            [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
        } catch {
            # 系统通知不可用时静默忽略，避免阻塞退出
        }
    }

    # 清理 7 天前的旧日志
    Get-ChildItem -Path $LogDir -Filter "autologin_*.log" -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) } |
        Remove-Item -ErrorAction SilentlyContinue

    # 读取配置
    $ConfigPath = Join-Path $ScriptDir "config.ps1"
    if (-not (Test-Path $ConfigPath)) {
        Write-Log "ERROR" "找不到 config.ps1，请从 config.example.ps1 复制并填写账号密码"
        exit 1
    }
    . $ConfigPath

    if ([string]::IsNullOrEmpty($CampusUsername) -or [string]::IsNullOrEmpty($CampusPassword)) {
        Write-Log "ERROR" "config.ps1 中账号或密码为空,请先填写校园网账号密码"
        Show-FailureNotification -Title "校园网自动登录失败" -Message "config.ps1 中账号或密码为空，请先填写校园网账号密码。"
        exit 1
    }

    if ($null -eq $EnableAutoPriority) { $EnableAutoPriority = $true }
    if ($null -eq $RespectManualFallback) { $RespectManualFallback = $true }
    $ScriptFallbackMarker = Join-Path $LogDir ".script_fallback_connect"

    # --- 辅助函数 ---
    function Get-CurrentSsid {
        foreach ($line in (& netsh.exe wlan show interfaces 2>$null)) {
            if ($line -match "^\s*SSID\s*:" -and $line -notmatch "BSSID") {
                return ($line -split ":", 2)[1].Trim()
            }
        }
        return $null
    }

    function Test-SsidEquals {
        param([string]$A, [string]$B)
        if ([string]::IsNullOrWhiteSpace($A) -or [string]::IsNullOrWhiteSpace($B)) { return $false }
        return [string]::Equals($A.Trim(), $B.Trim(), [System.StringComparison]::OrdinalIgnoreCase)
    }

    function Ensure-WlanHelper {
        if ("WlanHelper" -as [type]) { return $true }
        try {
            Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
public class WlanHelper {
    public delegate void WlanNotificationCallback(IntPtr data, IntPtr context);

    [DllImport("wlanapi.dll")]
    public static extern uint WlanOpenHandle(uint dwClientVersion, IntPtr pReserved, out uint pdwNegotiatedVersion, out IntPtr phClientHandle);
    [DllImport("wlanapi.dll")]
    public static extern uint WlanCloseHandle(IntPtr hClientHandle, IntPtr pReserved);
    [DllImport("wlanapi.dll")]
    public static extern uint WlanEnumInterfaces(IntPtr hClientHandle, IntPtr pReserved, out IntPtr ppInterfaceList);
    [DllImport("wlanapi.dll")]
    public static extern uint WlanScan(IntPtr hClientHandle, ref Guid pInterfaceGuid, IntPtr pDot11Ssid, IntPtr pIeData, IntPtr pReserved);
    [DllImport("wlanapi.dll")]
    public static extern uint WlanRegisterNotification(IntPtr hClientHandle, uint dwNotifSource, bool bIgnoreDuplicate, WlanNotificationCallback funcCallback, IntPtr pCallbackContext, IntPtr pReserved, out uint pdwPrevNotifSource);
    [DllImport("wlanapi.dll")]
    public static extern uint WlanGetAvailableNetworkList(IntPtr hClientHandle, ref Guid pInterfaceGuid, uint dwFlags, IntPtr pReserved, out IntPtr ppAvailableNetworkList);
    [DllImport("wlanapi.dll")]
    public static extern uint WlanGetProfileList(IntPtr hClientHandle, ref Guid pInterfaceGuid, IntPtr pReserved, out IntPtr ppProfileList);
    [DllImport("wlanapi.dll")]
    public static extern uint WlanQueryInterface(IntPtr hClientHandle, ref Guid pInterfaceGuid, int OpCode, IntPtr pReserved, out uint pdwDataSize, out IntPtr ppData, out int pWlanOpcodeValueType);
    [DllImport("wlanapi.dll")]
    public static extern void WlanFreeMemory(IntPtr pMemory);

    public static int GetCurrentConnectionMode() {
        uint ver; IntPtr handle;
        if (WlanOpenHandle(2, IntPtr.Zero, out ver, out handle) != 0) return -1;
        try {
            IntPtr listPtr;
            if (WlanEnumInterfaces(handle, IntPtr.Zero, out listPtr) != 0) return -1;
            try {
                int count = Marshal.ReadInt32(listPtr, 0);
                for (int i = 0; i < count; i++) {
                    IntPtr itemPtr = IntPtr.Add(listPtr, 8 + i * 532);
                    Guid guid = (Guid)Marshal.PtrToStructure(itemPtr, typeof(Guid));
                    uint sz; IntPtr dataPtr; int valType;
                    // 7 = wlan_intf_opcode_current_connection; offset 0 = isState (1=connected), offset 4 = wlanConnectionMode (0=manual profile, 4=auto)
                    if (WlanQueryInterface(handle, ref guid, 7, IntPtr.Zero, out sz, out dataPtr, out valType) == 0) {
                        try {
                            int state = Marshal.ReadInt32(dataPtr, 0);
                            if (state == 1) {
                                return Marshal.ReadInt32(dataPtr, 4);
                            }
                        } finally { WlanFreeMemory(dataPtr); }
                    }
                }
            } finally { WlanFreeMemory(listPtr); }
        } finally { WlanCloseHandle(handle, IntPtr.Zero); }
        return -1;
    }

    public static string[] GetSavedProfiles() {
        var result = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        uint ver; IntPtr handle;
        if (WlanOpenHandle(2, IntPtr.Zero, out ver, out handle) != 0) return result.ToArray();
        try {
            IntPtr listPtr;
            if (WlanEnumInterfaces(handle, IntPtr.Zero, out listPtr) != 0) return result.ToArray();
            try {
                int count = Marshal.ReadInt32(listPtr, 0);
                for (int i = 0; i < count; i++) {
                    IntPtr itemPtr = IntPtr.Add(listPtr, 8 + i * 532);
                    Guid guid = (Guid)Marshal.PtrToStructure(itemPtr, typeof(Guid));
                    IntPtr profList;
                    if (WlanGetProfileList(handle, ref guid, IntPtr.Zero, out profList) == 0) {
                        try {
                            int pCount = Marshal.ReadInt32(profList, 0);
                            for (int j = 0; j < pCount; j++) {
                                IntPtr pPtr = IntPtr.Add(profList, 8 + j * 516);
                                string name = Marshal.PtrToStringUni(pPtr);
                                if (!string.IsNullOrEmpty(name) && seen.Add(name.Trim())) {
                                    result.Add(name.Trim());
                                }
                            }
                        } finally { WlanFreeMemory(profList); }
                    }
                }
            } finally { WlanFreeMemory(listPtr); }
        } finally { WlanCloseHandle(handle, IntPtr.Zero); }
        return result.ToArray();
    }

    public static string[] ScanAndGetVisibleSsids(bool skipScan, int timeoutMs, int minSignal) {
        var result = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        uint ver; IntPtr handle;
        if (WlanOpenHandle(2, IntPtr.Zero, out ver, out handle) != 0) return result.ToArray();
        try {
            IntPtr listPtr;
            if (WlanEnumInterfaces(handle, IntPtr.Zero, out listPtr) != 0) return result.ToArray();
            try {
                int count = Marshal.ReadInt32(listPtr, 0);
                if (count <= 0) return result.ToArray();

                if (!skipScan) {
                    var scanDone = new ManualResetEvent(false);
                    WlanNotificationCallback cb = (dataPtr, ctx) => {
                        try {
                            uint src = (uint)Marshal.ReadInt32(dataPtr, 0);
                            uint code = (uint)Marshal.ReadInt32(dataPtr, 4);
                            // WLAN_NOTIFICATION_SOURCE_ACM = 8; scan_complete = 7, scan_list_refresh = 26
                            if (src == 8 && (code == 7 || code == 26)) {
                                scanDone.Set();
                            }
                        } catch { }
                    };
                    uint prevSource;
                    uint regRc = WlanRegisterNotification(handle, 8, false, cb, IntPtr.Zero, IntPtr.Zero, out prevSource);
                    try {
                        for (int i = 0; i < count; i++) {
                            IntPtr itemPtr = IntPtr.Add(listPtr, 8 + i * 532);
                            Guid guid = (Guid)Marshal.PtrToStructure(itemPtr, typeof(Guid));
                            scanDone.Reset();
                            if (WlanScan(handle, ref guid, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero) == 0 && regRc == 0) {
                                scanDone.WaitOne(timeoutMs);
                            }
                        }
                        if (regRc != 0) {
                            Thread.Sleep(3000);
                        } else {
                            Thread.Sleep(250);
                        }
                    } finally {
                        if (regRc == 0) {
                            uint dummy;
                            WlanRegisterNotification(handle, 0, false, null, IntPtr.Zero, IntPtr.Zero, out dummy);
                        }
                        GC.KeepAlive(cb);
                    }
                }

                for (int i = 0; i < count; i++) {
                    IntPtr itemPtr = IntPtr.Add(listPtr, 8 + i * 532);
                    Guid guid = (Guid)Marshal.PtrToStructure(itemPtr, typeof(Guid));
                    IntPtr netList;
                    if (WlanGetAvailableNetworkList(handle, ref guid, 0, IntPtr.Zero, out netList) == 0) {
                        try {
                            int nCount = Marshal.ReadInt32(netList, 0);
                            for (int j = 0; j < nCount; j++) {
                                IntPtr nPtr = IntPtr.Add(netList, 8 + j * 628);
                                int ssidLen = Marshal.ReadInt32(nPtr, 512);
                                int sig = Marshal.ReadInt32(nPtr, 604);
                                if (ssidLen > 0 && ssidLen <= 32 && sig >= minSignal) {
                                    byte[] buf = new byte[ssidLen];
                                    Marshal.Copy(IntPtr.Add(nPtr, 516), buf, 0, ssidLen);
                                    string ssid = Encoding.UTF8.GetString(buf).Trim();
                                    if (!string.IsNullOrEmpty(ssid) && seen.Add(ssid)) {
                                        result.Add(ssid);
                                    }
                                }
                            }
                        } finally { WlanFreeMemory(netList); }
                    }
                }
            } finally { WlanFreeMemory(listPtr); }
        } finally { WlanCloseHandle(handle, IntPtr.Zero); }
        return result.ToArray();
    }
}
"@ -ErrorAction Stop
            return $true
        } catch {
            return $false
        }
    }

    function Get-SavedWlanProfiles {
        if (Ensure-WlanHelper) {
            try {
                $native = [WlanHelper]::GetSavedProfiles()
                if ($native -and $native.Count -gt 0) {
                    return @($native)
                }
            } catch {}
        }
        $profiles = @()
        foreach ($line in (& netsh.exe wlan show profiles 2>$null)) {
            if ($line -match "^\s*(?:All User Profile|Current User Profile|所有用户配置文件|当前用户配置文件)\s*:\s*(.+)$") {
                $name = $Matches[1].Trim()
                if (-not [string]::IsNullOrEmpty($name)) {
                    $profiles += $name
                }
            }
        }
        return $profiles
    }

    function Get-VisibleSsids {
        param([switch]$SkipScan)
        if (Ensure-WlanHelper) {
            try {
                $native = [WlanHelper]::ScanAndGetVisibleSsids([bool]$SkipScan, 6000, 20)
                if ($native -and $native.Count -gt 0) {
                    return @($native)
                }
            } catch {}
        }
        $bestSignal = @{}
        $currentItem = $null
        foreach ($line in (& netsh.exe wlan show networks mode=bssid 2>$null)) {
            if ($line -match "^\s*SSID\s+\d+\s*:\s*(.*)$") {
                $currentItem = $Matches[1].Trim()
                if (-not [string]::IsNullOrEmpty($currentItem) -and -not $bestSignal.ContainsKey($currentItem)) {
                    $bestSignal[$currentItem] = 0
                }
            } elseif ($currentItem -and $line -match "^\s*(?:Signal|信号)\s*:\s*(\d+)\s*%") {
                $sig = [int]$Matches[1]
                if ($sig -gt $bestSignal[$currentItem]) {
                    $bestSignal[$currentItem] = $sig
                }
            }
        }
        $visible = @()
        foreach ($k in $bestSignal.Keys) {
            if ($bestSignal[$k] -ge 20) {
                $visible += $k
            }
        }
        return $visible
    }

    function Find-BestSavedCandidate {
        param([string[]]$Candidates, [string[]]$VisibleSsids, [string[]]$SavedProfiles)
        foreach ($cand in $Candidates) {
            if ([string]::IsNullOrWhiteSpace($cand)) { continue }
            $isVisible = $false
            foreach ($v in $VisibleSsids) {
                if (Test-SsidEquals $v $cand) { $isVisible = $true; break }
            }
            if (-not $isVisible) { continue }

            foreach ($p in $SavedProfiles) {
                if (Test-SsidEquals $p $cand) { return $p }
            }
        }
        return $null
    }

    function Connect-TargetWifi {
        param([string]$TargetSsid, [int]$TimeoutSec = 8)
        & netsh.exe wlan connect name="$TargetSsid" 2>$null | Out-Null
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 700
            $nowSsid = Get-CurrentSsid
            if (Test-SsidEquals $nowSsid $TargetSsid) {
                return $true
            }
        }
        return $false
    }

    function Get-LatestFallbackConnectEvent {
        param([string]$TargetSsid)
        try {
            $safeSsid = $TargetSsid.Replace("'", "''")
            $xpath = "*[System[EventID=8001]] and *[EventData[Data[@Name='SSID']='$safeSsid']]"
            $ev = Get-WinEvent -LogName "Microsoft-Windows-WLAN-AutoConfig/Operational" -FilterXPath $xpath -MaxEvents 1 -ErrorAction SilentlyContinue
            if ($ev) {
                $xml = [xml]$ev.ToXml()
                $modeNode = $xml.Event.EventData.Data | Where-Object { $_.Name -eq "ConnectionMode" } | Select-Object -First 1
                return @{
                    TimeUtc = $ev.TimeCreated.ToUniversalTime()
                    Mode = if ($modeNode) { $modeNode.'#text' } else { "" }
                }
            }
        } catch {}
        return $null
    }

    function Test-IsManualFallbackConnection {
        $mode = -1
        if (Ensure-WlanHelper) {
            try { $mode = [WlanHelper]::GetCurrentConnectionMode() } catch {}
        }

        if ($mode -eq 4) {
            # 4 = wlan_connection_mode_auto（系统自动连接）
            return $false
        }

        $latestEv = $null
        if ($mode -lt 0) {
            $latestEv = Get-LatestFallbackConnectEvent -TargetSsid $FallbackSsid
            if ($latestEv -and ($latestEv.Mode -match "自动|auto")) {
                return $false
            }
            if (-not $latestEv -or -not ($latestEv.Mode -match "手动|manual|profile")) {
                return $false
            }
        }

        # 手动 Profile 模式（connMode != 4）：排除脚本自己在状态 E 通过 netsh 发起的保底连接
        if (Test-Path $ScriptFallbackMarker) {
            try {
                $markerRaw = (Get-Content -Path $ScriptFallbackMarker -Raw -ErrorAction Stop).Trim()
                $markerUtc = [DateTime]::Parse($markerRaw, $null, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                if (-not $latestEv) {
                    $latestEv = Get-LatestFallbackConnectEvent -TargetSsid $FallbackSsid
                }
                if ($latestEv) {
                    $diffSec = [Math]::Abs(($latestEv.TimeUtc - $markerUtc).TotalSeconds)
                    if ($diffSec -le 20) {
                        return $false
                    }
                } else {
                    if ([Math]::Abs(([DateTime]::UtcNow - $markerUtc).TotalSeconds) -le 20) {
                        return $false
                    }
                }
            } catch {}
            Remove-Item -Path $ScriptFallbackMarker -Force -ErrorAction SilentlyContinue
        }
        return $true
    }

    # --- 1. 根据当前网络状态执行严格状态机 ---
    $currentSsid = Get-CurrentSsid
    $isDx = Test-SsidEquals $currentSsid $WlanSsid
    $isHotspot = Test-SsidEquals $currentSsid $HotspotSsid
    $isFallback = Test-SsidEquals $currentSsid $FallbackSsid

    if (-not $isFallback -and (Test-Path $ScriptFallbackMarker)) {
        Remove-Item -Path $ScriptFallbackMarker -Force -ErrorAction SilentlyContinue
    }

    # 状态 A: 已连手机热点 -> 绝不切走、绝不主动扫描
    if ($isHotspot) {
        if (-not $PeriodicCheck) {
            Write-Log "INFO" "当前已连接手机热点 [$currentSsid]，保持连接不切换"
        }
        exit 0
    }

    # 状态 B: 已连其他非托管网络(如家庭 Wi-Fi) -> 绝不扫描、绝不切走
    if (-not [string]::IsNullOrWhiteSpace($currentSsid) -and -not $isDx -and -not $isFallback) {
        if (-not $PeriodicCheck) {
            Write-Log "INFO" "当前 WiFi [$currentSsid] 非托管校园网络，保持不动"
        }
        exit 0
    }

    # 状态 C: 已连 DX-WLAN -> 定时巡检直接秒退；事件/开机触发则进入下方 Portal 登录流程
    if ($isDx) {
        if ($PeriodicCheck) {
            exit 0
        }
    }

    # 状态 D: 已连 GD-WLAN (保底网络) -> 检查周围是否有 DX-WLAN > 手机热点
    if ($isFallback) {
        if (-not $EnableAutoPriority) {
            if (-not $PeriodicCheck) {
                Write-Log "INFO" "当前 WiFi [$currentSsid] 不是 [$WlanSsid]，且自动优选未开启，不处理"
            }
            exit 0
        }

        if ($RespectManualFallback -and (Test-IsManualFallbackConnection)) {
            if (-not $PeriodicCheck) {
                Write-Log "INFO" "检测到 [$currentSsid] 为手动连接，尊重手动选择保持连接不切换"
            }
            exit 0
        }

        $candidates = @($WlanSsid, $HotspotSsid) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        if ($candidates.Count -eq 0) { exit 0 }

        $savedProfiles = Get-SavedWlanProfiles
        $visibleSsids = Get-VisibleSsids
        $target = Find-BestSavedCandidate -Candidates $candidates -VisibleSsids $visibleSsids -SavedProfiles $savedProfiles

        if ($target) {
            Write-Log "INFO" "当前在 [$currentSsid]，检测到更高优先级网络 [$target]，正在自动切换..."
            if (Connect-TargetWifi -TargetSsid $target -TimeoutSec 8) {
                $currentSsid = Get-CurrentSsid
                Write-Log "OK" "已成功从 [$FallbackSsid] 切换至 [$currentSsid]"
                if (-not (Test-SsidEquals $currentSsid $WlanSsid)) {
                    # 若切换到了手机热点，直接完成退出，不碰 Portal
                    exit 0
                }
            } else {
                Write-Log "WARN" "尝试从 [$currentSsid] 切换至 [$target] 超时，下次巡检再试"
                exit 0
            }
        } else {
            if (-not $PeriodicCheck) {
                Write-Log "INFO" "当前在 [$currentSsid]，扫描到 $($visibleSsids.Count) 个可见网络 / $($savedProfiles.Count) 个已保存配置，未发现 [$($candidates -join ' / ')]，保持连接"
            }
            exit 0
        }
    }

    # 状态 E: 当前未连接任何 Wi-Fi -> 若开启自动优选，按 DX-WLAN > 手机热点 > GD-WLAN 尝试连接
    if ([string]::IsNullOrWhiteSpace($currentSsid)) {
        if (-not $EnableAutoPriority) {
            if (-not $WaitNetwork) {
                if (-not $PeriodicCheck) {
                    Write-Log "INFO" "当前未连接任何 WiFi，不处理"
                }
                exit 0
            }
        }

        $allCandidates = @($WlanSsid, $HotspotSsid, $FallbackSsid) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        $savedProfiles = Get-SavedWlanProfiles
        $maxLoops = if ($WaitNetwork) { 5 } else { 1 }

        $connectedTarget = $null
        for ($loop = 1; $loop -le $maxLoops; $loop++) {
            $nowSsid = Get-CurrentSsid
            if (-not [string]::IsNullOrWhiteSpace($nowSsid)) {
                $currentSsid = $nowSsid
                break
            }

            if ($EnableAutoPriority -and $allCandidates.Count -gt 0) {
                $visibleSsids = Get-VisibleSsids -SkipScan:($loop -gt 1)
                $target = Find-BestSavedCandidate -Candidates $allCandidates -VisibleSsids $visibleSsids -SavedProfiles $savedProfiles
                if ($target) {
                    Write-Log "INFO" "当前未连网，检测到可用网络 [$target]，正在自动连接..."
                    if (Connect-TargetWifi -TargetSsid $target -TimeoutSec 8) {
                        $currentSsid = Get-CurrentSsid
                        $connectedTarget = $currentSsid
                        if (Test-SsidEquals $currentSsid $FallbackSsid) {
                            [System.IO.File]::WriteAllText($ScriptFallbackMarker, [DateTime]::UtcNow.ToString("o"), [System.Text.Encoding]::UTF8)
                        }
                        Write-Log "OK" "已自动连接至 [$currentSsid]"
                        break
                    }
                }
            }

            if ($loop -lt $maxLoops) {
                Start-Sleep -Seconds 3
            }
        }

        if ([string]::IsNullOrWhiteSpace($currentSsid)) {
            if (-not $PeriodicCheck) {
                Write-Log "INFO" "未检测到可用校园网络或热点，退出"
            }
            exit 0
        }

        if (-not (Test-SsidEquals $currentSsid $WlanSsid)) {
            if ((Test-SsidEquals $currentSsid $FallbackSsid) -and $EnableAutoPriority) {
                # 刚自动连上保底网络，直接结束(下次事件/巡检若有更优信号会自动切)
                exit 0
            }
            exit 0
        }
    }

    # --- 2. 确保最终处于目标 DX-WLAN 才执行 Portal 在线检测与登录 ---
    if (-not [string]::IsNullOrWhiteSpace($WlanSsid) -and -not (Test-SsidEquals $currentSsid $WlanSsid)) {
        exit 0
    }

    function Test-Online {
        foreach ($check in $OnlineCheckUrls) {
            if ($check.OkBody) {
                # 带内容校验:劫持页虽返回 200 但不含 Success,不能算在线
                $body = (& curl.exe -s --max-time 3 $check.Url 2>$null) -join " "
                if ($body -like "*$($check.OkBody)*") { return $true }
            } else {
                $code = & curl.exe -s -o NUL -w "%{http_code}" --max-time 3 $check.Url 2>$null
                if ("$code" -eq "$($check.OkCode)") { return $true }
            }
        }
        return $false
    }

    function Wait-PortalReady {
        param([int]$TimeoutSec = 30)
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        while ((Get-Date) -lt $deadline) {
            $code = & curl.exe -s -o NUL -w "%{http_code}" --max-time 2 $PortalProbeUrl 2>$null
            if ("$code" -ne "000") { return $true }
            Start-Sleep -Seconds 1
        }
        return $false
    }

    # 快速在线探测(在线场景秒退)
    if (Test-Online) {
        Write-Log "INFO" "网络已在线,无需登录"
        exit 0
    }

    # 等待网络栈恢复(Portal 可达即恢复,避免盲等外网检测超时)
    if (-not (Wait-PortalReady -TimeoutSec 30)) {
        Write-Log "WARN" "等待 30 秒 Portal 仍不可达,网络栈可能未恢复,仍尝试登录"
    }

    # 二次确认离线(防快速探测误判)
    Start-Sleep -Seconds 1
    if (Test-Online) {
        Write-Log "INFO" "复检网络已在线,无需登录"
        exit 0
    }
    Write-Log "INFO" "确认离线,开始自动登录..."

    # --- 3. 提交登录(模拟浏览器表单,login 字段为 GBK 编码的“登录”)---
    $u = [System.Uri]::EscapeDataString($CampusUsername)
    $p = [System.Uri]::EscapeDataString($CampusPassword)
    $body = "wname=$u&wpwd=$p&login=%B5%C7%C2%BC"
    $responseText = ""

    for ($attempt = 1; $attempt -le 2; $attempt++) {
        $response = & curl.exe -s --max-time 10 -X POST -H "Content-Type: application/x-www-form-urlencoded" -d $body $PortalLoginUrl 2>$null
        $responseText = ($response -join " ")

        # --- 4. 登录后复查网络确认结果 ---
        Start-Sleep -Seconds 2
        if (Test-Online) {
            Write-Log "OK" "登录成功,网络已恢复(第 $attempt 次尝试)"
            exit 0
        }
        if ($attempt -eq 1) {
            Write-Log "WARN" "第 1 次登录尝试未见效,5 秒后重试(可能是开机后 Portal 未就绪)"
            Start-Sleep -Seconds 5
        }
    }

    $respSnippet = $responseText -replace "\s+", " "
    if ($respSnippet.Length -gt 300) { $respSnippet = $respSnippet.Substring(0, 300) }
    if ([string]::IsNullOrEmpty($respSnippet)) { $respSnippet = "(Portal 无响应)" }
    Write-Log "ERROR" "登录 2 次后仍无法上网,请检查账号密码是否正确。Portal 响应: $respSnippet"
    Show-FailureNotification -Title "DX-WLAN 校园网自动登录失败" -Message "连续 2 次尝试登录未成功，请检查校园网账号密码或认证状态（详见 logs 日志）。"
    exit 1
} finally {
    if ($hasLock) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    if ($mutex) {
        $mutex.Dispose()
    }
}
