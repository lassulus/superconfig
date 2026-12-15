import Toybox.Application;
import Toybox.Complications;
import Toybox.Graphics;
import Toybox.Lang;
import Toybox.Math;
import Toybox.System;
import Toybox.Time;
import Toybox.Time.Gregorian;
import Toybox.WatchUi;

// A context older than this is drawn grey, with its age.
const STALE_SECONDS = 20 * 60;
// Vorlauf range of the ring, °C
const VORLAUF_MIN = 20.0;
const VORLAUF_MAX = 90.0;

const DIM = 0x333333;
const GREY = 0x888888;
const FIRE = 0xff5500;
// c-base: the event lanes, outermost first
const LANE_COLORS = [0x00aaff, 0x55ff55, 0xff55ff] as Array<Number>;
const LIGHT = 0xffaa00;

class FaceView extends WatchUi.WatchFace {
    var sleeping as Boolean = false;
    var cx as Number = 0;
    var cy as Number = 0;
    // radius and width of the ring
    var r as Number = 0;
    var pen as Number = 0;

    function initialize() {
        WatchFace.initialize();
    }

    function onLayout(dc as Graphics.Dc) as Void {
        cx = dc.getWidth() / 2;
        cy = dc.getHeight() / 2;
        pen = dc.getWidth() / 32;
        r = cx - pen / 2 - 4;
    }

    function onEnterSleep() as Void {
        sleeping = true;
        WatchUi.requestUpdate();
    }

    function onExitSleep() as Void {
        sleeping = false;
        WatchUi.requestUpdate();
    }

    function onUpdate(dc as Graphics.Dc) as Void {
        dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_BLACK);
        dc.clear();
        dc.setAntiAlias(true);
        var clock = System.getClockTime();
        var time = clock.hour.format("%02d") + ":" + clock.min.format("%02d");
        var h = dc.getHeight();

        // always-on: the time only, dim, few pixels lit (AMOLED burn-in)
        if (sleeping) {
            text(dc, cy, Graphics.FONT_NUMBER_MEDIUM, GREY, time);
            return;
        }

        text(dc, cy, Graphics.FONT_NUMBER_HOT, Graphics.COLOR_WHITE, time);
        var info = Gregorian.info(Time.now(), Time.FORMAT_MEDIUM);
        var battery = System.getSystemStats().battery.format("%d") + "%";
        text(dc, cy + h * 17 / 100, Graphics.FONT_SMALL, GREY, info.day_of_week + " " + info.day + "  " + battery);

        var app = Application.getApp() as FaceApp;
        var ctx = app.ctx;
        var code = app.code;
        if (ctx == null) {
            text(dc, cy + h * 30 / 100, Graphics.FONT_XTINY, GREY, code == null ? "no data" : "no data " + code);
            return;
        }
        var age = Time.now().value() - (ctx["ts"] as Number);
        var stale = age > STALE_SECONDS;
        var status = "";
        if (stale) {
            status = age < 2 * 3600 ? (age / 60) + "m old" : (age / 3600) + "h old";
            if (code != null) {
                status += " (" + code + ")";
            }
        } else if (ctx["err"] != null) {
            status = "! " + (ctx["err"] as String);
        }
        text(dc, cy + h * 30 / 100, Graphics.FONT_XTINY, stale ? GREY : Graphics.COLOR_RED, status);

