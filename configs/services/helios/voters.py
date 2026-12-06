"""Helios' voter CSV for one election, from a source of GitHub accounts.

Helios matches GitHub voters by login, which people can change and which
GitHub frees for others. So voters are taken by their numeric GitHub id
where the source has one, and the login printed is the one the id has now:
a renamed voter gets the new login, a freed old login gets nothing.
Accounts that no longer exist are skipped and counted on stderr. Stdout is
only the CSV, one `github,<login>` line per voter; emails are never read.
"""

import csv
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.parse
import urllib.request

import jwt

USAGE = """\
usage: helios-voters SOURCE

SOURCE is one of
  eligible [URL]        the githubId column of a CSV (default URL:
                        $HELIOS_VOTERS_ELIGIBLE_URL)
  committers            the members/ files of github.com/NixOS/nixpkgs-committers,
                        the public copy of @NixOS/nixpkgs-committers: logins
                        only, checked to exist
  nixpkgs-team NAME     lib.teams.NAME of nixpkgs ($HELIOS_VOTERS_NIXPKGS,
                        default github:NixOS/nixpkgs), by githubId; needs nix
  github-team ORG/SLUG  the members of a GitHub team; needs the app installed
                        on ORG with the organization permission Members: read

GitHub: as the app's installation (GITHUB_APP_ID, GITHUB_APP_KEY_FILE) on
its owner's account, for github-team on ORG; or GITHUB_TOKEN if set.
GITHUB_API_URL defaults to https://api.github.com.
"""

LOGIN = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})")
API = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
# its main branch, without the API
COMMITTERS = os.environ.get(
    "HELIOS_VOTERS_COMMITTERS_URL",
    "https://codeload.github.com/NixOS/nixpkgs-committers/tar.gz/refs/heads/main")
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


def pages(url, auth, what):
    """The items of a paginated list."""
    items = []
    for page in range(1, 1000):
        status, _, body = call(f"{url}{'&' if '?' in url else '?'}per_page=100&page={page}", auth)
        batch = ok(status, body, what)
        items += batch
        if len(batch) < 100:
            return items
    fail(f"{what}: too many pages")


class Installation:
    """Tokens of the app's installation on an account: the given one, or
    the one that owns the app."""

    def __init__(self, app_id, key, account=None):
        self.app_id = app_id
        self.key = key
        app = ok(*self.app_call(f"{API}/app"), "the app")
        account = account or app["owner"]["login"]
        installations = pages(f"{API}/app/installations", self.app_auth, "the app's installations")
        ids = [i["id"] for i in installations if i["account"]["login"].lower() == account.lower()]
        if not ids:
            hint = "" if account == app["owner"]["login"] else \
                f"; an owner of {account} has to install it (organization permission Members: read)"
            fail(f"the app {app['slug']} is not installed on {account}{hint}")
        self.id = ids[0]
        self.token = None
        self.issued = 0.0

    def app_auth(self):
        now = int(time.time())
        claims = {"iat": now - 60, "exp": now + 540, "iss": str(self.app_id)}
        return "Bearer " + jwt.encode(claims, self.key, algorithm="RS256")

    def app_call(self, url, method="GET"):
        status, _, body = call(url, self.app_auth, method)
        return status, body

    def auth(self):
        if self.token is None or time.monotonic() - self.issued > TOKEN_AGE:
            status, body = self.app_call(f"{API}/app/installations/{self.id}/access_tokens", "POST")
            self.token = ok(status, body, "an installation token")["token"]
            self.issued = time.monotonic()
        return f"Bearer {self.token}"


def github_auth(account=None):
    """(auth(), what it is) for GitHub."""
    token = os.environ.get("GITHUB_TOKEN")
    if token:
        def token_auth():
            return f"Bearer {token}"
        return token_auth, "GITHUB_TOKEN"
    try:
        app_id = os.environ["GITHUB_APP_ID"]
        with open(os.environ["GITHUB_APP_KEY_FILE"]) as f:
            key = f.read()
    except KeyError as e:
        fail(f"{e.args[0]} is not set (nor GITHUB_TOKEN)")
    return Installation(app_id, key, account).auth, f"the app's installation on {account or 'its owner'}"


def eligible_ids(url):
    request = urllib.request.Request(url, headers={"User-Agent": "helios-voters"})
    with urllib.request.urlopen(request, timeout=30) as response:
        text = response.read().decode("utf-8-sig")
    reader = csv.DictReader(io.StringIO(text))
    if not reader.fieldnames or "githubId" not in reader.fieldnames:
        fail("no githubId column")
    ids = []
    for number, row in enumerate(reader, start=2):
        value = (row.get("githubId") or "").strip()
        if not value.isdigit():
            fail(f"line {number}: not a GitHub id")
        ids.append(int(value))
    return ids


