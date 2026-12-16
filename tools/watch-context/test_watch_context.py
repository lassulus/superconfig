"""Tests of watch_context against recorded upstream responses (fixtures/)."""

import base64
import copy
import datetime
import http.server
import json
import os
import pathlib
import tempfile
import threading
import unittest
import urllib.error
import urllib.parse
import urllib.request
import zoneinfo

import watch_context

FIXTURES = pathlib.Path(__file__).parent / "fixtures"
BERLIN = zoneinfo.ZoneInfo("Europe/Berlin")
ICS_URL = "https://c-base.org/calendar/exported/c-base-events.ics"
HASS = "http://hass.test:8123"
GRAFANA = "http://grafana.test"
WEATHER = "https://weather.test/v1/forecast"
CALDAV = "https://cal.test/dav/cal/lass%40test/calendar/"

CONFIG = {
    "listen": {"host": "127.0.0.1", "port": 0},
    "timezone": "Europe/Berlin",
    "cache_seconds": {"hass": 60, "grafana": 60, "dashboard": 3600, "calendar": 3600, "weather": 900},
    "hass": {"url": HASS, "person": "person.lass"},
    "zones": {"home": "gg23", "c-base": "cbase", "Alte Hölle": "hoelle"},
    "boiler": {
        "grafana": GRAFANA,
        "dashboard": "lSU6Xy57z",
        "vorlauf": "Temperatur Vorlauf",
        "flori": "Heizungsvorlauf  ΔT / Δt  [K/min]",
        "threshold": 30,
    },
    "calendars": [ICS_URL],
    "weather": {"url": WEATHER},
    "caldav": {"url": CALDAV, "user": "lass@test"},
    "lights": [
        {"entity": "light.l_essen", "name": "Küche"},
        {"entity": "light.l_wohn", "name": "Wohnzimmer"},
        {"entity": "light.l_bett", "name": "Schlafzimmer"},
        {"entity": "light.l_flur", "name": "Flur"},
        {"entity": "light.l_nass", "name": "Bad"},
        {"entities": ["light.l_wohn_big_white", "light.l_wohn_big_rgb"], "name": "Deckenlicht"},
    ],
}


# the lights of fixtures/hass-states.json
LIGHTS = [
    ["Küche", 1],
    ["Wohnzimmer", 0],
    ["Schlafzimmer", None],
    ["Flur", 1],
    ["Bad", 0],
    ["Deckenlicht", 0],
]


# lass's own events of fixtures/caldav-report.xml on 2026-12-15: UTC, TZID
# local (overlapping), a weekly event's moved occurrence; the all-day one
# over three days is left out
OWN_EVENTS = [[540, 630, "Standup"], [600, 660, "Review"], [1200, 1260, "Weekly sync (moved)"]]
# fixtures/open-meteo.json
TEMP = 27.6
PLAIN = {"mode": "plain", "temp": TEMP, "events": OWN_EVENTS}


def at(*args):
    return datetime.datetime(*args, tzinfo=BERLIN).timestamp()


class Upstreams:
    """Fake upstreams answering with the fixtures; `down` lists failing hosts."""

    def __init__(self, place="home", vorlauf_response=None, flori_response=None):
        self.states = {s["entity_id"]: s for s in json.loads((FIXTURES / "hass-states.json").read_text())}
        self.states["person.lass"]["state"] = place
        self.states["person.lass"]["attributes"].update(latitude=1.5, longitude=2.5)
        self.grafana = vorlauf_response or (FIXTURES / "grafana-vorlauf.json").read_bytes()
        self.flori = flori_response or (FIXTURES / "grafana-flori.json").read_bytes()
        # the Heizhaus dashboard (its two panels); None: that request fails
        self.dashboard = json.loads((FIXTURES / "grafana-dashboard.json").read_text())
        self.ics = (FIXTURES / "c-base-events.ics").read_bytes()
        self.report = (FIXTURES / "caldav-report.xml").read_bytes()
        self.weather = (FIXTURES / "open-meteo.json").read_bytes()
        self.queries = []
        self.down = set()
        self.services = []
        self.late = set()
        self.calls = []

    def fetch(self, url, headers=None, body=None, method=None):
        self.calls.append(url)
        host = url.split("/")[2]
        if host in self.down:
            raise urllib.error.URLError("connection refused")
        if url.startswith(f"{HASS}/api/states/"):
            assert headers == {"Authorization": "Bearer hass-token"}
            return json.dumps(self.states[url.rsplit("/", 1)[1]]).encode()
        if url == f"{GRAFANA}/api/dashboards/uid/lSU6Xy57z":
            if self.dashboard is None:
                raise urllib.error.URLError("connection refused")
            return json.dumps(self.dashboard).encode()
        if url == f"{GRAFANA}/api/ds/query":
            # the panel's own query, its datasource from the panel; Grafana
            # resolves v.timeRangeStart from the range
            request = json.loads(body)
            assert (request["from"], request["to"]) == ("now-30m", "now")
            query = request["queries"][0]
            assert query["datasource"]["uid"] == "JMFvYRcnk"
            assert "v.timeRangeStart" in query["query"]
            return self.flori if "derivative(" in query["query"] else self.grafana
        if url.startswith(f"{HASS}/api/services/light/"):
            # HA switches and answers the states that changed; a bulb in
            # `late` reports after the answer
            assert headers["Authorization"] == "Bearer hass-token"
            assert headers["Content-Type"] == "application/json"
            service = url.rsplit("/", 1)[1]
            entities = json.loads(body)["entity_id"]
            self.services.append((service, entities))
            changed = []
            for e in entities:
                old = self.states[e]["state"]
                new = {"turn_on": "on", "turn_off": "off", "toggle": {"on": "off", "off": "on"}.get(old, old)}[service]
                self.states[e]["state"] = new
                if new != old and e not in self.late:
                    changed.append(self.states[e])
            return json.dumps(changed).encode()
        if url == ICS_URL:
            return self.ics
        if url.startswith(f"{WEATHER}?"):
            self.queries.append(urllib.parse.parse_qs(url.split("?", 1)[1]))
            return self.weather
        if url == CALDAV:
            assert method == "REPORT"
            assert headers["Authorization"] == "Basic " + base64.b64encode(b"lass@test:caldav-password").decode()
            assert headers["Depth"] == "1"
            self.queries.append(body.decode())
            return self.report
        raise AssertionError(url)


