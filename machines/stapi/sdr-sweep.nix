# Every 3 hours, while no client is connected to rtl-spyserver, stop it,
# sweep 24-1766 MHz with rtl_power and compare it with the sweeps before
# (sdr-sweep-check.py), then start it again. CSVs and check results of the
# last 14 days are served on retiolum, latest.json is the newest result.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  systemctl = "${config.systemd.package}/bin/systemctl";
  stateDir = "/var/lib/sdr-sweep";

  check = pkgs.writers.writePython3Bin "sdr-sweep-check" {
    libraries = [ pkgs.python3Packages.numpy ];
    flakeIgnore = [ "E501" ];
  } ./sdr-sweep-check.py;

  # exits 1 (skips the sweep) while rtl-spyserver has clients or is not running
  idle = pkgs.writeShellApplication {
    name = "sdr-sweep-idle";
    runtimeInputs = [ pkgs.iproute2 ];
    text = ''
      ${systemctl} is-active --quiet rtl-spyserver.service
      [ -z "$(ss -Htn state established '( sport = :${toString config.lass.servicePorts.rtl-spyserver} )')" ]
    '';
  };

  # 2.8 MHz hops with 87.4 kHz bins; -c 40% drops the hop edges, where the
  # filter rolls off (with 10% every hop still showed as a 6 dB arch). Two
  # halves, because rtl_power overflows an int when the range / (1 - crop)
  # exceeds 2^31 Hz; 1 minute of 10 s intervals each gives 6 rows
  sweep = pkgs.writeShellApplication {
    name = "sdr-sweep";
    runtimeInputs = [
      pkgs.rtl-sdr-blog
      pkgs.coreutils
      pkgs.findutils
      check
    ];
    text = ''
      ts=$(date -u +%Y%m%dT%H%M%SZ)
      for range in 24M:895M 895M:1766M; do
        rtl_power -f "$range:100k" -c 40% -i 10 -e 1m - >> "$ts.csv"
      done
      sdr-sweep-check "$ts.csv"
      ln -sfn "$ts.json" latest.json.tmp
      mv -T latest.json.tmp latest.json
      find . -maxdepth 1 \( -name '*Z.csv' -o -name '*Z.npy' -o -name '*Z.json' \) -mtime +13 -delete
    '';
  };

  # starts rtl-spyserver again after every sweep, also a failed or timed out
  # one, but not after a skip, so a stopped rtl-spyserver stays stopped
  restart = pkgs.writeShellScript "sdr-sweep-restart" ''
    [ "$SERVICE_RESULT" = exec-condition ] || ${systemctl} start rtl-spyserver.service
  '';
in
{
  lass.ports."8074" = "sdr-sweep";
  networking.firewall.interfaces.retiolum.allowedTCPPorts = [ config.lass.servicePorts.sdr-sweep ];

  systemd.timers.sdr-sweep = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "00/3:00";
      Persistent = false;
    };
  };

  # both units share the dynamic user sdr-sweep and its state directory
  systemd.services.sdr-sweep.serviceConfig = {
    Type = "oneshot";
    DynamicUser = true;
    User = "sdr-sweep";
    StateDirectory = "sdr-sweep";
    WorkingDirectory = stateDir;
    SupplementaryGroups = [ "plugdev" ];
    ExecCondition = lib.getExe idle;
    ExecStartPre = "+${systemctl} stop rtl-spyserver.service";
    ExecStart = lib.getExe sweep;
    ExecStopPost = "+${restart}";
    TimeoutStartSec = "10min";
  };

  systemd.services.sdr-sweep-http = {
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${lib.getExe pkgs.darkhttpd} ${stateDir} --port ${toString config.lass.servicePorts.sdr-sweep} --ipv6 --no-server-id";
      DynamicUser = true;
      User = "sdr-sweep";
      StateDirectory = "sdr-sweep";
      Restart = "on-failure";
    };
  };
}
