{
  config,
  lib,
  pkgs,
  ...
}:
{
  lass.sync-containers3.containers.radio = {
    sshKey = config.secrets.store.radio-container.files."radio.sync.key".path;
    startCommand = ''
      export PATH=$PATH:${pkgs.git}/bin
      until ${pkgs.dig.host}/bin/host github.com; do sleep 1; done
      ${pkgs.nixos-rebuild}/bin/nixos-rebuild --refresh --flake github:lassulus/superconfig#radio switch --no-write-lock-file
    '';
  };
  containers.radio = {
    bindMounts."/var/music" = {
      hostPath = "/var/music";
      isReadOnly = false;
    };
  };
  secrets.store.radio-container = {
    files."radio.sync.key" = { };
    prompts.key.description = ''
      copy or reference the secret key from the container into here, so we can actually start/sync the container
    '';
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "radio-container";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts"/key > "$out"/radio.sync.key
          '';
        }
      );
  };
}
