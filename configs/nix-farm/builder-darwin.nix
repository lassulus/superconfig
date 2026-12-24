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

  # the NixOS builders compute these from the disk size (configs/nix.nix)
  nix.settings.min-free = 20 * 1024 * 1024 * 1024;
  nix.settings.max-free = 50 * 1024 * 1024 * 1024;

  services.nix-grpc-daemon = lib.mkIf config.nix.linux-builder.enable {
    extraSystems = config.nix.linux-builder.systems;
    # the VM is reached through nix-daemon's build hook, which the daemon
    # disables by default
    buildHook = true;
  };
}
