package io.github.mineraleyt.secondscreenbridge;

import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import android.text.TextUtils;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.util.Collections;

public final class MainActivity extends Activity {
    private TextView status;
    private TextView address;
    private Button serviceButton;
    private Button overlayButton;
    private final Handler handler = new Handler(Looper.getMainLooper());

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        buildUi();
        if (Build.VERSION.SDK_INT >= 33
                && checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{android.Manifest.permission.POST_NOTIFICATIONS}, 1);
        }
        startBridge();
    }

    @Override
    protected void onResume() {
        super.onResume();
        refresh();
        handler.postDelayed(new Runnable() {
            @Override
            public void run() {
                if (isFinishing()) return;
                refresh();
                handler.postDelayed(this, 1000);
            }
        }, 1000);
    }

    @Override
    protected void onPause() {
        handler.removeCallbacksAndMessages(null);
        super.onPause();
    }

    // MARK: UI

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private void buildUi() {
        ScrollView scroll = new ScrollView(this);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        int pad = dp(24);
        root.setPadding(pad, pad, pad, pad);
        scroll.addView(root);

        TextView title = new TextView(this);
        title.setText(R.string.app_name);
        title.setTextSize(24);
        title.setTypeface(null, Typeface.BOLD);
        root.addView(title);

        TextView intro = new TextView(this);
        intro.setText("Il Mac apre il secondo schermo su questo tablet via Wi\u2011Fi, "
                + "senza cavo e senza debug. Tieni attiva questa app: il Mac la "
                + "contatta sulla porta " + BridgeService.PORT + ".");
        intro.setTextSize(15);
        addSpace(root, 12);
        root.addView(intro);

        status = new TextView(this);
        status.setTextSize(16);
        addSpace(root, 20);
        root.addView(status);

        address = new TextView(this);
        address.setTextSize(14);
        address.setTextIsSelectable(true);
        addSpace(root, 4);
        root.addView(address);

        serviceButton = new Button(this);
        serviceButton.setText("Avvia il servizio");
        addSpace(root, 20);
        serviceButton.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View view) {
                if (BridgeService.running) {
                    stopService(new Intent(MainActivity.this, BridgeService.class));
                } else {
                    startBridge();
                }
                refresh();
            }
        });
        root.addView(serviceButton, matchWidth());

        overlayButton = new Button(this);
        overlayButton.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View view) {
                if (!Settings.canDrawOverlays(MainActivity.this)) {
                    startActivity(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                            Uri.parse("package:" + getPackageName())));
                }
            }
        });
        addSpace(root, 8);
        root.addView(overlayButton, matchWidth());

        TextView hint = new TextView(this);
        hint.setText("L'avvio automatico serve a lanciare lo schermo senza toccare il tablet. "
                + "Se non lo consenti, quando il Mac chiede il secondo schermo compare una "
                + "notifica: toccala per collegare.");
        hint.setTextSize(13);
        addSpace(root, 8);
        root.addView(hint);

        TextView how = new TextView(this);
        how.setText("Galaxy Connect sul Mac: collegalo a questo tablet via Bluetooth, poi "
                + "usa \u201CSecondo schermo\u201D. Il tablet deve avere il Wi\u2011Fi acceso "
                + "sulla stessa rete del Mac.");
        how.setTextSize(13);
        addSpace(root, 20);
        root.addView(how);

        setContentView(scroll);
    }

    private LinearLayout.LayoutParams matchWidth() {
        return new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
    }

    private void addSpace(LinearLayout root, int dp) {
        View space = new View(this);
        space.setMinimumHeight(dp(dp));
        root.addView(space, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, dp(dp)));
    }

    // MARK: State

    private void startBridge() {
        startForegroundService(new Intent(this, BridgeService.class));
        refresh();
    }

    private void refresh() {
        boolean active = BridgeService.running;
        status.setText(active ? "Attivo" : "Non attivo");
        status.setTextColor(active ? 0xFF2E7D32 : 0xFFB3261E);
        serviceButton.setText(active ? "Ferma il servizio" : "Avvia il servizio");
        String ip = wifiAddress();
        address.setText(active
                ? "Indirizzo: " + (ip == null ? "Wi\u2011Fi non connesso" : ip) + " · porta " + BridgeService.PORT
                : "");
        boolean overlay = Settings.canDrawOverlays(this);
        overlayButton.setText(overlay
                ? "Avvio automatico consentito \u2713"
                : "Consenti avvio automatico (senza toccare il tablet)");
        overlayButton.setEnabled(!overlay);
    }

    private String wifiAddress() {
        try {
            for (NetworkInterface network : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                if (!network.isUp() || network.isLoopback()) continue;
                String name = network.getName();
                if (!name.startsWith("wlan")) continue;
                for (InetAddress address : Collections.list(network.getInetAddresses())) {
                    if (address instanceof Inet4Address && !address.isLoopbackAddress()) {
                        return address.getHostAddress();
                    }
                }
            }
        } catch (Exception ignored) {
        }
        return null;
    }
}
