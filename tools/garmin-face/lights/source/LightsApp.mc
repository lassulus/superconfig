// The gg23 lights (watch-context, GET /lights and POST /toggle) as a
// glance and an app: swipe up from the face to the glance, tap it, tap a
// light (or select it with up/down and press start) to switch it.
import Toybox.Application;
import Toybox.Communications;
import Toybox.Lang;
import Toybox.WatchUi;

(:glance)
class LightsApp extends Application.AppBase {
    function initialize() {
        AppBase.initialize();
    }

    function getGlanceView() as [WatchUi.GlanceView] or [WatchUi.GlanceView, WatchUi.GlanceViewDelegate] or Null {
        var lights = new Lights();
        lights.fetch();
        return [new LightsGlance(lights)];
    }

    (:typecheck(disableGlanceCheck))
    function getInitialView() as [WatchUi.Views] or [WatchUi.Views, WatchUi.InputDelegates] {
        var lights = new Lights();
        lights.fetch();
        var view = new LightsView(lights);
        return [view, new LightsDelegate(lights, view)];
    }
}

// The lights as watch-context answers them: [name, 1 on / 0 off / null
// unknown], the last answer kept in Storage for the next start.
(:glance)
class Lights {
    var lights as Array<Array>?;
    // a request is running
    var busy as Boolean = false;
    // HTTP/Communications code of the last failed request
    var code as Number? = null;

    function initialize() {
        lights = Storage.getValue("lights") as Array<Array>?;
    }

    function fetch() as Void {
        request("/lights", null, Communications.HTTP_REQUEST_METHOD_GET);
    }

    function toggle(index as Number) as Void {
        if (!busy) {
            request("/toggle", {"light" => index}, Communications.HTTP_REQUEST_METHOD_POST);
        }
    }

    function request(path as String, body as Dictionary<Object, Object>?, method as Communications.HttpRequestMethod) as Void {
        busy = true;
        Communications.makeWebRequest(
            (Properties.getValue("url") as String) + path,
            body,
            {
                :method => method,
                :headers => {
                    "Authorization" => "Bearer " + (Properties.getValue("token") as String),
                    "Content-Type" => Communications.REQUEST_CONTENT_TYPE_JSON
                },
                :responseType => Communications.HTTP_RESPONSE_CONTENT_TYPE_JSON
            },
            method(:onReply)
        );
        WatchUi.requestUpdate();
    }

    function onReply(code as Number, data as Dictionary or String or Null) as Void {
        busy = false;
        if (code == 200 && data instanceof Dictionary && data["lights"] instanceof Array) {
            lights = data["lights"] as Array<Array>;
            self.code = null;
            Storage.setValue("lights", lights as Array<Storage.ValueType>);
        } else {
            self.code = code;
        }
        WatchUi.requestUpdate();
    }
}
