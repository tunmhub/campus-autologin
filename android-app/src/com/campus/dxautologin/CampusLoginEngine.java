package com.campus.dxautologin;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.wifi.ScanResult;
import android.net.wifi.WifiConfiguration;
import android.net.wifi.WifiInfo;
import android.net.wifi.WifiManager;
import android.net.wifi.WifiNetworkSuggestion;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;

import java.io.BufferedReader;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

@SuppressWarnings("deprecation")
public class CampusLoginEngine {
    private static final String FAIL_CHANNEL_ID = "dx_login_failure_channel";
    private static final int FAIL_NOTIFICATION_ID = 2002;

    private static final ExecutorService EXECUTOR = Executors.newSingleThreadExecutor();
    private static final AtomicBoolean IS_RUNNING = new AtomicBoolean(false);
    private static volatile long lastOnlineLogTimeMs = 0L;
    private static volatile long lastSwitchAttemptTimeMs = 0L;

    // 手动连 GD 智能识别状态追踪字段
    private static volatile String lastConnectedSsid = null;
    private static volatile long lastConnectedTimeMs = 0L;
    private static volatile String lastLostSsid = null;
    private static volatile long lastLostTimeMs = 0L;
    private static volatile long lastFallbackLostTimeMs = 0L;
    private static volatile long lastAutoSwitchFromFallbackTimeMs = 0L;
    private static volatile long lastSelfConnectToFallbackTimeMs = 0L;

    public interface Callback {
        void onResult(boolean success, String summary);
    }

    public static void triggerAsync(final Context context, final String triggerSource, final boolean isManual, final Callback callback) {
        final Context appCtx = context.getApplicationContext();
        if (!isManual && !AppConfig.isAutoEnabled(appCtx)) {
            return;
        }
        if (!IS_RUNNING.compareAndSet(false, true)) {
            if (isManual) {
                notifyCallback(callback, false, "正在执行检测中，请稍候...");
            }
            return;
        }
        EXECUTOR.execute(new Runnable() {
            @Override
            public void run() {
                try {
                    runLoginFlow(appCtx, triggerSource, isManual, callback);
                } catch (Throwable t) {
                    AppConfig.appendLog(appCtx, "ERROR", "执行异常(" + triggerSource + "): " + t.getMessage());
                    if (isManual) {
                        notifyCallback(callback, false, "异常: " + t.getMessage());
                    }
                } finally {
                    IS_RUNNING.set(false);
                }
            }
        });
    }

    /**
     * 服务启动时同步当前已连 Wi-Fi 状态，避免从已连的 DX/热点手动切至 GD 时缺少前态
     */
    public static synchronized void syncCurrentWifiState(Context ctx) {
        if (ctx == null) return;
        Context appCtx = ctx.getApplicationContext();
        ConnectivityManager cm = (ConnectivityManager) appCtx.getSystemService(Context.CONNECTIVITY_SERVICE);
        if (findActiveWifiNetwork(cm) != null) {
            String ssid = getReadableSsid(appCtx);
            if (ssid != null) {
                lastConnectedSsid = ssid;
                lastConnectedTimeMs = System.currentTimeMillis();
            }
        }
    }

    public static void onWifiAvailable(Context ctx) {
        if (ctx == null) return;
        Context appCtx = ctx.getApplicationContext();
        evaluateTransition(appCtx, getReadableSsid(appCtx), false);
    }

    public static synchronized void onWifiLost(Context ctx) {
        if (ctx == null) return;
        Context appCtx = ctx.getApplicationContext();
        long now = System.currentTimeMillis();
        if (lastConnectedSsid != null) {
            lastLostSsid = lastConnectedSsid;
            lastLostTimeMs = now;
            String fallbackSsid = AppConfig.getFallbackSsid(appCtx);
            if (!fallbackSsid.isEmpty() && lastConnectedSsid.equalsIgnoreCase(fallbackSsid)) {
                lastFallbackLostTimeMs = now;
            }
            lastConnectedSsid = null;
        }
    }

    public static synchronized void clearManualFallbackLock(Context ctx) {
        if (ctx == null) return;
        Context appCtx = ctx.getApplicationContext();
        boolean wasLocked = AppConfig.isManualFallbackLocked(appCtx);
        AppConfig.setManualFallbackLocked(appCtx, false);
        lastAutoSwitchFromFallbackTimeMs = 0L;
        registerHighPrioritySuggestion(appCtx, AppConfig.getSsid(appCtx));
        if (wasLocked) {
            AppConfig.appendLog(appCtx, "INFO", "已手动解除留在 " + AppConfig.getFallbackSsid(appCtx) + " 锁定，恢复自动优选");
        }
    }

