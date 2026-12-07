# What `clan vars upload` with the password-store backend leaves on a
# machine, for the rollout test (rollout-test.nix). Follows clan-core
# 78d5de23bd56b72b9766673e3b78d64fc852cf30:
# clan_lib/vars/secret_modules/password_store.py (populate_dir,
# generate_hash) for phases activation, users and services, and
# clan_lib/ssh/upload.py (upload of a directory).
# usage: clan-upload.py <generators.json> <secretLocation>
# generators.json: [{rel_dir, files: [{name, deploy, secret, neededFor,
# mode, owner, group}]}], the values are `pass show clan-vars/<rel_dir>/<name>`.
import io
import json
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

generators = json.loads(Path(sys.argv[1]).read_text())
location = sys.argv[2]


def get(rel_dir: str, name: str) -> bytes:
    return subprocess.run(
        ["pass", "show", f"clan-vars/{rel_dir}/{name}"], stdout=subprocess.PIPE, check=True
    ).stdout


def generate_hash() -> bytes:
    git_hash = subprocess.run(
        ["pass", "git", "log", "-1", "--format=%H", "clan-vars"], stdout=subprocess.PIPE
    ).stdout.strip()
    if not git_hash:
        return b""
    manifest = [f"{g['rel_dir']}/{f['name']}".encode() for g in generators for f in g["files"]]
    manifest.append(git_hash)
    return b"\n".join(manifest)


def populate_dir(output_dir: Path) -> None:
    # "users": every deployed secret file, with its mode only
    with tarfile.open(output_dir / "secrets_for_users.tar.gz", "w:gz") as user_tar:
        for g in generators:
            for f in g["files"]:
                if not f["deploy"] or not f["secret"]:
                    continue
                info = tarfile.TarInfo(name=f"{g['rel_dir']}/{f['name']}")
                content = get(g["rel_dir"], f["name"])
                info.size = len(content)
                info.mode = int(f["mode"], 8)
                user_tar.addfile(tarinfo=info, fileobj=io.BytesIO(content))
    # "services": the same files, with a 0511 dir per generator, owner and group
    with tarfile.open(output_dir / "secrets.tar.gz", "w:gz") as tar:
        for g in generators:
            dir_exists = False
            for f in g["files"]:
                if not f["deploy"] or not f["secret"]:
                    continue
                if not dir_exists:
                    tar_dir = tarfile.TarInfo(name=g["rel_dir"])
                    tar_dir.type = tarfile.DIRTYPE
                    tar_dir.mode = 0o511
                    tar.addfile(tarinfo=tar_dir)
                    dir_exists = True
                info = tarfile.TarInfo(name=f"{g['rel_dir']}/{f['name']}")
                content = get(g["rel_dir"], f["name"])
                info.size = len(content)
                info.mode = int(f["mode"], 8)
                info.uname = f["owner"]
                info.gname = f["group"]
                tar.addfile(tarinfo=info, fileobj=io.BytesIO(content))
    # "activation": plain files
    for g in generators:
        for f in g["files"]:
            if f["neededFor"] == "activation":
                out_file = output_dir / "activation" / g["rel_dir"] / f["name"]
                out_file.parent.mkdir(parents=True, exist_ok=True)
                out_file.write_bytes(get(g["rel_dir"], f["name"]))
    hash_data = generate_hash()
    if hash_data:
        (output_dir / ".pass_info").write_bytes(hash_data)


def upload(local_src: Path, remote_dest: str) -> None:
    # root:root, dirs 0700, files 0400; the destination is emptied first
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        for root, dirs, files in local_src.walk():
            for name in dirs:
                p = root / name
                info = tar.gettarinfo(p, arcname=str(p.relative_to(local_src)))
                info.mode, info.uname, info.gname = 0o700, "root", "root"
                tar.addfile(info)
            for name in files:
                p = root / name
                info = tar.gettarinfo(p, arcname=str(p.relative_to(local_src)))
                info.mode, info.uname, info.gname = 0o400, "root", "root"
                with p.open("rb") as fh:
                    tar.addfile(info, fh)
    cmd = 'install -d -m "$1" "$0" && find "$0" -mindepth 1 -delete && tar -C "$0" -xzf -'
    subprocess.run(["bash", "-c", cmd, remote_dest, "700"], input=buf.getvalue(), check=True)


with tempfile.TemporaryDirectory(prefix="vars-upload-") as tmp:
    populate_dir(Path(tmp))
    upload(Path(tmp), location)
