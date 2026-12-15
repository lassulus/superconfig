"""Serve the context of lass's Garmin watch face (tools/garmin-face) as one small JSON.

GET /context: where lass is (Home Assistant's person state, mapped to a mode by
the config) and what the face's ring shows there. GET /lights: the gg23 lights,
POST /toggle (`{"light": <index>}` or `?light=<index>`): switch one of them, for
the lights app (tools/garmin-face/lights). GET /menu: the GarminHomeAssistant
menu of the configured lights. All need the watch token, as
`Authorization: Bearer <token>` (face, lights app) or `X-Watch-Token: <token>`
(GarminHomeAssistant sends that as its custom header with every request).
"""

import argparse
import datetime
import hmac
import json
import socket
import sys
import threading
import time
import urllib.parse
import urllib.request
import zoneinfo
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import icalendar
import recurring_ical_events

# Event titles are cut to this many characters: the face shows one line and
# the JSON has to fit the watch's background memory.
TITLE_CHARS = 24


def http_fetch(url, headers=None, body=None):
    request = urllib.request.Request(url, data=body, headers=headers or {})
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


class Context:
    def __init__(self, config, hass_token, fetch=http_fetch, clock=time.time):
        self.config, self.fetch, self.clock = config, fetch, clock
        self.tz = zoneinfo.ZoneInfo(config["timezone"])
        ttl = config["cache_seconds"]
        hass = config["hass"]
        headers = {"Authorization": f"Bearer {hass_token}"}
        self.hass_url, self.hass_headers = hass["url"], headers

        def state(entity):
            url = f"{hass['url']}/api/states/{entity}"
            return lambda: json.loads(fetch(url, headers))["state"]

        entities = [hass["person"]] + [e for light in config["lights"] for e in light_entities(light)]
        self.states = {e: Upstream("hass", ttl["hass"], state(e)) for e in entities}
        self.vorlauf = Upstream("grafana", ttl["grafana"], self.load_vorlauf)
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

    def load_vorlauf(self):
        boiler = self.config["boiler"]
        query = {"refId": "A", "datasource": {"uid": boiler["datasource"]}, "query": boiler["query"]}
        response = self.fetch(
            f"{boiler['grafana']}/api/ds/query",
            {"Content-Type": "application/json"},
            json.dumps({"queries": [query]}).encode(),
        )
        frames = json.loads(response)["results"]["A"].get("frames") or [{}]
        values = frames[0].get("data", {}).get("values") or []
        # [[ms timestamps], [°C]]; nothing in the query's range: no sensor data
        return values[1][-1] if len(values) == 2 and values[1] else None

    def events(self, now, errors):
        day = datetime.datetime.fromtimestamp(now, self.tz).date()
        calendars = [c.get(now, errors) for c in self.calendars]
        key = (day, tuple(c.version for c in self.calendars))
        if key != self.events_key:
            self.events_key, self.events_value = key, self.expand(day, calendars)
        return self.events_value

    def expand(self, day, calendars):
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
                title = str(event.get("SUMMARY", ""))[:TITLE_CHARS]
                events.add((minute(event.start), minute(event.end), title))
        return [list(e) for e in sorted(events)]

    def get(self):
        with self.lock:
            now = self.clock()
            errors = set()
            config = self.config
            place = self.states[config["hass"]["person"]].get(now, errors)
            mode = config["zones"].get(place)
            context = {"mode": "plain"}
            if mode == "hoelle":
                vorlauf = self.vorlauf.get(now, errors)
                if vorlauf is not None and vorlauf >= config["boiler"]["threshold"]:
                    context = {"mode": "hoelle", "vorlauf": round(vorlauf, 1)}
            elif mode == "cbase":
                context = {"mode": "cbase", "events": self.events(now, errors)}
            elif mode == "gg23":
                context = {"mode": "gg23", "lights": self.lights(now, errors)}
            context["ts"] = int(now)
            if errors:
                context["err"] = ",".join(sorted(errors))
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


def handler(context, menu, token):
    class Handler(BaseHTTPRequestHandler):
        def authorized(self):
            scheme, _, bearer = self.headers.get("Authorization", "").partition(" ")
            sent = self.headers.get("X-Watch-Token") or (bearer if scheme == "Bearer" else "")
            return hmac.compare_digest(sent.encode(), token.encode())

        def do_GET(self):
            if not self.authorized():
                return self.reply(401, {"error": "unauthorized"})
            path = urllib.parse.urlsplit(self.path).path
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


def server(config, context, token):
    class Server(ThreadingHTTPServer):
        address_family = socket.AF_INET6 if ":" in config["listen"]["host"] else socket.AF_INET

    address = (config["listen"]["host"], config["listen"]["port"])
    return Server(address, handler(context, menu(config), token))


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--config", required=True, help="JSON config")
    parser.add_argument("--token-file", required=True, help="the watch token")
    parser.add_argument("--hass-token-file", required=True, help="Home Assistant long-lived access token")
    args = parser.parse_args()
    with open(args.config) as f:
        config = json.load(f)
    with open(args.token_file) as f:
        token = f.read().strip()
    # an empty token would let everyone in
    if not token:
        sys.exit(f"{args.token_file} is empty")
    with open(args.hass_token_file) as f:
        hass_token = f.read().strip()
    server(config, Context(config, hass_token), token).serve_forever()


if __name__ == "__main__":
    main()