    private static synchronized void evaluateTransition(Context ctx, String currentSsid, boolean isManualTrigger) {
        String dxSsid = AppConfig.getSsid(ctx);
        String hotspotSsid = AppConfig.getHotspotSsid(ctx);
        String fallbackSsid = AppConfig.getFallbackSsid(ctx);
        long now = System.currentTimeMillis();

        if (isManualTrigger) {
            if (AppConfig.isManualFallbackLocked(ctx)) {
                AppConfig.setManualFallbackLocked(ctx, false);
                AppConfig.appendLog(ctx, "INFO", "手动触发检测，自动解除留在 " + fallbackSsid + " 锁定");
            }
            lastAutoSwitchFromFallbackTimeMs = 0L;
            return;
        }

        if (currentSsid == null) {
            if (AppConfig.isManualFallbackLocked(ctx) && lastFallbackLostTimeMs > 0 && (now - lastFallbackLostTimeMs > 60_000L)) {
                try {
                    WifiManager wm = (WifiManager) ctx.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
                    if (wm != null && wm.isWifiEnabled()) {
                        List<ScanResult> results = wm.getScanResults();
                        // 仅在 Wi-Fi 开启、能扫到周围信号且确实已无 GD-WLAN 信号时，才确认已离开覆盖区并解锁
                        if (results != null && !results.isEmpty() && !isSsidCurrentlyStrong(ctx, fallbackSsid, -90)) {
                            AppConfig.setManualFallbackLocked(ctx, false);
                            registerHighPrioritySuggestion(ctx, dxSsid);
                            AppConfig.appendLog(ctx, "INFO", "已离开 " + fallbackSsid + " 信号覆盖区，自动解除手动锁定");
                        }
                    }
                } catch (Throwable ignored) {}
            }
            return;
        }

        if (fallbackSsid.isEmpty() || !currentSsid.equalsIgnoreCase(fallbackSsid)) {
            lastConnectedSsid = currentSsid;
            lastConnectedTimeMs = now;
            lastFallbackLostTimeMs = 0L;
            if (AppConfig.isManualFallbackLocked(ctx)) {
                AppConfig.setManualFallbackLocked(ctx, false);
                registerHighPrioritySuggestion(ctx, dxSsid);
                AppConfig.appendLog(ctx, "INFO", "已连接至 [" + currentSsid + "]，自动解除留在 " + fallbackSsid + " 锁定");
            }
            return;
        }

        // 当前连接的是保底网络 (GD-WLAN)
        lastFallbackLostTimeMs = 0L;
        if (lastSelfConnectToFallbackTimeMs > 0 && (now - lastSelfConnectToFallbackTimeMs <= 15_000L)) {
            lastConnectedSsid = currentSsid;
            lastConnectedTimeMs = now;
            return;
        }

        if (!AppConfig.isManualFallbackLocked(ctx) && AppConfig.isRespectManualFallback(ctx) && isScreenInteractive(ctx)) {
            String prevHigher = null;
            if (isHigherManagedSsid(lastConnectedSsid, dxSsid, hotspotSsid)) {
                prevHigher = lastConnectedSsid;
            } else if (lastLostSsid != null && (now - lastLostTimeMs <= 25_000L)
                    && isHigherManagedSsid(lastLostSsid, dxSsid, hotspotSsid)) {
                prevHigher = lastLostSsid;
            }

            if (prevHigher != null && isSsidCurrentlyStrong(ctx, prevHigher, -78)) {
                AppConfig.setManualFallbackLocked(ctx, true);
                clearHighPrioritySuggestion(ctx, dxSsid);
                AppConfig.appendLog(ctx, "INFO", "检测到亮屏状态下从强信号 [" + prevHigher + "] 切至 [" + currentSsid + "]，判定为手动连接，锁定保持不切回");
            } else if (lastAutoSwitchFromFallbackTimeMs > 0 && (now - lastAutoSwitchFromFallbackTimeMs <= 120_000L)) {
                AppConfig.setManualFallbackLocked(ctx, true);
                clearHighPrioritySuggestion(ctx, dxSsid);
                AppConfig.appendLog(ctx, "INFO", "检测到自动切换后用户手动切回 [" + currentSsid + "]，尊重手动选择保持连接不切回");
            }
        }

        lastConnectedSsid = currentSsid;
        lastConnectedTimeMs = now;
    }

