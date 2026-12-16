# plan.py PLAN: ./plan.nix's operations as stalwart-cli's NDJSON, with the
# values that are not in the store filled in: {"$env": NAME} is an
# environment variable, {"$addresses": {add, file, skip}} the set of the
# addresses in add and in the credential file (spaces or commas between
# them), without skip; the outside mailboxes' markers ("$outside",
# "$outsideDomains", "$outsideAliases", see ./plan.nix) take the address
# in the credential outside-<key>-address. Says which outside mailboxes
# it found when they differ from the last start's.
import json
import os
import re
import sys

credentials = os.environ["CREDENTIALS_DIRECTORY"]


def read(name):
    with open(os.path.join(credentials, name)) as f:
        return f.read()


def outside_mailboxes():
    mailboxes = {}
    for name in sorted(os.listdir(credentials)):
        match = re.fullmatch(r"outside-(.+)-address", name)
        if not match:
            continue
        address = read(name).strip().lower()
        # it ends up in expressions between quotes
        if not re.fullmatch(r"[a-z0-9._%+-]+@[a-z0-9-]+(\.[a-z0-9-]+)+", address):
            sys.exit(f"{name}: not a mail address")
        local, domain = address.split("@")
        mailboxes[match[1]] = {"address": address, "local": local, "domain": domain}
    return mailboxes


outside = outside_mailboxes()


def fill(value):
    if isinstance(value, dict):
        if "$env" in value:
            return os.environ[value["$env"]]
        if "$addresses" in value:
            spec = value["$addresses"]
            addresses = list(spec["add"])
            if spec["file"]:
                addresses += re.split(r"[\s,]+", read(spec["file"]))
            return {a: True for a in addresses if a and a.lower() != spec["skip"].lower()}
        if "$outside" in value:
            spec = value["$outside"]
            return spec["format"].format(**outside[spec["mailbox"]])
        if "$outsideAliases" in value:
            aliases = list(fill(value["$outsideAliases"]).values())
            aliases += [{"name": box["local"], "domainId": f"#dom-{box['domain']}"} for box in outside.values()]
            return {str(i): alias for i, alias in enumerate(aliases)}
        filled = {k: fill(v) for k, v in value.items() if k != "$outsideDomains"}
        if "$outsideDomains" in value:
            for domain in sorted({box["domain"] for box in outside.values()}):
                filled[f"dom-{domain}"] = dict(fill(value["$outsideDomains"]), name=domain)
        return filled
    if isinstance(value, list):
        return [fill(v) for v in value]
    return value


summary = "".join(f"{key}: {box['address']}\n" for key, box in outside.items())
seen = os.path.join(os.environ["CACHE_DIRECTORY"], "outside-mailboxes")
if not os.path.exists(seen) or open(seen).read() != summary:
    print("outside mailboxes now:\n" + (summary or "none\n"), end="", file=sys.stderr, flush=True)
    with open(seen, "w") as f:
        f.write(summary)

for op in json.load(open(sys.argv[1])):
    print(json.dumps(fill(op)))
