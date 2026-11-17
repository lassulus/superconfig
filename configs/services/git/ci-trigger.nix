{
  config,
  lib,
  pkgs,
  ...
}:
# Starts CI for a new round of a superconfig PR right after its push
# (ci-trigger.py): watches the repo on the knot (knot.nix) and dispatches
# .github/workflows/tangled-prs.yml on GitHub, whose cron is only the
# fallback. Outbound only; the knot is asked on its local address.
let
  trigger = pkgs.writers.writePython3Bin "tangled-ci-trigger" {
    flakeIgnore = [ "E501" ];
  } ./ci-trigger.py;
  knot = "http://127.0.0.1:${toString config.lass.servicePorts.tangled-knot}";
in
{
  # A fine-grained personal access token of lassulus: repository access
  # only lassulus/superconfig, permission Actions: read and write (nothing
  # else). It can start and cancel workflow runs of master, it cannot change
  # code or workflows. The prompt value is stored once as a file.
  secrets.store.tangled-ci-trigger = {
    prompts.github-token.description = "GitHub fine-grained token, lassulus/superconfig only, Actions: read and write";
    files.github-token = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "tangled-ci-trigger";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/github-token" > "$out/github-token"
          '';
        }
      );
  };

  systemd.services.tangled-ci-trigger = {
    description = "dispatch CI for new superconfig PR rounds";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network-online.target"
      "knot-rs.service"
    ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      ExecStart = "${lib.getExe trigger} --knot ${knot}";
      LoadCredential = "github-token:${config.secrets.store.tangled-ci-trigger.files.github-token.path}";
      Restart = "always";
      RestartSec = 30;
      DynamicUser = true;
      CapabilityBoundingSet = [ ];
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      # AF_UNIX: name resolution (nscd, resolved)
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" ];
      MemoryMax = "128M";
    };
  };
}
