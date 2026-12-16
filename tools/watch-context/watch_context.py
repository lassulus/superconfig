"""Serve the context of lass's Garmin watch face (tools/garmin-face) as one small JSON.

GET /context: where lass is (Home Assistant's person state, mapped to a mode by
the config) and what the face shows there; anywhere else ("plain") lass's own
calendar of today (CalDAV) and the temperature at his position (Open-Meteo).
PUT/GET/DELETE /trip (agent token, README.md): lass's
current trip, which beats every other mode while it is on; with an ntfy URL a
push before every boarding and getting off (vibration alarm). GET /lights: the
gg23 lights,
POST /toggle (`{"light": <index>}` or `?light=<index>`): switch one of them, for
the lights app (tools/garmin-face/lights). GET /menu: the GarminHomeAssistant
menu of the configured lights. All need the watch token, as
`Authorization: Bearer <token>` (face, lights app) or `X-Watch-Token: <token>`
(GarminHomeAssistant sends that as its custom header with every request).
"""

import argparse
import base64
import datetime
import hmac
import json
import os
import socket
import sys
import threading
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
import zoneinfo
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import icalendar
import recurring_ical_events

# Event titles are cut to this many characters: the face shows one line and
# the JSON has to fit the watch's background memory.
TITLE_CHARS = 24


# Grafana's named colours (dark theme, getDarkHues of
# packages/grafana-data/src/themes/createVisualizationColors.ts)
GRAFANA_COLORS = {
    f"{shade}{hue}": color
    for hue, colors in {
        "red": ["#FFA6B0", "#FF7383", "#F2495C", "#E02F44", "#C4162A"],
        "orange": ["#FFCB7D", "#FFB357", "#FF9830", "#FF780A", "#FA6400"],
        "yellow": ["#FFF899", "#FFEE52", "#FADE2A", "#F2CC0C", "#E0B400"],
        "green": ["#C8F2C2", "#96D98D", "#73BF69", "#56A64B", "#37872D"],
        "blue": ["#C0D8FF", "#8AB8FF", "#5794F2", "#3274D9", "#1F60C4"],
        "purple": ["#DEB6F2", "#CA95E5", "#B877D9", "#A352CC", "#8F3BB8"],
    }.items()
    for shade, color in zip(["super-light-", "light-", "", "semi-dark-", "dark-"], colors)
}


def grafana_color(name):
    """A Grafana colour (named or #rrggbb) as 0xRRGGBB, None if unknown."""
    color = GRAFANA_COLORS.get(name, name)
    if isinstance(color, str) and len(color) == 7 and color[0] == "#":
        try:
            return int(color[1:], 16)
        except ValueError:
            pass
    return None


def threshold_color(steps, value):
    """The colour of Grafana's absolute thresholds at value: the first step
    is the base (from -Infinity), each further one from its value on."""
    color = None
    for i, step in enumerate(steps):
        if i == 0 or (step.get("value") is not None and value >= step["value"]):
            color = step.get("color")
    return grafana_color(color)


def http_fetch(url, headers=None, body=None, method=None):
    request = urllib.request.Request(url, data=body, headers=headers or {}, method=method)
    with urllib.request.urlopen(request, timeout=10) as response:
        return response.read()


class Upstream:
    """Last value of an upstream, loaded again once it is `ttl` seconds old.

    A failed load is retried on the next get. Meanwhile get reports the
    failure and returns the last good value if `keep_stale`, else None."""

    def __init__(self, name, ttl, load, keep_stale=False):
        self.name, self.ttl, self.load, self.keep_stale = name, ttl, load, keep_stale
        self.value, self.loaded, self.ok, self.version = None, None, True, 0

    def get(self, now, errors):
        if self.loaded is None or not self.ok or now - self.loaded >= self.ttl:
            try:
                self.value = self.load()
                self.loaded, self.ok = now, True
                self.version += 1
            except Exception as e:
                print(f"{self.name}: {e!r}", file=sys.stderr)
                self.ok = False
                if not self.keep_stale:
                    self.value = None
        if not self.ok:
            errors.add(self.name)
        return self.value


def light_entities(light):
    """A light is one entity or several switched together (`entities`)."""
    return light.get("entities") or [light["entity"]]


class HassError(Exception):
    pass


