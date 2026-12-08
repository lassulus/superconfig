package us.lassul.assist;

import android.Manifest;
import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Bundle;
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

/**
 * The Hermes Webapp in a WebView; its GPT-Live voice chat is the call. The page tells the app
 * through `Assist` when a call starts and ends, and CallService keeps the app in the foreground
 * meanwhile. The WebView's window always counts as visible, so Chromium never pauses the page:
 * the call goes on behind other apps and with the screen off. ASSIST and VOICE_COMMAND start a
 * call (the page asks autostart(), or gets the assistautostart event once loaded); during a call
 * the same event hangs it up, and so does the headset button (CallService's media session).
 */
public class MainActivity extends Activity {
    private static final String URL = "https://hermes.lassul.us";

    private WebView page;
    private PermissionRequest pendingMic;
    private volatile boolean autostart;
    private volatile boolean call;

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
        setContentView(page);
        getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                OnBackInvokedDispatcher.PRIORITY_DEFAULT, new OnBackInvokedCallback() {
                    @Override
                    public void onBackInvoked() {
                        if (page.canGoBack()) {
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
        CallService.headsetButton = new Runnable() {
            @Override
            public void run() {
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        tellPage();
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
        if (autostart) {
            // The page is loaded already, maybe in a call: tell it instead of reloading.
            tellPage();
        }
    }

    // The page starts a call, or hangs up the running one.
    private void tellPage() {
        page.evaluateJavascript(
                "window.assistAutostart = true; window.dispatchEvent(new Event('assistautostart'));", null);
    }

    // ASSIST and VOICE_COMMAND come over the lock screen, until the call ends.
    private void take(Intent intent) {
        String action = intent.getAction();
        autostart = Intent.ACTION_ASSIST.equals(action) || Intent.ACTION_VOICE_COMMAND.equals(action);
        lockScreen(autostart);
    }

    private void lockScreen(boolean show) {
        setShowWhenLocked(show);
        setTurnScreenOn(show);
    }

    @Override
    protected void onDestroy() {
        CallService.headsetButton = null;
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
        }

        @JavascriptInterface
        public void callEnded() {
            call = false;
            stopService(new Intent(MainActivity.this, CallService.class));
            runOnUiThread(new Runnable() {
                @Override
                public void run() {
                    lockScreen(false);
                }
            });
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
