# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Repository Overview

This is lassulus's personal NixOS/nix-darwin configuration repository, built on clan-core for managing multiple machines. It includes:
- Multiple machine configurations in `machines/`
- Configuration modules in `configs/` and `modules/`
- Custom packages in `pkgs/`
- packages which could in theory be upstreamed to nixkgs should go into the pkgs folder, in the tools folder we add tools we write ourself which are more complex or not upstreamable

## Key Architecture Components

### Machine Management
- **Clan-core**: Primary framework for managing multiple machines
- **Secrets**: `secrets.store.<name>` (nixos-secrets) with our password-store
  and in_repo backends (modules/secrets), generated and deployed by `s deploy`. NixOS
  machines must not use clan.core.vars (asserted); barnacle (nix-darwin)
  still does. On nix-darwin machines with physical.nix (modules/secrets)
  every secret file is an activation file (no /run/secrets there)

### Network Overlays
The repository manages multiple overlay networks:
- **Tor**: Anonymous network access

### Module System
- `configs/`: Main configuration modules
- `configs/default.nix`: imported by all machines
- `modules/`: Custom NixOS module definitions
- Stockholm modules are also imported for krebs infrastructure

### nixpkgs, Security Fixes and Build Fixes
- `nixpkgs.nix`: the one nixpkgs instance per system, imported once with
  `overlays.default` and the nixpkgs config (allowUnfree,
  permittedInsecurePackages). It is the perSystem `pkgs` of packages, checks
  and devShells, flake output `pkgs.<system>`, and `nixpkgs.pkgs` of every
  machine (`configs/nixpkgs.nix`). Modules NEVER set `nixpkgs.overlays` or
  `nixpkgs.config`; that goes here or into an overlay.
- `overlays/security/<cve>.nix`: one plain overlay (`final: prev: { ... }`)
  per CVE in a nixpkgs package, patch files next to it, named after the CVE.
  Header comment: what is vulnerable, who is exposed, where the fix comes
  from. Overriding a package here reaches every consumer: the machines and
  the flake's own packages (`pkgs/`, `tools/`), not the packages other flakes
  build (`inputs.<x>.packages`).
- `overlays/fixes/<package>.nix`: one overlay per build or evaluation fix of
  a nixpkgs package (failing build, missing passthru, insecure marker).
- Every security overlay (and build fix, where it can tell) asserts what it
  expects from nixpkgs (usually the version it patches) with
  `prev.lib.assertMsg`, evaluated with the attribute it sets, so the
  evaluation fails once nixpkgs ships the fix. The flake check
  `overlay-tripwires` evaluates every attribute the overlays set, also those
  no machine uses. When it trips: check upstream, then drop or update the
  overlay.
- Packages of this flake (`pkgs/`) get their fixes in the package itself,
  with the same kind of header comment, written so that it fails (e.g.
  `substituteInPlace --replace-fail`, a patch that no longer applies) once
  upstream has the fix.