def grafana(values, fixture="grafana-vorlauf.json"):
    response = json.loads((FIXTURES / fixture).read_text())
    response["results"]["A"]["frames"][0]["data"]["values"] = values
    return json.dumps(response).encode()


def hoelle(vorlauf, flori):
    return Upstreams("Alte Hölle", grafana([[1], [vorlauf]]), grafana([[1], [flori]], "grafana-flori.json"))


# Grafana's colours of the Heizhaus dashboard's thresholds
DARK_BLUE, SEMI_DARK_YELLOW, DARK_GREEN = 0x1F60C4, 0xF2CC0C, 0x37872D
ORANGE, RED, DARK_PURPLE, LIGHT_RED, GREEN = 0xFF9830, 0xF2495C, 0x8F3BB8, 0xFF7383, 0x73BF69


class Clock:
    def __init__(self, now):
        self.now = now

    def __call__(self):
        return self.now


def context(upstreams, now, config=CONFIG, trip=None):
    return watch_context.Context(
        config, "hass-token", "caldav-password", trip, fetch=upstreams.fetch, clock=Clock(now)
    )


def trip_file(test, trip=None):
    """A trip file in a temporary directory, with the fixture trip (or none)."""
    directory = tempfile.TemporaryDirectory()
    test.addCleanup(directory.cleanup)
    path = os.path.join(directory.name, "trip.json")
    if trip is not False:
        with open(path, "w") as f:
            json.dump(trip or json.loads((FIXTURES / "trip.json").read_text()), f)
    return path


def epoch(hour, minute):
    return int(at(2026, 12, 16, hour, minute))


