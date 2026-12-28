package us.lassul.assist;

import android.Manifest;
import android.app.Activity;
import android.app.KeyguardManager;
import android.content.ActivityNotFoundException;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;
import android.view.View;
import android.webkit.CookieManager;
import android.webkit.JavascriptInterface;
import android.webkit.PermissionRequest;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.window.OnBackInvokedCallback;
import android.window.OnBackInvokedDispatcher;
import androidx.webkit.WebSettingsCompat;
import androidx.webkit.WebViewFeature;
import java.util.Locale;
import java.util.function.Consumer;

/**
 * The Hermes Webapp in a WebView; its GPT-Live voice chat is the call. The page tells the app
 * through `Assist` when a call starts and ends; CallService keeps the app in the foreground and
 * CallConnectionService holds a Telecom call meanwhile. The WebView's window always counts as
 * visible, so Chromium never pauses the page: the call goes on behind other apps and with the
 * screen off. ASSIST and VOICE_COMMAND start a call (the page asks autostart(), or gets the
 * assistautostart event once loaded); during a call they hang it up, as does the headset button
 * (through Telecom).
 */
public class MainActivity extends Activity {
    private static final String URL = "https://hermes.lassul.us";
    private static final String TAG = CallService.TAG;
    // Ends the page's call, never starts one: a page that handles assisthangup cancels it, an
    // older one only has the assistautostart toggle, which is sent only while its call runs.
    private static final String HANG_UP = "if (window.Assist && Assist.callRunning()"
            + " && window.dispatchEvent(new Event('assisthangup', {cancelable: true}))) {"
            + " window.assistAutostart = true; window.dispatchEvent(new Event('assistautostart')); }";

    // How long an assist press shows Connecting before the page starts its call.
    private static final long CONNECT_MS = 20000;

