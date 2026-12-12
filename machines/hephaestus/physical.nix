{
  imports = [ ./config.nix ];

  # Mac mini M1, 16 GB RAM, 228 GiB disk
  nixpkgs.hostPlatform = "aarch64-darwin";
}
