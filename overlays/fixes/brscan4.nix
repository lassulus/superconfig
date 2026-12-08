# nixpkgs' sane module requires passthru.saneBackendNames since
# NixOS/nixpkgs#582714, brscan4 lacks it (configs/br.nix)
_final: prev: {
  brscan4 =
    assert prev.lib.assertMsg (
      !prev.brscan4 ? saneBackendNames
    ) "nixpkgs brscan4 sets saneBackendNames now, drop overlays/fixes/brscan4.nix";
    prev.brscan4.overrideAttrs (old: {
      passthru = (old.passthru or { }) // {
        saneBackendNames = [ "brother4" ];
      };
    });
}