class ModeTest(unittest.TestCase):
    def test_gg23_lights(self):
        now = at(2026, 12, 15, 20, 0)
        self.assertEqual(
            context(Upstreams("home"), now).get(),
            {
                "mode": "gg23",
                # l_bett is unavailable: unknown, not off
                "lights": LIGHTS,
                "ts": int(now),
            },
        )

    def test_hoelle_boiler_running(self):
        # the recorded answers: 74.2 °C, falling by 0.18 K/min
        now = at(2026, 12, 15, 20, 0)
        self.assertEqual(
            context(Upstreams("Alte Hölle"), now).get(),
            {
                "mode": "hoelle",
                "vorlauf": 74.2,
                "color": DARK_GREEN,
                "scale": [0, 110],
                "flori": -0.2,
                "flori_color": LIGHT_RED,
                "flori_unit": "Flori",
                "ts": int(now),
            },
        )

    def test_hoelle_colors(self):
        # the panel's steps: 0 dark-blue, 40 semi-dark-yellow, 69 dark-green,
        # 84 orange, 94 red, 100 dark-purple
        now = at(2026, 12, 15, 20, 0)
        for vorlauf, color in [
            (35, DARK_BLUE),
            (40, SEMI_DARK_YELLOW),
            (55, SEMI_DARK_YELLOW),
            (68.9, SEMI_DARK_YELLOW),
            (69, DARK_GREEN),
            (78, DARK_GREEN),
            (88, ORANGE),
            (94, RED),
            (100, DARK_PURPLE),
            (120, DARK_PURPLE),
        ]:
            with self.subTest(vorlauf=vorlauf):
                self.assertEqual(context(hoelle(vorlauf, 0.8), now).get()["color"], color)

    def test_flori_colors(self):
        # below 0 light-red (the base step), from 0 green
        now = at(2026, 12, 15, 20, 0)
        for flori, color in [(0.8, GREEN), (0.0, GREEN), (-0.04, LIGHT_RED), (-0.4, LIGHT_RED)]:
            with self.subTest(flori=flori):
                reply = context(hoelle(78, flori), now).get()
                self.assertEqual((reply["flori"], reply["flori_color"]), (round(flori, 1), color))

    def test_hoelle_no_flori_data(self):
        now = at(2026, 12, 15, 20, 0)
        upstreams = Upstreams("Alte Hölle", flori_response=grafana([], "grafana-flori.json"))
        self.assertNotIn("flori", context(upstreams, now).get())

    def test_hoelle_flori_panel_missing(self):
        now = at(2026, 12, 15, 20, 0)
        upstreams = Upstreams("Alte Hölle")
        upstreams.dashboard["dashboard"]["panels"] = upstreams.dashboard["dashboard"]["panels"][:1]
        reply = context(upstreams, now).get()
        self.assertEqual(reply["vorlauf"], 74.2)
        self.assertFalse({"flori", "flori_color", "flori_unit", "err"} & reply.keys())

    def test_hoelle_vorlauf_panel_missing(self):
        now = at(2026, 12, 15, 20, 0)
        upstreams = Upstreams("Alte Hölle")
        upstreams.dashboard["dashboard"]["panels"] = upstreams.dashboard["dashboard"]["panels"][1:]
        self.assertEqual(context(upstreams, now).get(), {**PLAIN, "ts": int(now), "err": "grafana"})

    def test_hoelle_panel_in_collapsed_row(self):
        now = at(2026, 12, 15, 20, 0)
        upstreams = Upstreams("Alte Hölle")
        panels = upstreams.dashboard["dashboard"]["panels"]
        upstreams.dashboard["dashboard"]["panels"] = [{"type": "row", "title": "Heizhaus", "panels": panels}]
        self.assertEqual(context(upstreams, now).get()["color"], DARK_GREEN)

    def test_hoelle_without_colors(self):
        # unknown colour names, no min/max: the face's own colour and scale
        now = at(2026, 12, 15, 20, 0)
        upstreams = Upstreams("Alte Hölle")
        defaults = upstreams.dashboard["dashboard"]["panels"][0]["fieldConfig"]["defaults"]
        del defaults["min"], defaults["max"]
        for step in defaults["thresholds"]["steps"]:
            step["color"] = "rgba(1, 2, 3, 0.5)"
        reply = context(upstreams, now).get()
        self.assertEqual((reply["vorlauf"], reply["flori_color"]), (74.2, LIGHT_RED))
        self.assertFalse({"color", "scale"} & reply.keys())
        # #rrggbb is taken as is
        defaults["thresholds"]["steps"][2]["color"] = "#12aB3c"
        self.assertEqual(context(upstreams, now).get()["color"], 0x12AB3C)

    def test_dashboard_cached_and_stale(self):
        upstreams = Upstreams("Alte Hölle")
        ctx = context(upstreams, at(2026, 12, 15, 20, 0))
        dashboard = f"{GRAFANA}/api/dashboards/uid/lSU6Xy57z"
        ctx.get()
        ctx.clock.now += 61
        ctx.get()
        self.assertEqual(upstreams.calls.count(dashboard), 1)
        # an hour later the dashboard fails: its panels are kept, flagged
        upstreams.dashboard = None
        ctx.clock.now += 3600
        reply = ctx.get()
        self.assertEqual((reply["color"], reply["err"]), (DARK_GREEN, "grafana"))
        self.assertEqual(upstreams.calls.count(dashboard), 2)

    def test_hoelle_boiler_threshold(self):
        now = at(2026, 12, 15, 20, 0)
        cold = Upstreams("Alte Hölle", grafana([[1797353261830], [29.9]]))
        self.assertEqual(context(cold, now).get(), {**PLAIN, "ts": int(now)})
        warm = Upstreams("Alte Hölle", grafana([[1797353261830], [30.0]]))
        self.assertEqual(context(warm, now).get()["vorlauf"], 30.0)
        config = copy.deepcopy(CONFIG)
        config["boiler"]["threshold"] = 75
        self.assertEqual(context(Upstreams("Alte Hölle"), now, config).get()["mode"], "plain")

    def test_hoelle_no_recent_sample(self):
        # what Grafana answers when the query's range has no sample
        now = at(2026, 12, 15, 20, 0)
        self.assertEqual(context(Upstreams("Alte Hölle", grafana([])), now).get(), {**PLAIN, "ts": int(now)})

    def test_cbase_events_with_rrule(self):
        # Kotlin Meetup (single event) and NixOS-Stammtisch (weekly RRULE,
        # Europe/Amsterdam) on Tuesday 2026-12-15
        now = at(2026, 12, 15, 17, 0)
        self.assertEqual(
            context(Upstreams("c-base"), now).get(),
            {
                "mode": "cbase",
                "events": [[1080, 1320, "Kotlin Meetup"], [1140, 1435, "NixOS-Stammtisch"]],
                "ts": int(now),
            },
        )

    def test_cbase_exdate_duration_and_all_day(self):
        upstreams = Upstreams("c-base")
        # EXDATE 20251230T190000: no Stammtisch that Tuesday
        self.assertEqual(context(upstreams, at(2025, 12, 30, 12, 0)).get()["events"], [])
        # RRULE with COUNT and DURATION instead of DTEND
        self.assertEqual(context(upstreams, at(2019, 11, 15, 12, 0)).get()["events"], [[1080, 1290, "Kotlin Lounge"]])
        # the all-day "camp" (2015-08-05 to 2015-08-24) is left out
        self.assertEqual(context(upstreams, at(2015, 8, 10, 12, 0)).get()["events"], [])

    def test_not_home(self):
        now = at(2026, 12, 15, 20, 0)
        self.assertEqual(context(Upstreams("not_home"), now).get(), {**PLAIN, "ts": int(now)})

    def test_unmapped_zone(self):
        now = at(2026, 12, 15, 20, 0)
        self.assertEqual(context(Upstreams("Arbeit"), now).get(), {**PLAIN, "ts": int(now)})


