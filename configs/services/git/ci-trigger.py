"""Starts CI for a new round of a superconfig PR right after its push.

.github/workflows/tangled-prs.yml polls tangled.org for PR rounds that were
not built yet and runs ci.yml on each; on its own only every few minutes.
This watches the repo on the knot instead: every INTERVAL seconds it asks
for the repo's latest commit (one small request to the local knot). When
that changed, it lists the repo's rounds (org.tangled.review.patch records)
and, for each round not seen before, waits until api.tangled.org (where
tangled-prs.sh looks) shows it as the PR's latest round, at most WAIT
seconds, then dispatches tangled-prs.yml. The workflow decides what to build
and skips rounds built already (refs/tangled-ci/<sha> on GitHub), so a
dispatch too many costs one short poll job and nothing else.

Rounds that exist when it starts count as seen (the cron picks them up),
unless --since is given: then rounds created since then are new.
"""

import argparse
import json
import os
import sys
import time
import urllib.parse
import urllib.request

REPO = "did:plc:xtz34eivhh2bcj7pgvoipkn5"  # lass.pds.lassul.us/superconfig
GITHUB_REPO = "lassulus/superconfig"
WORKFLOW = "tangled-prs.yml"
PAGE = 100


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def get(base, method, **params):
    url = f"{base}/xrpc/{method}?{urllib.parse.urlencode(params)}"
    with urllib.request.urlopen(url, timeout=30) as r:
        return json.load(r)


class Trigger:
    def __init__(self, knot, appview, dispatch, wait=180, give_up=600, since=None):
        self.knot = knot
        self.appview = appview
        self.dispatch = dispatch
        self.wait = wait
        self.give_up = give_up
        self.since = since
        self.rev = None
        self.seen = None
        # PR number -> (head commit, createdAt, when it was found) of its
        # newest round not dispatched yet; tangled-prs.sh only builds a
        # PR's latest round
        self.pending = {}

    def rounds(self):
        """All rounds of the repo: {record URI: (PR number, head commit, createdAt)}."""
        out = {}
        cursor = None
        while True:
            params = {"repo": REPO, "collection": "org.tangled.review.patch", "limit": PAGE}
            if cursor:
                params["cursor"] = cursor
            page = get(self.knot, "com.atproto.repo.listRecords", **params)
            for r in page["records"]:
                v = r["value"]
                out[r["uri"]] = (str(v.get("ticket", "")), (v.get("head") or {}).get("oid", ""), v.get("createdAt", ""))
            new_cursor = page.get("cursor")
            if len(page["records"]) < PAGE or not new_cursor or new_cursor == cursor:
                return out
            cursor = new_cursor

    def latest(self, pr):
        """The head commit of the PR's latest round on api.tangled.org."""
        page = get(
            self.appview,
            "org.tangled.temp.review.listPatches",
            ticket=f"at://{REPO}/org.tangled.track.ticket/{pr}",
            order="desc",
            limit=1,
        )
        items = page.get("items") or []
        return ((items[0].get("value") or {}).get("head") or {}).get("oid") if items else None

    def step(self, now):
        """One poll. Returns whether it dispatched."""
        rev = get(self.knot, "com.atproto.sync.getLatestCommit", did=REPO)["rev"]
        if rev != self.rev:
            rounds = self.rounds()
            if self.seen is None:
                self.seen = {u for u, (_, _, created) in rounds.items() if self.since is None or created < self.since}
            for uri in rounds.keys() - self.seen:
                pr, sha, created = rounds[uri]
                if not (pr.isdigit() and len(sha) == 40):
                    continue
                log(f"PR {pr}: new round {sha}")
                if pr not in self.pending or self.pending[pr][1] < created:
                    self.pending[pr] = (sha, created, now)
            self.seen |= rounds.keys()
            self.rev = rev

        ready = []
        for pr, (sha, _, found) in list(self.pending.items()):
            if now - found >= self.give_up:
                log(f"PR {pr}: giving up on {sha}, the cron picks it up")
                del self.pending[pr]
            elif now - found >= self.wait:
                log(f"PR {pr}: {sha} not on api.tangled.org after {self.wait}s, dispatching anyway")
                ready.append(pr)
            elif self.latest(pr) == sha:
                ready.append(pr)
        if not ready:
            return False
        self.dispatch()
        for pr in ready:
            log(f"PR {pr}: dispatched {WORKFLOW} for {self.pending.pop(pr)[0]}")
        return True


def github_dispatch(api, token):
    def dispatch():
        req = urllib.request.Request(
            f"{api}/repos/{GITHUB_REPO}/actions/workflows/{WORKFLOW}/dispatches",
            data=json.dumps({"ref": "master"}).encode(),
            method="POST",
            headers={
                "Authorization": f"Bearer {token}",
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28",
            },
        )
        urllib.request.urlopen(req, timeout=30).close()

    return dispatch


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--knot", default="https://knot.lassul.us")
    p.add_argument("--appview", default="https://api.tangled.org")
    p.add_argument("--github", default="https://api.github.com")
    p.add_argument("--token-file", help="GitHub token with actions:write on " + GITHUB_REPO)
    p.add_argument("--interval", type=float, default=10)
    p.add_argument("--wait", type=float, default=180)
    p.add_argument("--since", help="createdAt (e.g. 2026-12-09T13:00:00Z): rounds since then are new at start")
    p.add_argument("--dry-run", action="store_true", help="print instead of dispatching")
    p.add_argument("--once", action="store_true", help="exit once no round is pending")
    args = p.parse_args()

    if args.dry_run:
        def dispatch():
            log(f"dry run: would dispatch {WORKFLOW}")
    else:
        with open(args.token_file or os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "github-token")) as f:
            dispatch = github_dispatch(args.github, f.read().strip())

    t = Trigger(args.knot, args.appview, dispatch, wait=args.wait, since=args.since)
    while True:
        try:
            t.step(time.monotonic())
        except (OSError, ValueError, KeyError) as e:
            # network, HTTP (urllib's HTTPError is an OSError), JSON
            log(f"error: {e!r}")
        if args.once and t.seen is not None and not t.pending:
            return
        time.sleep(args.interval)


if __name__ == "__main__":
    main()
