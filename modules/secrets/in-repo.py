# nixos-secrets store backend for public files on clan's in_repo layout.
# usage: in-repo.py <manifest.json> get|set|delete <secret> <file>
#        in-repo.py <manifest.json> list
#
# Files are vars/<prefix>/<secret>/<file>/value in the repo, <prefix> is
# per-machine/<machine>.
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

manifest = json.loads(Path(sys.argv[1]).read_text())
op, args = sys.argv[2], sys.argv[3:]
prefix = manifest["prefix"]


def repo() -> Path:
    # where the CLI was pointed at: --flake <dir>#..., or SECRETS_REPO
    r = os.environ.get("SECRETS_REPO") or os.environ.get("NIXOS_SECRETS_FLAKE", "")
    r = r.split("#")[0].removeprefix("git+file://").removeprefix("path:")
    return Path(r or ".").resolve()


def value(secret: str, name: str) -> Path:
    return repo() / "vars" / prefix / secret / name / "value"


def git(*a: str | Path) -> None:
    subprocess.run(["git", "-C", repo(), *a])


if op == "get":
    shutil.copyfile(value(*args), os.environ["out"])

elif op == "set":
    p = value(*args)
    p.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(os.environ["in"], p)
    # new files must be tracked to be visible to the flake
    git("add", "--", p.relative_to(repo()))

elif op == "delete":
    p = value(*args).parent
    if p.exists():
        git("rm", "-rqf", "--", p.relative_to(repo()))
        shutil.rmtree(p, ignore_errors=True)

elif op == "list":
    for f in (repo() / "vars" / prefix).glob("*/*/value"):
        print(f.parent.parent.name, f.parent.name)

else:
    sys.exit(f"unknown command {op}")