class UpstreamTest(unittest.TestCase):
    def test_hass_down(self):
        upstreams = Upstreams("home")
        upstreams.down.add("hass.test:8123")
        now = at(2026, 12, 15, 20, 0)
        # no position either: no temperature
        self.assertEqual(
            context(upstreams, now).get(), {"mode": "plain", "events": OWN_EVENTS, "ts": int(now), "err": "hass"}
        )

    def test_hass_cached_then_down(self):
        upstreams = Upstreams("home")
        ctx = context(upstreams, at(2026, 12, 15, 20, 0))
        ctx.get()
        upstreams.down.add("hass.test:8123")
        # within the TTL: cached, no new request
        calls = len(upstreams.calls)
        ctx.clock.now += 30
        self.assertEqual(ctx.get()["mode"], "gg23")
        self.assertEqual(len(upstreams.calls), calls)
        # after the TTL a failing Home Assistant is not taken as still home
        ctx.clock.now += 60
        self.assertEqual(ctx.get(), {"mode": "plain", "events": OWN_EVENTS, "ts": int(ctx.clock.now), "err": "hass"})
        upstreams.down.clear()
        ctx.clock.now += 1
        self.assertNotIn("err", ctx.get())

    def test_grafana_down(self):
        upstreams = Upstreams("Alte Hölle")
        upstreams.down.add("grafana.test")
        now = at(2026, 12, 15, 20, 0)
        self.assertEqual(context(upstreams, now).get(), {**PLAIN, "ts": int(now), "err": "grafana"})

    def test_calendar_stale(self):
        # the last good calendar is kept and flagged while c-base.org fails
        upstreams = Upstreams("c-base")
        ctx = context(upstreams, at(2026, 12, 15, 17, 0))
        events = ctx.get()["events"]
        upstreams.down.add("c-base.org")
        ctx.clock.now += 2 * 3600
        context_ = ctx.get()
        self.assertEqual(context_["events"], events)
        self.assertEqual(context_["err"], "calendar")

    def test_calendar_down_from_start(self):
        upstreams = Upstreams("c-base")
        upstreams.down.add("c-base.org")
        now = at(2026, 12, 15, 17, 0)
        self.assertEqual(context(upstreams, now).get(), {"mode": "cbase", "events": [], "ts": int(now), "err": "calendar"})

    def test_calendar_fetched_hourly(self):
        upstreams = Upstreams("c-base")
        ctx = context(upstreams, at(2026, 12, 15, 17, 0))
        for _ in range(12):
            ctx.get()
            ctx.clock.now += 300
        self.assertEqual(upstreams.calls.count(ICS_URL), 1)
        ctx.get()
        self.assertEqual(upstreams.calls.count(ICS_URL), 2)


class PlainTest(unittest.TestCase):
    def test_query(self):
        upstreams = Upstreams("not_home")
        context(upstreams, at(2026, 12, 15, 20, 0)).get()
        weather, report = upstreams.queries
        self.assertEqual(weather, {"latitude": ["1.5"], "longitude": ["2.5"], "current": ["temperature_2m"]})
        # the Berlin day in UTC, unexpanded: the server's expand turns
        # all-day events into UTC datetimes
        self.assertNotIn("expand", report)
        self.assertIn('<C:time-range start="20261214T230000Z" end="20261215T230000Z"/>', report)

    def test_weather_down(self):
        upstreams = Upstreams("not_home")
        upstreams.down.add("weather.test")
        now = at(2026, 12, 15, 20, 0)
        self.assertEqual(
            context(upstreams, now).get(), {"mode": "plain", "events": OWN_EVENTS, "ts": int(now), "err": "weather"}
        )

    def test_calendar_down(self):
        upstreams = Upstreams("not_home")
        upstreams.down.add("cal.test")
        now = at(2026, 12, 15, 20, 0)
        self.assertEqual(context(upstreams, now).get(), {**PLAIN, "events": [], "ts": int(now), "err": "caldav"})

    def test_no_position(self):
        upstreams = Upstreams("not_home")
        del upstreams.states["person.lass"]["attributes"]["latitude"]
        now = at(2026, 12, 15, 20, 0)
        self.assertEqual(context(upstreams, now).get(), {"mode": "plain", "events": OWN_EVENTS, "ts": int(now)})
        self.assertFalse(any(url.startswith(WEATHER) for url in upstreams.calls))

    def test_cached(self):
        upstreams = Upstreams("not_home")
        ctx = context(upstreams, at(2026, 12, 15, 20, 0))
        ctx.get()
        ctx.clock.now += 600
        ctx.get()
        self.assertEqual(len(upstreams.queries), 2)
        # weather after 15 minutes, the calendar again on the next day
        ctx.clock.now += 300
        ctx.get()
        self.assertEqual(len(upstreams.queries), 3)
        ctx.clock.now = at(2026, 12, 16, 0, 5)
        upstreams.down.add("cal.test")
        # yesterday's events are not today's
        self.assertEqual(ctx.get()["events"], [])
        self.assertEqual(upstreams.calls[-1], CALDAV)

    def test_recurrence_expanded_here(self):
        # the weekly event's master on the next Tuesday, none on its EXDATE
        self.assertEqual(
            context(Upstreams("not_home"), at(2026, 12, 22, 12, 0)).get()["events"], [[1080, 1140, "Weekly sync"]]
        )
        self.assertEqual(context(Upstreams("not_home"), at(2026, 12, 8, 12, 0)).get()["events"], [])

    def test_events_of_other_days_dropped(self):
        # the fixture's events are of 2026-12-15, the server answered them anyway
        self.assertEqual(context(Upstreams("not_home"), at(2026, 12, 16, 12, 0)).get()["events"], [])

    def test_gg23_has_no_plain_data(self):
        upstreams = Upstreams("home")
        self.assertNotIn("events", context(upstreams, at(2026, 12, 15, 20, 0)).get())
        self.assertEqual(upstreams.queries, [])