# The calendar resources with a VEVENT on the day, unexpanded: the server's
# <C:expand> turns all-day DATE values into UTC datetimes (Stalwart does),
# so recurrences are expanded here, like the c-base calendar.
CALDAV_QUERY = """<?xml version="1.0" encoding="utf-8"?>
<C:calendar-query xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
  <D:prop><C:calendar-data/></D:prop>
  <C:filter>
    <C:comp-filter name="VCALENDAR">
      <C:comp-filter name="VEVENT"><C:time-range start="{start}" end="{end}"/></C:comp-filter>
    </C:comp-filter>
  </C:filter>
</C:calendar-query>
"""


TRIP_MODES = {"train", "bus", "tram", "subway", "ferry", "plane", "walk"}
# keys of a leg: required, then optional text and optional delays (minutes)
LEG_TEXT = {"mode", "to", "dep", "arr"}, {"line", "from", "at", "note"}
LEG_DELAYS = {"dep_delay", "arr_delay"}
# the watch has little memory: short texts, few legs
TRIP_TEXT_CHARS = 48
TRIP_LEGS = 12
# legs in /context
TRAVEL_LEGS = 4
# a trip is on from this long before its first departure
TRIP_LEAD_SECONDS = 30 * 60


def validate_trip(trip):
    """The trip as stored, or ValueError with a short reason."""

    def text(value, key):
        if not isinstance(value, str) or not value or len(value) > TRIP_TEXT_CHARS:
            raise ValueError(f"{key}: text of 1-{TRIP_TEXT_CHARS} characters")
        return value

    if not isinstance(trip, dict) or set(trip) != {"dest", "legs"}:
        raise ValueError("expected an object with dest and legs")
    text(trip["dest"], "dest")
    legs = trip["legs"]
    if not isinstance(legs, list) or not 0 < len(legs) <= TRIP_LEGS:
        raise ValueError(f"legs: 1-{TRIP_LEGS} legs")
    for i, leg in enumerate(legs):
        required, optional = LEG_TEXT
        if not isinstance(leg, dict):
            raise ValueError(f"legs[{i}]: expected an object")
        if not required <= set(leg) <= required | optional | LEG_DELAYS:
            raise ValueError(f"legs[{i}]: needs {', '.join(sorted(required))}, may have "
                             f"{', '.join(sorted(optional | LEG_DELAYS))}")
        for key in required | optional:
            if key in leg:
                text(leg[key], f"legs[{i}].{key}")
        if leg["mode"] not in TRIP_MODES:
            raise ValueError(f"legs[{i}].mode: one of {', '.join(sorted(TRIP_MODES))}")
        for key in LEG_DELAYS:
            delay = leg.get(key, 0)
            if not isinstance(delay, int) or isinstance(delay, bool) or not -60 <= delay <= 1440:
                raise ValueError(f"legs[{i}].{key}: minutes, -60 to 1440")
        try:
            dep, arr = (datetime.datetime.fromisoformat(leg[key]) for key in ("dep", "arr"))
        except ValueError:
            raise ValueError(f"legs[{i}]: dep and arr are ISO 8601 times") from None
        if dep.tzinfo is None or arr.tzinfo is None:
            raise ValueError(f"legs[{i}]: dep and arr need an offset (+01:00)")
        if arr < dep:
            raise ValueError(f"legs[{i}]: arr before dep")
        if i and dep < datetime.datetime.fromisoformat(legs[i - 1]["dep"]):
            raise ValueError(f"legs[{i}]: departs before legs[{i - 1}]")
    return trip


def live(leg, key):
    """Epoch of the leg's dep or arr with its delay."""
    planned = datetime.datetime.fromisoformat(leg[key]).timestamp()
    return int(planned) + 60 * leg.get(f"{key}_delay", 0)


