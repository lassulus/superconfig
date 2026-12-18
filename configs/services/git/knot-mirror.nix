{
  config,
  lib,
  pkgs,
  ...
}:
# superconfig's source of truth is git.lassul.us (Gitea, lass/superconfig);
# the repo on the knot (tangled.org/lass.pds.lassul.us/superconfig) is a
# read-only mirror of its master. Each change of master in Gitea's repo
# (push or merge) starts this: it fetches master from the local Gitea and
# pushes it to the knot as hermes.pds.lassul.us, a collaborator on the repo,
# with an SSH key on that account (vars/per-machine/neoprism/knot-mirror,
# key.pub). Fast-forward only: a push the knot would have to rewind fails.
let
  gitea = config.services.gitea.settings.server;
  knotSsh = "ssh://git@[::1]:2222/lass.pds.lassul.us/superconfig";
in
{
  secrets.store.knot-mirror = {
    files.key = { };
    # an org.tangled.key.sshKey record of hermes.pds.lassul.us
    files."key.pub".backend = "in_repo";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "knot-mirror";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssh
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            ssh-keygen -q -t ed25519 -N "" -C knot-mirror@neoprism -f "$out/key"
          '';
        }
      );
  };

  systemd.services.knot-mirror = {
    description = "Push superconfig's master from Gitea to the knot";
    after = [
      "gitea.service"
      "knot-rs.service"
    ];
    path = [
      pkgs.git
      pkgs.openssh
    ];
    serviceConfig = {
      Type = "oneshot";
      DynamicUser = true;
      StateDirectory = "knot-mirror";
      LoadCredential = [
        "key:${config.secrets.store.knot-mirror.files.key.path}"
        "host-key:/var/lib/tangled-knot/ssh_host_key"
      ];
    };
    script = ''
      repo=$STATE_DIRECTORY/superconfig.git
      [ -d "$repo" ] || git init -q --bare "$repo"
      cd "$repo"
      echo "[::1]:2222 $(ssh-keygen -y -f "$CREDENTIALS_DIRECTORY/host-key")" > "$STATE_DIRECTORY/known_hosts"
      export GIT_SSH_COMMAND="ssh -i $CREDENTIALS_DIRECTORY/key -o IdentitiesOnly=yes -o UserKnownHostsFile=$STATE_DIRECTORY/known_hosts"
      git fetch -q http://127.0.0.1:${toString gitea.HTTP_PORT}/lass/superconfig.git +refs/heads/master:refs/heads/master
      git push -q ${knotSsh} refs/heads/master:refs/heads/master
    '';
  };

  # Gitea's push mirrors push over HTTPS only, and the knot takes pushes
  # over SSH only. git renames the new ref into place, which fires here
  # also when master was packed (git gc then starts one idle run).
  systemd.paths.knot-mirror = {
    wantedBy = [ "paths.target" ];
    pathConfig.PathChanged = "${config.services.gitea.repositoryRoot}/lass/superconfig.git/refs/heads/master";
  };
}