class ToggleTest(unittest.TestCase):
    def test_single(self):
        upstreams = Upstreams("home")
        ctx = context(upstreams, at(2026, 12, 15, 20, 0))
        reply = ctx.toggle(0)
        self.assertEqual(upstreams.services, [("toggle", ["light.l_essen"])])
        self.assertEqual(reply["lights"][0], ["Küche", 0])
        # /context sees the new state at once, not the cached one
        self.assertEqual(ctx.get()["lights"][0], ["Küche", 0])

    def test_single_reads_current_state(self):
        # the cached state is old: the toggle decides on the fresh one
        upstreams = Upstreams("home")
        ctx = context(upstreams, at(2026, 12, 15, 20, 0))
        ctx.get()
        upstreams.states["light.l_essen"]["state"] = "off"
        self.assertEqual(ctx.toggle(0)["lights"][0], ["Küche", 1])

    def test_group_all_off_turns_on(self):
        upstreams = Upstreams("home")
        reply = context(upstreams, at(2026, 12, 15, 20, 0)).toggle(5)
        self.assertEqual(upstreams.services, [("turn_on", ["light.l_wohn_big_white", "light.l_wohn_big_rgb"])])
        self.assertEqual(reply["lights"][5], ["Deckenlicht", 1])

    def test_group_any_on_turns_off(self):
        upstreams = Upstreams("home")
        upstreams.states["light.l_wohn_big_rgb"]["state"] = "on"
        ctx = context(upstreams, at(2026, 12, 15, 20, 0))
        self.assertEqual(ctx.get()["lights"][5], ["Deckenlicht", 1])
        reply = ctx.toggle(5)
        self.assertEqual(upstreams.services, [("turn_off", ["light.l_wohn_big_white", "light.l_wohn_big_rgb"])])
        self.assertEqual(reply["lights"][5], ["Deckenlicht", 0])
        self.assertEqual(upstreams.states["light.l_wohn_big_white"]["state"], "off")

    def test_late_state_is_the_expected_one(self):
        upstreams = Upstreams("home")
        upstreams.late = {"light.l_wohn_big_rgb", "light.l_wohn_big_white"}
        reply = context(upstreams, at(2026, 12, 15, 20, 0)).toggle(5)
        self.assertEqual(reply["lights"][5], ["Deckenlicht", 1])

    def test_unknown_index(self):
        with self.assertRaises(IndexError):
            context(Upstreams("home"), at(2026, 12, 15, 20, 0)).toggle(6)

    def test_hass_down(self):
        upstreams = Upstreams("home")
        upstreams.down.add("hass.test:8123")
        with self.assertRaises(watch_context.HassError):
            context(upstreams, at(2026, 12, 15, 20, 0)).toggle(0)
        self.assertEqual(upstreams.services, [])


