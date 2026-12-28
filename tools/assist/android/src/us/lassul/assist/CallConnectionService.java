package us.lassul.assist;

import android.content.ComponentName;
import android.content.Context;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.OutcomeReceiver;
import android.os.SystemClock;
import android.telecom.CallEndpoint;
import android.telecom.CallEndpointException;
import android.telecom.Connection;
import android.telecom.ConnectionRequest;
import android.telecom.ConnectionService;
import android.telecom.DisconnectCause;
import android.telecom.PhoneAccount;
import android.telecom.PhoneAccountHandle;
import android.telecom.TelecomManager;
import android.util.Log;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.Executor;
import java.util.function.Consumer;

/**
 * The page's call as a self-managed Telecom call, from callStarted to callEnded: only a call
 * Telecom knows gets the headset's hang-up. WebRTC puts a Bluetooth headset into an HFP voice
 * call, where a press is AT+CHUP; BluetoothInCallService hands it to Telecom, which calls
 * onDisconnect. A wired headset's press goes to Telecom's HeadsetMediaButton session, which takes
 * media buttons with exclusive priority while any call exists, and disconnects the call too. A
 * real phone call coming in holds this one. Each of these hangs up the page's call through
 * {@link CallService#hangUp}. Placing the call may fail or be refused: the page's call then runs
 * without Telecom, and without the headset button. Main thread.
 */
public class CallConnectionService extends ConnectionService {
    private static final String TAG = CallService.TAG;
    private static final Uri ADDRESS = Uri.fromParts(PhoneAccount.SCHEME_SIP, "assist", null);
    // A headset ignored a call that went from dialing to active at once; it took one that dialed
    // for about 2 s.
    private static final long DIALING_MS = 2000;
    private static final Handler main = new Handler(Looper.getMainLooper());

    private static Call call;
    // placeCall went out and Telecom has not created the connection yet.
    private static boolean placing;

    static void start(Context context) {
        if (call != null || placing) {
            return;
        }
        TelecomManager telecom = context.getSystemService(TelecomManager.class);
        PhoneAccountHandle account = new PhoneAccountHandle(
                new ComponentName(context, CallConnectionService.class), "assist");
        try {
            telecom.registerPhoneAccount(PhoneAccount.builder(account, "Assist")
                    .setCapabilities(PhoneAccount.CAPABILITY_SELF_MANAGED)
                    .addSupportedUriScheme(PhoneAccount.SCHEME_SIP)
                    .build());
            if (!telecom.isOutgoingCallPermitted(account)) {
                Log.i(TAG, "telecom: call not permitted now, the call runs without Telecom");
                return;
            }
            Bundle extras = new Bundle();
            extras.putParcelable(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, account);
            telecom.placeCall(ADDRESS, extras);
            placing = true;
            Log.i(TAG, "telecom: placeCall");
        } catch (RuntimeException e) {
            Log.w(TAG, "telecom: placing the call failed, the call runs without Telecom", e);
        }
    }

    // The page's call ended.
    static void end() {
        placing = false;
        if (call != null) {
            Log.i(TAG, "telecom: the page's call ended, disconnecting");
            disconnect();
        }
    }

    private static void disconnect() {
        Call ended = call;
        call = null;
        main.removeCallbacksAndMessages(ended);
        ended.setDisconnected(new DisconnectCause(DisconnectCause.LOCAL));
        ended.destroy();
    }

    @Override
    public Connection onCreateOutgoingConnection(PhoneAccountHandle account, ConnectionRequest request) {
        if (!placing) {
            Log.i(TAG, "telecom: onCreateOutgoingConnection after the page's call ended, canceled");
            return Connection.createCanceledConnection();
        }
        placing = false;
        Log.i(TAG, "telecom: onCreateOutgoingConnection, dialing");
        final Call created = new Call();
        call = created;
        main.postAtTime(new Runnable() {
            @Override
            public void run() {
                if (call == created) {
                    Log.i(TAG, "telecom: active");
                    created.setActive();
                }
            }
        }, created, SystemClock.uptimeMillis() + DIALING_MS);
        return created;
    }

    @Override
    public void onCreateOutgoingConnectionFailed(PhoneAccountHandle account, ConnectionRequest request) {
        placing = false;
        Log.i(TAG, "telecom: onCreateOutgoingConnectionFailed, the call runs without Telecom");
    }

    private static final class Call extends Connection {
        private CallEndpoint endpoint;
        private List<CallEndpoint> endpoints = Collections.emptyList();

        Call() {
            setConnectionProperties(PROPERTY_SELF_MANAGED);
            // Hold, so a real phone call coming in asks this one to hold (onHold) and it hangs up.
            setConnectionCapabilities(CAPABILITY_HOLD | CAPABILITY_SUPPORT_HOLD | CAPABILITY_MUTE);
            setAudioModeIsVoip(true);
            setAddress(ADDRESS, TelecomManager.PRESENTATION_ALLOWED);
            setCallerDisplayName("Assist", TelecomManager.PRESENTATION_ALLOWED);
            setDialing();
        }

        // Telecom (headset, car, end call key, incoming call) ends the call. It must be
        // disconnected at once, Telecom force-ends it after 5 s otherwise.
        private void hangUp(String callback) {
            Log.i(TAG, "telecom: " + callback);
            if (call != this) {
                return;
            }
            disconnect();
            Consumer<String> hangUp = CallService.hangUp;
            if (hangUp != null) {
                hangUp.accept("telecom " + callback);
            }
        }

        @Override
        public void onDisconnect() {
            hangUp("onDisconnect");
        }

        @Override
        public void onAbort() {
            hangUp("onAbort");
        }

        @Override
        public void onHold() {
            hangUp("onHold");
        }

        @Override
        public void onStateChanged(int state) {
            Log.i(TAG, "telecom: onStateChanged " + stateToString(state));
        }

        @Override
        public void onMuteStateChanged(boolean muted) {
            Log.i(TAG, "telecom: onMuteStateChanged " + muted);
        }

        @Override
        public void onCallEndpointChanged(CallEndpoint endpoint) {
            Log.i(TAG, "telecom: onCallEndpointChanged " + endpoint);
            this.endpoint = endpoint;
            route();
        }

        @Override
        public void onAvailableCallEndpointsChanged(List<CallEndpoint> endpoints) {
            Log.i(TAG, "telecom: onAvailableCallEndpointsChanged " + endpoints);
            this.endpoints = endpoints;
            route();
        }

        // Telecom starts a call on the earpiece when no headset is connected: the loudspeaker,
        // as before Telecom, or Bluetooth if a headset is available.
        private void route() {
            if (endpoint == null || endpoint.getEndpointType() != CallEndpoint.TYPE_EARPIECE) {
                return;
            }
            CallEndpoint target = null;
            for (CallEndpoint available : endpoints) {
                if (available.getEndpointType() == CallEndpoint.TYPE_BLUETOOTH) {
                    target = available;
                    break;
                }
                if (available.getEndpointType() == CallEndpoint.TYPE_SPEAKER) {
                    target = available;
                }
            }
            if (target == null) {
                return;
            }
            Log.i(TAG, "telecom: requestCallEndpointChange " + target);
            requestCallEndpointChange(target, new Executor() {
                @Override
                public void execute(Runnable command) {
                    command.run();
                }
            }, new OutcomeReceiver<Void, CallEndpointException>() {
                @Override
                public void onResult(Void result) {}

                @Override
                public void onError(CallEndpointException error) {
                    Log.w(TAG, "telecom: requestCallEndpointChange failed", error);
                }
            });
        }
    }
}
