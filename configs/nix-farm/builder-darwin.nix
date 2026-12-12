{
  config,
  lib,
  self,
  ...
}:
# A builder of the build farm (builder.nix) on nix-darwin: upstream's
# darwin module (launchd) instead of its NixOS one, which node.nix imports.
# With nix.linux-builder it also offers the VM's systems: the daemon submits
# builds to the local nix-daemon, whose build hook hands them to the VM.
{
  imports = [
    ./builder.nix
    self.inputs.nix-grpc-store.darwinModules.default
  ];
  disabledModules = [ self.inputs.nix-grpc-store.nixosModules.server ];

  services.nix-grpc-daemon.extraSystems = lib.mkIf config.nix.linux-builder.enable config.nix.linux-builder.systems;
}
