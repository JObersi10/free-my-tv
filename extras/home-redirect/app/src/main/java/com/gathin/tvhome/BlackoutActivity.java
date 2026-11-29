package com.gathin.tvhome;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.Intent;
import android.graphics.Color;
import android.os.Bundle;
import android.os.Handler;
import android.util.Log;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.ViewGroup;
import android.widget.FrameLayout;
import android.widget.TextView;

/**
 * A plain black, no-animation stopover between "the unwanted app's window just appeared" and
 * "the real destination is up". Covers the screen the instant Android can show *anything* for
 * this activity, instead of leaving the destination's own first frame - which can be slower,
 * especially when the TV is already lagging - as the only thing masking the unwanted app. Tries
 * EXTRA_TARGET, falls back to EXTRA_FALLBACK if that fails to start, then finishes either way.
 *
 * When EXTRA_NOTICE is set (a button remap, not the plain Home bounce), this instead shows that
 * text ("Prime Video → Netflix") over the black screen for NOTICE_MS before continuing, so
 * the person understands why the app they opened wasn't the one that appeared - Enter/DPAD
 * center skips straight to the destination. No notice means the old instant, no-UI behavior.
 */
public class BlackoutActivity extends Activity {

    static final String EXTRA_TARGET = "target";
    static final String EXTRA_FALLBACK = "fallback";
    static final String EXTRA_NOTICE = "notice";
    private static final String TAG = "HomeRedirect";
    private static final long NOTICE_MS = 1800;

    private final Handler handler = new Handler();
    private boolean proceeded;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        String notice = getIntent().getStringExtra(EXTRA_NOTICE);
        if (notice == null || notice.isEmpty()) {
            proceed();
            return;
        }
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);
        TextView text = new TextView(this);
        text.setText(notice);
        text.setTextColor(Color.WHITE);
        text.setTextSize(20);
        text.setGravity(Gravity.CENTER);
        root.addView(text, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER));
        setContentView(root);
        handler.postDelayed(this::proceed, NOTICE_MS);
    }

    @Override
    public boolean onKeyDown(int keyCode, KeyEvent event) {
        if (keyCode == KeyEvent.KEYCODE_ENTER || keyCode == KeyEvent.KEYCODE_DPAD_CENTER
                || keyCode == KeyEvent.KEYCODE_NUMPAD_ENTER) {
            proceed();
            return true;
        }
        return super.onKeyDown(keyCode, event);
    }

    private void proceed() {
        if (proceeded) return;
        proceeded = true;
        handler.removeCallbacksAndMessages(null);
        Intent target = getIntent().getParcelableExtra(EXTRA_TARGET);
        if (!tryStart(target)) {
            tryStart((Intent) getIntent().getParcelableExtra(EXTRA_FALLBACK));
        }
        finish();
        overridePendingTransition(0, 0);
    }

    private boolean tryStart(Intent intent) {
        if (intent == null) return false;
        try {
            startActivity(intent);
            return true;
        } catch (ActivityNotFoundException | SecurityException e) {
            Log.w(TAG, "blackout hand-off to " + intent + " failed (" + e + ")");
            return false;
        }
    }
}