    private static boolean isHigherManagedSsid(String ssid, String dxSsid, String hotspotSsid) {
        if (ssid == null || ssid.trim().isEmpty()) return false;
        return (!dxSsid.isEmpty() && ssid.equalsIgnoreCase(dxSsid))
                || (!hotspotSsid.isEmpty() && ssid.equalsIgnoreCase(hotspotSsid));
    }

    private static boolean isScreenInteractive(Context ctx) {
        try {
            PowerManager pm = (PowerManager) ctx.getSystemService(Context.POWER_SERVICE);
            return pm == null || pm.isInteractive();
        } catch (Throwable ignored) {
            return true;
        }
    }

    private static boolean isSsidCurrentlyStrong(Context ctx, String targetSsid, int minDbm) {
        if (targetSsid == null || targetSsid.trim().isEmpty()) return false;
        try {
            WifiManager wm = (WifiManager) ctx.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
            if (wm == null || !wm.isWifiEnabled()) return false;
            List<ScanResult> results = wm.getScanResults();
            if (results != null) {
                for (ScanResult sr : results) {
                    if (sr != null && sr.SSID != null && sr.SSID.equalsIgnoreCase(targetSsid.trim()) && sr.level >= minDbm) {
                        return true;
                    }
                }
            }
        } catch (Throwable ignored) {}
        return false;
    }

    /**
     * 仅在“未连任何 Wi-Fi”或“当前连在保底网络(GD-WLAN)且未被手动锁定”时才需要主动扫描切换；
     * 已连 DX-WLAN、手机热点、手动留在 GD-WLAN 或其他家庭 Wi-Fi 时返回 false，零扫描零打断。
     */
    public static boolean shouldPeriodicScan(Context ctx) {
        if (!AppConfig.isAutoEnabled(ctx) || !AppConfig.isPreferDxEnabled(ctx)) {
            return false;
        }
        if (AppConfig.isRespectManualFallback(ctx) && AppConfig.isManualFallbackLocked(ctx)) {
            return false;
        }
        ConnectivityManager cm = (ConnectivityManager) ctx.getSystemService(Context.CONNECTIVITY_SERVICE);
        Network wifiNetwork = findActiveWifiNetwork(cm);
        if (wifiNetwork == null) {
            return true;
        }
        String currentSsid = getReadableSsid(ctx);
        String fallbackSsid = AppConfig.getFallbackSsid(ctx);
        if (currentSsid != null && !fallbackSsid.isEmpty() && currentSsid.equalsIgnoreCase(fallbackSsid)) {
            if (AppConfig.isRespectManualFallback(ctx) && AppConfig.isManualFallbackLocked(ctx)) {
                return false;
            }
            return true;
        }
        return false;
    }

