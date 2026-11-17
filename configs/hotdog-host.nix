{
  config,
  lib,
  pkgs,
  ...
}:
{
  lass.sync-containers3.containers.hotdog = {
    sshKey = config.secrets.store.hotdog-container.files."hotdog.sync.key".path;
    startCommand = ''
      export PATH=$PATH:${pkgs.git}/bin
      ln -sfrT /var/lib/var_src /var/src
      until ${pkgs.dig.host}/bin/host github.com; do sleep 1; done
      ${pkgs.nixos-rebuild}/bin/nixos-rebuild --refresh --flake 'git+https://github.com/krebs/stockholm?submodules=1#hotdog' switch --no-write-lock-file
    '';
  };
  containers.hotdog.bindMounts."/var/lib" = {
    hostPath = "/var/lib/sync-containers3/hotdog/state";
    isReadOnly = false;
  };
  secrets.store.hotdog-container = {
    files."hotdog.sync.key" = { };
    files."hotdog.sync.pub".backend = "in_repo";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hotdog-container";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssh
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            ssh-keygen -t ed25519 -N "" -f "$out"/hotdog.sync.key
            mv "$out"/hotdog.sync.key.pub "$out"/hotdog.sync.pub
          '';
        }
      );
  };
}
