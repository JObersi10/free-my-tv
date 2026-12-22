package com.gathin.tvhome;

import android.app.Notification;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;

import java.io.BufferedReader;
import java.io.File;
import java.io.InputStreamReader;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;

/**
 * HomeRedirectService's job (the Home redirect only, not its button/keycode redirects — see below), for
 * Fire OS 6 (Android 7.1) specifically. github.com/dyascj/FireFrame independently hit, and documented, the
 * same wall: Fire OS 6 never starts a third-party accessibility service at all — not "doesn't deliver
 * events to it", the service's own onCreate/onServiceConnected never run — so HomeRedirectService (an
 * AccessibilityService) does nothing there whatsoever. FireFrame's HomeWatcher.java is the same fix this
 * mirrors: Fire OS still writes every activity that comes to the front to the system's own event log, so
 * this tails that log (READ_LOGS, already declared for HomeRedirectService's own keycode watcher) instead
 * of TYPE_WINDOW_STATE_CHANGED. Unlike FireFrame's version, it hands the destination off through
 * BlackoutActivity (already built here for exactly this) rather than a persistent SYSTEM_ALERT_WINDOW
 * overlay — one fewer sensitive permission, and this project's own established way of masking a transition.
 *
 * Deliberately scoped to the Home redirect only. HomeRedirectService's quick-app-button window-watch and
 * keycode-based redirects are NOT ported here, to keep this fallback's surface small; a Fire OS 6 device
 * that wants those still needs the accessibility path to somehow run, which on that OS it can't. A CEC
 * remote with no Home button reaching this device (FireFrame's "Back brings it back" case) isn't handled
 * either, for the same reason — both are real gaps, left for a later pass once this core piece is confirmed
 * working on real Fire OS 6 hardware.
 *
 * Never started unless wanted() is true (SDK_INT < 26): on every other Fire OS version this class is
 * untouched and HomeRedirectService is the only thing running, exactly as before this file existed.
 */
public class HomeWatcherService extends Service {
    private static final String TAG = "HomeWatcher";
    private static final String AMAZON_LAUNCHER = "com.amazon.tv.launcher";
    private static final String AMAZON_HOME = "HomeActivity";
    private static final String[] SETTINGS_APPS = {"com.amazon.tv.settings", "com.amazon.tv.quicksettings"};
    private static final long SETTINGS_GRACE_MS = 2000;
    private static final long BOOT_WINDOW_MS = 3 * 60_000;
    // Keep in step with HomeRedirectService.ACTION_PAUSE / its own pause duration: both classes answer the
    // same broadcast from FreeMyTV's Fire TV Home shortcut, but only one of them is ever alive on a given
    // Fire OS version, so there's no shared state to synchronize — just the same contract.
    private static final String ACTION_PAUSE = "com.gathin.tvhome.PAUSE_REDIRECT";
    private static final long PAUSE_MS = 45_000;
    private static final String REDIRECT_PACKAGE = "io.freemytv";
    private static final String REDIRECT_ACTIVITY = "io.freemytv.HomeActivity";

    private static HomeWatcherService running;

    /** Only where HomeRedirectService's accessibility path can't run at all. */
    static boolean wanted() {
        return Build.VERSION.SDK_INT < 26;
    }

    /** Idempotent: safe to call every time the app would otherwise rely on the accessibility service. */
    static void start(Context c) {
        if (!wanted() || running != null) return;
        try {
            c.startService(new Intent(c, HomeWatcherService.class));
        } catch (RuntimeException e) {
            Log.w(TAG, "couldn't start: " + e);
        }
    }

    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable redirect = this::openLauncher;
    private long settingsSeenAt = -SETTINGS_GRACE_MS;
    private long pausedUntil = 0;
    private volatile boolean stopped;
    private volatile Process eventsProcess;
    private Thread eventsThread;

