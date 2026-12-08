# Security fixes for nixpkgs packages, one overlay per CVE (AGENTS.md).
# Every other .nix file in this directory is an overlay; this composes them,
# in file name order.
let
  files = builtins.filter (name: name != "default.nix" && builtins.match ".*\\.nix" name != null) (
    builtins.attrNames (builtins.readDir ./.)
  );
in
final: prev: prev.lib.composeManyExtensions (map (name: import (./. + "/${name}")) files) final prev
