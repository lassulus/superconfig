{
  config,
  lib,
  pkgs,
  ...
}:
{
  lass.sync-containers3.containers.green = {
    sshKey = config.secrets.store.green-container.files."green.sync.key".path;
    startCommand = ''
      export PATH=$PATH:${pkgs.git}/bin
      until ${pkgs.dig.host}/bin/host github.com; do sleep 1; done
      ${pkgs.nixos-rebuild}/bin/nixos-rebuild --refresh --flake github:lassulus/superconfig#green switch --no-write-lock-file
    '';
  };
  secrets.store.green-container = {
    files."green.sync.key" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "green-container";
          excludeShellChecks = [ "SC2154" ];
          text = ":";
        }
      );
    prompts.warn = {
      description = ''
        copy or reference the secret key from the container into here, so we can actually start/sync the container
      '';
    };
  };
}
