package io.github.mineraleyt.secondscreenbridge;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Starts the bridge after a restart, so the Mac never needs to open it. */
public final class BootReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        String action = intent.getAction();
        if (!Intent.ACTION_BOOT_COMPLETED.equals(action)
                && !Intent.ACTION_MY_PACKAGE_REPLACED.equals(action)) {
            return;
        }
        try {
            context.startForegroundService(new Intent(context, BridgeService.class));
        } catch (Exception ignored) {
            // Some Android versions refuse this at boot: opening the app starts it.
        }
    }
}
