{ config, lib, ... }:
{
  imports = [
    ../../configs
    ../../configs/retiolum.nix
    ../../configs/syncthing.nix
    ../../configs/services/radio
    ../../configs/autoupdate.nix
  ];

  secrets.settings.store.pass.secretLocation = "/var/state/secrets";

  system.stateVersion = "24.05";

  security.acme = {
    acceptTerms = true;
    defaults.email = "acme@lassul.us";
  };

  lass.sync-containers3.inContainer = {
    enable = true;
    pubkey = config.secrets.store.radio-sync.files."radio.sync.pub".value;
  };

  secrets.store.radio-sync = {
    files."radio.sync.key" = { };
    files."radio.sync.pub".backend = "in_repo";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "radio-sync";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssh
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            ssh-keygen -t ed25519 -N "" -f "$out"/radio.sync.key
            mv "$out"/radio.sync.key.pub "$out"/radio.sync.pub
          '';
        }
      );
  };
}
