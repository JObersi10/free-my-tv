package io.freemytv;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothProfile;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.provider.Settings;

import android.os.Handler;
import android.os.Looper;

import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Paired Bluetooth devices for the home screen's Bluetooth button: a status-only list (no connect) sits
 * behind BLUETOOTH_DEVICE items, plus a "Bluetooth settings" row.
 *
 * BluetoothDevice's own hidden connect()/isConnected() are fully blocked by Android's hidden-API policy at
 * this app's targetSdk (confirmed live: reflection throws NoSuchMethodException as if the methods didn't
 * exist). But github.com/saihgupr/AndroidTVBluetooth does the same job a different way: bind the A2DP,
 * Headset and Input Device *profile proxies* (public API, BluetoothAdapter.getProfileProxy) and reflect into
 * their hidden connect(BluetoothDevice)/disconnect(BluetoothDevice) instead of BluetoothDevice's own — a
 * different hidden method on a different class, evidently not on the same blocklist tier. Status reads the
 * profiles' public getConnectionState(device) instead of the hidden isConnected(), for the same reason and
 * because it doesn't depend on reflection succeeding at all.
 */
final class Bluetooth {
    private Bluetooth() {}

    private static BluetoothProfile a2dp, headset, inputDevice;
    private static boolean bindStarted;
    private static final ExecutorService IO = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "bluetooth");
        t.setDaemon(true);
        return t;
    });
    private static final Handler MAIN = new Handler(Looper.getMainLooper());


    /** Binds the profile proxies once, in the background; connect/disconnect/status work once they're in. */
    static void bind(Context c) {
        if (bindStarted) return;
        bindStarted = true;
        BluetoothAdapter adapter = BluetoothAdapter.getDefaultAdapter();
        if (adapter == null) return;
        Context app = c.getApplicationContext();
        try {
            adapter.getProfileProxy(app, listener(p -> a2dp = p, () -> a2dp = null), BluetoothProfile.A2DP);
            adapter.getProfileProxy(app, listener(p -> headset = p, () -> headset = null), BluetoothProfile.HEADSET);
            adapter.getProfileProxy(app, listener(p -> inputDevice = p, () -> inputDevice = null), 4);   // INPUT_DEVICE
        } catch (SecurityException e) {   // Android 12+ without BLUETOOTH_CONNECT
            bindStarted = false;
        }
    }

    private static BluetoothProfile.ServiceListener listener(java.util.function.Consumer<BluetoothProfile> onUp, Runnable onDown) {
        return new BluetoothProfile.ServiceListener() {
            @Override public void onServiceConnected(int profile, BluetoothProfile proxy) { onUp.accept(proxy); }
            @Override public void onServiceDisconnected(int profile) { onDown.run(); }
        };
    }

    /** Paired devices (connected ones first), then a "Bluetooth settings" row; empty if there's no adapter at all. */
    static List<HomeApps.Item> items(Context c) {
        bind(c);
        List<HomeApps.Item> out = new ArrayList<>();
        BluetoothAdapter adapter = BluetoothAdapter.getDefaultAdapter();
        if (adapter != null && adapter.isEnabled()) {
            try {
                List<HomeApps.Item> on = new ArrayList<>(), off = new ArrayList<>();
                for (BluetoothDevice device : adapter.getBondedDevices()) {
                    HomeApps.Item it = new HomeApps.Item();
                    it.kind = HomeApps.BLUETOOTH_DEVICE;
                    it.key = "bt:" + device.getAddress();
                    String name = device.getName();
                    it.label = name == null || name.trim().isEmpty() ? device.getAddress() : name;
                    it.symbol = "bluetooth";
                    it.pkg = device.getAddress();
                    it.connected = isConnected(device);
                    (it.connected ? on : off).add(it);
                }
                out.addAll(on);
                out.addAll(off);
                if (out.isEmpty()) out.add(statusRow(Ui.tr("No paired devices")));
            } catch (SecurityException ignored) {   // Android 12+ without BLUETOOTH_CONNECT
            }
        } else if (adapter != null) {
            out.add(statusRow(Ui.tr("Bluetooth is off")));
        }
        HomeApps.Item settings = new HomeApps.Item();
        settings.kind = HomeApps.DEVICE;
        settings.key = "bt-settings";
        settings.label = Ui.tr("Bluetooth settings");
        settings.symbol = "settings";
        settings.intent = settingsIntent(c);
        out.add(settings);
        return out;
    }

    /** A plain message row (Bluetooth is off, or no paired devices): BLUETOOTH_DEVICE with no address, so OK on
     * it is the same no-op as OK on a real device (HomeView.pickBluetoothMenu), just with nothing to show off. */
    private static HomeApps.Item statusRow(String label) {
        HomeApps.Item it = new HomeApps.Item();
        it.kind = HomeApps.BLUETOOTH_DEVICE;
        it.key = "bt-status:" + label;
        it.label = label;
        it.symbol = "bluetooth";
        it.connected = false;
        return it;
    }

    /** Connected on any of the three profiles once they're bound; the hidden isConnected() as a fallback
     * before they are (first open, right after bind() kicks off binding in the background). */
    static boolean isConnected(BluetoothDevice device) {
        boolean any = false, bound = false;
        for (BluetoothProfile p : new BluetoothProfile[] {a2dp, headset, inputDevice}) {
            if (p == null) continue;
            bound = true;
            try {
                if (p.getConnectionState(device) == BluetoothProfile.STATE_CONNECTED) any = true;
            } catch (SecurityException ignored) {
            }
        }
        if (bound) return any;
        try {
            Object result = BluetoothDevice.class.getMethod("isConnected").invoke(device);
            return result instanceof Boolean && (Boolean) result;
        } catch (Exception e) {
            return false;
        }
    }

    /** Address of an item re-read as BluetoothDevice for isConnected() after a connect/disconnect attempt. */
    static BluetoothDevice device(HomeApps.Item it) {
        BluetoothAdapter adapter = BluetoothAdapter.getDefaultAdapter();
        if (adapter == null || it.pkg == null) return null;
        try {
            return adapter.getRemoteDevice(it.pkg);
        } catch (Exception e) {
            return null;
        }
    }

    /**
     * OK on a paired device: connects it if it isn't connected, disconnects it if it is. Runs the reflected
     * Binder calls off the main thread (same idea as HomeAssistant.activate); both callbacks run on the main
     * thread. `started` fires right away with whether the request itself was accepted (for a toast, same as a
     * failure one) — the actual link can take a couple of seconds to come up or drop, so `settled` fires again
     * after a short wait with the real state, to correct the dot without a second toast.
     */
    static void toggle(HomeApps.Item it, java.util.function.Consumer<Boolean> started,
            java.util.function.Consumer<Boolean> settled) {
        final boolean wantConnect = !it.connected;
        IO.execute(() -> {
            boolean ok = act(it, wantConnect);
            MAIN.post(() -> { if (started != null) started.accept(ok); });
            if (!ok) return;
            try {
                Thread.sleep(1500);
            } catch (InterruptedException ignored) {
            }
            BluetoothDevice device = device(it);
            boolean nowConnected = device != null && isConnected(device);
            MAIN.post(() -> { if (settled != null) settled.accept(nowConnected); });
        });
    }

    /** Connects (or disconnects) on every bound profile that has this method; true if at least one accepted
     * the call (not necessarily that the link is up yet — that's what the status re-read afterward is for). */
    private static boolean act(HomeApps.Item it, boolean connect) {
        BluetoothDevice device = device(it);
        if (device == null) return false;
        String methodName = connect ? "connect" : "disconnect";
        boolean any = false;
        for (BluetoothProfile p : new BluetoothProfile[] {a2dp, headset, inputDevice}) {
            if (p == null) continue;
            try {
                Method m = p.getClass().getMethod(methodName, BluetoothDevice.class);
                Object result = m.invoke(p, device);
                any |= !(result instanceof Boolean) || (Boolean) result;
            } catch (Exception e) {
                // Method.invoke() wraps the profile's own thrown exception in InvocationTargetException,
                // whose own getMessage() is null — the real reason is one level down, in its cause.
                Throwable cause = e instanceof java.lang.reflect.InvocationTargetException ? e.getCause() : e;
                AppLog.w("bluetooth: " + methodName + " on " + p.getClass().getSimpleName() + " for " + it.label
                        + " failed: " + (cause == null ? e : cause).getClass().getSimpleName() + ": "
                        + (cause == null ? e : cause).getMessage());
            }
        }
        return any;
    }

    /**
     * Fire TV calls this screen "Controllers & Bluetooth Devices"; other TVs vary, so each candidate is tried
     * against the package manager and the first that actually resolves wins (the plain one if none do: Android's
     * installer always has it, so it is the dependable last resort even where `resolveActivity` lies, as some
     * TV firmware's does).
     */
    private static Intent settingsIntent(Context c) {
        PackageManager pm = c.getPackageManager();
        String[] actions = {Settings.ACTION_BLUETOOTH_SETTINGS, "android.settings.CONTROLLERS_SETTINGS",
                "com.amazon.device.settings.action.CONTROLLERS"};
        for (String action : actions) {
            Intent intent = new Intent(action);
            ResolveInfo info = pm.resolveActivity(intent, 0);
            if (info != null) return intent;
        }
        return new Intent(Settings.ACTION_BLUETOOTH_SETTINGS);
    }
}