class Trip:
    """lass's current trip as an agent put it, kept in a file over restarts.
    Agents update it; this only stores it and says when it is on."""

    def __init__(self, path):
        self.path, self.trip, self.lock = path, None, threading.Lock()
        try:
            with open(path) as f:
                self.trip = validate_trip(json.load(f))
        except FileNotFoundError:
            pass
        except ValueError as e:
            print(f"trip: ignoring {path}: {e}", file=sys.stderr)

    def put(self, trip):
        trip = validate_trip(trip)
        with self.lock:
            with open(f"{self.path}.tmp", "w") as f:
                json.dump(trip, f, ensure_ascii=False)
            os.replace(f"{self.path}.tmp", self.path)
            self.trip = trip

    def get(self):
        return self.trip

    def delete(self):
        with self.lock:
            self.trip = None
            try:
                os.remove(self.path)
            except FileNotFoundError:
                pass

    def travel(self, now):
        """The travel context while the trip is on (from TRIP_LEAD_SECONDS
        before the first departure to the last arrival, live times), else
        None; an ended trip is dropped."""
        trip = self.trip
        if trip is None or now < live(trip["legs"][0], "dep") - TRIP_LEAD_SECONDS:
            return None
        if now >= live(trip["legs"][-1], "arr"):
            self.delete()
            return None
        legs = [
            [
                live(leg, "dep"),
                live(leg, "arr"),
                leg.get("dep_delay", 0),
                leg.get("arr_delay", 0),
                leg["mode"],
                leg.get("line", ""),
                leg["to"],
                leg.get("at", ""),
                leg.get("note", ""),
            ]
            for leg in trip["legs"]
            if live(leg, "arr") > now
        ]
        return {"mode": "travel", "dest": trip["dest"], "legs": legs[:TRAVEL_LEGS]}


# an alarm whose moment is longer ago than this is not sent (any more)
ALARM_LATE_SECONDS = 60


def header_text(text):
    """A header value: non-ASCII as RFC 2047 encoded word, which ntfy decodes."""
    if text.isascii():
        return text
    return "=?UTF-8?B?" + base64.b64encode(text.encode()).decode() + "?="


class Alarms:
    """Vibration alarms of the trip: `lead` seconds before every live
    departure (board) and arrival (get off) of a non-walk leg, a push to ntfy
    that Gadgetbridge forwards to the watch. What was sent is kept in
    `sent_path` over restarts; a key holds the live time, so a delay that
    moves the time gives a new alarm."""

    def __init__(self, trip, url, lead, tz, sent_path, send=http_fetch, clock=time.time):
        self.trip, self.url, self.lead, self.tz = trip, url, lead, tz
        self.sent_path, self.send, self.clock = sent_path, send, clock
        self.sent = set()
        try:
            with open(sent_path) as f:
                self.sent = {tuple(key) for key in json.load(f)}
        except FileNotFoundError:
            pass
        except (ValueError, TypeError) as e:
            print(f"alarms: ignoring {sent_path}: {e}", file=sys.stderr)

    def moments(self, trip):
        """(key, epoch, title) of every alarm of the trip."""
        for i, leg in enumerate(trip["legs"]):
            if leg["mode"] == "walk":
                continue
            board = " ".join(filter(None, [leg.get("line"), leg.get("at")])) or leg["mode"]
            for kind, key, title in [("board", "dep", f"Board: {board}"), ("off", "arr", f"Get off: {leg['to']}")]:
                when = live(leg, key)
                yield (kind, i, when), when, title

    def tick(self):
        trip, now = self.trip.get(), self.clock()
        due = []
        if trip is not None:
            for key, when, title in self.moments(trip):
                moment = when - self.lead
                if key not in self.sent and moment <= now <= moment + ALARM_LATE_SECONDS:
                    due.append((key, when, title))
        for key, when, title in due:
            body = datetime.datetime.fromtimestamp(when, self.tz).strftime("%H:%M")
            try:
                self.send(self.url, {"Title": header_text(title), "Priority": "4"}, body.encode(), "POST")
            except Exception as e:
                # sent again on the next tick, until it is too late
                print(f"alarms: {title}: {e}", file=sys.stderr)
                continue
            self.sent.add(key)
        # keys that cannot be due any more are dropped
        old = {key for key in self.sent if key[2] - self.lead + ALARM_LATE_SECONDS < now}
        if due or old:
            self.sent -= old
            with open(f"{self.sent_path}.tmp", "w") as f:
                json.dump(sorted(self.sent), f)
            os.replace(f"{self.sent_path}.tmp", self.sent_path)


