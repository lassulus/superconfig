import Toybox.Graphics;
import Toybox.Lang;
import Toybox.WatchUi;

// "Lights" and the names of the lights that are on
(:glance)
class LightsGlance extends WatchUi.GlanceView {
    var lights as Lights;

    function initialize(lights as Lights) {
        GlanceView.initialize();
        self.lights = lights;
    }

    function onUpdate(dc as Graphics.Dc) as Void {
        var h = dc.getHeight();
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(0, h / 4, Graphics.FONT_GLANCE, "Lights", Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER);
        var list = lights.lights;
        var on = "";
        var color = LIGHT;
        if (list == null) {
            on = lights.busy ? "..." : "? " + lights.code;
            color = GREY;
        } else {
            for (var i = 0; i < list.size(); i++) {
                if (list[i][1] == 1) {
                    on += (on.length() > 0 ? ", " : "") + (list[i][0] as String);
                }
            }
            if (on.length() == 0) {
                on = "all off";
                color = GREY;
            }
        }
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        dc.drawText(0, h * 3 / 4, Graphics.FONT_GLANCE, fit(dc, on, Graphics.FONT_GLANCE, dc.getWidth()), Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER);
    }
}

(:glance)
const LIGHT = 0xffaa00;
(:glance)
const DIM = 0x555555;
(:glance)
const GREY = 0x999999;

// s, cut with "…" to at most width pixels
(:glance)
function fit(dc as Graphics.Dc, s as String, font as Graphics.FontType, width as Number) as String {
    if (dc.getTextWidthInPixels(s, font) <= width) {
        return s;
    }
    while (s.length() > 1 && dc.getTextWidthInPixels(s + "…", font) > width) {
        s = s.substring(0, s.length() - 1) as String;
    }
    return s + "…";
}
