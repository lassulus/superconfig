package us.lassul.assist;

import android.Manifest;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.os.IBinder;

/**
 * Keeps the app in the foreground while the page's call runs, so Android leaves its mic and
 * audio alone; the WebView stays MainActivity's. Started by the page's callStarted(), stopped by
 * callEnded(). The microphone type needs RECORD_AUDIO already granted; MainActivity starts the
 * service again once it is. The TV goes silent while it runs (Tv.muted()).
 */
public class CallService extends Service {
    static final String TAG = "Assist";
    // Main thread, like Live.
    private static boolean running;

    static boolean running() {
        return running;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        NotificationManager notifications = getSystemService(NotificationManager.class);
        notifications.createNotificationChannel(
                new NotificationChannel("call", "Call", NotificationManager.IMPORTANCE_LOW));
        PendingIntent open = PendingIntent.getActivity(this, 0,
                new Intent(this, MainActivity.class), PendingIntent.FLAG_IMMUTABLE);
        Notification notification = new Notification.Builder(this, "call")
                .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setContentTitle("Assist: call running")
                .setContentIntent(open)
                .setOngoing(true)
                .build();
        int type = ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK;
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            type |= ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE;
        }
        startForeground(1, notification, type);
        if (!running) {
            running = true;
            Live.changed();
        }
        return START_NOT_STICKY;
    }

    @Override
    public void onDestroy() {
        running = false;
        Live.changed();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
