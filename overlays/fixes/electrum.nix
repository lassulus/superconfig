# electrum (daedalus): two of its Python dependencies don't build with the
# pytest 9.2 and flit-core 4 of nixos-unstable, on Hydra neither.
# - aiorpcx: pytest-asyncio 0.26 uses a private pytest attribute that is gone
#   in 9.2. Tests run with pytest 9.1, as in nixpkgs#608067 (open).
# - construct-classes: wants flit-core < 4. Gets nixpkgs' flit-core_3, what
#   its maintainer asks for in nixpkgs#607741 (open).
# Only electrum's Python gets them; nothing else here uses the two.
_final: prev:
let
  inherit (prev) lib;
  tripwire =
    name: arg:
    lib.assertMsg (prev.python3Packages.${name}.override.__functionArgs ? ${arg})
      "nixpkgs' ${name} no longer takes ${arg}, so it is probably fixed; drop its part of overlays/fixes/electrum.nix";
in
{
  electrum =
    assert tripwire "aiorpcx" "pytestCheckHook";
    assert tripwire "construct-classes" "flit-core";
    prev.electrum.override {
      python3 = prev.python3.override {
        packageOverrides = pyfinal: pyprev: {
          aiorpcx = pyprev.aiorpcx.override { pytestCheckHook = pyfinal.pytest9_1CheckHook; };
          construct-classes = pyprev.construct-classes.override { flit-core = pyfinal.flit-core_3; };
        };
      };
    };
}
