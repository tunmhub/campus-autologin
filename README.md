# 校园网自动登录工具

支持 **Windows 电脑端** 与 **鸿蒙 4.2 / Android 平板端** 的校园网 (`DX-WLAN` / Dr.COM) 自动静默登录工具，内置 **三级 Wi-Fi 优选切换**（`DX-WLAN` > `手机热点` > `GD-WLAN`）：

- **连在 `DX-WLAN`**：自动静默完成 Portal 认证（零黑窗、不打断当前屏幕）。
- **连在手机热点**：保持稳定连接，绝不切走、不扫描、不打断游戏/下载。
- **连在 `GD-WLAN` 或未连网**：
  - 若由系统默认自动连上 `GD-WLAN`（或开机未连网）：自动检测周围信号，发现 `DX-WLAN` 时立刻切过去并完成登录；未发现 `DX-WLAN` 但检测到你的手机热点开启时，自动切到手机热点。
  - **手动连接智能识别**（Windows & 鸿蒙平板双端均支持）：Windows 端通过系统连接模式识别手动点连；鸿蒙平板端通过亮屏强信号切换/防拉回检测识别手动切回 `GD-WLAN`，锁定期间保持在 `GD-WLAN` 不强行拉回，直到切回其他网络或离开后自动恢复优选。

---

## Windows 电脑端快速开始

1. 复制 [config.example.ps1](config.example.ps1) 为 `config.ps1`（已被 `.gitignore` 忽略，安全保存在本地），填写配置：

```powershell
$CampusUsername = "你的校园网账号"
$CampusPassword = "你的校园网密码"

$WlanSsid = "DX-WLAN"
$HotspotSsid = "你的手机热点名" # 留空表示不启用热点自动切换
$FallbackSsid = "GD-WLAN"
$EnableAutoPriority = $true
$RespectManualFallback = $true # 手动连接 GD-WLAN 时尊重手动选择，不强制拉回 DX/热点
```

2. 运行一次 [install_task.ps1](install_task.ps1) 注册计划任务并同步系统 Wi-Fi 优先级：

```powershell
powershell -ExecutionPolicy Bypass -File .\install_task.ps1
```

### Windows 端核心机制

- **彻底零黑窗**：三个计划任务全部通过 `wscript.exe` 调用 [run_hidden.vbs](run_hidden.vbs) 以 `SW_HIDE` 运行。
- **系统底层优先级同步**：`install_task.ps1` 自动配置 `DX-WLAN (优先级1)` > `手机热点 (优先级2)` > `GD-WLAN (优先级3)`，并统一关闭系统原生 `autoSwitch`，切换策略完全交由脚本智能控制。
- **三路无感触发**：
  - `CampusAutoLogin-NetEvent`：XPath 仅监听 `DX-WLAN` 与 `GD-WLAN` 连接事件（屏蔽加速器和家庭 Wi-Fi）。
  - `CampusAutoLogin-Logon`：开机登录桌面 + 锁屏解锁瞬间兜底检测。
  - `CampusAutoLogin-PriorityWatch`：每 1 分钟轻量巡检；**仅在 `GD-WLAN` 或断网时**调用 `wlanapi.dll` 原生扫描检查 `DX-WLAN` 与手机热点，**已连 `DX-WLAN`、`手机热点` 或家庭 Wi-Fi 时 0.03 秒零扫描退出**。

---

## 鸿蒙 4.2 / Android 平板端

请直接下载 Release 中的 `DX校园网自动登录_鸿蒙专版.apk` 安装使用，详细权限与鸿蒙「WLAN+ / 智慧场景」配置见 [android-autologin-guide.md](android-autologin-guide.md)。

---

## 目录结构

| 文件 | 作用 |
|---|---|
| `config.example.ps1` | 开源配置模板（复制为 `config.ps1` 后填写账号与热点名称） |
| `run_hidden.vbs` | VBS 隐藏窗口启动器：彻底消除控制台黑窗闪烁 |
| `auto_login.ps1` | Windows 主脚本：状态机切网 + 两轮在线检测 + Dr.COM 登录 + 失败通知 |
| `install_task.ps1` | 同步系统 Wi-Fi 优先级并注册三个计划任务 |
| `android-app/` | 鸿蒙 4.2 / Android 原生 APK 源码与单命令行打包脚本 `build_apk.ps1` |
| `DX校园网自动登录_鸿蒙专版.apk` | 脱敏通用版安装包（开源版本，首次打开界面填写账号与热点名） |
| `android-autologin-guide.md` | 平板安装、关闭 WLAN+ 与智慧场景保活指南 |

---

## 手动测试与常用命令

立即触发一次巡检或登录测试：

```powershell
Start-ScheduledTask -TaskName "CampusAutoLogin-PriorityWatch"
Start-ScheduledTask -TaskName "CampusAutoLogin-Logon"
```

查看今日日志：

```powershell
Get-Content ".\logs\autologin_$(Get-Date -Format yyyyMMdd).log" -Tail 20
```

重新编译 APK：

```powershell
.\android-app\build_apk.ps1           # 生成脱敏开源版
.\android-app\build_apk.ps1 -Personal # 若本地存在 config.ps1，注入个人配置生成自用版（不上传 Git）
```
