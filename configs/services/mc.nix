# Airships and Axploration Minecraft server for mc.lassul.us, from
# github:lassulus/mc.lassul.us. Online mode, no whitelist; that flake's
# `client` package is a PrismLauncher instance with the same mods.
{ self, ... }:
let
  stateDir = "/var/lib/airships-and-axploration";
in
{
  imports = [ self.inputs.mc-lassul-us.nixosModules.default ];

  # the module's openFirewall opens this fixed port
  lass.ports."25565" = "airships-and-axploration";

  services.airships-and-axploration = {
    enable = true;
    eula = true;
    openFirewall = true;
  };

  lass.backup.state.airships-and-axploration = {
    folders = [ stateDir ];
    exclude = [
      "${stateDir}/logs"
      "${stateDir}/crash-reports"
    ];
  };
}