    private final Handler main = new Handler(Looper.getMainLooper());
    private WebView page;
    private CallScreen screen;
    private PermissionRequest pendingMic;
    private volatile boolean autostart;
    private volatile boolean call;
    // Main thread, what the call screen shows. connecting: after an assist press, until the
    // page's call starts. status and muted come from callState (status null: a page without it);
    // connected: the call listened or spoke once. chat: the page revealed; login: the page is on
    // the login, which is never covered. hungUpAt: Hang up while connecting, until the next
    // assist press.
    private boolean connecting;
    private long startedAt;
    private long hungUpAt;
    private String status;
    private boolean muted;
    private boolean connected;
    private boolean chat;
    private boolean login;
    private boolean overLockScreen;
    private final Runnable tick = new Runnable() {
        @Override
        public void run() {
            render();
            if (call) {
                main.postDelayed(this, 1000);
            }
        }
    };
    private final Runnable connectTimeout = new Runnable() {
        @Override
        public void run() {
            connecting = false;
            render();
        }
    };

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        page = new WebView(this) {
            @Override
            protected void onWindowVisibilityChanged(int visibility) {
                super.onWindowVisibilityChanged(View.VISIBLE);
            }
        };
        WebSettings settings = page.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setDomStorageEnabled(true);
        settings.setMediaPlaybackRequiresUserGesture(false);
        // The OIDC login on id.lassul.us.
        CookieManager.getInstance().setAcceptThirdPartyCookies(page, true);
        // Its passkeys: WebView hands navigator.credentials to the Credential Manager as this
        // app, which id.lassul.us/.well-known/assetlinks.json vouches for.
        if (WebViewFeature.isFeatureSupported(WebViewFeature.WEB_AUTHENTICATION)) {
            WebSettingsCompat.setWebAuthenticationSupport(
                    settings, WebSettingsCompat.WEB_AUTHENTICATION_SUPPORT_FOR_APP);
        }
        page.addJavascriptInterface(new Bridge(), "Assist");
        page.setWebViewClient(new Client());
        page.setWebChromeClient(new Chrome());
        screen = new CallScreen(this, page, new CallScreen.Actions() {
            @Override
            public void hangUp() {
                MainActivity.this.hangUp("call screen");
            }

            @Override
            public void mute() {
                page.evaluateJavascript(
                        "window.dispatchEvent(new CustomEvent('assistmute', {detail: " + !muted + "}))", null);
            }

            @Override
            public void chat() {
                KeyguardManager keyguard = getSystemService(KeyguardManager.class);
                if (!keyguard.isKeyguardLocked()) {
                    showChat(true);
                    return;
                }
                // The page only after unlocking.
                keyguard.requestDismissKeyguard(MainActivity.this, new KeyguardManager.KeyguardDismissCallback() {
                    @Override
                    public void onDismissSucceeded() {
                        showChat(true);
                    }
                });
            }

            @Override
            public void back() {
                showChat(false);
            }
        });
        setContentView(screen.root);
        getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                OnBackInvokedDispatcher.PRIORITY_DEFAULT, new OnBackInvokedCallback() {
                    @Override
                    public void onBackInvoked() {
                        if (screen.screen.getVisibility() == View.VISIBLE) {
                            moveTaskToBack(true);
                        } else if (page.canGoBack()) {
                            page.goBack();
                        } else {
                            moveTaskToBack(true);
                        }
                    }
                });
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[] {
                Manifest.permission.RECORD_AUDIO, Manifest.permission.POST_NOTIFICATIONS
            }, 1);
        }
        take(getIntent());
        CallService.hangUp = new Consumer<String>() {
            @Override
            public void accept(final String source) {
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        hangUp(source);
                    }
                });
            }
        };
        page.loadUrl(URL);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        take(intent);
        if (autostart && call) {
            hangUp("assist button");
        } else if (autostart) {
            // The page is loaded already: tell it instead of reloading.
            page.evaluateJavascript(
                    "window.assistAutostart = true; window.dispatchEvent(new Event('assistautostart'));", null);
        }
    }

    // Main thread. The page ends its call and then reports callEnded, which ends the rest.
    private void hangUp(String source) {
        Log.i(TAG, "hang-up: " + source);
        autostart = false;
        if (!call && connecting) {
            // The page has not started the call: it no longer takes the autostart, and a call it
            // starts from one it took already is hung up on callStarted.
            connecting = false;
            hungUpAt = SystemClock.elapsedRealtime();
            render();
            return;
        }
        page.evaluateJavascript(HANG_UP, null);
    }

    // ASSIST and VOICE_COMMAND turn the screen on and show Connecting until the call starts.
    private void take(Intent intent) {
        String action = intent.getAction();
        autostart = Intent.ACTION_ASSIST.equals(action) || Intent.ACTION_VOICE_COMMAND.equals(action);
        setTurnScreenOn(autostart);
        if (autostart && !call) {
            connecting = true;
            hungUpAt = 0;
            chat = false;
            main.removeCallbacks(connectTimeout);
            main.postDelayed(connectTimeout, CONNECT_MS);
        }
        render();
    }

    private void showChat(boolean show) {
        chat = show;
        render();
    }

    // Main thread. The call screen covers the page while a call runs or connects, unless the
    // page was revealed or shows the login; then the bar shows. The app comes over the lock
    // screen meanwhile, but not with the page revealed.
    private void render() {
        boolean running = call || connecting;
        boolean cover = running && !chat && !login;
        String time = "";
        if (call) {
            long seconds = (SystemClock.elapsedRealtime() - startedAt) / 1000;
            time = String.format(Locale.ROOT, "%02d:%02d", seconds / 60, seconds % 60);
        }
        String state;
        if (!call || (status != null && !connected)) {
            state = "Connecting";
        } else if (status == null) {
            state = null;
        } else if (muted) {
            state = "Muted";
        } else if ("listening".equals(status)) {
            state = "Listening";
        } else if ("speaking".equals(status)) {
            state = "Speaking";
        } else {
            state = "Working";
        }
        screen.show(cover, running && !cover, state, time, call && status != null ? muted : null,
                call ? "Call running, " + time : "Connecting");
        boolean lockScreen = running && !chat;
        if (lockScreen != overLockScreen) {
            overLockScreen = lockScreen;
            setShowWhenLocked(lockScreen);
        }
    }

    @Override
    protected void onStop() {
        super.onStop();
        CookieManager.getInstance().flush();
    }

    @Override
    protected void onDestroy() {
        main.removeCallbacksAndMessages(null);
        CallService.hangUp = null;
        CallConnectionService.end();
        stopService(new Intent(this, CallService.class));
        page.destroy();
        super.onDestroy();
    }

    // The page's getUserMedia waits for the app's RECORD_AUDIO; a running call's service then
    // takes the microphone type.
    @Override
    public void onRequestPermissionsResult(int code, String[] permissions, int[] results) {
        boolean mic = checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED;
        if (pendingMic != null) {
            if (mic) {
                pendingMic.grant(new String[] {PermissionRequest.RESOURCE_AUDIO_CAPTURE});
            } else {
                pendingMic.deny();
            }
            pendingMic = null;
        }
        if (mic && call) {
            startForegroundService(new Intent(this, CallService.class));
        }
    }

    private final class Bridge {
        @JavascriptInterface
        public void callStarted() {
            call = true;
            startForegroundService(new Intent(MainActivity.this, CallService.class));
            runOnUiThread(new Runnable() {
                @Override
                public void run() {
                    CallConnectionService.start(MainActivity.this);
                    startedAt = SystemClock.elapsedRealtime();
                    status = null;
                    muted = false;
                    connected = false;
                    chat = false;
                    connecting = false;
                    main.removeCallbacks(connectTimeout);
                    main.removeCallbacks(tick);
                    tick.run();
                    if (hungUpAt != 0 && startedAt - hungUpAt < CONNECT_MS) {
                        hangUp("call screen, before the call started");
                    }
                    hungUpAt = 0;
                }
            });
        }

        @JavascriptInterface
        public void callEnded() {
            call = false;
            stopService(new Intent(MainActivity.this, CallService.class));
            runOnUiThread(new Runnable() {
                @Override
                public void run() {
                    CallConnectionService.end();
                    setTurnScreenOn(false);
                    render();
                }
            });
        }

        // Page -> app on every change of the running call's status or mute.
        @JavascriptInterface
        public void callState(final String status, final boolean muted) {
            runOnUiThread(new Runnable() {
                @Override
                public void run() {
                    MainActivity.this.status = status;
                    MainActivity.this.muted = muted;
                    connected |= "listening".equals(status) || "speaking".equals(status);
                    render();
                }
            });
        }

        // For HANG_UP: read inside the page's script, so a callEnded the page sent before it
        // ran is seen.
        @JavascriptInterface
        public boolean callRunning() {
            return call;
        }

        // True once per ASSIST or VOICE_COMMAND, so a reload does not call again.
        @JavascriptInterface
        public boolean autostart() {
            boolean start = autostart;
            autostart = false;
            return start;
        }
    }

    private final class Client extends WebViewClient {
        // Everything but the Webapp and its login opens in the browser.
        @Override
        public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
            Uri url = request.getUrl();
            if ("https".equals(url.getScheme())
                    && ("hermes.lassul.us".equals(url.getHost()) || "id.lassul.us".equals(url.getHost()))) {
                return false;
            }
            try {
                startActivity(new Intent(Intent.ACTION_VIEW, url));
            } catch (ActivityNotFoundException e) {
                // Nothing handles it: stay on the page.
            }
            return true;
        }

        // The session cookies rotate: on disk now, not whenever WebView gets to it, so a process
        // killed meanwhile keeps the login.
        @Override
        public void onPageFinished(WebView view, String url) {
            CookieManager.getInstance().flush();
        }

        // Every navigation, the Webapp's own (history API) too: is the page on the login?
        @Override
        public void doUpdateVisitedHistory(WebView view, String url, boolean isReload) {
            Uri uri = Uri.parse(url);
            String path = uri.getPath();
            login = "id.lassul.us".equals(uri.getHost()) || (path != null && path.startsWith("/login"));
            render();
        }
    }

    private final class Chrome extends WebChromeClient {
        @Override
        public void onPermissionRequest(PermissionRequest request) {
            boolean audio = false;
            for (String resource : request.getResources()) {
                audio |= PermissionRequest.RESOURCE_AUDIO_CAPTURE.equals(resource);
            }
            if (!audio) {
                request.deny();
            } else if (checkSelfPermission(Manifest.permission.RECORD_AUDIO)
                    == PackageManager.PERMISSION_GRANTED) {
                request.grant(new String[] {PermissionRequest.RESOURCE_AUDIO_CAPTURE});
            } else {
                if (pendingMic != null) {
                    pendingMic.deny();
                }
                pendingMic = request;
                requestPermissions(new String[] {Manifest.permission.RECORD_AUDIO}, 1);
            }
        }
    }
}
