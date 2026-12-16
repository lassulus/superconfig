#!/usr/bin/env python3
"""MCP server (stdio) for a 24/7 TV channel (tools/tv) and its media stack.

Schedule and playback go to the channel's admin API, new movies and shows are
requested in Jellyseerr, series episodes are looked up in Jellyfin. Every URL
and key comes from the environment: TV_URL (secret base URL, trailing slash),
TV_ADMIN_KEY, JELLYSEERR_URL, JELLYSEERR_API_KEY, JELLYFIN_URL,
JELLYFIN_API_KEY. None of them appears in tool output or errors.
"""

from __future__ import annotations

import json
import os
import re
import time
import urllib.error
import urllib.request
from datetime import datetime
from typing import Any, Literal
from urllib.parse import quote, urlsplit
from zoneinfo import ZoneInfo

from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError

TZ = ZoneInfo("Europe/Berlin")
SECRET_VARS = (
    "TV_URL",
    "TV_ADMIN_KEY",
    "JELLYSEERR_URL",
    "JELLYSEERR_API_KEY",
    "JELLYFIN_URL",
    "JELLYFIN_API_KEY",
)
YOUTUBE_HOSTS = {
    "youtube.com",
    "www.youtube.com",
    "m.youtube.com",
    "music.youtube.com",
    "youtu.be",
}
YOUTUBE_ID = re.compile(r"[A-Za-z0-9_-]{11}")
JELLYFIN_ID = re.compile(r"[0-9a-f]{32}")
STATUS = {2: "pending", 3: "processing", 4: "partially available", 5: "available"}


def env(name: str) -> str:
    value = os.environ.get(name)
    if not value:
        raise ToolError(f"{name} is not set")
    return value


def scrub(text: str) -> str:
    """Text with every configured URL, its path and every key removed."""
    for name in SECRET_VARS:
        value = os.environ.get(name, "")
        candidates = {value, value.rstrip("/")}
        if name.endswith("_URL"):
            candidates.add(urlsplit(value).path.strip("/"))
        for c in sorted(candidates, key=len, reverse=True):
            if len(c) >= 6:
                text = text.replace(c, "<redacted>")
    return text


def request(
    service: Literal["tv", "jellyseerr", "jellyfin"],
    path: str,
    body: dict[str, Any] | None = None,
    post: bool = False,
) -> Any:
    """JSON response of one API call; errors as ToolError with status and the
    server's message."""
    if service == "tv":
        url = env("TV_URL") + path
        headers = {"Authorization": f"Bearer {env('TV_ADMIN_KEY')}"}
    elif service == "jellyseerr":
        url = env("JELLYSEERR_URL").rstrip("/") + path
        headers = {"X-Api-Key": env("JELLYSEERR_API_KEY")}
    else:
        url = env("JELLYFIN_URL").rstrip("/") + path
        headers = {"Authorization": f'MediaBrowser Token="{env("JELLYFIN_API_KEY")}"'}
    headers["Accept"] = "application/json"
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    method = "POST" if post or body is not None else "GET"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        # play_now prepares the item before it cuts in
        with urllib.request.urlopen(req, timeout=150) as response:
            text = scrub(response.read().decode(errors="replace"))
    except urllib.error.HTTPError as e:
        detail = scrub(e.read().decode(errors="replace")).strip()[:500]
        raise ToolError(f"{service}: HTTP {e.code}: {detail or e.reason}") from None
    except (urllib.error.URLError, OSError) as e:
        reason = getattr(e, "reason", e)
        raise ToolError(f"{service}: request failed: {scrub(str(reason))}") from None
    if not text.strip():
        return {"ok": True}
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        return {"ok": True, "message": text.strip()[:500]}


