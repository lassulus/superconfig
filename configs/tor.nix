{ config, lib, ... }:
{
  services.tor = {
    enable = true;
    relay.onionServices.clan_tor = {
      version = 3;
      map = [
        {
          port = 22;
          target.port = 22;
        }
      ];
      secretKey = config.secrets.store.tor_tor.files.hs_ed25519_secret_key.path;
    };
  };

  # tor_tor: the name clan's tor service gave it, so the keys are kept
  secrets.store.tor_tor = {
    files.hs_ed25519_secret_key = { };
    files.hostname = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "tor_tor";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.tor
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            mkdir -p data
            echo -e "DataDirectory ./data\nSocksPort 0\nHiddenServiceDir ./hs\nHiddenServicePort 80 127.0.0.1:80" > torrc
            timeout 2 tor -f torrc || :
            mv hs/hs_ed25519_secret_key "$out"/hs_ed25519_secret_key
            mv hs/hostname "$out"/hostname
          '';
        }
      );
  };
}
