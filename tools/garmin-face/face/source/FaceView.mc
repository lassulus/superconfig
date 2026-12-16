import Toybox.ActivityMonitor;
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
// Vorlauf range of the ring without the Grafana panel's min/max, °C
const VORLAUF_MIN = 20.0;
const VORLAUF_MAX = 90.0;

const DIM = 0x333333;
const GREY = 0x888888;
const FIRE = 0xff5500;
// c-base and plain: one colour per event, in order of start time; none of
// the status colours, repeated only after the last
const EVENT_COLORS = [0x00aaff, 0x55ff55, 0xff55ff, 0xffff55, 0x00ffff, 0xaa77ff] as Array<Number>;
const LIGHT = 0xffaa00;

class FaceView extends WatchUi.WatchFace {
    var sleeping as Boolean = false;
    var cx as Number = 0;
    var cy as Number = 0;
    // radius and width of the ring
    var r as Number = 0;
    var pen as Number = 0;
    // centre of the time, lower in c-base mode when the event lines need room
    var timeY as Number = 0;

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

        var app = Application.getApp() as FaceApp;
        var ctx = app.ctx;
        var code = app.code;
        var mode = ctx == null ? "" : ctx["mode"] as String;
        // the trip is over by the watch's clock (all legs arrived, maybe
        // without a fetch since): the plain face from the plain data the
        // travel context carries
        if (mode.equals("travel") && !onTrip(ctx as Dictionary)) {
            mode = "plain";
        }
        // travel has its own centre
        if (!mode.equals("travel")) {
            var info = Gregorian.info(Time.now(), Time.FORMAT_MEDIUM);
            var battery = System.getSystemStats().battery.format("%d") + "%";
            text(dc, cy + h * 17 / 100, Graphics.FONT_SMALL, GREY, info.day_of_week + " " + info.day + "  " + battery);
        }
        if (ctx == null) {
            text(dc, cy, Graphics.FONT_NUMBER_HOT, Graphics.COLOR_WHITE, time);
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
        // plain has its temperature and steps line there
        var statusY = cy + h * (mode.equals("plain") || mode.equals("travel") ? 37 : 30) / 100;
        text(dc, statusY, Graphics.FONT_XTINY, stale ? GREY : Graphics.COLOR_RED, status);

        var timeFont = Graphics.FONT_NUMBER_HOT as Graphics.FontType;
        timeY = cy;
        if (mode.equals("hoelle")) {
            drawVorlauf(dc, ctx, stale);
        } else if (mode.equals("cbase")) {
            // the current half of the dial: 00:00-12:00 or 12:00-24:00
            var now = clock.hour * 60 + clock.min;
            timeFont = drawEvents(dc, ctx["events"] as Array<Array>, now, stale, now < 720 ? 0 : 720, 720);
        } else if (mode.equals("plain")) {
            timeFont = drawPlain(dc, ctx, clock.hour * 60 + clock.min, stale);
        } else if (mode.equals("gg23")) {
            drawLights(dc, ctx["lights"] as Array<Array>, stale);
        } else if (mode.equals("travel")) {
            timeFont = drawTravel(dc, ctx, stale);
        }
        text(dc, timeY, timeFont, Graphics.COLOR_WHITE, time);
    }

