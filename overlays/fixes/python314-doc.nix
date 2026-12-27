# python3.doc (the HTML docs) doesn't build since CPython 3.14.11: its
# Doc/conf.py names the search scorer relative to Doc/, sphinx-build runs one
# directory up (nixpkgs#607229). Every machine with python3 in
# systemPackages and documentation.doc.enable (the default) wants it, as
# buildEnv takes the `doc` attribute of a package for an output: here the VM
# tests flax-zip and stalwart.
# Fix: nixpkgs 12ac6567 (master, not yet in nixos-unstable). Only passthru
# changes, Python itself and its packages keep their hashes.
_final: prev: {
  python314 =
    assert prev.lib.assertMsg (!(prev.python314.doc ? preBuildSphinx))
      "nixpkgs' python314.doc has the search_scorer.js workaround; drop overlays/fixes/python314-doc.nix";
    prev.python314.overrideAttrs (old: {
      passthru = old.passthru // {
        doc = old.passthru.doc.overrideAttrs { preBuildSphinx = "ln -s Doc/tools tools"; };
      };
    });
}