def alarm_loop(config, trip, trip_file, ntfy_url_file):
    """The alarms of the trip in a background thread, every
    alarm.tick_seconds; None without an ntfy URL."""
    if ntfy_url_file is None:
        return None
    with open(ntfy_url_file) as f:
        url = f.read().strip()
    if not url:
        sys.exit(f"{ntfy_url_file} is empty")
    alarm = config["alarm"]
    sent_path = os.path.join(os.path.dirname(os.path.abspath(trip_file)), "alarms-sent.json")
    alarms = Alarms(trip, url, alarm["lead_seconds"], zoneinfo.ZoneInfo(config["timezone"]), sent_path)

    def loop():
        while True:
            try:
                alarms.tick()
            except Exception as e:
                # the alarms are best effort; the service and the loop go on
                print(f"alarms: {e}", file=sys.stderr)
            time.sleep(alarm["tick_seconds"])

    thread = threading.Thread(target=loop, name="alarms", daemon=True)
    thread.start()
    return thread


class Context:
    def __init__(self, config, hass_token, caldav_password, trip=None, fetch=http_fetch, clock=time.time):
        self.config, self.fetch, self.clock, self.trip = config, fetch, clock, trip
        self.tz = zoneinfo.ZoneInfo(config["timezone"])
        ttl = config["cache_seconds"]
        hass = config["hass"]
        headers = {"Authorization": f"Bearer {hass_token}"}
        self.hass_url, self.hass_headers = hass["url"], headers

        def state(entity):
            url = f"{hass['url']}/api/states/{entity}"
            return lambda: json.loads(fetch(url, headers))["state"]

        person = f"{hass['url']}/api/states/{hass['person']}"
        # state (zone) and attributes (latitude, longitude)
        self.person = Upstream("hass", ttl["hass"], lambda: json.loads(fetch(person, headers)))
        entities = [e for light in config["lights"] for e in light_entities(light)]
        self.states = {e: Upstream("hass", ttl["hass"], state(e)) for e in entities}
        # where the temperature is for, set before each get
        self.position = None
        self.weather = Upstream("weather", ttl["weather"], self.load_weather)
        caldav = config["caldav"]
        credentials = base64.b64encode(f"{caldav['user']}:{caldav_password}".encode()).decode()
        self.caldav_headers = {
            "Authorization": f"Basic {credentials}",
            "Content-Type": "application/xml; charset=utf-8",
            "Depth": "1",
        }
        # the day the cached events of lass's calendar are of
        self.caldav_day = None
        self.caldav = Upstream("caldav", ttl["calendar"], self.load_caldav, keep_stale=True)
        # the panels of the boiler's dashboard: queries, thresholds, min/max
        self.dashboard = Upstream("grafana", ttl["dashboard"], self.load_dashboard, keep_stale=True)
        self.vorlauf = Upstream("grafana", ttl["grafana"], lambda: self.panel_value("vorlauf"))
        self.flori = Upstream("grafana", ttl["grafana"], lambda: self.panel_value("flori"))
        self.calendars = [
            Upstream(
                "calendar",
                ttl["calendar"],
                lambda url=url: icalendar.Calendar.from_ical(fetch(url)),
                keep_stale=True,
            )
            for url in config["calendars"]
        ]
        # (day, calendar versions) -> events: expanding the RRULEs of the
        # whole c-base calendar takes seconds.
        self.events_key, self.events_value = None, None
        self.lock = threading.Lock()

    def load_dashboard(self):
        """The Vorlauf and Flori panels of the boiler's dashboard, by title
        (the Flori one may be missing: no Flori then)."""
        boiler = self.config["boiler"]
        response = self.fetch(f"{boiler['grafana']}/api/dashboards/uid/{boiler['dashboard']}")
        by_title = {}

        def walk(panels):
            # rows keep their collapsed panels inside
            for panel in panels:
                by_title.setdefault(panel.get("title"), panel)
                walk(panel.get("panels", []))

        walk(json.loads(response)["dashboard"].get("panels", []))
        panels = {key: by_title.get(boiler[key]) for key in ("vorlauf", "flori")}
        for key, panel in panels.items():
            if panel is None:
                print(f"grafana: no panel {boiler[key]!r} in dashboard {boiler['dashboard']}", file=sys.stderr)
        if panels["vorlauf"] is None:
            raise ValueError("no Vorlauf panel")
        return panels

    def panel_value(self, key):
        """The last value of the panel's own queries over the last 30
        minutes, like its lastNotNull; None without data in that range.
        Grafana resolves v.timeRangeStart and v.windowPeriod."""
        panel = self.dashboard.value[key]
        queries = [
            {**target, "datasource": target.get("datasource") or panel["datasource"], "intervalMs": 60000, "maxDataPoints": 30}
            for target in panel.get("targets", [])
            if not target.get("hide")
        ]
        response = self.fetch(
            f"{self.config['boiler']['grafana']}/api/ds/query",
            {"Content-Type": "application/json"},
            json.dumps({"from": "now-30m", "to": "now", "queries": queries}).encode(),
        )
        values = [
            value
            for result in json.loads(response)["results"].values()
            for frame in result.get("frames", [])
            for field, column in zip(frame["schema"]["fields"], frame["data"]["values"])
            if field.get("type") == "number"
            for value in column
            if value is not None
        ]
        return values[-1] if values else None

    def gauge(self, key, value):
        """Colour of the panel's thresholds at value, its min/max and unit,
        as far as the panel has them."""
        defaults = self.dashboard.value[key].get("fieldConfig", {}).get("defaults", {})
        gauge = {"color": threshold_color(defaults.get("thresholds", {}).get("steps", []), value)}
        if isinstance(defaults.get("min"), (int, float)) and isinstance(defaults.get("max"), (int, float)):
            gauge["scale"] = [defaults["min"], defaults["max"]]
        gauge["unit"] = defaults.get("unit")
        return {k: v for k, v in gauge.items() if v is not None}

    def load_weather(self):
        latitude, longitude = self.position
        query = urllib.parse.urlencode(
            {"latitude": latitude, "longitude": longitude, "current": "temperature_2m"}
        )
        return json.loads(self.fetch(f"{self.config['weather']['url']}?{query}"))["current"]["temperature_2m"]

    def load_caldav(self):
        day = self.caldav_day
        midnight = datetime.datetime.combine(day, datetime.time(), self.tz)
        start, end = (
            (midnight + datetime.timedelta(days=d)).astimezone(datetime.UTC).strftime("%Y%m%dT%H%M%SZ")
            for d in (0, 1)
        )
        response = self.fetch(
            self.config["caldav"]["url"],
            self.caldav_headers,
            CALDAV_QUERY.format(start=start, end=end).encode(),
            "REPORT",
        )
        calendars = [
            icalendar.Calendar.from_ical(data.text)
            for data in ET.fromstring(response).iter("{urn:ietf:params:xml:ns:caldav}calendar-data")
        ]
        return self.expand(day, calendars)

    def own_events(self, now, errors):
        """Today's events of lass's calendar."""
        day = datetime.datetime.fromtimestamp(now, self.tz).date()
        if day != self.caldav_day:
            self.caldav_day, self.caldav.value, self.caldav.loaded = day, None, None
        return self.caldav.get(now, errors) or []

    def events(self, now, errors):
        day = datetime.datetime.fromtimestamp(now, self.tz).date()
        calendars = [c.get(now, errors) for c in self.calendars]
        key = (day, tuple(c.version for c in self.calendars))
        if key != self.events_key:
            self.events_key, self.events_value = key, self.expand(day, calendars)
        return self.events_value

    def expand(self, day, calendars):
        """[start, end, title] of the calendars' events on the day, in minutes
        since its midnight, cut to the day, sorted; all-day events left out."""

        def minute(dt):
            dt = dt.astimezone(self.tz) if dt.tzinfo else dt.replace(tzinfo=self.tz)
            if dt.date() < day:
                return 0
            if dt.date() > day:
                return 1440
            return dt.hour * 60 + dt.minute

        events = set()
        for calendar in calendars:
            if calendar is None:
                continue
            for event in recurring_ical_events.of(calendar).at(day):
                # all-day events would cover the whole ring
                if not isinstance(event.start, datetime.datetime):
                    continue
                start, end = minute(event.start), minute(event.end)
                # nothing of it on this day (or no length) to draw
                if start < end:
                    events.add((start, end, str(event.get("SUMMARY", ""))[:TITLE_CHARS]))
        return [list(e) for e in sorted(events)]

    def get(self):
        with self.lock:
            now = self.clock()
            errors = set()
            config = self.config
            person = self.person.get(now, errors) or {}
            # travel carries the plain data too: the face falls back to it
            # once the last leg has arrived by the watch's clock, also
            # without a new fetch
            travel = self.trip and self.trip.travel(now)
            mode = config["zones"].get(person.get("state"))
            context = {"mode": "plain"}
            if travel:
                context = travel
            elif mode == "hoelle" and self.dashboard.get(now, errors):
                vorlauf = self.vorlauf.get(now, errors)
                if vorlauf is not None and vorlauf >= config["boiler"]["threshold"]:
                    context = self.hoelle(now, vorlauf, errors)
            elif mode == "cbase":
                context = {"mode": "cbase", "events": self.events(now, errors)}
            elif mode == "gg23":
                context = {"mode": "gg23", "lights": self.lights(now, errors)}
            if context["mode"] in ("plain", "travel"):
                attributes = person.get("attributes", {})
                self.position = (attributes.get("latitude"), attributes.get("longitude"))
                if None not in self.position:
                    temp = self.weather.get(now, errors)
                    if temp is not None:
                        context["temp"] = round(temp, 1)
                context["events"] = self.own_events(now, errors)
            context["ts"] = int(now)
            if errors:
                context["err"] = ",".join(sorted(errors))
            return context


    def hoelle(self, now, vorlauf, errors):
        """The Vorlauf and the Flori (its change in K/min) with the colours,
        scale and unit of their panels."""
        gauge = self.gauge("vorlauf", vorlauf)
        context = {"mode": "hoelle", "vorlauf": round(vorlauf, 1)}
        context.update({k: gauge[k] for k in ("color", "scale") if k in gauge})
        flori = self.flori.get(now, errors) if self.dashboard.value["flori"] else None
        if flori is not None:
            gauge = self.gauge("flori", flori)
            # + 0.0: no -0.0, the face writes the sign
            context["flori"] = round(flori, 1) + 0.0
            context.update({f"flori_{k}": gauge[k] for k in ("color", "unit") if k in gauge})
        return context

    def lights(self, now, errors):
        """[name, 1 on / 0 off / None unknown]: on if any of its entities is
        on (unavailable or not fetched counts as unknown)."""
        lights = []
        for light in self.config["lights"]:
            states = [self.states[e].get(now, errors) for e in light_entities(light)]
            state = 1 if "on" in states else (0 if "off" in states else None)
            lights.append([light["name"], state])
        return lights

    def get_lights(self):
        with self.lock:
            now = self.clock()
            errors = set()
            reply = {"lights": self.lights(now, errors), "ts": int(now)}
            if errors:
                reply["err"] = ",".join(sorted(errors))
            return reply

    def toggle(self, index):
        """Switch light `index` (IndexError if there is none): one entity
        with light.toggle, several off if any is on, else all on. Answers the
        lights with the states HA reports back, or the expected ones."""
        light = self.config["lights"][index]
        entities = light_entities(light)
        with self.lock:
            now = self.clock()
            errors = set()
            # the current states, not the cached ones
            for e in entities:
                self.states[e].loaded = None
            states = [self.states[e].get(now, errors) for e in entities]
            if errors:
                raise HassError("states")
            if len(entities) == 1:
                service, expected = "toggle", {"on": "off", "off": "on"}.get(states[0])
            elif "on" in states:
                service, expected = "turn_off", "off"
            else:
                service, expected = "turn_on", "on"
            try:
                response = self.fetch(
                    f"{self.hass_url}/api/services/light/{service}",
                    {**self.hass_headers, "Content-Type": "application/json"},
                    json.dumps({"entity_id": entities}).encode(),
                )
            except Exception as e:
                print(f"hass: {e!r}", file=sys.stderr)
                raise HassError(service) from e
            # HA answers the states that changed during the call; a bulb
            # that reports late gets the expected state
            changed = {s["entity_id"]: s["state"] for s in json.loads(response or b"[]")}
            for e in entities:
                state = changed.get(e, expected)
                if state is not None:
                    self.states[e].value, self.states[e].loaded = state, now
            reply = {"lights": self.lights(now, errors), "ts": int(now)}
            if errors:
                reply["err"] = ",".join(sorted(errors))
            return reply