def item_url(item: str) -> str:
    """A YouTube video URL or Jellyfin id as the TV API takes it; anything
    else is refused, so the server never fetches an arbitrary URL."""
    item = item.strip()
    if item.startswith("yt:") and YOUTUBE_ID.fullmatch(item[3:]):
        return f"https://www.youtube.com/watch?v={item[3:]}"
    item = item.removeprefix("jf:")
    jf = item.replace("-", "").lower()
    if JELLYFIN_ID.fullmatch(jf):
        return jf
    parts = urlsplit(item)
    host = (parts.hostname or "").lower()
    if parts.scheme in ("http", "https") and host in YOUTUBE_HOSTS:
        video = ""
        if host == "youtu.be":
            video = parts.path.strip("/")
        elif parts.path == "/watch":
            query = dict(p.split("=", 1) for p in parts.query.split("&") if "=" in p)
            video = query.get("v", "")
        elif parts.path.startswith(("/shorts/", "/live/", "/embed/")):
            video = parts.path.split("/")[2]
        if YOUTUBE_ID.fullmatch(video):
            return f"https://www.youtube.com/watch?v={video}"
    raise ToolError(
        f"not a YouTube video URL or Jellyfin id: {item!r} "
        "(find Jellyfin ids with search_library or list_episodes)"
    )


def wall(ms: int) -> str:
    return datetime.fromtimestamp(ms / 1000, TZ).strftime("%a %Y-%m-%d %H:%M")


def entry(e: dict[str, Any]) -> dict[str, Any]:
    start = int(e.get("start", 0))
    return {
        "id": e.get("id"),
        "title": e.get("title"),
        "source": e.get("source"),
        "start": start,
        "at": wall(start),
        "minutes": round(int(e.get("duration", 0)) / 60000),
    }


def with_times(x: Any) -> Any:
    """x with a wall time next to every millisecond start/at field."""
    if isinstance(x, list):
        return [with_times(v) for v in x]
    if not isinstance(x, dict):
        return x
    out = {k: with_times(v) for k, v in x.items() if k != "link"}
    for k in ("start", "at"):
        if isinstance(x.get(k), int) and x[k] > 10**11:
            out[f"{k}_local"] = wall(x[k])
    return out


def ref(start: int | None, id: str | None) -> dict[str, Any] | None:
    if start is None and id is None:
        return None
    if start is None or id is None:
        raise ToolError("an entry needs both start and id (from schedule)")
    return {"start": start, "id": id}


mcp = MCPServer(
    "glotz",
    instructions=(
        "Controls a 24/7 TV channel. schedule shows what plays; entries are "
        "addressed by start and id from it. Items to play are Jellyfin ids "
        "(search_library, list_episodes) or YouTube video URLs. New movies "
        "and shows are found with media_search and added with request_media."
    ),
)


@mcp.tool()
def schedule(count: int = 10) -> dict[str, Any]:
    """What plays now and the next `count` entries (times Europe/Berlin),
    the pending items being prepared and the fixed-time slots."""
    data = request("tv", "api/schedule")
    now = int(time.time() * 1000)
    raw = data.get("entries", [])
    playing = [
        entry(e)
        for e in raw
        if e.get("start", 0) <= now < e.get("start", 0) + e.get("duration", 0)
    ]
    upcoming = [entry(e) for e in raw if e.get("start", 0) > now]
    return {
        "now": wall(now),
        "playing": playing[0] if playing else None,
        "next": upcoming[: max(count, 0)],
        "pending": with_times(data.get("pending", [])),
        "slots": with_times(data.get("slots", [])),
        "viewers": data.get("viewers"),
    }


@mcp.tool()
def search_library(query: str) -> Any:
    """Movies and episodes in the library whose title matches (not series
    names: use list_episodes for a series). Returns Jellyfin ids."""
    return request("tv", "api/search?q=" + quote(query, safe=""))


@mcp.tool()
def list_episodes(series: str, season: int | None = None) -> dict[str, Any]:
    """Episodes (Jellyfin ids) of a series in the library, optionally of
    one season."""
    found = request(
        "jellyfin",
        "/Items?searchTerm="
        + quote(series, safe="")
        + "&IncludeItemTypes=Series&Recursive=true",
    ).get("Items", [])
    exact = [s for s in found if str(s.get("Name", "")).casefold() == series.casefold()]
    matches = exact or found
    if not matches:
        raise ToolError(f"no series matching {series!r} in the library")
    if len(matches) > 1:
        return {
            "ambiguous": [
                {"name": s.get("Name"), "year": s.get("ProductionYear")}
                for s in matches
            ]
        }
    show = matches[0]
    path = f"/Shows/{quote(str(show['Id']), safe='')}/Episodes"
    if season is not None:
        path += f"?Season={season}"
    episodes = request("jellyfin", path).get("Items", [])
    return {
        "series": {"name": show.get("Name"), "year": show.get("ProductionYear")},
        "episodes": [
            {
                "id": e.get("Id"),
                "season": e.get("ParentIndexNumber"),
                "episode": e.get("IndexNumber"),
                "name": e.get("Name"),
                "minutes": round(int(e.get("RunTimeTicks") or 0) / 600_000_000),
            }
            for e in episodes
        ],
    }