class TripTest(unittest.TestCase):
    def setUp(self):
        self.path = trip_file(self)
        self.trip = watch_context.Trip(self.path)

    def get(self, hour, minute, place="home"):
        return context(Upstreams(place), at(2026, 12, 16, hour, minute), trip=self.trip).get()

    def test_window_start(self):
        # 30 minutes before the RE7 at 18:12
        self.assertEqual(self.get(17, 41)["mode"], "gg23")
        self.assertEqual(self.get(17, 42)["mode"], "travel")

    def test_travel_beats_every_mode(self):
        for place in ["home", "c-base", "Alte Hölle", "not_home"]:
            self.assertEqual(self.get(18, 40, place)["mode"], "travel")

    def test_legs(self):
        self.assertEqual(
            self.get(18, 40),
            {
                "mode": "travel",
                "dest": "Alte Hölle",
                "legs": [
                    # live times: the RE7 arrives 3 minutes late
                    [epoch(18, 12), epoch(19, 8), 0, 3, "train", "RE7", "Bad Belzig", "platform 2", "front carriage"],
                    [epoch(19, 20), epoch(19, 52), 0, 0, "bus", "588", "Reetzerhütten", "stop C", ""],
                    [epoch(19, 52), epoch(20, 15), 0, 0, "walk", "", "Alte Hölle", "", ""],
                ],
                # the plain data, for after the last arrival (no own events
                # on 2026-12-16 in the fixture)
                "temp": TEMP,
                "events": [],
                "ts": epoch(18, 40),
            },
        )
        # the RE7 arrived (live): the 588 is next
        self.assertEqual([leg[5] for leg in self.get(19, 8)["legs"]], ["588", ""])

    def test_plain_data(self):
        # one leg on 2026-12-15, the day of the fixture's own events
        leg = {"mode": "train", "line": "RE7", "to": "Wiesenburg", "dep": "2026-12-15T11:00+01:00", "arr": "2026-12-15T11:30+01:00"}
        self.trip.put({"dest": "Wiesenburg", "legs": [leg]})
        upstreams = Upstreams("not_home")
        ctx = context(upstreams, at(2026, 12, 15, 11, 24), trip=self.trip)
        reply = ctx.get()
        self.assertEqual((reply["mode"], reply["temp"], reply["events"]), ("travel", TEMP, OWN_EVENTS))
        self.assertNotIn("err", reply)
        # cached: no upstream calls for the next fetch
        calls = len(upstreams.calls)
        ctx.clock.now += 30
        self.assertEqual(ctx.get()["events"], OWN_EVENTS)
        self.assertEqual(len(upstreams.calls), calls)

    def test_plain_data_down(self):
        # as in plain mode: what failed is left out and named in err
        upstreams = Upstreams("not_home")
        upstreams.down = {"weather.test", "cal.test"}
        reply = context(upstreams, at(2026, 12, 16, 18, 40), trip=self.trip).get()
        self.assertEqual(reply["mode"], "travel")
        self.assertEqual(len(reply["legs"]), 3)
        self.assertNotIn("temp", reply)
        self.assertEqual(reply["events"], [])
        self.assertEqual(reply["err"], "caldav,weather")

    def test_at_most_four_legs(self):
        leg = json.loads((FIXTURES / "trip.json").read_text())["legs"][2]
        self.trip.put({"dest": "far", "legs": [leg] * 6})
        self.assertEqual(len(self.get(20, 0)["legs"]), 4)

    def test_window_end(self):
        self.assertEqual(self.get(20, 14)["mode"], "travel")
        # arrived: the trip is dropped, gg23 again
        self.assertEqual(self.get(20, 15)["mode"], "gg23")
        self.assertIsNone(self.trip.get())
        self.assertFalse(os.path.exists(self.path))

    def test_window_end_live(self):
        trip = self.trip.get()
        trip["legs"][2]["arr_delay"] = 10
        self.trip.put(trip)
        self.assertEqual(self.get(20, 24)["mode"], "travel")
        self.assertEqual(self.get(20, 25)["mode"], "gg23")

    def test_persistence(self):
        trip = self.trip.get()
        trip["dest"] = "elsewhere"
        self.trip.put(trip)
        self.assertEqual(watch_context.Trip(self.path).get()["dest"], "elsewhere")
        self.trip.delete()
        self.assertIsNone(watch_context.Trip(self.path).get())

    def test_broken_file_ignored(self):
        with open(self.path, "w") as f:
            f.write('{"dest": 1}')
        self.assertIsNone(watch_context.Trip(self.path).get())

    def test_validation(self):
        trip = json.loads((FIXTURES / "trip.json").read_text())

        def leg(**change):
            changed = copy.deepcopy(trip)
            changed["legs"][0].update(change)
            return changed

        for bad in [
            [],
            {"dest": "x"},
            {"dest": "x", "legs": []},
            {"dest": "x", "legs": "train"},
            {**trip, "extra": 1},
            {**trip, "dest": ""},
            {**trip, "dest": "x" * 49},
            leg(mode="car"),
            leg(dep="18:12"),
            leg(dep="2026-12-16T18:12"),
            leg(arr="2026-12-16T18:00+01:00"),
            leg(arr_delay="3"),
            leg(arr_delay=True),
            leg(platform="2"),
            leg(note=7),
            {"dest": "x", "legs": [trip["legs"][1], trip["legs"][0]]},
            {"dest": "x", "legs": [trip["legs"][2]] * 13},
        ]:
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    self.trip.put(bad)
        self.assertEqual(self.trip.get(), trip)


class Ntfy:
    """A fake ntfy server: records the pushes, fails the next `failing`."""

    def __init__(self, test):
        self.pushes, self.failing = [], 0
        ntfy = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"])).decode()
                if ntfy.failing:
                    ntfy.failing -= 1
                    self.send_response(500)
                else:
                    ntfy.pushes.append((self.path, self.headers["Title"], self.headers["Priority"], body))
                    self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        test.addCleanup(self.server.server_close)
        test.addCleanup(self.server.shutdown)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}/lass-topic"