def menu(config):
    """GarminHomeAssistant's menu (its config_url): the lights as toggles, a
    light of several entities as one toggle per entity."""
    items = []
    for light in config["lights"]:
        entities = light_entities(light)
        for i, entity in enumerate(entities):
            name = light["name"] if len(entities) == 1 else f"{light['name']} {i + 1}"
            items.append({"entity": entity, "name": name, "type": "toggle"})
    return {"items": items}


# largest PUT /trip body
TRIP_BYTES = 8192


def handler(context, menu, token, agent_token):
    class Handler(BaseHTTPRequestHandler):
        def sent(self):
            scheme, _, bearer = self.headers.get("Authorization", "").partition(" ")
            return (self.headers.get("X-Watch-Token") or (bearer if scheme == "Bearer" else "")).encode()

        def authorized(self):
            return hmac.compare_digest(self.sent(), token.encode())

        def trip(self, method):
            """/trip, for agents only: the watch token may only read /context."""
            if not hmac.compare_digest(self.sent(), agent_token.encode()):
                if self.authorized():
                    return self.reply(403, {"error": "agents only"})
                return self.reply(401, {"error": "unauthorized"})
            if method == "GET":
                trip = context.trip.get()
                return self.reply(200, trip) if trip else self.reply(404, {"error": "no trip"})
            if method == "DELETE":
                context.trip.delete()
                return self.reply(200, {})
            length = int(self.headers.get("Content-Length") or 0)
            if length > TRIP_BYTES:
                return self.reply(413, {"error": f"more than {TRIP_BYTES} bytes"})
            try:
                context.trip.put(json.loads(self.rfile.read(length)))
            except ValueError as e:
                return self.reply(400, {"error": str(e)})
            return self.reply(200, context.trip.get())

        def do_PUT(self):
            if urllib.parse.urlsplit(self.path).path != "/trip":
                return self.reply(404, {"error": "not found"})
            return self.trip("PUT")

        def do_DELETE(self):
            if urllib.parse.urlsplit(self.path).path != "/trip":
                return self.reply(404, {"error": "not found"})
            return self.trip("DELETE")

        def do_GET(self):
            path = urllib.parse.urlsplit(self.path).path
            if path == "/trip":
                return self.trip("GET")
            if not self.authorized():
                return self.reply(401, {"error": "unauthorized"})
            if path == "/context":
                return self.reply(200, context.get())
            if path == "/lights":
                return self.reply(200, context.get_lights())
            if path == "/menu":
                return self.reply(200, menu)
            return self.reply(404, {"error": "not found"})

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else b""
            if not self.authorized():
                return self.reply(401, {"error": "unauthorized"})
            url = urllib.parse.urlsplit(self.path)
            if url.path != "/toggle":
                return self.reply(404, {"error": "not found"})
            try:
                light = json.loads(body)["light"] if body else urllib.parse.parse_qs(url.query)["light"][0]
                index = int(light)
                if isinstance(light, bool) or index < 0:
                    raise ValueError(light)
                return self.reply(200, context.toggle(index))
            except (KeyError, IndexError, ValueError, TypeError):
                return self.reply(400, {"error": "no such light"})
            except HassError:
                return self.reply(502, {"error": "hass"})

        def reply(self, status, value):
            body = json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

    return Handler


