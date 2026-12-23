{
  config,
  options,
  lib,
  pkgs,
  ...
}:
# A NixOS builder (builder.nix, tribuchet-worker.nix) that takes no farm
# builds while Sunshine streams (configs/sunray.nix): idle priority does not
# protect a game from builds next to it (shared caches, memory bandwidth, SMT
# siblings). Sunshine's global_prep_cmd starts nix-farm-pause.service, as the
# Sunshine user (polkit allows it that unit only), for every session, and
# stops it when the session's app quits or Sunshine exits. With the Desktop
# app a client that disconnects without quitting it keeps the session.
#
# The pause kills what builds (a stop drains for up to an hour), the farm
# hands those builds to other builders. While /run/nix-farm-paused exists the
# builders' starts are skipped: their Restart= after the kill, the
# multi-user.target a deploy starts, flakelet's start of a new tribuchet.
# ExecCondition, not ConditionPathExists: systemd skips Condition*= checks
# on an automatic restart.
let
  cfg = config.lass.nix-farm.pauseWhileStreaming;
  flag = "/run/nix-farm-paused";
  # exit 1 skips the start, Restart= leaves a skipped unit alone
  condition = "${pkgs.coreutils}/bin/test ! -e ${flag}";
  systemctl = "${config.systemd.package}/bin/systemctl";
  tribuchet = lib.hasAttrByPath [ "services" "flakelets" "services" "tribuchet-worker" ] config;
  # what takes farm builds; tribuchet's agents (socket-activated by the
  # worker) run its builds
  builders = [ "nix-grpc-daemon.service" ] ++ lib.optional tribuchet "tribuchet-worker.service";
  running = builders ++ lib.optional tribuchet "tribuchet-worker-agent@*.service";
in
{
  options.lass.nix-farm.pauseWhileStreaming = lib.mkEnableOption "pausing the farm builders while Sunshine streams";

  config = lib.optionalAttrs (options ? systemd.tmpfiles) (
    lib.mkIf cfg {
      systemd.services.nix-farm-pause = {
        description = "Farm builders paused while Sunshine streams";
        # a deploy during a session leaves the pause in place
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # `-`: a unit with nothing running has nothing to kill; at shutdown
          # the builders cannot start
          ExecStart = [
            "${pkgs.coreutils}/bin/touch ${flag}"
            "-${systemctl} kill --signal=SIGKILL ${lib.escapeShellArgs running}"
          ];
          ExecStop = [
            "${pkgs.coreutils}/bin/rm -f ${flag}"
            "-${systemctl} start --no-block ${lib.escapeShellArgs builders}"
          ];
        };
      };

      systemd.services.nix-grpc-daemon.serviceConfig.ExecCondition = condition;
      # an update during the pause fails its health check (the new worker's
      # start is skipped), rolls back and is held; the next timer run updates
      systemd.services.flakelet-tribuchet-worker = lib.mkIf tribuchet {
        serviceConfig.ExecCondition = condition;
      };
      systemd.services.flakelet-tribuchet-worker-auto = lib.mkIf tribuchet {
        serviceConfig.ExecCondition = condition;
      };
      # flakelet links tribuchet's units into /run/systemd/system
      systemd.packages = lib.optional tribuchet (
        pkgs.writeTextDir "etc/systemd/system/tribuchet-worker.service.d/nix-farm-pause.conf" ''
          [Service]
          ExecCondition=${condition}
        ''
      );

      security.polkit.enable = true;
      security.polkit.extraConfig = ''
        polkit.addRule(function (action, subject) {
          if (
            action.id == "org.freedesktop.systemd1.manage-units" &&
            action.lookup("unit") == "nix-farm-pause.service" &&
            (action.lookup("verb") == "start" || action.lookup("verb") == "stop") &&
            subject.user == "${config.lass.sunshine.user}"
          )
            return polkit.Result.YES;
        });
      '';

      # every session, whatever the app; Sunshine runs the commands itself,
      # without a shell
      services.sunshine.settings.global_prep_cmd = builtins.toJSON [
        {
          do = "${systemctl} start nix-farm-pause.service";
          undo = "${systemctl} stop nix-farm-pause.service";
        }
      ];
    }
  );
}
