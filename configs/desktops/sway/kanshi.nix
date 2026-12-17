{
  pkgs,
  lib,
  ...
}:
let
  # Saves the current layout (arranged e.g. with wdisplays) as a kanshi
  # profile in ~/.config/kanshi/config; the noctalia bar has a button for it.
  kanshi-save-layout = pkgs.writeShellApplication {
    name = "kanshi-save-layout";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnused
      pkgs.jq
      pkgs.libnotify
      pkgs.sway
      pkgs.systemd
    ];
    text = builtins.readFile ./kanshi-save-layout.sh;
  };
in
{
  # kanshi applies the saved profile matching the connected screens, at login
  # and on every plug. A user service, so it is restarted when it dies (it
  # used to be exec'd from the sway config and was simply gone after that).
  systemd.user.services.kanshi = {
    description = "kanshi output profiles";
    partOf = [ "sway-session.target" ];
    wantedBy = [ "sway-session.target" ];
    after = [ "sway-session.target" ];
    # kanshi exits at once without a config; the save button starts it.
    unitConfig.ConditionPathExists = "%h/.config/kanshi/config";
    serviceConfig = {
      ExecStart = lib.getExe pkgs.kanshi;
      Restart = "always";
      RestartSec = 2;
    };
  };

  environment.systemPackages = [ kanshi-save-layout ];

  lass.noctalia.settings = {
    widget.save-layout = {
      type = "custom_button";
      glyph = "device-desktop";
      tooltip = "Save screen layout";
      actions.left = "exec ${lib.getExe kanshi-save-layout}";
    };
    bar.default.end = [ "save-layout" ];
  };
}
