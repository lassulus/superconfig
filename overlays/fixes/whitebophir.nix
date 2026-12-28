# whitebophir (paint.lassul.us) 1.19.1 crashes at startup on Node.js 26, the
# nixos-unstable default: its buffer-equal-constant-time dependency uses
# SlowBuffer, which Node.js 25 removed. Runs it on Node.js 24.
# nixpkgs#575352 (open) updates it to 2.x.
_final: prev: {
  whitebophir =
    assert prev.lib.assertMsg (prev.whitebophir.version == "1.19.1")
      "nixpkgs has whitebophir ${prev.whitebophir.version}; check that it runs on the default nodejs and drop overlays/fixes/whitebophir.nix";
    prev.whitebophir.override { nodejs = prev.nodejs_24; };
}
