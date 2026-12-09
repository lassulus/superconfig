# age 1.4 encrypts to age1tag1 recipients (pass's TPM keys) with p256tagv2
# stanzas, which age-plugin-tpm 1.0.1 can't read, so nixpkgs marks it broken
# (Foxboron/age-plugin-tpm#51). The patch is the open upstream fix
# (Foxboron/age-plugin-tpm#52, e0a4714c): it reads p256tagv2 next to p256tag
# with the same keys and builds against age 1.4. Drop once a release has it.
_final: prev: {
  age-plugin-tpm =
    assert prev.lib.assertMsg (prev.age-plugin-tpm.version == "1.0.1")
      "nixpkgs age-plugin-tpm is now ${prev.age-plugin-tpm.version}, check p256tagv2 and drop overlays/fixes/age-plugin-tpm.nix";
    prev.age-plugin-tpm.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ./age-plugin-tpm-p256tagv2.patch ];
      vendorHash = "sha256-3mowMNt8brgxyxagoDRZpO2CFlyG2FbyPhTXnWBbWmU=";
      meta = old.meta // {
        broken = false;
      };
    });
}
