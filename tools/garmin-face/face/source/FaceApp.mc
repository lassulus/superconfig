// Watch face whose outer ring shows the context watch-context
// (tools/watch-context) serves for where lass is. A background service
// fetches it every 5 minutes through the phone and stores it in
// Application.Storage itself; the view draws the app's copy of it.
//
// Foreground and background each have their own copy of Storage, and on the
// Descent Mk3i firmware a stale copy can overwrite a newer one: a context
// written by the foreground in onBackgroundData was gone again minutes later.
// So only the background writes Storage (allowed since API 3.2), the app
// keeps what onBackgroundData delivers in memory, and a value read back
// from Storage never replaces a newer one.
import Toybox.Application;
import Toybox.Background;
import Toybox.Communications;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;
import Toybox.WatchUi;

(:background)
class FaceApp extends Application.AppBase {
    // the last context, and the HTTP/Communications error code of the last
    // fetch if it failed (a failed fetch keeps the last context)
    var ctx as Dictionary? = null;
    var code as Number? = null;

    function initialize() {
        AppBase.initialize();
    }

    (:typecheck(disableBackgroundCheck))
    function getInitialView() as [WatchUi.Views] or [WatchUi.Views, WatchUi.InputDelegates] {
        load();
        // 5 minutes is the shortest interval; registering again would push
        // the next event back, so only once
        if (Background.getTemporalEventRegisteredTime() == null) {
            Background.registerForTemporalEvent(new Time.Duration(5 * 60));
        }
        return [new FaceView(), new FaceDelegate()];
    }

    function getServiceDelegate() as [System.ServiceDelegate] {
        return [new ContextService()];
    }

    (:typecheck(disableBackgroundCheck))
    function onBackgroundData(data as Application.PersistableType) as Void {
        if (data instanceof Dictionary) {
            ctx = data;
            code = null;
        } else {
            code = data as Number;
        }
        WatchUi.requestUpdate();
    }

    // the background wrote Storage while the face runs; only the background
    // writes it, so this never runs in the background process
    (:typecheck(disableBackgroundCheck))
    function onStorageChanged() as Void {
        load();
        WatchUi.requestUpdate();
    }

    // Storage's context, unless the one in memory is newer
    function load() as Void {
        var stored = Storage.getValue("ctx") as Dictionary?;
        if (ctx == null || (stored != null && (stored["ts"] as Number) > ((ctx as Dictionary)["ts"] as Number))) {
            ctx = stored;
            code = Storage.getValue("code") as Number?;
        }
    }
}

(:background)
class ContextService extends System.ServiceDelegate {
    function initialize() {
        ServiceDelegate.initialize();
    }

    function onTemporalEvent() as Void {
        Communications.makeWebRequest(
            Properties.getValue("context_url") as String,
            null,
            {
                :method => Communications.HTTP_REQUEST_METHOD_GET,
                :headers => {"Authorization" => "Bearer " + (Properties.getValue("token") as String)},
                :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
            },
            method(:onResponse)
        );
    }

    function onResponse(code as Number, data as Dictionary or String or Null) as Void {
        if (code == 200 && data instanceof Dictionary) {
            Storage.setValue("ctx", data as Storage.ValueType);
            Storage.deleteValue("code");
            Background.exit(data as Application.PersistableType);
        } else {
            Storage.setValue("code", code);
            Background.exit(code);
        }
    }
}
