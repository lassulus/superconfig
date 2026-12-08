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
import android.media.session.MediaSession;
import android.media.session.PlaybackState;
import android.os.IBinder;
import android.util.Log;
import android.view.KeyEvent;

/**
 * Keeps the app in the foreground while the page's call runs, so Android leaves its mic and
 * audio alone; the WebView stays MainActivity's. Started by the page's callStarted(), stopped by
 * callEnded(). The microphone type needs RECORD_AUDIO already granted; MainActivity starts the
 * service again once it is.
 *
 * While the call holds audio, the headset's button arrives as a media key (HEADSETHOOK or
 * PLAY_PAUSE) for the active media session, not as VOICE_COMMAND. This service's session takes
 * it and runs {@link #headsetButton} (MainActivity: the page's assistautostart, which hangs up a
 * running call). Without a call there is no session and media buttons go where they did.
 */
public class CallService extends Service {
    static final String TAG = "Assist";
    // Main thread.
    private static boolean running;
    // Set by MainActivity while it lives.
    static volatile Runnable headsetButton;

    private MediaSession session;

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
        }
        if (session == null) {
            session = new MediaSession(this, TAG);
            session.setCallback(new MediaSession.Callback() {
                @Override
                public boolean onMediaButtonEvent(Intent button) {
                    KeyEvent key = button.getParcelableExtra(Intent.EXTRA_KEY_EVENT, KeyEvent.class);
                    if (key == null) {
                        return false;
                    }
                    int code = key.getKeyCode();
                    if (code != KeyEvent.KEYCODE_HEADSETHOOK && code != KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE) {
                        return false;
                    }
                    // One press: its first down. Long presses (repeats) and the up are ignored.
                    if (key.getAction() == KeyEvent.ACTION_DOWN && key.getRepeatCount() == 0) {
                        Log.i(TAG, "headset button " + KeyEvent.keyCodeToString(code) + " during the call");
                        Runnable action = headsetButton;
                        if (action != null) {
                            action.run();
                        }
                    }
                    return true;
                }
            });
            // Playing, so the media buttons come to this session.
            session.setPlaybackState(new PlaybackState.Builder()
                    .setActions(PlaybackState.ACTION_PLAY_PAUSE)
                    .setState(PlaybackState.STATE_PLAYING, PlaybackState.PLAYBACK_POSITION_UNKNOWN, 1f)
                    .build());
            session.setActive(true);
        }
        return START_NOT_STICKY;
    }

    @Override
    public void onDestroy() {
        running = false;
        if (session != null) {
            session.release();
            session = null;
        }
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
