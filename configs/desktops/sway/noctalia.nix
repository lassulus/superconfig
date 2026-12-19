{
  pkgs,
  lib,
  config,
  self,
  ...
}:
let
  cfg = config.lass.noctalia;
  noctalia = cfg.package;
in
{
  options.lass.noctalia = {
    settings = lib.mkOption {
      type = (pkgs.formats.toml { }).type;
      default = { };
      example = lib.literalExpression "{ lockscreen.enabled = false; }";
      description = ''
        Per-machine noctalia config, merged over the settings of
        tools/noctalia.
      '';
    };
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default =
        (self.packages.${pkgs.stdenv.hostPlatform.system}.noctalia.passthru.configuration.apply {
          inherit (cfg) settings;
        }).wrapper;
      description = "noctalia wrapped with the settings above.";
    };
  };

  config = {
    # noctalia's default end lane; a configured lane replaces the default as a
    # whole, so it is set here and other modules append to it.
    lass.noctalia.settings.bar.default.end = [
      "media"
      "tray"
      "notifications"
      "clipboard"
      "network"
      "bluetooth"
      "volume"
      "brightness"
      "battery"
      "control-center"
      "session"
    ];

    systemd.user.services.noctalia = {
      description = "Noctalia Shell - Wayland desktop shell";
      documentation = [ "https://docs.noctalia.dev/v5/" ];
      partOf = [ "sway-session.target" ];
      wantedBy = [ "sway-session.target" ];
      after = [ "sway-session.target" ];
      path = [
        pkgs.bash
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.gawk
        pkgs.procps
        pkgs.util-linux
        pkgs.sway
        pkgs.brightnessctl
        pkgs.pulseaudio
        pkgs.networkmanager
        pkgs.wl-clipboard
        # the launcher starts installed apps by name
        "/run/wrappers"
        "/etc/profiles/per-user/%u"
        "/run/current-system/sw"
      ];
      # noctalia holds the ext-session-lock. Restarting it on switch while the
      # screen is locked leaves sway's abandoned-lock red screen; the new
      # version is picked up on the next login.
      restartIfChanged = false;
      serviceConfig = {
        ExecStart = "${noctalia}/bin/noctalia";
        Restart = "on-failure";
      };
    };

    environment.systemPackages = [
      noctalia
      # ryzenadj and power-profile for power profile control
      pkgs.ryzenadj
      self.packages.${pkgs.stdenv.hostPlatform.system}.power-profile
    ];

    # Idle inhibit service - toggled by bar button
    systemd.user.services.sway-idle-inhibit = {
      description = "Inhibit idle/sleep";
      serviceConfig = {
        Type = "simple";
        ExecStart = "${pkgs.systemd}/bin/systemd-inhibit --what=idle:sleep --who=noctalia --why='User requested' --mode=block sleep infinity";
      };
    };

    # Allow user to run ryzenadj without password (for power profile switching)
    security.sudo.extraRules = [
      {
        users = [ config.users.users.mainUser.name ];
        commands = [
          {
            command = "/run/current-system/sw/bin/ryzenadj";
            options = [ "NOPASSWD" ];
          }
        ];
      }
    ];

    # Make RAPL energy counters readable for power monitoring
    services.udev.extraRules = ''
      SUBSYSTEM=="powercap", ACTION=="add", RUN+="${pkgs.coreutils}/bin/chmod a+r /sys/class/powercap/%k/energy_uj"
    '';
  };
}