    private final BroadcastReceiver pauseReceiver = new BroadcastReceiver() {
        @Override public void onReceive(Context ctx, Intent intent) {
            pausedUntil = SystemClock.uptimeMillis() + PAUSE_MS;
            Log.i(TAG, "redirect paused for " + (PAUSE_MS / 1000) + "s (Fire TV Home shortcut)");
            startActivity(new Intent()
                    .setComponent(new ComponentName(AMAZON_LAUNCHER, "com.amazon.tv.launcher.ui.HomeActivity_vNext"))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION));
        }
    };

    @Override
    public void onCreate() {
        super.onCreate();
        running = this;
        // Pre-26 only (wanted() gates every entry point): no notification channel to set up here.
        startForeground(1, new Notification.Builder(this)
                .setSmallIcon(getApplicationInfo().icon)
                .setContentTitle(getString(R.string.app_name))
                .setPriority(Notification.PRIORITY_MIN)
                .build());
        registerReceiver(pauseReceiver, new IntentFilter(ACTION_PAUSE));
        eventsThread = new Thread(this::readEvents, "HomeWatcher-Events");
        eventsThread.setDaemon(true);
        eventsThread.start();
        if (SystemClock.elapsedRealtime() < BOOT_WINDOW_MS) openLauncher();
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        stopped = true;
        if (eventsProcess != null) eventsProcess.destroy();
        try {
            unregisterReceiver(pauseReceiver);
        } catch (RuntimeException ignored) {
        }
        running = null;
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    // Follows the system's event log for activities coming to the front, e.g. "I am_resume_activity:
    // [0,123,45,com.amazon.tv.launcher/.ui.HomeActivity_vNext]". Pressing Home again while Amazon's home
    // screen is already in front doesn't resume it (nothing to resume), but still hands it a fresh intent —
    // "I am_new_intent: [0,123,45,com.amazon.tv.launcher/.ui.HomeActivity_vNext,android.intent.action.MAIN,...]"
    // — so that line is treated the same way a resume of it would be.
    private void readEvents() {
        while (!stopped) {
            String since = new SimpleDateFormat("MM-dd HH:mm:ss.SSS", Locale.US).format(new Date());
            Process p = null;
            try {
                p = Runtime.getRuntime().exec(new String[] {"logcat", "-v", "brief", "-b", "events", "-T", since,
                        "am_resume_activity:I", "am_new_intent:I", "*:S"});
                eventsProcess = p;
                if (stopped) break;
                try (BufferedReader r = new BufferedReader(new InputStreamReader(p.getInputStream()))) {
                    String line;
                    while ((line = r.readLine()) != null) {
                        String component = component(line);
                        if (component != null && isAmazonHome(component)) handler.post(() -> onFront(component));
                    }
                }
            } catch (Exception ignored) {
            } finally {
                if (p != null) {
                    p.destroy();
                    eventsProcess = null;
                }
            }
            if (!stopped) SystemClock.sleep(2000);   // the log reader died; start it again
        }
    }

    /** The bracketed CSV's one field with a "/" in it — the component the event is about. */
    private static String component(String line) {
        int open = line.lastIndexOf('['), close = line.lastIndexOf(']');
        if (open < 0 || close < open) return null;
        for (String part : line.substring(open + 1, close).split(",")) {
            if (part.indexOf('/') > 0) return part.trim();
        }
        return null;
    }

    private static boolean isAmazonHome(String component) {
        return component.startsWith(AMAZON_LAUNCHER + "/") && component.contains(AMAZON_HOME);
    }

    // Same rules as HomeRedirectService.onAccessibilityEvent, from a logged component name instead of an
    // AccessibilityEvent — settings-grace and pause aren't tracked for non-home windows here (no button
    // redirect in this fallback to need it), only for Amazon's home screen itself.
    private void onFront(String component) {
        long now = SystemClock.uptimeMillis();
        handler.removeCallbacks(redirect);
        if (new File(getFilesDir(), "home_redirect_off").exists()) return;
        if (now - settingsSeenAt < SETTINGS_GRACE_MS) {
            Log.i(TAG, "home screen on the way into Settings: left alone");
            return;
        }
        if (now < pausedUntil) {
            Log.i(TAG, "redirect paused (Fire TV Home shortcut): leaving Amazon's home up");
            return;
        }
        Log.i(TAG, "home screen: opening launcher");
        handler.post(redirect);
    }

    private void openLauncher() {
        Intent via = new Intent(this, BlackoutActivity.class)
                .putExtra(BlackoutActivity.EXTRA_TARGET, new Intent()
                        .setComponent(new ComponentName(REDIRECT_PACKAGE, REDIRECT_ACTIVITY))
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION))
                .putExtra(BlackoutActivity.EXTRA_FALLBACK, new Intent(this, MainActivity.class)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        startActivity(via);
    }
}
