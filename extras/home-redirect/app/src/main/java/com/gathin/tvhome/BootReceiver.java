package com.gathin.tvhome;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/**
 * Starts HomeWatcherService after every reboot — Fire OS 6 only (HomeWatcherService.start() is a no-op
 * everywhere else). HomeRedirectService needs nothing like this: Android restarts an enabled accessibility
 * service on its own after boot, but a plain Service has no such thing, and MainActivity.onCreate() (the
 * only other place HomeWatcherService.start() is called) won't run again on its own after a reboot either.
 */
public class BootReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        if (Intent.ACTION_BOOT_COMPLETED.equals(intent.getAction())) {
            HomeWatcherService.start(context);
        }
    }
}
