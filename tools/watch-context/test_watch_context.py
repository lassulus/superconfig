"""Tests of watch_context against recorded upstream responses (fixtures/)."""

import base64
import copy
import datetime
import json
import pathlib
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
    "cache_seconds": {"hass": 60, "grafana": 60, "calendar": 3600, "weather": 900},
    "hass": {"url": HASS, "person": "person.lass"},
    "zones": {"home": "gg23", "c-base": "cbase", "Alte Hölle": "hoelle"},
    "boiler": {"grafana": GRAFANA, "datasource": "JMFvYRcnk", "query": "from(bucket: ...)", "threshold": 30},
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

    def __init__(self, place="home", vorlauf_response=None):
        self.states = {s["entity_id"]: s for s in json.loads((FIXTURES / "hass-states.json").read_text())}
        self.states["person.lass"]["state"] = place
        self.states["person.lass"]["attributes"].update(latitude=1.5, longitude=2.5)
        self.grafana = vorlauf_response or (FIXTURES / "grafana-vorlauf.json").read_bytes()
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
        if url == f"{GRAFANA}/api/ds/query":
            query = json.loads(body)["queries"][0]
            assert query["datasource"]["uid"] == "JMFvYRcnk"
            return self.grafana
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


def grafana(values):
    response = json.loads((FIXTURES / "grafana-vorlauf.json").read_text())
    response["results"]["A"]["frames"][0]["data"]["values"] = values
    return json.dumps(response).encode()


class Clock:
    def __init__(self, now):
        self.now = now

    def __call__(self):
        return self.now


def context(upstreams, now, config=CONFIG):
    return watch_context.Context(config, "hass-token", "caldav-password", fetch=upstreams.fetch, clock=Clock(now))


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
        now = at(2026, 12, 15, 20, 0)
        self.assertEqual(
            context(Upstreams("Alte Hölle"), now).get(),
            {"mode": "hoelle", "vorlauf": 73.5, "ts": int(now)},
        )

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


class HttpTest(unittest.TestCase):
    def setUp(self):
        self.upstreams = Upstreams("home")
        ctx = context(self.upstreams, at(2026, 12, 15, 20, 0))
        self.server = watch_context.server(CONFIG, ctx, "watch-token")
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def get(self, path, headers, body=None):
        request = urllib.request.Request(self.base + path, data=body, headers=headers)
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

    def test_unknown_path(self):
        self.assertEqual(self.get("/", {"Authorization": "Bearer watch-token"})[0], 404)


if __name__ == "__main__":
    unittest.main()