    private static void runLoginFlow(Context ctx, String source, boolean isManual, Callback callback) {
        String username = AppConfig.getUsername(ctx);
        String password = AppConfig.getPassword(ctx);
        String dxSsid = AppConfig.getSsid(ctx);
        String hotspotSsid = AppConfig.getHotspotSsid(ctx);
        String fallbackSsid = AppConfig.getFallbackSsid(ctx);
        String loginUrl = AppConfig.getLoginUrl(ctx);
        String probeUrl = AppConfig.getProbeUrl(ctx);
        boolean autoSwitch = AppConfig.isPreferDxEnabled(ctx);

        if (username.isEmpty() || password.isEmpty()) {
            AppConfig.appendLog(ctx, "ERROR", "账号或密码为空，请先打开 DX校园网设置 填写");
            showFailureNotification(ctx, "账号或密码为空，请打开 DX校园网设置 填写。");
            notifyCallback(callback, false, "账号或密码为空");
            return;
        }

        ConnectivityManager cm = (ConnectivityManager) ctx.getSystemService(Context.CONNECTIVITY_SERVICE);
        Network wifiNetwork = findActiveWifiNetwork(cm);
        String currentSsid = (wifiNetwork != null) ? getReadableSsid(ctx) : null;

        evaluateTransition(ctx, currentSsid, isManual);

        // 仅在未处于“手动留在 GD”锁定时，才向系统注册 DX-WLAN 高优先级建议
        if (!(AppConfig.isRespectManualFallback(ctx) && AppConfig.isManualFallbackLocked(ctx))) {
            registerHighPrioritySuggestion(ctx, dxSsid);
        }

        // 场景 A：当前未连接任何 Wi-Fi -> 按 DX > 热点 > GD 尝试连接最高优先级可见网络
        if (wifiNetwork == null) {
            if (AppConfig.isRespectManualFallback(ctx) && AppConfig.isManualFallbackLocked(ctx)) {
                // 手动锁定留在 GD-WLAN 期间，即使遇 AP 漫游闪断或休眠重连也按兵不动，绝不抢连热点或 DX
                return;
            }
            if (autoSwitch) {
                List<String> allCandidates = AppConfig.getPriorityList(ctx);
                ScanResult best = findBestVisibleResult(ctx, allCandidates);
                if (best != null) {
                    AppConfig.appendLog(ctx, "INFO", "[" + source + "] 当前未连 Wi-Fi，检测到可用网络 [" + best.SSID + "]，尝试自动连接...");
                    boolean switched = switchToTargetWifi(ctx, best.SSID, isOpenSecurity(best));
                    if (switched) {
                        Network connectedNet = waitForWifiConnected(cm, ctx, best.SSID, 8000);
                        if (connectedNet != null) {
                            wifiNetwork = connectedNet;
                            currentSsid = getReadableSsid(ctx);
                            lastConnectedSsid = currentSsid != null ? currentSsid : best.SSID;
                            lastConnectedTimeMs = System.currentTimeMillis();
                            if (!fallbackSsid.isEmpty() && best.SSID.equalsIgnoreCase(fallbackSsid)) {
                                lastSelfConnectToFallbackTimeMs = System.currentTimeMillis();
                            }
                            AppConfig.appendLog(ctx, "OK", "[" + source + "] 已自动连接至 [" + best.SSID + "]");
                            if (!dxSsid.isEmpty() && !best.SSID.equalsIgnoreCase(dxSsid)) {
                                notifyCallback(callback, true, "已自动连接 " + best.SSID);
                                return;
                            }
                        }
                    }
                }
            }
            if (wifiNetwork == null) {
                if (isManual) {
                    AppConfig.appendLog(ctx, "INFO", "[" + source + "] 当前未连接任何 Wi-Fi");
                    notifyCallback(callback, false, "当前未连接 Wi-Fi");
                }
                return;
            }
        }

        // 场景 B：当前已连手机热点 -> 保持连接，绝不切走、绝不扫描
        if (currentSsid != null && !hotspotSsid.isEmpty() && currentSsid.equalsIgnoreCase(hotspotSsid)) {
            if (isManual) {
                AppConfig.appendLog(ctx, "INFO", "[" + source + "] 当前已连接手机热点 [" + currentSsid + "]，保持连接不切换");
                notifyCallback(callback, true, "当前已连手机热点 (" + currentSsid + ")，保持连接不切换");
            }
            return;
        }

        // 场景 C：当前已连保底公共网络 (GD-WLAN) -> 扫描周围是否有 DX-WLAN > 手机热点
        if (currentSsid != null && !fallbackSsid.isEmpty() && currentSsid.equalsIgnoreCase(fallbackSsid)) {
            if (!autoSwitch) {
                if (isManual) {
                    AppConfig.appendLog(ctx, "INFO", "[" + source + "] 当前 Wi-Fi [" + currentSsid + "] 非 [" + dxSsid + "]，自动切换未开启");
                    notifyCallback(callback, false, "当前 Wi-Fi (" + currentSsid + ") 不是 " + dxSsid);
                }
                return;
            }

            if (AppConfig.isRespectManualFallback(ctx) && AppConfig.isManualFallbackLocked(ctx)) {
                return;
            }

            List<String> higherCandidates = new ArrayList<>();
            if (!dxSsid.isEmpty()) higherCandidates.add(dxSsid);
            if (!hotspotSsid.isEmpty() && !hotspotSsid.equalsIgnoreCase(dxSsid)) higherCandidates.add(hotspotSsid);

            ScanResult bestHigher = findBestVisibleResult(ctx, higherCandidates);
            if (bestHigher != null) {
                long now = System.currentTimeMillis();
                if (isManual || (now - lastSwitchAttemptTimeMs > 15_000L)) {
                    lastSwitchAttemptTimeMs = now;
                    lastAutoSwitchFromFallbackTimeMs = now;
                    AppConfig.appendLog(ctx, "INFO", "[" + source + "] 当前连在 [" + currentSsid + "]，检测到 [" + bestHigher.SSID + "] 信号，正在自动切换...");
                    boolean switched = switchToTargetWifi(ctx, bestHigher.SSID, isOpenSecurity(bestHigher));
                    if (switched) {
                        Network newWifi = waitForWifiConnected(cm, ctx, bestHigher.SSID, 8000);
                        if (newWifi != null) {
                            wifiNetwork = newWifi;
                            currentSsid = getReadableSsid(ctx);
                            lastConnectedSsid = currentSsid != null ? currentSsid : bestHigher.SSID;
                            lastConnectedTimeMs = System.currentTimeMillis();
                            AppConfig.appendLog(ctx, "OK", "[" + source + "] 已成功从 [" + fallbackSsid + "] 切换至 [" + bestHigher.SSID + "]");
                            if (!dxSsid.isEmpty() && !bestHigher.SSID.equalsIgnoreCase(dxSsid)) {
                                // 切换到手机热点后直接结束，无需执行校园网 Portal 登录
                                notifyCallback(callback, true, "已自动切换至手机热点 " + bestHigher.SSID);
                                return;
                            }
                        } else {
                            AppConfig.appendLog(ctx, "WARN", "[" + source + "] 已发起切换至 [" + bestHigher.SSID + "]，等待系统完成连接（建议关闭鸿蒙 WLAN+）");
                            if (isManual) {
                                notifyCallback(callback, false, "已发起切换到 " + bestHigher.SSID + "，若未切过去请关闭鸿蒙 WLAN+");
                            }
                            return;
                        }
                    } else {
                        if (isManual) {
                            notifyCallback(callback, false, "切换到 " + bestHigher.SSID + " 未成功，请检查是否已保存热点密码并关闭 WLAN+");
                        }
                        return;
                    }
                } else {
                    return;
                }
            } else {
                if (isManual) {
                    AppConfig.appendLog(ctx, "INFO", "[" + source + "] 当前连在 [" + currentSsid + "]，周围未发现 DX 或手机热点，保持连接");
                    notifyCallback(callback, true, "当前连在 " + currentSsid + "（周围无 DX/热点信号，保持连接）");
                }
                return;
            }
        }

        // 场景 D：已连其他非托管 Wi-Fi（如家庭 Wi-Fi）-> 绝不切换
        if (currentSsid != null && !dxSsid.isEmpty() && !currentSsid.equalsIgnoreCase(dxSsid)) {
            if (isManual) {
                AppConfig.appendLog(ctx, "INFO", "[" + source + "] 当前 Wi-Fi [" + currentSsid + "] 非托管校园网络，保持连接");
                notifyCallback(callback, true, "当前连在 " + currentSsid + "（非校园网，保持连接）");
            }
            return;
        }

        // 场景 E：当前已连 DX-WLAN（或因无定位权限导致 currentSsid == null，交由内网网关 172.18.0.11 兜底识别）
        if (isWifiOnline(wifiNetwork)) {
            long now = System.currentTimeMillis();
            if (isManual || (now - lastOnlineLogTimeMs > 120_000L)) {
                lastOnlineLogTimeMs = now;
                AppConfig.appendLog(ctx, "INFO", "[" + source + "] DX-WLAN 网络已在线，无需重复登录");
            }
            if (cm != null) {
                try {
                    cm.reportNetworkConnectivity(wifiNetwork, true);
                } catch (Throwable ignored) {}
            }
            notifyCallback(callback, true, "当前 DX-WLAN 已在线，无需登录");
            return;
        }

        // 探测内网网关 http://172.18.0.11/ 是否可达
        if (!waitForPortalReachable(wifiNetwork, probeUrl, isManual ? 6000 : 12000)) {
            if (isManual) {
                AppConfig.appendLog(ctx, "WARN", "[" + source + "] 校园网网关 (172.18.0.11) 不可达，当前不在宿舍 DX-WLAN 网络下");
                notifyCallback(callback, false, "未检测到校园网网关 (172.18.0.11)，当前不在 DX-WLAN 下");
            }
            return;
        }

        // 二次确认离线（防连网瞬间抖动误判）
        sleepQuietly(800);
        if (isWifiOnline(wifiNetwork)) {
            AppConfig.appendLog(ctx, "INFO", "[" + source + "] 复检网络已在线，无需登录");
            notifyCallback(callback, true, "网络已在线");
            return;
        }

        AppConfig.appendLog(ctx, "INFO", "[" + source + "] 检测到 DX-WLAN 离线，开始自动登录...");

        // 提交 Dr.COM 表单登录
        String lastResponseSnippet = "";
        for (int attempt = 1; attempt <= 2; attempt++) {
            lastResponseSnippet = sendPortalLoginPost(wifiNetwork, loginUrl, username, password);
            sleepQuietly(1500);

            if (isWifiOnline(wifiNetwork)) {
                AppConfig.appendLog(ctx, "OK", "[" + source + "] 登录成功，网络已恢复（第 " + attempt + " 次尝试）");
                if (cm != null) {
                    try {
                        cm.reportNetworkConnectivity(wifiNetwork, true);
                    } catch (Throwable ignored) {}
                }
                notifyCallback(callback, true, "登录成功，网络已恢复！");
                return;
            }

            if (attempt == 1) {
                AppConfig.appendLog(ctx, "WARN", "[" + source + "] 第 1 次登录尝试未生效，3 秒后重试...");
                sleepQuietly(3000);
            }
        }

        if (lastResponseSnippet.isEmpty()) {
            lastResponseSnippet = "(Portal 无响应)";
        } else if (lastResponseSnippet.length() > 160) {
            lastResponseSnippet = lastResponseSnippet.substring(0, 160);
        }
        String errMsg = "连续 2 次尝试登录仍无法上网，请检查账号密码或校园网状态。响应: " + lastResponseSnippet;
        AppConfig.appendLog(ctx, "ERROR", "[" + source + "] " + errMsg);
        showFailureNotification(ctx, "连续 2 次登录未成功，请检查校园网账号密码或认证状态。");
        notifyCallback(callback, false, "登录失败，请检查账号密码或查看日志");
    }

