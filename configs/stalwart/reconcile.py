# stalwart-reconcile CONFIG (configs/stalwart/server.nix), as the fallback
# admin impersonating the accounts (<account>%admin):
# - app passwords: Stalwart makes up their secret and shows it once, so
#   each one is created only when its token file or its credential is
#   missing (a missing file replaces the credential), and written to the
#   token file; never printed;
# - shares: JMAP shareWith on every mailbox or calendar of the owner that
#   lacks it.
# It says what it does and how long that takes (no secrets).
import base64
import json
import os
import subprocess
import sys
import time
import urllib.request

config = json.load(open(sys.argv[1]))
with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "admin-password")) as f:
    password = f.read().strip()
USING = [
    "urn:ietf:params:jmap:core",
    "urn:ietf:params:jmap:mail",
    "urn:ietf:params:jmap:calendars",
    "urn:stalwart:jmap",
]


def log(message):
    print(message, flush=True)


def call(user, path, body=None):
    auth = base64.b64encode(f"{user}%admin:{password}".encode()).decode()
    req = urllib.request.Request(
        config["url"] + path,
        data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": f"Basic {auth}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        return json.load(resp)


def jmap(user, method, args):
    [[name, res, _]] = call(user, "/jmap/", {"using": USING, "methodCalls": [[method, args, "0"]]})["methodResponses"]
    # an error response has neither created nor updated
    if name == "error" or res.get("notCreated") or res.get("notUpdated") or res.get("notDestroyed"):
        sys.exit(f"{user}: {method}: {res}")
    return res


def account_id(user, capability):
    return call(user, "/jmap/session")["primaryAccounts"][capability]


restart = set()
for token in config["tokens"]:
    user, client = token["account"], token["client"]
    path = os.path.join(config["tokenDir"], f"{user}-{client}")
    account = account_id(user, "urn:stalwart:jmap")
    existing = [c["id"] for c in jmap(user, "x:AppPassword/get", {"accountId": account})["list"] if c["description"] == client]
    if existing and os.path.exists(path):
        log(f"{user}: app password {client}: there")
        continue
    if existing:
        jmap(user, "x:AppPassword/set", {"accountId": account, "destroy": existing})
    new = {"description": client}
    if token["permissions"] is not None:
        new["permissions"] = {"@type": "Replace", "permissions": {p: True for p in token["permissions"]}}
    created = jmap(user, "x:AppPassword/set", {"accountId": account, "create": {"t": new}})["created"]["t"]
    with open(path + ".new", "w") as f:
        f.write(f"{token['envVar']}={created['secret']}\n" if token["envVar"] else created["secret"])
    os.replace(path + ".new", path)
    log(f"{user}: app password {client}: new" + (" (its file was missing)" if existing else ""))
    restart.update(token["restart"])

for share in config["shares"]:
    started = time.monotonic()
    owner, kind = share["owner"], share["type"]
    account = account_id(owner, "urn:ietf:params:jmap:mail")
    grantee = account_id(share["grantee"], "urn:ietf:params:jmap:mail")
    items = jmap(owner, f"{kind}/get", {"accountId": account, "ids": None, "properties": ["id", "shareWith"]})["list"]
    rights = {right: True for right in share["rights"]}
    # shareWith lists every right, the ones not granted as false
    missing = [i["id"] for i in items if {r: v for r, v in ((i.get("shareWith") or {}).get(grantee) or {}).items() if v} != rights]
    if missing:
        jmap(owner, f"{kind}/set", {"accountId": account, "update": {i: {f"shareWith/{grantee}": rights} for i in missing}})
    log(f"{owner}: {kind}: {len(items)} shared with {share['grantee']}, {len(missing)} of them now ({time.monotonic() - started:.1f}s)")

for unit in sorted(restart):
    log(f"restarting {unit} (new app password)")
    subprocess.run(["systemctl", "restart", "--no-block", unit], check=True)
