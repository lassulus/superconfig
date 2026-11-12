# nixos-secrets store backend on clan's password-store layout.
# usage: pass.py <manifest.json> get|set|delete <secret> <file>
#        pass.py <manifest.json> list
#        pass.py <manifest.json> deploy-local <root>    (file list on stdin)
#        pass.py <manifest.json> deploy-remote          (file list on stdin)
#
# Files are pass entries clan-vars/<prefix>/<secret>/<file>, <prefix> is
# per-machine/<machine> (pass) or shared (pass-shared), deployed to
# <location> on the target.
import io
import json
import os
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

manifest = json.loads(Path(sys.argv[1]).read_text())
op, args = sys.argv[2], sys.argv[3:]
prefix = manifest["prefix"]
secrets = manifest["secrets"]
location = manifest["location"]
META = ".nixos-secrets-metadata"


def store() -> Path:
    return Path(os.environ.get("PASSAGE_DIR", Path.home() / ".passage/store"))


def rel(secret: str) -> str:
    return f"{prefix}/{secret}"


def entry(secret: str, name: str) -> str:
    return f"clan-vars/{rel(secret)}/{name}"


def is_activation(secret: str, name: str) -> bool:
    return secrets[secret]["files"][name]["activation"]


def pass_(*a: str, input: bytes | None = None, check: bool = True) -> bytes:
    return subprocess.run(
        ["pass", *a], input=input, stdout=subprocess.PIPE, check=check
    ).stdout


def metadata(secret: str) -> str:
    # Existing vars have no metadata, so it is derived: one fixed id for all.
    # A regenerated secret gets a fresh id from the CLI within its run, which
    # still regenerates its dependents there; afterwards the fixed id holds.
    ids = {d: "clan-vars" for d in secrets[secret]["dependencies"]}
    return json.dumps({"version": 1, "id": "clan-vars", "dependencies": ids})


def stored_files() -> set[tuple[str, str]]:
    # No decryption, only looks at the entries' files in the manifest's dirs.
    found = set()
    for d in manifest["list"]:
        for f in (store() / "clan-vars").glob(f"{d}/*"):
            if f.suffix in (".age", ".gpg"):
                found.add((f.parent.name, f.stem))
    return found


def file_list() -> list[tuple[str, str]]:
    return [tuple(line.split()) for line in sys.stdin if line.strip()]


def pass_info(files: list[tuple[str, str]]) -> bytes:
    # the deployment fingerprint, without decrypting: what goes where, and
    # the password store's revision
    rev = pass_("git", "log", "-1", "--format=%H", "--", "clan-vars", check=False).strip()
    if not rev:
        return b""
    # lines as when owner/group/mode were options: root-owned ones unchanged
    lines = [
        f"{'activation/' if is_activation(s, name) else ''}{rel(s)}/{name} root:root 0400"
        for s, name in files
    ]
    return "\n".join(lines).encode() + b"\n" + rev


def populate(out: Path, files: list[tuple[str, str]], info: bytes) -> None:
    # One tarball, all root:root 0400: pass.nix installs it to /run/secrets
    # before users exist. Activation files are plain files below
    # activation/ instead, there before switch-to-configuration runs.
    dirs = set()
    with tarfile.open(out / "secrets.tar.gz", "w:gz") as tar:
        for s, name in files:
            data = pass_("show", entry(s, name))
            if is_activation(s, name):
                f = out / "activation" / rel(s) / name
                f.parent.mkdir(parents=True, exist_ok=True)
                f.write_bytes(data)
                continue
            if rel(s) not in dirs:
                d = tarfile.TarInfo(rel(s))
                d.type, d.mode = tarfile.DIRTYPE, 0o511
                tar.addfile(d)
                dirs.add(rel(s))
            i = tarfile.TarInfo(f"{rel(s)}/{name}")
            i.size, i.mode, i.uname, i.gname = len(data), 0o400, "root", "root"
            tar.addfile(i, io.BytesIO(data))
    if info:
        (out / ".pass_info").write_bytes(info)
    for p in [out, *out.rglob("*")]:
        p.chmod(0o700 if p.is_dir() else 0o400)


def deploy(read_info, write) -> None:
    files = file_list()
    info = pass_info(files)
    if info and read_info() == info:
        print(f"secrets in {location} unchanged", file=sys.stderr)
        return
    with tempfile.TemporaryDirectory() as tmp:
        populate(Path(tmp), files, info)
        write(Path(tmp))


if op == "get":
    s, name = args
    out = Path(os.environ["out"])
    if name == META:
        out.write_text(metadata(s))
    else:
        out.write_bytes(pass_("show", entry(s, name)))

elif op == "set":
    s, name = args
    data = Path(os.environ["in"]).read_bytes()
    if name != META:  # metadata is derived in get, nothing to store
        pass_("insert", "-m", "-f", entry(s, name), input=data)

elif op == "delete":
    s, name = args
    if any((store() / f"{entry(s, name)}{ext}").exists() for ext in (".age", ".gpg")):
        pass_("rm", "-f", entry(s, name))

elif op == "list":
    files = stored_files()
    for s, name in sorted(files):
        print(s, name)
    for s in secrets:
        if secrets[s]["metadata"]:
            print(s, META)

elif op == "deploy-local":
    target = Path(f"{args[0]}/{location}")

    def read_info():
        f = target / ".pass_info"
        return f.read_bytes() if f.exists() else None

    def write(tmp: Path):
        new, old = target.with_name(target.name + ".new"), target.with_name(target.name + ".old")
        shutil.rmtree(new, ignore_errors=True)
        shutil.rmtree(old, ignore_errors=True)
        new.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(tmp, new)
        if target.exists():
            target.rename(old)
        new.rename(target)
        shutil.rmtree(old, ignore_errors=True)

    deploy(read_info, write)

elif op == "deploy-remote":
    # SECRETS_TARGET=[user@]host, SECRETS_SSH_OPTS: extra ssh options
    ssh = ["ssh", *shlex.split(os.environ.get("SECRETS_SSH_OPTS", "")), os.environ["SECRETS_TARGET"]]

    def read_info():
        r = subprocess.run([*ssh, f"cat {shlex.quote(location)}/.pass_info"], capture_output=True)
        if r.returncode == 255:
            sys.exit(f"ssh failed: {r.stderr.decode()}")
        return r.stdout if r.returncode == 0 else None

    def write(tmp: Path):
        # swapped in with a rename so the directory is never empty
        cmd = (
            f"d={shlex.quote(location)};"
            ' rm -rf "$d.new" "$d.old" && install -d -m 700 "$d.new" && tar -C "$d.new" -xzf - &&'
            ' { [ ! -e "$d" ] || mv "$d" "$d.old"; } && mv "$d.new" "$d" && rm -rf "$d.old"'
        )
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as t:
            for p in sorted(tmp.rglob("*")):
                t.add(p, p.relative_to(tmp).as_posix(), recursive=False, filter=root_owned)
        subprocess.run([*ssh, cmd], input=buf.getvalue(), check=True)

    def root_owned(i: tarfile.TarInfo) -> tarfile.TarInfo:
        i.uid = i.gid = 0
        i.uname = i.gname = "root"
        return i

    deploy(read_info, write)

else:
    sys.exit(f"unknown command {op}")
