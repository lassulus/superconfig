# watch-context: the trip API for agents

lass's watch face shows his current trip while it is on: from 30 minutes
before the first departure until the last arrival (with delays). It beats
every other mode of the face. Agents write the trip; watch-context only
stores it (no timetable lookups, no delay logic). After the last arrival it
is dropped.

Base URL: `https://watch.lassul.us` (on coaxmetal also
`http://127.0.0.1:9122`). Every request needs the agent token
(`secrets.store.watch-context-agent` on coaxmetal):
`Authorization: Bearer <agent token>`.

- `GET /trip`: the stored trip, 404 if there is none.
- `PUT /trip`: replace the whole trip; answers it as stored. 400 with a short
  reason in `error` if it is not valid.
- `DELETE /trip`: drop it.

To change something (a delay, a new platform): `GET /trip`, change it, `PUT`
it back.

```json
{
  "dest": "Alte Hölle",
  "legs": [
    {
      "mode": "train",
      "line": "RE7",
      "from": "Berlin Hbf",
      "to": "Bad Belzig",
      "dep": "2026-12-16T18:12+01:00",
      "arr": "2026-12-16T19:05+01:00",
      "arr_delay": 3,
      "at": "platform 2",
      "note": "front carriage"
    },
    {
      "mode": "walk",
      "to": "Alte Hölle",
      "dep": "2026-12-16T19:52+01:00",
      "arr": "2026-12-16T20:15+01:00"
    }
  ]
}
```

- `dest`: where the trip ends, shown on the watch with the final arrival.
- `legs`: 1-12, in order of departure. Each needs `mode` (train, bus, tram,
  subway, ferry, plane, walk), `to` (where to get off), `dep` and `arr`
  (planned, ISO 8601 with an offset). Optional: `line` ("RE7", "LH123"),
  `from`, `at` (where to board: "platform 2", "gate B12", "stop C"), `note`
  ("front carriage"), `dep_delay` and `arr_delay` (minutes, the watch shows
  "+3").
- Texts are 1-48 characters; no other keys.

## Alarms

The watch vibrates 2 minutes before lass has to board and 2 minutes before he
has to get off: watch-context pushes a notification to lass's ntfy topic,
which Gadgetbridge forwards to the watch. For every leg that is not a walk:

- "Board: RE7 platform 2", body "18:12": before the live departure (`dep` +
  `dep_delay`).
- "Get off: Bad Belzig", body "19:08": before the live arrival (`arr` +
  `arr_delay`).

Agents only need to keep the times and delays of the trip right; the alarms
follow. A delay that moves a time gives a new alarm at the new time; putting
the trip again with the same times does not. Alarms whose moment is more than
a minute past are not sent, so a trip put late does not set off old ones.
