{
  imports = [
    ./knot.nix
    ./pds.nix
    # CI for new PR rounds right after their push
    ./ci-trigger.nix
    # read-only mirror of git.lassul.us's master
    ./knot-mirror.nix
  ];
}
