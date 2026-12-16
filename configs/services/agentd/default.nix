# agentd (github:lassulus/agentd): coding agents (ACP harnesses) behind a
# REST API, the same on every agentd host: http://<host>.r:8791.
# Runs as its own `agentd` user; the harness logins (~/.omp, ...) live in
# /var/lib/agentd. omp needs a one-time login per host:
# `runuser -u agentd -- omp`, then /login.
# Reachable only over retiolum and locally. slopulus is a client with the API
# token from the shared `agentd` secret below, agentd-web (web.nix)
# with the user's id.lassul.us login (oidc.nix).
#
# Clones are in ~/src, and every agent works in its own git worktree in
# ~/worktrees (omp/skills/git-worktrees, omp/RULES.md).
#
# Dev mode: agentd runs ~/dev/agentd/bin/agentd when that link exists, else
# the pinned package. `nix build --out-link ~/dev/agentd <agentd worktree>`
# as the agentd user restarts it onto that build; `rm ~/dev/agentd` goes
# back to the pinned one (omp/skills/agentd-dev).
{
  config,
  lib,
  options,
  pkgs,
  self,
  ...
}:
let
  port = config.lass.servicePorts.agentd;
  home = "/var/lib/agentd";
  # pushes to the slopulus account's forks on knot.lassul.us; each host's
  # public key is published on that account (tangled.org settings -> keys).
  # The root-only key is the agents' as a credential of agentd.service.
  sshConfig = pkgs.writeText "agentd-ssh-config" ''
    Host knot.lassul.us
      IdentityFile /run/credentials/agentd.service/ssh-key
      IdentitiesOnly yes
  '';
  pinned = self.inputs.agentd.packages.${pkgs.stdenv.hostPlatform.system}.default;
in
{
  imports = [
    self.inputs.agentd.nixosModules.default
    ./oidc.nix
  ];

  lass.ports."8791" = "agentd";

  services.agentd = {
    enable = true;
    package = pkgs.writeShellScriptBin "agentd" ''
      if [ -x ${home}/dev/agentd/bin/agentd ]; then
        exec ${home}/dev/agentd/bin/agentd "$@"
      fi
      exec ${pinned}/bin/agentd "$@"
    '';
    listen = "0.0.0.0:${toString port}";
    # agents may start in ~/src or in a worktree under ~/worktrees
    workspaceRoot = home;
    # nix, so agents can build and test (and deploy a dev agentd)
    path = options.services.agentd.path.default ++ [ config.nix.package ];
    harnesses.omp.command = [
      "${pkgs.omp}/bin/omp"
      "acp"
      # like interactive omp: in ACP mode omp asks for every bash call
      # unless yolo is set explicitly
      "--yolo"
    ];
    auth.tokensFile = config.secrets.store.agentd.files.tokens.path;
  };

  networking.firewall.interfaces.retiolum.allowedTCPPorts = [ port ];

  # Restart onto a new dev build. Watching the directory, not the link:
  # `nix build --out-link` renames a new link over the old one, which a
  # watch on the link itself does not see.
  systemd.paths.agentd-dev = {
    wantedBy = [ "paths.target" ];
    pathConfig = {
      PathChanged = "${home}/dev";
      Unit = "agentd-dev-restart.service";
    };
  };
  systemd.services.agentd-dev-restart = {
    serviceConfig.Type = "oneshot";
    script = "${config.systemd.package}/bin/systemctl restart agentd.service";
  };

  # Agents, their tools and their cargo/compilers all run in this unit's
  # cgroup. Cap it so a busy agent is throttled (High) and at worst killed
  # inside its own unit (Max) instead of the kernel OOM killer taking down
  # phonetpm, dbus or Hermes. Percent of the host's RAM.
  systemd.services.agentd.serviceConfig = {
    MemoryHigh = "45%";
    MemoryMax = "55%";
  };

  # Inherited by every agent.
  systemd.services.agentd.environment = {
    GIT_AUTHOR_NAME = "slopulus";
    GIT_AUTHOR_EMAIL = "slop@lassul.us";
    GIT_COMMITTER_NAME = "slopulus";
    GIT_COMMITTER_EMAIL = "slop@lassul.us";
  };

  # omp's user config: our skills and rules, read-only from the store. The
  # rest of ~/.omp/agent (login, sessions) stays omp's.
  systemd.tmpfiles.rules = [
    "d ${home}/src 0700 agentd agentd -"
    "d ${home}/worktrees 0700 agentd agentd -"
    "d ${home}/dev 0700 agentd agentd -"
    "d ${home}/.omp 0700 agentd agentd -"
    "d ${home}/.omp/agent 0700 agentd agentd -"
    "L+ ${home}/.omp/agent/skills - - - - ${./omp/skills}"
    "L+ ${home}/.omp/agent/RULES.md - - - - ${./omp/RULES.md}"
    "d ${home}/.ssh 0700 agentd agentd -"
    "L+ ${home}/.ssh/config - - - - ${sshConfig}"
  ];

  # slopulus' API token, one for every agentd host: shared, so the token in
  # slopulus' .env (hermes-env generator in configs/hermes-agent/bots/slopulus.nix) is
  # the one each agentd checks. agentd only gets its sha256; the raw token is
  # only read at generation time.
  secrets.store.agentd = {
    backend = "pass-shared";
    files.hermes-token.deploy = false;
    files.tokens = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "agentd";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 32 | tr -d '\n' > "$out/hermes-token"
            printf 'hermes %s\n' "$(sha256sum < "$out/hermes-token" | cut -d' ' -f1)" > "$out/tokens"
          '';
        }
      );
  };

  # Per host: every host has its own key on the slopulus account.
  secrets.store.agentd-ssh = {
    files.id_ed25519 = { };
    files."id_ed25519.pub".backend = "in_repo";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "agentd-ssh";
          runtimeInputs = [ pkgs.openssh ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            ssh-keygen -t ed25519 -N "" -C "agentd@${config.networking.hostName}" -f "$out/id_ed25519"
          '';
        }
      );
  };
  systemd.services.agentd.serviceConfig.LoadCredential = [
    "ssh-key:${config.secrets.store.agentd-ssh.files.id_ed25519.path}"
  ];

  # knot2's own host key (configs/services/git/knot.nix)
  programs.ssh.knownHosts."knot.lassul.us".publicKey =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBZ368b3nf45MzdgNQC4EkRpQTsssdhj3IEOoo4GdaX2";

  lass.backup.state.agentd = {
    folders = [ "/var/lib/agentd" ];
    exclude = [ "/var/lib/agentd/.cache" ];
  };
}