def seconds(hour, minute, second=0):
    return epoch(hour, minute) + second


def encoded(text):
    return "=?UTF-8?B?" + base64.b64encode(text.encode()).decode() + "?="


# the alarms of fixtures/trip.json (lead 120 s): moment, title, live time;
# none for the walk
TRIP_ALARMS = [
    (seconds(18, 10), "Board: RE7 platform 2", "18:12"),
    (seconds(19, 6), "Get off: Bad Belzig", "19:08"),
    (seconds(19, 18), "Board: 588 stop C", "19:20"),
    (seconds(19, 50), encoded("Get off: Reetzerhütten"), "19:52"),
]


class AlarmTest(unittest.TestCase):
    def setUp(self):
        self.ntfy = Ntfy(self)
        self.path = trip_file(self)
        self.trip = watch_context.Trip(self.path)
        self.clock = Clock(seconds(17, 0))
        self.alarms = self.make()

    def make(self):
        sent = os.path.join(os.path.dirname(self.path), "alarms-sent.json")
        return watch_context.Alarms(self.trip, self.ntfy.url, 120, BERLIN, sent, clock=self.clock)

    def tick(self, *at, alarms=None):
        self.clock.now = seconds(*at)
        (alarms or self.alarms).tick()

    def pushes(self):
        return [(title, body) for _, title, _, body in self.ntfy.pushes]

    def test_evening(self):
        # every 20 s from 18:00 to 20:20: each alarm once, at its moment
        for t in range(seconds(18, 0), seconds(20, 20), 20):
            self.clock.now = t
            before = len(self.ntfy.pushes)
            self.alarms.tick()
            for moment, title, body in TRIP_ALARMS:
                if t == moment:
                    self.assertEqual(self.pushes()[before:], [(title, body)])
        self.assertEqual(self.pushes(), [(title, body) for _, title, body in TRIP_ALARMS])
        self.assertEqual({(path, priority) for path, _, priority, _ in self.ntfy.pushes}, {("/lass-topic", "4")})

    def test_not_before_lead(self):
        self.tick(18, 9, 59)
        self.assertEqual(self.ntfy.pushes, [])
        self.tick(18, 10)
        self.assertEqual(self.pushes(), [("Board: RE7 platform 2", "18:12")])

    def test_delay_moves_alarm(self):
        self.tick(18, 10)
        trip = self.trip.get()
        trip["legs"][0]["dep_delay"] = 5
        self.trip.put(trip)
        self.tick(18, 10, 20)
        self.tick(18, 14, 59)
        self.assertEqual(len(self.ntfy.pushes), 1)
        self.tick(18, 15)
        self.assertEqual(self.pushes()[1:], [("Board: RE7 platform 2", "18:17")])

    def test_same_put_does_not_refire(self):
        self.tick(18, 10)
        self.trip.put(json.loads((FIXTURES / "trip.json").read_text()))
        self.tick(18, 10, 20)
        self.assertEqual(len(self.ntfy.pushes), 1)

    def test_old_moments(self):
        # PUT late: alarms more than 60 s ago are not sent
        self.tick(18, 11, 1)
        self.assertEqual(self.ntfy.pushes, [])
        self.tick(19, 7)
        self.assertEqual(self.pushes(), [("Get off: Bad Belzig", "19:08")])

    def test_restart(self):
        self.tick(18, 10)
        self.tick(18, 10, 20, alarms=self.make())
        self.assertEqual(len(self.ntfy.pushes), 1)

    def test_send_failure_retried(self):
        self.ntfy.failing = 2
        self.tick(18, 10)
        self.tick(18, 10, 20)
        self.assertEqual(self.ntfy.pushes, [])
        self.tick(18, 10, 40)
        self.assertEqual(self.pushes(), [("Board: RE7 platform 2", "18:12")])

    def test_send_failure_until_too_late(self):
        self.ntfy.failing = 4
        for second in (0, 20, 40, 60):
            self.tick(18, 10, second)
        self.tick(18, 11, 20)
        self.assertEqual(self.ntfy.pushes, [])

    def test_no_trip(self):
        self.trip.delete()
        self.tick(18, 10)
        self.assertEqual(self.ntfy.pushes, [])

    def test_no_url_no_alarms(self):
        self.assertIsNone(watch_context.alarm_loop({}, self.trip, self.path, None))


