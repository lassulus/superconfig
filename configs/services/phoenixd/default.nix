# phoenixd, the server version of the Phoenix wallet: a Lightning node that is
# always online, so the printed (reusable, BOLT12) QR code works without the
# phone. It runs the wallet that used to be in Phoenix on lass's phone; the
# phone now uses it remotely, through ./albyhub.nix. It only connects out (to
# ACINQ and Electrum servers); the API stays on localhost.
#
# The unit doesn't start until the seed is there. `phoenixd-import-seed`
# (root) asks for the 12 words. One seed must never run in two places: that
# can force-close the channels.
{ config, pkgs, ... }:
let
  port = config.lass.servicePorts.phoenixd;
  dataDir = "/var/lib/phoenixd";

  # reads the API password from the data directory
  phoenix-cli = pkgs.writeShellScriptBin "phoenix-cli" ''
    PHOENIX_DATADIR=${dataDir} exec ${pkgs.phoenixd}/bin/phoenix-cli --http-bind-port ${toString port} "$@"
  '';

  import-seed = pkgs.writeShellApplication {
    name = "phoenixd-import-seed";
    runtimeInputs = [ phoenix-cli ];
    text = ''
      seed=${dataDir}/seed.dat
      if [ -e "$seed" ]; then
        echo "$seed exists already, not touching it" >&2
        exit 1
      fi
      echo "Phoenix on the phone must not run any more: force stop it first."
      read -rsp "The 12 words, separated by spaces (not shown): " -a words
      echo
      if [ "''${#words[@]}" != 12 ]; then
        echo "got ''${#words[@]} words, not 12" >&2
        exit 1
      fi
      printf '%s' "''${words[*],,}" | install -m 0400 -o phoenixd -g phoenixd /dev/stdin "$seed"

      # phoenixd checks the words (they contain a checksum)
      systemctl restart phoenixd
      for _ in $(seq 60); do
        # exits 0 even when it can't connect
        info=$(phoenix-cli getinfo 2>&1) || true
        if [[ $info == *nodeId* ]]; then
          echo "$info"
          echo "Running. The nodeId must be the one Phoenix showed on the phone."
          exit 0
        fi
        sleep 1
        # wrong words: it exits at once
        systemctl is-active -q phoenixd || break
      done
      systemctl stop phoenixd
      rm "$seed"
      echo "phoenixd did not come up, removed the seed again; see journalctl -u phoenixd" >&2
      exit 1
    '';
  };
in
{
  lass.ports."9740" = "phoenixd";

  users.users.phoenixd = {
    isSystemUser = true;
    group = "phoenixd";
  };
  users.groups.phoenixd = { };

  # exists before the first start, for the seed and the backup
  systemd.tmpfiles.rules = [ "d ${dataDir} 0700 phoenixd phoenixd -" ];

  systemd.services.phoenixd = {
    description = "Phoenix Lightning node";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    # without a seed phoenixd would make a new wallet
    unitConfig.ConditionPathExists = "${dataDir}/seed.dat";
    environment.PHOENIX_DATADIR = dataDir;
    serviceConfig = {
      # The fee settings of the phone app: when the channel can't take a
      # payment, enlarge it by just that amount (1% + mining fee, at most 30%
      # of the payment). The default buys room for 2M sat each time, ~20k sat.
      ExecStart = "${pkgs.phoenixd}/bin/phoenixd --http-bind-port ${toString port} --auto-liquidity off --max-mining-fee 5000";
      User = "phoenixd";
      Group = "phoenixd";
      UMask = "0077";
      Restart = "always";
      RestartSec = 10;
      MemoryMax = "1G";
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ dataDir ];
    };
  };

  environment.systemPackages = [
    phoenix-cli
    import-seed
  ];

  # the seed (enough to recover the funds) and the payment database
  lass.backup.state.phoenixd = {
    folders = [ dataDir ];
    exclude = [
      "${dataDir}/*.db*"
      "${dataDir}/*.log"
    ];
    preBackup = ''
      for db in ${dataDir}/phoenix.mainnet.*.db; do
        [ -e "$db" ] || continue # no seed yet
        ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" "$db" ".backup /var/backup/phoenixd.sqlite3"
      done
    '';
    # WAL-mode SQLite readers need to write the -shm file
    readWritePaths = [ dataDir ];
  };
}
