import Toybox.Graphics;
import Toybox.Lang;
import Toybox.WatchUi;

// One row per light: on amber, off dim, unknown grey with "?"; the selected
// row (buttons) framed; "..." while a request runs, the error code if it
// failed.
class LightsView extends WatchUi.View {
    var lights as Lights;
    var selected as Number = 0;
    // rows: top and height, for taps
    var top as Number = 0;
    var rowHeight as Number = 0;

    function initialize(lights as Lights) {
        View.initialize();
        self.lights = lights;
    }

    function onUpdate(dc as Graphics.Dc) as Void {
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();
        dc.setAntiAlias(true);
        var w = dc.getWidth();
        var h = dc.getHeight();
        var cx = w / 2;
        var font = Graphics.FONT_SMALL;
        rowHeight = dc.getFontHeight(font) * 11 / 10;
        dc.setColor(GREY, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, h / 10, Graphics.FONT_XTINY, "Lights", Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);

        var list = lights.lights;
        var status = lights.busy ? "..." : (lights.code != null ? "Error " + lights.code : "");
        dc.drawText(cx, h * 9 / 10, Graphics.FONT_XTINY, status, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
        if (list == null) {
            return;
        }
        var n = list.size();
        top = h / 2 - n * rowHeight / 2;
        for (var i = 0; i < n; i++) {
            var y = top + i * rowHeight + rowHeight / 2;
            var on = list[i][1];
            var name = list[i][0] as String;
            var color = on == 1 ? LIGHT : (on == 0 ? DIM : GREY);
            if (on == null) {
                name = "? " + name;
            }
            if (i == selected) {
                dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
                dc.setPenWidth(2);
                var bw = dc.getTextWidthInPixels(name, font) + rowHeight;
                dc.drawRoundedRectangle(cx - bw / 2, y - rowHeight / 2 + 2, bw, rowHeight - 4, rowHeight / 2 - 2);
            }
            dc.setColor(color, Graphics.COLOR_TRANSPARENT);
            dc.drawText(cx, y, font, name, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
        }
    }

    // the row at y, or -1
    function rowAt(y as Number) as Number {
        var list = lights.lights;
        if (list == null || rowHeight == 0 || y < top) {
            return -1;
        }
        var i = (y - top) / rowHeight;
        return i < list.size() ? i : -1;
    }
}

class LightsDelegate extends WatchUi.BehaviorDelegate {
    var lights as Lights;
    var view as LightsView;

    function initialize(lights as Lights, view as LightsView) {
        BehaviorDelegate.initialize();
        self.lights = lights;
        self.view = view;
    }

    function onTap(event as WatchUi.ClickEvent) as Boolean {
        var i = view.rowAt(event.getCoordinates()[1]);
        if (i >= 0) {
            view.selected = i;
            lights.toggle(i);
        }
        return true;
    }

    function onSelect() as Boolean {
        if (lights.lights != null) {
            lights.toggle(view.selected);
        }
        return true;
    }

    function onNextPage() as Boolean {
        return move(1);
    }

    function onPreviousPage() as Boolean {
        return move(-1);
    }

    function move(by as Number) as Boolean {
        var list = lights.lights;
        if (list != null && list.size() > 0) {
            view.selected = (view.selected + by + list.size()) % list.size();
            WatchUi.requestUpdate();
        }
        return true;
    }
}
