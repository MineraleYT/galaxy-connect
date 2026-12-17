package io.github.mineraleyt.secondscreenbridge;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.provider.Settings;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.widget.Toast;

import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;

/**
 * Listens on the LAN for the Mac and starts Samsung's Second screen player
 * with the Mac's address. No adb, no cable, no permissions beyond the
 * network: the player activity is exported and unprotected.
 *
 * Protocol, one line per connection:
 *   HELLO          -> OK bridge 1
 *   START <port>   -> OK wfd://<mac>:<port> | TAP | ERR <reason>
 *   STOP           -> OK            (the session ends from the Mac side)
 */
public final class BridgeService extends Service {
    static final int PORT = 7241;
    private static final String CHANNEL = "bridge";
    private static final int NOTIFICATION_ID = 1;
    private static final String PLAYER_PACKAGE = "com.samsung.android.secondscreen";
    private static final String PLAYER_CLASS = "com.samsung.android.secondscreen.player.SecondScreenPlayer";

    static volatile boolean running;

    private final Handler main = new Handler(Looper.getMainLooper());
    private ServerSocket server;
    private Thread accept;
    private View overlay;

    @Override
    public void onCreate() {
        super.onCreate();
        running = true;
        createChannel();
        startForeground(NOTIFICATION_ID, notification("Pronto", "Il Mac può aprire il secondo schermo"));
        showOverlay();
        startServer();
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        // Sticky: Samsung's battery saver may kill us, the system starts us again.
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        running = false;
        stopServer();
        hideOverlay();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    // MARK: Server

    private void startServer() {
        if (accept != null) return;
        accept = new Thread(() -> {
            try {
                ServerSocket socket = new ServerSocket();
                socket.setReuseAddress(true);
                socket.bind(new InetSocketAddress(PORT));
                server = socket;
                while (!socket.isClosed()) {
                    Socket client = socket.accept();
                    Thread worker = new Thread(() -> handle(client), "bridge-client");
                    worker.setDaemon(true);
                    worker.start();
                }
            } catch (IOException e) {
                if (running) {
                    main.post(() -> {
                        toast("Porta " + PORT + " non disponibile: " + e.getMessage());
                        stopSelf();
                    });
                }
            }
        }, "bridge-accept");
        accept.setDaemon(true);
        accept.start();
    }

    private void stopServer() {
        try {
            if (server != null) server.close();
        } catch (IOException ignored) {
        }
        server = null;
        accept = null;
    }

    private void handle(Socket client) {
        try (Socket socket = client) {
            socket.setSoTimeout(5000);
            String peer = socket.getInetAddress().getHostAddress();
            BufferedReader in = new BufferedReader(
                    new InputStreamReader(socket.getInputStream(), StandardCharsets.UTF_8));
            BufferedWriter out = new BufferedWriter(
                    new OutputStreamWriter(socket.getOutputStream(), StandardCharsets.UTF_8));
            String line = in.readLine();
            if (line == null) return;
            line = line.trim();
            String reply;
            if (line.equals("HELLO") || line.equals("PING")) {
                reply = "OK bridge 1";
            } else if (line.startsWith("START ")) {
                int port;
                try {
                    port = Integer.parseInt(line.substring(6).trim());
                } catch (NumberFormatException e) {
                    port = 0;
                }
                if (port < 1 || port > 65535) {
                    reply = "ERR port";
                } else if (!isPrivate(peer)) {
                    reply = "ERR private-only";
                } else {
                    reply = startPlayer(peer, port);
                }
            } else if (line.equals("STOP")) {
                // The Mac closes the RTSP session; the player leaves by itself.
                reply = "OK";
            } else {
                reply = "ERR command";
            }
            out.write(reply);
            out.write('\n');
            out.flush();
        } catch (Exception ignored) {
        }
    }

    /** Only the local network: the Mac and the tablet are on the same Wi-Fi. */
    private static boolean isPrivate(String address) {
        String[] parts = address.split("\\.");
        if (parts.length != 4) return false;
        int a, b;
        try {
            a = Integer.parseInt(parts[0]);
            b = Integer.parseInt(parts[1]);
        } catch (NumberFormatException e) {
            return false;
        }
        return a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168);
    }

    // MARK: Starting the tablet's player

    private String startPlayer(String host, int port) {
        Intent intent = new Intent();
        intent.setComponent(new ComponentName(PLAYER_PACKAGE, PLAYER_CLASS));
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        intent.putExtra("uri", "wfd://" + host + ":" + port);
        intent.putExtra("ScreenSharing", true);
        intent.putExtra("pre_wifi_enable_status", true);
        intent.putExtra("isSamsungDevice", false);
        try {
            getPackageManager().getActivityInfo(intent.getComponent(), 0);
        } catch (Exception e) {
            return "ERR player-missing";
        }
        if (!Settings.canDrawOverlays(this)) {
            // No visible window: Android would drop the launch. The system
            // sending a PendingIntent is allowed, so ask for one tap instead.
            postTapNotification(intent, host, port);
            return "TAP";
        }
        try {
            startActivity(intent);
            return "OK wfd://" + host + ":" + port;
        } catch (Exception e) {
            postTapNotification(intent, host, port);
            return "TAP";
        }
    }

    private void postTapNotification(Intent player, String host, int port) {
        PendingIntent tap = PendingIntent.getActivity(this, 7, player,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        Notification notification = new Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle("Secondo schermo del Mac")
                .setContentText("Tocca per collegare " + host)
                .setContentIntent(tap)
                .addAction(new Notification.Action.Builder(null, "Avvia", tap).build())
                .setAutoCancel(true)
                .build();
        NotificationManager manager = getSystemService(NotificationManager.class);
        manager.notify(2, notification);
    }

    // MARK: Background activity launch

    /**
     * Android refuses startActivity from a background service unless the app
     * has a visible window. A 1x1 transparent overlay gives it one; without
     * the "display over other apps" permission the notification tap above is
     * the fallback.
     */
    private void showOverlay() {
        if (overlay != null || !Settings.canDrawOverlays(this)) return;
        WindowManager manager = (WindowManager) getSystemService(WINDOW_SERVICE);
        if (manager == null) return;
        View view = new View(this);
        view.setBackgroundColor(Color.TRANSPARENT);
        WindowManager.LayoutParams params = new WindowManager.LayoutParams(
                1, 1,
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                        | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                        | WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL
                        | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                PixelFormat.TRANSLUCENT);
        params.gravity = Gravity.TOP | Gravity.START;
        try {
            manager.addView(view, params);
            overlay = view;
        } catch (Exception ignored) {
        }
    }

    private void hideOverlay() {
        if (overlay == null) return;
        WindowManager manager = (WindowManager) getSystemService(WINDOW_SERVICE);
        try {
            if (manager != null) manager.removeView(overlay);
        } catch (Exception ignored) {
        }
        overlay = null;
    }

    // MARK: Notification

    private void createChannel() {
        NotificationManager manager = getSystemService(NotificationManager.class);
        NotificationChannel channel = new NotificationChannel(CHANNEL, "Second screen bridge",
                NotificationManager.IMPORTANCE_LOW);
        channel.setDescription("Keeps the Mac able to start the second screen");
        manager.createNotificationChannel(channel);
    }

    private Notification notification(String title, String text) {
        Intent open = new Intent(this, MainActivity.class);
        PendingIntent content = PendingIntent.getActivity(this, 0, open,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        return new Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle(title)
                .setContentText(text)
                .setContentIntent(content)
                .setOngoing(true)
                .build();
    }

    private void toast(String text) {
        Toast.makeText(this, text, Toast.LENGTH_LONG).show();
    }
}