    /**
     * 按优先级列表扫描并返回周围信号强度合格 (>= -84 dBm) 的最高优先级可见网络
     */
    private static ScanResult findBestVisibleResult(Context ctx, List<String> candidates) {
        if (candidates == null || candidates.isEmpty()) return null;
        try {
            WifiManager wm = (WifiManager) ctx.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
            if (wm == null || !wm.isWifiEnabled()) return null;

            try {
                wm.startScan();
            } catch (Throwable ignored) {}

            List<ScanResult> results = wm.getScanResults();
            if (results == null || results.isEmpty()) return null;

            for (String target : candidates) {
                if (target == null || target.trim().isEmpty()) continue;
                ScanResult strongest = null;
                for (ScanResult sr : results) {
                    if (sr != null && sr.SSID != null && sr.SSID.equalsIgnoreCase(target.trim()) && sr.level >= -84) {
                        if (strongest == null || sr.level > strongest.level) {
                            strongest = sr;
                        }
                    }
                }
                if (strongest != null) {
                    return strongest;
                }
            }
        } catch (Throwable ignored) {}
        return null;
    }

    private static boolean isOpenSecurity(ScanResult sr) {
        if (sr == null || sr.capabilities == null) return false;
        String cap = sr.capabilities.toUpperCase(Locale.ROOT);
        return !cap.contains("WPA") && !cap.contains("WEP") && !cap.contains("PSK")
                && !cap.contains("SAE") && !cap.contains("EAP") && !cap.contains("RSN");
    }