def server(config, context, token, agent_token):
    class Server(ThreadingHTTPServer):
        address_family = socket.AF_INET6 if ":" in config["listen"]["host"] else socket.AF_INET

    address = (config["listen"]["host"], config["listen"]["port"])
    return Server(address, handler(context, menu(config), token, agent_token))


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--config", required=True, help="JSON config")
    parser.add_argument("--token-file", required=True, help="the watch token")
    parser.add_argument("--hass-token-file", required=True, help="Home Assistant long-lived access token")
    parser.add_argument("--caldav-password-file", required=True, help="password of lass's calendar")
    parser.add_argument("--agent-token-file", required=True, help="the token agents write the trip with")
    parser.add_argument("--trip-file", required=True, help="where the trip is kept over restarts")
    parser.add_argument("--ntfy-url-file", help="ntfy URL (with topic) for the alarms of the trip; none: no alarms")
    args = parser.parse_args()
    with open(args.config) as f:
        config = json.load(f)
    tokens = []
    for path in (args.token_file, args.agent_token_file):
        with open(path) as f:
            tokens.append(f.read().strip())
        # an empty token would let everyone in
        if not tokens[-1]:
            sys.exit(f"{path} is empty")
    token, agent_token = tokens
    if token == agent_token:
        sys.exit("the watch and the agent token are the same")
    with open(args.hass_token_file) as f:
        hass_token = f.read().strip()
    with open(args.caldav_password_file) as f:
        caldav_password = f.read().strip()
    trip = Trip(args.trip_file)
    alarm_loop(config, trip, args.trip_file, args.ntfy_url_file)
    context = Context(config, hass_token, caldav_password, trip)
    server(config, context, token, agent_token).serve_forever()


if __name__ == "__main__":
    main()