        var mode = ctx["mode"] as String;
        if (mode.equals("hoelle")) {
            drawVorlauf(dc, (ctx["vorlauf"] as Numeric).toFloat(), stale);
        } else if (mode.equals("cbase")) {
            drawEvents(dc, ctx["events"] as Array<Array>, clock.hour * 60 + clock.min, stale);
        } else if (mode.equals("gg23")) {
            drawLights(dc, ctx["lights"] as Array<Array>, stale);
        }
    }

    function drawVorlauf(dc as Graphics.Dc, vorlauf as Float, stale as Boolean) as Void {
        var fraction = (vorlauf - VORLAUF_MIN) / (VORLAUF_MAX - VORLAUF_MIN);
        fraction = fraction < 0.0 ? 0.0 : (fraction > 1.0 ? 1.0 : fraction);
        dc.setPenWidth(pen);
        dc.setColor(DIM, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(cx, cy, r);
        dc.setColor(stale ? GREY : FIRE, Graphics.COLOR_TRANSPARENT);
        arc(dc, r, 0, (fraction * 360).toNumber());
        text(dc, cy - dc.getHeight() * 22 / 100, Graphics.FONT_MEDIUM, stale ? GREY : FIRE, vorlauf.format("%.0f") + "°");
    }

    // events: [start, end, title] of today, in minutes since midnight. The
    // ring is the current half of the dial (00:00-12:00 or 12:00-24:00),
    // read like the hour hand: each event from its start to its end, cut to
    // the half-day, overlapping events on their own lanes inside the outer
    // one, ended ones grey. Those not ended are listed above the time.
    function drawEvents(dc as Graphics.Dc, events as Array<Array>, now as Number, stale as Boolean) as Void {
        dc.setPenWidth(pen / 3);
        dc.setColor(DIM, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(cx, cy, r);
        dc.setPenWidth(pen);
        var half = now < 720 ? 0 : 720;
        // end of the last event on each lane, greedy by start time
        var laneEnds = [] as Array<Number>;
        var lines = [] as Array<[String, Number]>;
        for (var i = 0; i < events.size(); i++) {
            var event = events[i];
            var start = event[0] as Number;
            var end = event[1] as Number;
            var from = start > half ? start : half;
            var to = end < half + 720 ? end : half + 720;
            if (to <= from) {
                continue;
            }
            var lane = 0;
            while (lane < laneEnds.size() && laneEnds[lane] > from) {
                lane++;
            }
            var color = GREY;
            if (lane < LANE_COLORS.size()) {
                if (lane == laneEnds.size()) {
                    laneEnds.add(to);
                } else {
                    laneEnds[lane] = to;
                }
                color = stale || end <= now ? GREY : LANE_COLORS[lane];
                dc.setColor(color, Graphics.COLOR_TRANSPARENT);
                arc(dc, r - lane * (pen + 3), from / 2, to / 2);
            }
            if (end > now && lines.size() < LANE_COLORS.size()) {
                var hhmm = (start / 60).format("%02d") + ":" + (start % 60).format("%02d");
                lines.add([hhmm + " " + (event[2] as String), color]);
            }
        }
        // now
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        var p = point(now / 2.0, r);
        dc.fillCircle(p[0], p[1], pen / 2 + 2);

        // one line per event, above the time, cut to the innermost lane
        var font = Graphics.FONT_TINY;
        var lh = dc.getFontHeight(font);
        var inner = r - (laneEnds.size() - 1) * (pen + 3) - pen;
        var bottom = cy - dc.getFontHeight(Graphics.FONT_NUMBER_HOT) / 2 - lh / 2;
        for (var i = 0; i < lines.size(); i++) {
            var y = bottom - (lines.size() - 1 - i) * lh;
            var dy = cy - y + lh / 2;
            var width = dy < inner ? 2 * Math.sqrt(inner * inner - dy * dy).toNumber() - 8 : 0;
            var s = lines[i][0];
            while (s.length() > 1 && dc.getTextWidthInPixels(s, font) > width) {
                s = s.substring(0, s.length() - 1) as String;
            }
            text(dc, y, font, lines[i][1], s);
        }
    }

    // lights: [label, 1 on / 0 off / null unknown], one segment each
    function drawLights(dc as Graphics.Dc, lights as Array<Array>, stale as Boolean) as Void {
        var n = lights.size();
        if (n == 0) {
            return;
        }
        var step = 360 / n;
        dc.setPenWidth(pen);
        for (var i = 0; i < n; i++) {
            var on = lights[i][1];
            var color = on == null ? Graphics.COLOR_BLACK : (on == 1 ? (stale ? GREY : LIGHT) : DIM);
            dc.setColor(color, Graphics.COLOR_TRANSPARENT);
            arc(dc, r, i * step + 3, (i + 1) * step - 3);
            var p = point(i * step + step / 2.0, r - pen - 14);
            dc.setColor(on == 1 && !stale ? LIGHT : GREY, Graphics.COLOR_TRANSPARENT);
            dc.drawText(
                p[0],
                p[1],
                Graphics.FONT_XTINY,
                (on == null ? "?" : "") + (lights[i][0] as String),
                Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER
            );
        }
    }

    // arc clockwise between clock angles (degrees from 12 o'clock, may be
    // past 360)
    function arc(dc as Graphics.Dc, radius as Number, from as Number, to as Number) as Void {
        if (to - from >= 360) {
            dc.drawCircle(cx, cy, radius);
        } else if (to > from) {
            dc.drawArc(cx, cy, radius, Graphics.ARC_CLOCKWISE, (450 - from % 360) % 360, (450 - to % 360) % 360);
        }
    }

    function point(angle as Float, radius as Number) as [Number, Number] {
        var rad = Math.toRadians(angle - 90);
        return [cx + (radius * Math.cos(rad)).toNumber(), cy + (radius * Math.sin(rad)).toNumber()];
    }

    function text(dc as Graphics.Dc, y as Number, font as Graphics.FontType, color as Number, s as String) as Void {
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        dc.drawText(cx, y, font, s, Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
    }
}

class FaceDelegate extends WatchUi.WatchFaceDelegate {
    function initialize() {
        WatchFaceDelegate.initialize();
    }

    // Touch and hold on the ring at gg23: open GarminHomeAssistant through
    // the complication it publishes (tools/garmin-face/build.sh builds it).
    function onPress(event as WatchUi.ClickEvent) as Boolean {
        var ctx = (Application.getApp() as FaceApp).ctx;
        if (ctx == null || !"gg23".equals(ctx["mode"] as String)) {
            return false;
        }
        var xy = event.getCoordinates();
        var settings = System.getDeviceSettings();
        var dx = xy[0] - settings.screenWidth / 2;
        var dy = xy[1] - settings.screenHeight / 2;
        var inner = settings.screenWidth * 30 / 100;
        if (dx * dx + dy * dy < inner * inner) {
            return false;
        }
        var complications = Complications.getComplications();
        for (var c = complications.next(); c != null; c = complications.next()) {
            var id = c.complicationId;
            if (
                id != null &&
                c.getType() == Complications.COMPLICATION_TYPE_INVALID &&
                ("HomeAssistant".equals(c.longLabel) || "HA".equals(c.shortLabel))
            ) {
                try {
                    Complications.exitTo(id);
                    return true;
                } catch (e instanceof Lang.InvalidValueException) {
                    return false;
                }
            }
        }
        return false;
    }
}