    /**
     * 切换到指定 Wi-Fi：优先复用系统已保存配置；仅开放网络允许自动新建无密码配置，
     * 加密热点（如手机热点）若未在系统保存过密码则绝不覆盖，只记明确提示。
     */
    private static boolean switchToTargetWifi(Context ctx, String targetSsid, boolean isOpenNetwork) {
        try {
            WifiManager wm = (WifiManager) ctx.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
            if (wm == null) return false;

            String quotedSsid = "\"" + targetSsid + "\"";
            int targetNetId = -1;

            List<WifiConfiguration> configs = null;
            try {
                configs = wm.getConfiguredNetworks();
            } catch (Throwable ignored) {}

            if (configs != null) {
                for (WifiConfiguration cfg : configs) {
                    if (cfg != null && cfg.SSID != null &&
                            (cfg.SSID.equalsIgnoreCase(quotedSsid) || cfg.SSID.equalsIgnoreCase(targetSsid))) {
                        targetNetId = cfg.networkId;
                        cfg.priority = 99999;
                        try {
                            wm.updateNetwork(cfg);
                        } catch (Throwable ignored) {}
                        break;
                    }
                }
            }

            if (targetNetId == -1) {
                if (!isOpenNetwork) {
                    AppConfig.appendLog(ctx, "WARN", "未在系统找到加密热点 [" + targetSsid + "] 的已保存配置，请先在平板 WLAN 设置中手动连过一次该热点以保存密码");
                    return false;
                }
                WifiConfiguration openCfg = new WifiConfiguration();
                openCfg.SSID = quotedSsid;
                openCfg.allowedKeyManagement.set(WifiConfiguration.KeyMgmt.NONE);
                openCfg.priority = 99999;
                try {
                    targetNetId = wm.addNetwork(openCfg);
                } catch (Throwable ignored) {}
            }

            if (targetNetId != -1) {
                wm.disconnect();
                boolean enabled = wm.enableNetwork(targetNetId, true);
                wm.reconnect();
                return enabled;
            }
        } catch (Throwable ignored) {}
        return false;
    }