- Overlays only for one machine (e.g. `machines/massulus/overlay.nix`, the
  phone's closure trimming) stay with that machine.

## Common Development Commands

```bash
# Enter development shell
nix develop

# Deploy a NixOS or nix-darwin machine (tools/deploy): one Secure Enclave unlock for all
# secrets, builds on the target, shows source/closure diff, asks before
# switching. `s` runs apps from ~/src/superconfig, so pass --flake to deploy
# a different checkout/worktree. NEVER use `clan machines update`: it
# decrypts each secret separately and fails on the Secure Enclave prompt.
s deploy --flake . <MACHINE_NAME>

# Agents: deploy only when the user asked for it, and then always with
# --yes. Without it the run stops at the [y/N] switch prompt (and the source
# diff can wait in a pager) and looks hung. --yes skips both; the diffs are
# still printed, so read them in the output afterwards.
s deploy --flake . --yes <MACHINE_NAME>

# Format code
nix fmt

# Agents: NEVER build a whole system toplevel to check a change. It takes
# forever, fills the store and proves nothing beyond what CI builds anyway.
# Build only the changed thing, e.g. a package via its option path, or eval:
nix build .#nixosConfigurations.<machine-name>.config.services.<svc>.package
nix eval .#nixosConfigurations.<machine-name>.config.<option.path>

# Build Darwin configuration
nix build .#darwinConfigurations.barnacle.system

# Deploy/rebuild Darwin configuration (for barnacle)
sudo darwin-rebuild switch --flake .#barnacle

# Access machines via SSH (as root, see below)
ssh root@<machine-name>.r  # via retiolum
torify ssh root@$(pass show machines/<machine-name>/tor-hostname)  # via tor
```

## Remote Machine Access

**CRITICAL**: For privileged work on a remote machine (firewall rules,
journals of system services, systemctl, reading /run/secrets, ...), ssh in as
root (`ssh root@<machine>.r`). NEVER use `sudo` on remote systems. Ssh as the
normal user (`lass@`) only to act as that user, e.g. to run user tools.

## Important: Git Staging for Flake Evaluation

**CRITICAL**: New nix files must be staged (git add) before they are available in flake evaluation. When creating new packages, modules, or any nix files, always run `git add <files>` before testing with `nix build`, `nix run`, etc.

## Git Push Policy

**CRITICAL**: NEVER `git push` to any remote. Local commits are fine when asked.
A push happens only when the user runs it themselves or explicitly says
"push" for that specific change in the current conversation. This includes
all remotes (origin, HTTPS via gh credentials, pair) and all branches.

Changes reach master through pull requests on git.lassul.us (Gitea,
`lass/superconfig`), not direct pushes. The knot
(`knot.lassul.us/lass.pds.lassul.us/superconfig`) and GitHub are read-only
mirrors: never open PRs on tangled.org or GitHub. When the user says
"push", push the branch to your own fork on git.lassul.us and open a PR
there:

```bash
git fetch gitea && git rebase gitea/master
git push <your fork> HEAD:<branch>
# then a PR with head <your user>:<branch>, base master (web UI or
# POST /api/v1/repos/lass/superconfig/pulls)
```

ci.lassul.us (nixbot, `configs/services/nixbot`) builds the flake's checks
of every PR round and of master and reports them as commit statuses; wait
for them to be green before asking for review. The user reviews and merges
on git.lassul.us. Every change of master is pushed to the knot
(`configs/services/git/knot-mirror.nix`), and GitHub mirrors the knot.

## Machine Facts and Secrets via secrets.store

- SSH public keys
- Network identities (retiolum, zerotier)
- Syncthing IDs
- DKIM keys (for mail servers)

Secrets are managed via password-store (`clan-vars/...` entries), public
files (`files.<x>.backend = "in_repo"`, read at eval time via `.value`) live
in `vars/` in the repo; deploy uploads the secrets to `/etc/secrets` (and
`/etc/secrets-shared`; `/var/state/secrets` on green, radio and yellow) and
the activation installs them to `/run/secrets`. Without a deploy the
activation leaves `/run/secrets` as it is and fails with "run deploy". What
clan vars uploaded (`/etc/secret-vars`, `/var/state/secret-vars`) is left in
place for rolling back to a clan generation. Generators: `generate =
{ pkgs, ... }: lib.getExe (pkgs.writeShellApplication { name = "<name>";
runtimeInputs = [ pkgs.coreutils ... ]; excludeShellChecks = [ "SC2154" ];
text = ''...''; })`: the CLI runs
them with an empty environment, so strict mode, PATH (every tool the script
calls, coreutils too) and shellcheck come from writeShellApplication
(SC2154: `$out`, `$in`, `$prompts` are set by the CLI).
Prompts (`prompts.<x>.description`) are not asked on the terminal: answer
them before deploying with `secrets-prompts <machine> <secret>/<prompt>
<value>` (or pipe the value in, for several lines). `secrets-prompts`
lists every prompt generate would ask on all machines (or `secrets-prompts
<machine>...`), each `missing` or `answered`; generate fails on a missing
answer with that command. A successful generate removes the machine's
answers (the answer backend's fixup); a failed one keeps them.
Deployed secrets are root:root 0400, there is no owner option: a service
not running as root gets one with `serviceConfig.LoadCredential =
"<id>:<path>"` and reads `/run/credentials/<unit>.service/<id>`
(`$CREDENTIALS_DIRECTORY/<id>`).
The activation renames only new or changed files into `/run/secrets`, so a
service that must pick up a new value gets a path unit with `PathChanged=`
on the secret's path (e.g. `stalwart-secrets` in configs/stalwart).

## Adding New Machines

1. Create directory `machines/<name>/`
2. Add `config.nix`, `physical.nix`, and optionally `disk.nix`
3. Secrets are generated by the first `s deploy`
4. Add to inventory in `flake.nix`
5. Deploy using `s deploy --flake . <name>` (agents add `--yes`)

## Pre-Commit

**CRITICAL**: Always run `nix fmt` before committing to ensure all files pass the treefmt formatting check in CI.

## Commit Message Guidelines

- Use simple, descriptive commit messages without attribution footers
- Use flake attribute paths as prefixes (e.g., `tools.mutt:` not just `mutt:`)
- For flake.lock updates, use: "flake.lock: update"
- Follow existing patterns seen in git log