    // Alte Hölle with the boiler running: the Vorlauf as ring and number in
    // the colour of the Grafana panel's thresholds (FIRE without), the ring
    // over the panel's min/max (else VORLAUF_MIN-VORLAUF_MAX); below the
    // number the Flori (Vorlauf change, K/min) in its panel's colour.
    function drawVorlauf(dc as Graphics.Dc, ctx as Dictionary, stale as Boolean) as Void {
        var h = dc.getHeight();
        var vorlauf = (ctx["vorlauf"] as Numeric).toFloat();
        var scale = ctx["scale"] as Array<Numeric>?;
        var min = scale == null ? VORLAUF_MIN : scale[0].toFloat();
        var max = scale == null ? VORLAUF_MAX : scale[1].toFloat();
        var fraction = max > min ? (vorlauf - min) / (max - min) : 1.0;
        fraction = fraction < 0.0 ? 0.0 : (fraction > 1.0 ? 1.0 : fraction);
        var color = stale ? GREY : (ctx["color"] == null ? FIRE : ctx["color"] as Number);
        dc.setPenWidth(pen);
        dc.setColor(DIM, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(cx, cy, r);
        dc.setColor(color, Graphics.COLOR_TRANSPARENT);
        arc(dc, r, 0, (fraction * 360).toNumber());
        var flori = ctx["flori"] as Numeric?;
        if (flori == null) {
            text(dc, cy - h * 22 / 100, Graphics.FONT_MEDIUM, color, vorlauf.format("%.0f") + "°");
            return;
        }
        text(dc, cy - h * 27 / 100, Graphics.FONT_MEDIUM, color, vorlauf.format("%.0f") + "°");
        var f = flori.toFloat();
        var unit = ctx["flori_unit"] as String?;
        var floriColor = stale ? GREY : (ctx["flori_color"] == null ? Graphics.COLOR_WHITE : ctx["flori_color"] as Number);
        text(dc, cy - h * 17 / 100, Graphics.FONT_TINY, floriColor, (f >= 0 ? "+" : "") + f.format("%.1f") + (unit == null ? "" : " " + unit));
        timeY = cy + h * 2 / 100;
    }

    // Anywhere else: lass's own events of today on a 24 h dial (midnight
    // at the top, 0/6/12/18 marked), the temperature at his position and
    // today's steps below the date.
    function drawPlain(dc as Graphics.Dc, ctx as Dictionary, now as Number, stale as Boolean) as Graphics.FontType {
        var events = ctx["events"] as Array<Array>?;
        var timeFont = drawEvents(dc, events == null ? [] as Array<Array> : events, now, stale, 0, 1440);
        var font = Graphics.FONT_XTINY;
        for (var hour = 0; hour < 24; hour += 6) {
            var p = point(hour * 15.0, r);
            dc.setColor(Graphics.COLOR_BLACK, Graphics.COLOR_TRANSPARENT);
            dc.fillCircle(p[0], p[1], dc.getFontHeight(font) / 2);
            dc.setColor(GREY, Graphics.COLOR_TRANSPARENT);
            dc.drawText(p[0], p[1], font, hour.toString(), Graphics.TEXT_JUSTIFY_CENTER | Graphics.TEXT_JUSTIFY_VCENTER);
        }
        var temp = ctx["temp"] as Numeric?;
        var steps = ActivityMonitor.getInfo().steps;
        text(
            dc,
            cy + dc.getHeight() * 27 / 100,
            Graphics.FONT_TINY,
            Graphics.COLOR_WHITE,
            (temp == null ? "--" : temp.toFloat().format("%.0f")) + "°   " + grouped(steps == null ? 0 : steps) + " steps"
        );
        return timeFont;
    }

    // whether a leg of the travel context has not arrived yet
    function onTrip(ctx as Dictionary) as Boolean {
        var legs = ctx["legs"] as Array<Array>?;
        if (legs == null || legs.size() == 0) {
            return false;
        }
        var now = Time.now().value();
        return (legs[legs.size() - 1][1] as Number) > now;
    }

    // lass's trip (watch-context's travel mode): legs are [dep, arr (epochs,
    // live), dep delay, arr delay (minutes), mode, line, to, at, note]. The
    // current leg is the first not arrived, from the watch's clock, so ended
    // legs drop out between fetches; drawn only while one is left (onTrip).
    // On a leg the ring fills from departure to arrival; before a departure
    // it empties toward it, like a timer running out (from the previous
    // arrival, or 30 minutes before the first departure). Centre: the final
    // arrival small, the time, what to do next
    // large (where to get off, or the line and where to board) with its
    // planned time and the delay, the leg's note small.
    function drawTravel(dc as Graphics.Dc, ctx as Dictionary, stale as Boolean) as Graphics.FontType {
        var h = dc.getHeight();
        var now = Time.now().value();
        var legs = ctx["legs"] as Array<Array>;
        var i = 0;
        while (i < legs.size() && (legs[i][1] as Number) <= now) {
            i++;
        }
        timeY = cy - h * 13 / 100;
        dc.setPenWidth(pen);
        dc.setColor(DIM, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(cx, cy, r);
        var inner = r - pen / 2 - 6;
        var arrival = " " + hhmm(legs[legs.size() - 1][1] as Number);
        textIn(dc, cy - h * 29 / 100, Graphics.FONT_TINY, GREY, ctx["dest"] as String, arrival, inner);
        var leg = legs[i];
        var dep = leg[0] as Number;
        var arr = leg[1] as Number;
        var to = leg[6] as String;
        var action;
        var at;
        var delay;
        var fraction;
        if (now < dep) {
            var from = i > 0 ? legs[i - 1][1] as Number : dep - 30 * 60;
            fraction = (dep - now).toFloat() / (dep > from ? dep - from : 1);
            dc.setColor(stale ? GREY : LIGHT, Graphics.COLOR_TRANSPARENT);
            action = (leg[5] as String) + " " + (leg[7] as String);
            if (action.equals(" ")) {
                action = "Walk to " + to;
            }
            delay = leg[2] as Number;
            at = dep;
        } else {
            fraction = (now - dep).toFloat() / (arr > dep ? arr - dep : 1);
            dc.setColor(stale ? GREY : EVENT_COLORS[0], Graphics.COLOR_TRANSPARENT);
            action = ((leg[4] as String).equals("walk") ? "Walk to " : "Off at ") + to;
            delay = leg[3] as Number;
            at = arr;
        }
        arc(dc, r, 0, (fraction > 1.0 ? 360 : fraction * 360).toNumber());
        var font = Graphics.FONT_MEDIUM;
        textIn(dc, cy + h * 5 / 100, font, Graphics.COLOR_WHITE, action, "", inner);
        textLate(dc, cy + h * 16 / 100, font, hhmm(at - 60 * delay), delay, inner);
        // riding: what to catch next instead of the note
        if (now >= dep && i + 1 < legs.size()) {
            var next = legs[i + 1];
            if ((next[4] as String).equals("walk")) {
                textIn(dc, cy + h * 27 / 100, Graphics.FONT_TINY, Graphics.COLOR_WHITE, "» walk to " + (next[6] as String), "", inner);
            } else {
                var nextDelay = next[2] as Number;
                var catch_ = "» " + (next[5] as String) + " " + (next[7] as String) + " " + hhmm((next[0] as Number) - 60 * nextDelay);
                // smaller rather than cut, it is what lass has to catch
                var y = cy + h * 27 / 100;
                var small = Graphics.FONT_TINY;
                if (dc.getTextWidthInPixels(catch_ + (nextDelay > 0 ? " +" + nextDelay : ""), small) > widthAt(dc, y, small, inner)) {
                    small = Graphics.FONT_XTINY;
                }
                textLate(dc, y, small, catch_, nextDelay, inner);
            }
        } else {
            textIn(dc, cy + h * 27 / 100, Graphics.FONT_TINY, GREY, leg[8] as String, "", inner);
        }
        return Graphics.FONT_NUMBER_MEDIUM;
    }

    // s in white and "+delay" in the delay colour, centred together, s cut
    // so that both fit inside the circle of radius inner
    function textLate(dc as Graphics.Dc, y as Number, font as Graphics.FontType, s as String, delay as Number, inner as Number) as Void {
        var late = delay > 0 ? " +" + delay : "";
        s = fit(dc, s, font, widthAt(dc, y, font, inner) - dc.getTextWidthInPixels(late, font));
        var x = cx - dc.getTextWidthInPixels(s + late, font) / 2;
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x, y, font, s, Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER);
        dc.setColor(FIRE, Graphics.COLOR_TRANSPARENT);
        dc.drawText(x + dc.getTextWidthInPixels(s, font), y, font, late, Graphics.TEXT_JUSTIFY_LEFT | Graphics.TEXT_JUSTIFY_VCENTER);
    }

    // the width of the circle of radius inner at the letters of a line at y
    function widthAt(dc as Graphics.Dc, y as Number, font as Graphics.FontType, inner as Number) as Number {
        var dy = (y > cy ? y - cy : cy - y) + dc.getFontHeight(font) / 3;
        return dy < inner ? 2 * Math.sqrt(inner * inner - dy * dy).toNumber() : 0;
    }

    // the watch's local time of an epoch, "18:41"
    function hhmm(epoch as Number) as String {
        var info = Gregorian.info(new Time.Moment(epoch), Time.FORMAT_SHORT);
        return (info.hour as Number).format("%02d") + ":" + (info.min as Number).format("%02d");
    }

    // s and then keep centred at y, s cut with "…" so that both fit inside
    // the circle of radius inner
    function textIn(
        dc as Graphics.Dc,
        y as Number,
        font as Graphics.FontType,
        color as Number,
        s as String,
        keep as String,
        inner as Number
    ) as Void {
        var width = widthAt(dc, y, font, inner) - dc.getTextWidthInPixels(keep, font);
        text(dc, y, font, color, fit(dc, s, font, width) + keep);
    }

    // s, cut with "…" to at most width pixels
    function fit(dc as Graphics.Dc, s as String, font as Graphics.FontType, width as Number) as String {
        if (dc.getTextWidthInPixels(s, font) <= width) {
            return s;
        }
        while (s.length() > 1 && dc.getTextWidthInPixels(s + "…", font) > width) {
            s = s.substring(0, s.length() - 1) as String;
        }
        return s + "…";
    }

    // 4312 -> "4 312"
    function grouped(n as Number) as String {
        var s = (n % 1000).format(n >= 1000 ? "%03d" : "%d");
        return n >= 1000 ? grouped(n / 1000) + " " + s : s;
    }

    // events: [start, end, title] of today, in minutes since midnight, on
    // the part of the dial from `start` that is `span` minutes long
    // (720: read like the hour hand, 1440: midnight at the top): each event
    // from its start to its end, cut to that part, overlapping events on
    // their own lanes inside the outer one, ended ones grey, a dot at now.
    // Those not ended are listed above the time. Returns the font for the
    // time: smaller if the lines need the room.
    function drawEvents(
        dc as Graphics.Dc,
        events as Array<Array>,
        now as Number,
        stale as Boolean,
        first as Number,
        span as Number
    ) as Graphics.FontType {
        dc.setPenWidth(pen / 3);
        dc.setColor(DIM, Graphics.COLOR_TRANSPARENT);
        dc.drawCircle(cx, cy, r);
        dc.setPenWidth(pen);
        // end of the last event on each lane (at most 3), greedy by start time
        var laneEnds = [] as Array<Number>;
        var lines = [] as Array<[String, Number]>;
        // events of the window so far, for their colour
        var n = 0;
        for (var i = 0; i < events.size(); i++) {
            var event = events[i];
            var start = event[0] as Number;
            var end = event[1] as Number;
            var from = start > first ? start : first;
            var to = end < first + span ? end : first + span;
            if (to <= from) {
                continue;
            }
            var eventColor = EVENT_COLORS[n % EVENT_COLORS.size()];
            n++;
            var lane = 0;
            while (lane < laneEnds.size() && laneEnds[lane] > from) {
                lane++;
            }
            var color = GREY;
            if (lane < 3) {
                if (lane == laneEnds.size()) {
                    laneEnds.add(to);
                } else {
                    laneEnds[lane] = to;
                }
                color = stale || end <= now ? GREY : eventColor;
                dc.setColor(color, Graphics.COLOR_TRANSPARENT);
                arc(dc, r - lane * (pen + 3), from * 360 / span, to * 360 / span);
            }
            if (end > now && lines.size() < 3) {
                var hhmm = (start / 60).format("%02d") + ":" + (start % 60).format("%02d");
                lines.add([hhmm + " " + (event[2] as String), color]);
            }
        }
        // now
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        var p = point(now * 360.0 / span, r);
        dc.fillCircle(p[0], p[1], pen / 2 + 2);

        // one line per event above the time, inside the innermost lane: the
        // first of these layouts (time font, line font, the time moved down by
        // this many half lines) all lines fit in, else the last one, cut with "…"
        var inner = r - (laneEnds.size() - 1) * (pen + 3) - pen / 2 - 4;
        var layouts = [
            [Graphics.FONT_NUMBER_HOT, Graphics.FONT_TINY, 0],
            [Graphics.FONT_NUMBER_HOT, Graphics.FONT_XTINY, 0],
            [Graphics.FONT_NUMBER_MEDIUM, Graphics.FONT_XTINY, 1]
        ] as Array<[Graphics.FontType, Graphics.FontType, Number]>;
        for (var i = 0; i < layouts.size(); i++) {
            var last = i == layouts.size() - 1;
            timeY = cy + layouts[i][2] * dc.getFontHeight(layouts[i][1]) / 2;
            if (drawLines(dc, lines, inner, layouts[i][0], layouts[i][1], last)) {
                return layouts[i][0];
            }
        }
        return Graphics.FONT_NUMBER_HOT;
    }

    // the lines above the time in timeFont at timeY, if they fit or cut is set
    function drawLines(
        dc as Graphics.Dc,
        lines as Array<[String, Number]>,
        inner as Number,
        timeFont as Graphics.FontType,
        font as Graphics.FontType,
        cut as Boolean
    ) as Boolean {
        var lh = dc.getFontHeight(font);
        // the number font's box is about twice its digits: their top is about
        // its descent above the centre
        var bottom = timeY - Graphics.getFontDescent(timeFont) - lh / 2 - 2;
        var texts = [] as Array<String>;
        for (var i = 0; i < lines.size(); i++) {
            // the top of the line's letters is where it is narrowest
            var dy = lh / 3 + (lines.size() - 1 - i) * lh + cy - bottom;
            var width = dy < inner ? 2 * Math.sqrt(inner * inner - dy * dy).toNumber() : 0;
            var s = lines[i][0];
            if (!cut && dc.getTextWidthInPixels(s, font) > width) {
                return false;
            }
            texts.add(fit(dc, s, font, width));
        }
        for (var i = 0; i < texts.size(); i++) {
            text(dc, bottom - (texts.size() - 1 - i) * lh, font, lines[i][1], texts[i]);
        }
        return true;
    }

    // lights: [name, 1 on / 0 off / null unknown], one segment each in
    // watch-context's order, without names (the lights app has them):
    // on amber, off dim, unknown a thin dim line
    function drawLights(dc as Graphics.Dc, lights as Array<Array>, stale as Boolean) as Void {
        var n = lights.size();
        if (n == 0) {
            return;
        }
        var step = 360 / n;
        for (var i = 0; i < n; i++) {
            var on = lights[i][1];
            dc.setPenWidth(on == null ? pen / 3 : pen);
            dc.setColor(on == 1 ? (stale ? GREY : LIGHT) : DIM, Graphics.COLOR_TRANSPARENT);
            arc(dc, r, i * step + 3, (i + 1) * step - 3);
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
