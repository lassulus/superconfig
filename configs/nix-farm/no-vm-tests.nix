{ lib, ... }:
# A builder of the build farm (builder.nix) that takes no NixOS VM tests.
# A builder offers the scheduler what nix.settings.system-features lists,
# on NixOS by default nixos-test, benchmark, big-parallel and kvm, so it is
# sent VM tests (requiredSystemFeatures kvm, nixos-test), e.g. CI's checks.
# Without kvm and nixos-test the scheduler sends them to the other builders;
# this machine's own VM tests go to the farm too (client.nix).
{
  nix.settings.system-features = lib.mkForce [
    "benchmark"
    "big-parallel"
  ];
}
