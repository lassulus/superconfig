"""Helios' voter CSV from the eligible voter list at the URL in argv[1].

Helios matches GitHub voters by login, which people can change and which
GitHub frees for others. So the login of every voter is looked up now from
the numeric githubId column (GET /user/<id>): a renamed voter gets the new
login, a freed old login gets nothing. Ids that no longer resolve (deleted
accounts) are skipped and counted on stderr. Stdout is only the CSV, one
`github,<login>` line per voter; the other columns (emails) are dropped.

GitHub allows 60 unauthenticated requests an hour, too few for a list of
any size, so the lookups go out as a GitHub App's installation on its
owner's account (at least 5000 requests an hour; the app needs no
permissions for public profiles):
  GITHUB_APP_ID        the app's id
  GITHUB_APP_KEY_FILE  its private key (PEM)
or, if set, with GITHUB_TOKEN (e.g. a fine-grained personal access token
without any permissions).
GITHUB_API_URL defaults to https://api.github.com.
"""

import csv
import io
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

import jwt

LOGIN = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})")
API = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
TRIES = 6
# installation tokens live an hour; a new one well before
TOKEN_AGE = 45 * 60


def log(message):
    print(f"helios-voters: {message}", file=sys.stderr, flush=True)


def fail(message):
    log(message)
    sys.exit(1)


def call(url, auth, method="GET"):
    """(status, headers, body), with retries on server errors and limits.
    auth() gives the Authorization header, anew for every try."""
    for attempt in range(TRIES):
        request = urllib.request.Request(url, method=method, headers={
            "Accept": "application/vnd.github+json",
            "User-Agent": "helios-voters",
            "Authorization": auth(),
        })
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return response.status, response.headers, response.read()
        except urllib.error.HTTPError as e:
            status, headers, body = e.code, e.headers, e.read()
        except OSError as e:
            status, headers, body = None, {}, str(e).encode()
        if status in (403, 429):
            if headers.get("Retry-After"):
                wait = int(headers["Retry-After"])
            elif headers.get("X-RateLimit-Remaining") == "0":
                wait = max(0, int(headers.get("X-RateLimit-Reset", "0")) - int(time.time())) + 1
            elif status == 429 or b"secondary rate limit" in body.lower():
                wait = 60 * (attempt + 1)
            else:
                return status, headers, body
            log(f"rate limited, waiting {wait}s")
            time.sleep(wait)
        elif status is None or status >= 500:
            time.sleep(2 ** attempt)
        else:
            return status, headers, body
    fail(f"giving up on {url} after {TRIES} tries")


def ok(status, body, what):
    if status not in (200, 201):
        fail(f"{what}: HTTP {status} {body[:200].decode(errors='replace')}")
    return json.loads(body)


class Installation:
    """Tokens of the app's installation on the account that owns the app."""

    def __init__(self, app_id, key):
        self.app_id = app_id
        self.key = key
        app = ok(*self.app_call(f"{API}/app"), "the app")
        owner = app["owner"]["login"]
        installations = ok(*self.app_call(f"{API}/app/installations"), "the app's installations")
        ids = [i["id"] for i in installations if i["account"]["login"].lower() == owner.lower()]
        if not ids:
            fail(f"the app {app['slug']} is not installed on {owner}'s account")
        self.id = ids[0]
        self.token = None
        self.issued = 0.0

    def app_call(self, url, method="GET"):
        def auth():
            now = int(time.time())
            claims = {"iat": now - 60, "exp": now + 540, "iss": str(self.app_id)}
            return "Bearer " + jwt.encode(claims, self.key, algorithm="RS256")
        status, _, body = call(url, auth, method)
        return status, body

    def auth(self):
        if self.token is None or time.monotonic() - self.issued > TOKEN_AGE:
            status, body = self.app_call(f"{API}/app/installations/{self.id}/access_tokens", "POST")
            self.token = ok(status, body, "an installation token")["token"]
            self.issued = time.monotonic()
        return f"Bearer {self.token}"


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: helios-voters <url of the eligible voter list>")
    request = urllib.request.Request(sys.argv[1], headers={"User-Agent": "helios-voters"})
    with urllib.request.urlopen(request, timeout=30) as response:
        text = response.read().decode("utf-8-sig")
    reader = csv.DictReader(io.StringIO(text))
    if not reader.fieldnames or "githubId" not in reader.fieldnames:
        fail("no githubId column")
    ids = {}  # ordered, without repeats
    for number, row in enumerate(reader, start=2):
        value = (row.get("githubId") or "").strip()
        if not value.isdigit():
            fail(f"line {number}: not a GitHub id")
        ids.setdefault(int(value), None)
    if not ids:
        fail("no voters")

    token = os.environ.get("GITHUB_TOKEN")
    if token:
        def token_auth():
            return f"Bearer {token}"
        auth = token_auth
        source = "GITHUB_TOKEN"
    else:
        try:
            app_id = os.environ["GITHUB_APP_ID"]
            with open(os.environ["GITHUB_APP_KEY_FILE"]) as f:
                key = f.read()
        except KeyError as e:
            fail(f"{e.args[0]} is not set (nor GITHUB_TOKEN)")
        auth = Installation(app_id, key).auth
        source = "the app's installation"
    status, _, body = call(f"{API}/rate_limit", auth)
    core = ok(status, body, f"the rate limit with {source}")["resources"]["core"]
    log(f"{len(ids)} ids; GitHub allows {source} {core['limit']} requests an hour, {core['remaining']} left")
    if core["limit"] < len(ids):
        fail(f"{core['limit']} requests an hour are too few for {len(ids)} ids")

    logins = []
    gone = []
    for github_id in ids:
        status, _, body = call(f"{API}/user/{github_id}", auth)
        if status == 404:
            gone.append(github_id)
            continue
        login = ok(status, body, f"GitHub id {github_id}").get("login", "")
        if not LOGIN.fullmatch(login):
            fail(f"GitHub id {github_id}: not a login")
        logins.append(login)
    for login in logins:
        print(f"github,{login}")
    log(f"{len(logins)} voters")
    if gone:
        log(f"{len(gone)} ids no longer exist (deleted accounts), skipped: {' '.join(map(str, gone))}")


if __name__ == "__main__":
    main()
