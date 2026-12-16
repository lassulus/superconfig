{
  imports = [
    ./knot.nix
    ./pds.nix
    # CI for new PR rounds right after their push
    ./ci-trigger.nix
  ];
}