class HttpTest(unittest.TestCase):
    def setUp(self):
        self.upstreams = Upstreams("home")
        self.trip = watch_context.Trip(trip_file(self, False))
        ctx = context(self.upstreams, at(2026, 12, 15, 20, 0), trip=self.trip)
        self.server = watch_context.server(CONFIG, ctx, "watch-token", "agent-token")
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def get(self, path, headers, body=None, method=None):
        request = urllib.request.Request(self.base + path, data=body, headers=headers, method=method)
        try:
            with urllib.request.urlopen(request) as response:
                return response.status, json.loads(response.read())
        except urllib.error.HTTPError as e:
            with e:
                return e.code, json.loads(e.read())

    def test_auth(self):
        for headers in [
            {},
            {"Authorization": "Bearer wrong"},
            {"Authorization": "watch-token"},
            {"Authorization": "Basic watch-token"},
            {"X-Watch-Token": "wrong"},
        ]:
            with self.subTest(headers=headers):
                self.assertEqual(self.get("/context", headers), (401, {"error": "unauthorized"}))
                self.assertEqual(self.get("/menu", headers)[0], 401)
                self.assertEqual(self.get("/lights", headers)[0], 401)
                self.assertEqual(self.get("/toggle", headers, b'{"light": 0}')[0], 401)
        self.assertEqual(self.upstreams.calls, [])

    def test_context(self):
        status, body = self.get("/context", {"Authorization": "Bearer watch-token"})
        self.assertEqual(status, 200)
        self.assertEqual(body["mode"], "gg23")

    def test_menu(self):
        status, body = self.get("/menu", {"X-Watch-Token": "watch-token"})
        self.assertEqual(status, 200)
        self.assertEqual(body["items"][0], {"entity": "light.l_essen", "name": "Küche", "type": "toggle"})
        self.assertEqual(
            body["items"][5:],
            [
                {"entity": "light.l_wohn_big_white", "name": "Deckenlicht 1", "type": "toggle"},
                {"entity": "light.l_wohn_big_rgb", "name": "Deckenlicht 2", "type": "toggle"},
            ],
        )

    def test_lights_in_any_mode(self):
        self.upstreams.states["person.lass"]["state"] = "not_home"
        status, body = self.get("/lights", {"Authorization": "Bearer watch-token"})
        self.assertEqual((status, body["lights"]), (200, LIGHTS))

    def test_toggle(self):
        auth = {"Authorization": "Bearer watch-token"}
        json_body = {**auth, "Content-Type": "application/json"}
        status, body = self.get("/toggle", json_body, b'{"light": 5}')
        self.assertEqual((status, body["lights"][5]), (200, ["Deckenlicht", 1]))
        # the query parameter does the same
        status, body = self.get("/toggle?light=5", auth, b"")
        self.assertEqual((status, body["lights"][5]), (200, ["Deckenlicht", 0]))
        for request in [b'{"light": 6}', b'{"light": -1}', b'{"light": true}', b'{"lamp": 0}', b"light=0", b"[0]"]:
            with self.subTest(request=request):
                self.assertEqual(self.get("/toggle", json_body, request), (400, {"error": "no such light"}))
        self.assertEqual(self.get("/toggle?light=x", auth, b"")[0], 400)
        self.assertEqual(len(self.upstreams.services), 2)

    def test_toggle_hass_down(self):
        self.upstreams.down.add("hass.test:8123")
        status, body = self.get("/toggle", {"Authorization": "Bearer watch-token"}, b'{"light": 0}')
        self.assertEqual((status, body), (502, {"error": "hass"}))

    def test_trip(self):
        agent = {"Authorization": "Bearer agent-token"}
        trip = (FIXTURES / "trip.json").read_bytes()
        self.assertEqual(self.get("/trip", agent), (404, {"error": "no trip"}))
        self.assertEqual(self.get("/trip", agent, trip, "PUT"), (200, json.loads(trip)))
        self.assertEqual(self.get("/trip", agent), (200, json.loads(trip)))
        self.assertEqual(self.get("/trip", agent, None, "DELETE"), (200, {}))
        self.assertEqual(self.get("/trip", agent)[0], 404)

    def test_trip_auth(self):
        trip = (FIXTURES / "trip.json").read_bytes()
        watch = {"Authorization": "Bearer watch-token"}
        for method, body in [("PUT", trip), ("GET", None), ("DELETE", None)]:
            with self.subTest(method=method):
                self.assertEqual(self.get("/trip", watch, body, method), (403, {"error": "agents only"}))
                self.assertEqual(self.get("/trip", {}, body, method)[0], 401)
                self.assertEqual(self.get("/trip", {"Authorization": "Bearer x"}, body, method)[0], 401)
        self.assertIsNone(self.trip.get())
        # the agent token is only for /trip
        agent = {"Authorization": "Bearer agent-token"}
        for path in ["/context", "/lights", "/menu"]:
            self.assertEqual(self.get(path, agent)[0], 401)
        self.assertEqual(self.get("/toggle", agent, b'{"light": 0}')[0], 401)

    def test_trip_bad(self):
        agent = {"Authorization": "Bearer agent-token"}
        self.assertEqual(self.get("/trip", agent, b"{", "PUT")[0], 400)
        status, body = self.get("/trip", agent, b'{"dest": "x", "legs": [{"mode": "car"}]}', "PUT")
        self.assertEqual(status, 400)
        self.assertIn("legs[0]", body["error"])
        self.assertEqual(self.get("/trip", agent, b" " * 9000, "PUT")[0], 413)
        self.assertIsNone(self.trip.get())

    def test_unknown_path(self):
        self.assertEqual(self.get("/", {"Authorization": "Bearer watch-token"})[0], 404)


if __name__ == "__main__":
    unittest.main()
