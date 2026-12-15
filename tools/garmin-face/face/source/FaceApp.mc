// Watch face whose outer ring shows the context watch-context
// (tools/watch-context) serves for where lass is. A background service
// fetches it every 5 minutes through the phone; the view draws the last one
// from Application.Storage.
import Toybox.Application;
import Toybox.Background;
import Toybox.Communications;
import Toybox.Lang;
import Toybox.System;
import Toybox.Time;
import Toybox.WatchUi;

(:background)
class FaceApp extends Application.AppBase {
    function initialize() {
        AppBase.initialize();
    }

    (:typecheck(disableBackgroundCheck))
    function getInitialView() as [WatchUi.Views] or [WatchUi.Views, WatchUi.InputDelegates] {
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

    // The context (a Dictionary) or the HTTP/Communications error code of
    // the last fetch; a failed fetch keeps the last context.
    (:typecheck(disableBackgroundCheck))
    function onBackgroundData(data as Application.PersistableType) as Void {
        if (data instanceof Dictionary) {
            Storage.setValue("ctx", data as Storage.ValueType);
            Storage.deleteValue("code");
        } else {
            Storage.setValue("code", data as Storage.ValueType);
        }
        WatchUi.requestUpdate();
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
        Background.exit((code == 200 && data instanceof Dictionary ? data : code) as Application.PersistableType);
    }
}