    private static void registerHighPrioritySuggestion(Context ctx, String openCampusSsid) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && openCampusSsid != null && !openCampusSsid.isEmpty()) {
            try {
                WifiManager wm = (WifiManager) ctx.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
                if (wm == null) return;
                WifiNetworkSuggestion suggestion = new WifiNetworkSuggestion.Builder()
                        .setSsid(openCampusSsid)
                        .setPriority(1000)
                        .setIsAppInteractionRequired(false)
                        .build();
                List<WifiNetworkSuggestion> list = new ArrayList<>();
                list.add(suggestion);
                wm.addNetworkSuggestions(list);
            } catch (Throwable ignored) {}
        }
    }

    private static void clearHighPrioritySuggestion(Context ctx, String openCampusSsid) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && openCampusSsid != null && !openCampusSsid.isEmpty()) {
            try {
                WifiManager wm = (WifiManager) ctx.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
                if (wm == null) return;
                WifiNetworkSuggestion suggestion = new WifiNetworkSuggestion.Builder()
                        .setSsid(openCampusSsid)
                        .setPriority(1000)
                        .setIsAppInteractionRequired(false)
                        .build();
                List<WifiNetworkSuggestion> list = new ArrayList<>();
                list.add(suggestion);
                wm.removeNetworkSuggestions(list);
            } catch (Throwable ignored) {}
        }
    }

    private static Network waitForWifiConnected(ConnectivityManager cm, Context ctx, String targetSsid, long timeoutMs) {
        long deadline = System.currentTimeMillis() + timeoutMs;
        while (System.currentTimeMillis() < deadline) {
            sleepQuietly(600);
            Network net = findActiveWifiNetwork(cm);
            if (net != null) {
                String ssid = getReadableSsid(ctx);
                if (ssid != null && ssid.equalsIgnoreCase(targetSsid)) {
                    return net;
                }
            }
        }
        return null;
    }

    public static Network findActiveWifiNetwork(ConnectivityManager cm) {
        if (cm == null) return null;
        try {
            Network[] networks = cm.getAllNetworks();
            if (networks != null) {
                for (Network net : networks) {
                    NetworkCapabilities caps = cm.getNetworkCapabilities(net);
                    if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                        return net;
                    }
                }
            }
        } catch (Throwable ignored) {}
        return null;
    }

    public static String getReadableSsid(Context ctx) {
        try {
            WifiManager wm = (WifiManager) ctx.getApplicationContext().getSystemService(Context.WIFI_SERVICE);
            if (wm != null) {
                WifiInfo info = wm.getConnectionInfo();
                if (info != null) {
                    String ssid = info.getSSID();
                    if (ssid != null) {
                        if (ssid.startsWith("\"") && ssid.endsWith("\"") && ssid.length() >= 2) {
                            ssid = ssid.substring(1, ssid.length() - 1);
                        }
                        if (!ssid.isEmpty() && !"<unknown ssid>".equalsIgnoreCase(ssid)) {
                            return ssid;
                        }
                    }
                }
            }
        } catch (Throwable ignored) {}
        return null;
    }

    private static boolean isWifiOnline(Network wifiNetwork) {
        if (checkHttp204(wifiNetwork, "http://connect.rom.miui.com/generate_204")) {
            return true;
        }
        if (checkHttp204(wifiNetwork, "http://www.gstatic.com/generate_204")) {
            return true;
        }
        return checkCaptiveApple(wifiNetwork, "http://captive.apple.com/hotspot-detect.html");
    }

    private static boolean checkHttp204(Network network, String urlStr) {
        HttpURLConnection conn = null;
        try {
            URL url = new URL(urlStr);
            conn = (HttpURLConnection) network.openConnection(url);
            conn.setInstanceFollowRedirects(false);
            conn.setConnectTimeout(2500);
            conn.setReadTimeout(2500);
            conn.setUseCaches(false);
            int code = conn.getResponseCode();
            return code == 204;
        } catch (Throwable ignored) {
            return false;
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    private static boolean checkCaptiveApple(Network network, String urlStr) {
        HttpURLConnection conn = null;
        try {
            URL url = new URL(urlStr);
            conn = (HttpURLConnection) network.openConnection(url);
            conn.setInstanceFollowRedirects(false);
            conn.setConnectTimeout(2500);
            conn.setReadTimeout(2500);
            conn.setUseCaches(false);
            int code = conn.getResponseCode();
            if (code != 200) return false;
            String body = readStream(conn.getInputStream());
            return body.contains("Success");
        } catch (Throwable ignored) {
            return false;
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    private static boolean waitForPortalReachable(Network network, String probeUrl, long timeoutMs) {
        long deadline = System.currentTimeMillis() + timeoutMs;
        while (System.currentTimeMillis() < deadline) {
            HttpURLConnection conn = null;
            try {
                URL url = new URL(probeUrl);
                conn = (HttpURLConnection) network.openConnection(url);
                conn.setInstanceFollowRedirects(false);
                conn.setConnectTimeout(1500);
                conn.setReadTimeout(1500);
                int code = conn.getResponseCode();
                if (code > 0) {
                    return true;
                }
            } catch (Throwable ignored) {
            } finally {
                if (conn != null) conn.disconnect();
            }
            sleepQuietly(1000);
        }
        return false;
    }

    private static String sendPortalLoginPost(Network network, String loginUrl, String username, String password) {
        HttpURLConnection conn = null;
        try {
            String u = URLEncoder.encode(username, "UTF-8");
            String p = URLEncoder.encode(password, "UTF-8");
            String body = "wname=" + u + "&wpwd=" + p + "&login=%B5%C7%C2%BC";
            byte[] postBytes = body.getBytes(StandardCharsets.UTF_8);

            URL url = new URL(loginUrl);
            conn = (HttpURLConnection) network.openConnection(url);
            conn.setRequestMethod("POST");
            conn.setDoOutput(true);
            conn.setInstanceFollowRedirects(true);
            conn.setConnectTimeout(5000);
            conn.setReadTimeout(5000);
            conn.setRequestProperty("Content-Type", "application/x-www-form-urlencoded");
            conn.setRequestProperty("User-Agent", "Mozilla/5.0 (Linux; HarmonyOS 4.2; Tablet) AppleWebKit/537.36");
            conn.setFixedLengthStreamingMode(postBytes.length);

            try (OutputStream os = conn.getOutputStream()) {
                os.write(postBytes);
                os.flush();
            }

            int code = conn.getResponseCode();
            InputStream is = (code >= 200 && code < 400) ? conn.getInputStream() : conn.getErrorStream();
            return readStream(is).replaceAll("\\s+", " ").trim();
        } catch (Throwable e) {
            return "请求异常: " + e.getMessage();
        } finally {
            if (conn != null) conn.disconnect();
        }
    }

    private static String readStream(InputStream is) {
        if (is == null) return "";
        StringBuilder sb = new StringBuilder();
        try (BufferedReader reader = new BufferedReader(new InputStreamReader(is, StandardCharsets.UTF_8))) {
            char[] buf = new char[512];
            int n;
            while ((n = reader.read(buf)) != -1 && sb.length() < 1024) {
                sb.append(buf, 0, n);
            }
        } catch (Throwable ignored) {}
        return sb.toString();
    }

    private static void showFailureNotification(Context ctx, String message) {
        try {
            NotificationManager nm = (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
            if (nm == null) return;

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                NotificationChannel channel = new NotificationChannel(
                        FAIL_CHANNEL_ID,
                        "校园网登录失败提醒",
                        NotificationManager.IMPORTANCE_HIGH
                );
                channel.setDescription("仅在校园网连续自动登录失败时提醒");
                nm.createNotificationChannel(channel);
            }

            Intent intent = new Intent(ctx, MainActivity.class);
            intent.setFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
            int flags = PendingIntent.FLAG_UPDATE_CURRENT;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                flags |= PendingIntent.FLAG_IMMUTABLE;
            }
            PendingIntent pi = PendingIntent.getActivity(ctx, 0, intent, flags);

            Notification.Builder builder = (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                    ? new Notification.Builder(ctx, FAIL_CHANNEL_ID)
                    : new Notification.Builder(ctx);

            builder.setSmallIcon(R.drawable.ic_tile)
                    .setContentTitle("DX-WLAN 校园网自动登录失败")
                    .setContentText(message)
                    .setContentIntent(pi)
                    .setAutoCancel(true);

            nm.notify(FAIL_NOTIFICATION_ID, builder.build());
        } catch (Throwable ignored) {}
    }

    private static void notifyCallback(final Callback callback, final boolean success, final String summary) {
        if (callback == null) return;
        new Handler(Looper.getMainLooper()).post(new Runnable() {
            @Override
            public void run() {
                callback.onResult(success, summary);
            }
        });
    }

    private static void sleepQuietly(long ms) {
        try {
            Thread.sleep(ms);
        } catch (InterruptedException ignored) {
            Thread.currentThread().interrupt();
        }
    }
}