@mcp.tool()
def play_now(item: str) -> Any:
    """Cut in with an item right away (it is prepared first)."""
    return request("tv", "api/skip", {"url": item_url(item)})


@mcp.tool()
def queue_next(item: str) -> Any:
    """Play an item right after the current one."""
    return request("tv", "api/queue", {"url": item_url(item)})


@mcp.tool()
def skip() -> Any:
    """Skip the item playing now."""
    return request("tv", "api/skip", post=True)


@mcp.tool()
def insert(
    item: str, after_start: int | None = None, after_id: str | None = None
) -> Any:
    """Insert an item into the schedule after the entry (start, id), or at
    the front without one."""
    return request(
        "tv",
        "api/schedule/insert",
        {"url": item_url(item), "after": ref(after_start, after_id)},
    )


@mcp.tool()
def move(
    start: int,
    id: str,
    after_start: int | None = None,
    after_id: str | None = None,
) -> Any:
    """Move the entry (start, id) behind the entry (after_start, after_id),
    or to the front without one."""
    return request(
        "tv",
        "api/schedule/move",
        {"start": start, "id": id, "after": ref(after_start, after_id)},
    )


@mcp.tool()
def delete(start: int, id: str) -> Any:
    """Remove the entry (start, id) from the schedule."""
    return request("tv", "api/schedule/delete", {"start": start, "id": id})


@mcp.tool()
def add_slot(item: str, at: str) -> Any:
    """Play an item at a fixed time; `at` is an ISO date and time,
    Europe/Berlin unless it carries an offset (e.g. 2026-12-24T20:15)."""
    try:
        when = datetime.fromisoformat(at)
    except ValueError:
        raise ToolError(f"not an ISO date and time: {at!r}") from None
    if when.tzinfo is None:
        when = when.replace(tzinfo=TZ)
    return request(
        "tv",
        "api/slots/add",
        {"url": item_url(item), "at": int(when.timestamp() * 1000)},
    )


@mcp.tool()
def remove_slot(id: str) -> Any:
    """Remove a fixed-time slot (id from schedule's slots)."""
    return request("tv", "api/slots/remove", {"id": id})


@mcp.tool()
def media_search(query: str) -> list[dict[str, Any]]:
    """Find movies and shows to add (TMDB) with their status: available,
    partially available, processing, pending or not requested."""
    data = request(
        "jellyseerr", "/api/v1/search?query=" + quote(query, safe="") + "&page=1"
    )
    results = []
    for r in data.get("results", []):
        if r.get("mediaType") not in ("movie", "tv"):
            continue
        date = r.get("releaseDate") or r.get("firstAirDate") or ""
        status: int = (r.get("mediaInfo") or {}).get("status") or 0
        results.append(
            {
                "type": r["mediaType"],
                "tmdb_id": r.get("id"),
                "title": r.get("title") or r.get("name"),
                "year": date[:4] or None,
                "status": STATUS.get(status, "not requested"),
            }
        )
    return results


@mcp.tool()
def request_media(
    type: Literal["movie", "tv"], tmdb_id: int, seasons: list[int] | None = None
) -> dict[str, Any]:
    """Request a movie or show (tmdb_id from media_search) for download. For
    a show, without seasons every regular season is requested."""
    body: dict[str, Any] = {"mediaType": type, "mediaId": tmdb_id}
    if type == "tv":
        if not seasons:
            show = request("jellyseerr", f"/api/v1/tv/{tmdb_id}")
            seasons = [
                s["seasonNumber"]
                for s in show.get("seasons", [])
                if s.get("seasonNumber", 0) > 0
            ]
        body["seasons"] = seasons
    result = request("jellyseerr", "/api/v1/request", body)
    return {
        "requested": type,
        "tmdb_id": tmdb_id,
        "seasons": body.get("seasons"),
        "status": STATUS.get(result.get("media", {}).get("status"), "requested"),
    }


def main() -> None:
    mcp.run()


if __name__ == "__main__":
    main()
