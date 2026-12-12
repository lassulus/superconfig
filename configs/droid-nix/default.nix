# droid-nix configuration shared by every droid-nix device
# (droidNixConfigurations in flake.nix: massulus, snowball, thorulus).
{
  imports = [
    ./nix.nix
    ./packages.nix
    ./ssh.nix
    ./themes.nix
    ./time.nix
  ];
}
