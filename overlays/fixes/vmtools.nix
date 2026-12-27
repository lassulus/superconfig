# vmTools' initrd copies a fixed list of libraries next to kmod, which now
# links libz too: insmod doesn't start in the VM ("libz.so.1: cannot open
# shared object file"), no module loads, mounting the store fails and init
# exits (kernel panic). That breaks every disk image from make-disk-image,
# here the initrd-unlock test and barnacle's rosetta-builder.
# Fixed in nixpkgs 252b151d (master, not yet in nixos-unstable) by building the
# initrd with makeInitrdNG, a rewrite that can't be applied from an overlay.
# Until then vmTools gets a kmod without zlib: it only loads nixpkgs' own .ko.xz.
_final: prev: {
  vmTools =
    assert prev.lib.assertMsg (
      prev.vmTools ? initrdUtils
    ) "nixpkgs' vmTools builds its initrd with makeInitrdNG; drop overlays/fixes/vmtools.nix";
    prev.vmTools.override {
      kmod = prev.kmod.overrideAttrs (old: {
        buildInputs = prev.lib.remove prev.zlib old.buildInputs;
        mesonFlags = old.mesonFlags ++ [ (prev.lib.mesonEnable "zlib" false) ];
      });
    };
}