def nixpkgs_team_ids(name):
    if not re.fullmatch(r"[A-Za-z0-9_-]+", name):
        fail(f"not a team name: {name}")
    nixpkgs = os.environ.get("HELIOS_VOTERS_NIXPKGS", "github:NixOS/nixpkgs")
    apply = f'teams: if teams ? "{name}" then map (m: m.githubId or m.github or "?") teams."{name}".members else null'
    result = subprocess.run(
        ["nix", "--extra-experimental-features", "nix-command flakes",
         "eval", "--json", f"{nixpkgs}#lib.teams", "--apply", apply],
        stdout=subprocess.PIPE, text=True)
    if result.returncode != 0:
        fail(f"nix eval of {nixpkgs}#lib.teams failed")
    members = json.loads(result.stdout)
    if members is None:
        fail(f"no team {name} in {nixpkgs}#lib.teams")
    ids = [m for m in members if isinstance(m, int)]
    unknown = [str(m) for m in members if not isinstance(m, int)]
    if unknown:
        log(f"{len(unknown)} members without a githubId, skipped: {' '.join(unknown)}")
    return ids


def committer_logins():
    """The names of the files in members/ of the committers repo."""
    request = urllib.request.Request(COMMITTERS, headers={"User-Agent": "helios-voters"})
    with urllib.request.urlopen(request, timeout=60) as response:
        archive = tarfile.open(fileobj=io.BytesIO(response.read()), mode="r:gz")
    # <repo>-<branch>/members/<login>
    return [m.name.split("/")[2] for m in archive.getmembers()
            if m.isfile() and m.name.count("/") == 2 and m.name.split("/")[1] == "members"]


def github_team_logins(org_slug):
    org, _, slug = org_slug.partition("/")
    if not (LOGIN.fullmatch(org) and re.fullmatch(r"[A-Za-z0-9_.-]+", slug)):
        fail(f"not ORG/SLUG: {org_slug}")
    auth, _ = github_auth(org)
    status, _, body = call(f"{API}/orgs/{org}/teams/{slug}", auth)
    if status == 403:
        fail(f"the app may not read {org}'s teams: it needs the organization permission Members: read, approved by an owner of {org}")
    if status == 404:
        fail(f"no team {org}/{slug} (or the app may not see it)")
    ok(status, body, f"the team {org}/{slug}")
    return [m["login"] for m in pages(f"{API}/orgs/{org}/teams/{slug}/members", auth, f"the members of {org}/{slug}")]


def resolve(urls, auth, source):
    """Logins at the given /user/<id> or /users/<login> URLs, in order and
    each once; the keys of URLs that no longer resolve are reported."""
    status, _, body = call(f"{API}/rate_limit", auth)
    core = ok(status, body, f"the rate limit with {source}")["resources"]["core"]
    log(f"{len(urls)} accounts; GitHub allows {source} {core['limit']} requests an hour, {core['remaining']} left")
    if core["limit"] < len(urls):
        fail(f"{core['limit']} requests an hour are too few for {len(urls)} accounts")
    logins = []
    gone = []
    for key, url in urls.items():
        status, _, body = call(url, auth)
        if status == 404:
            gone.append(str(key))
            continue
        logins.append(ok(status, body, f"GitHub account {key}").get("login", ""))
    if gone:
        log(f"{len(gone)} accounts no longer exist (deleted or renamed), skipped: {' '.join(gone)}")
    return logins


def main():
    args = sys.argv[1:]
    source = args[0] if args else None
    if source == "eligible" and len(args) <= 2:
        url = args[1] if len(args) == 2 else os.environ.get("HELIOS_VOTERS_ELIGIBLE_URL")
        if not url:
            fail("no URL, and HELIOS_VOTERS_ELIGIBLE_URL is not set")
        ids = eligible_ids(url)
    elif source == "nixpkgs-team" and len(args) == 2:
        ids = nixpkgs_team_ids(args[1])
    elif source == "committers" and len(args) == 1:
        ids = None
    elif source == "github-team" and len(args) == 2:
        ids = None
        logins = github_team_logins(args[1])
    else:
        sys.exit(USAGE)

    if source != "github-team":
        auth, what = github_auth()
        if ids is not None:
            urls = {i: f"{API}/user/{i}" for i in ids}
        else:
            urls = {name: f"{API}/users/{urllib.parse.quote(name)}" for name in committer_logins()}
        logins = resolve(urls, auth, what)

    unique = []
    seen = set()
    for login in logins:
        if not LOGIN.fullmatch(login):
            fail(f"not a GitHub login: {login!r}")
        if login.lower() not in seen:
            seen.add(login.lower())
            unique.append(login)
    if not unique:
        fail("no voters")
    for login in unique:
        print(f"github,{login}")
    log(f"{len(unique)} voters")


if __name__ == "__main__":
    main()
