{ lib, pkgs, ... }:
{
  # nixpkgs' sane module requires passthru.saneBackendNames since NixOS/nixpkgs#582714, brscan4 lacks it
  nixpkgs.overlays = [
    (_final: prev: {
      brscan4 =
        assert lib.assertMsg (
          !prev.brscan4 ? saneBackendNames
        ) "nixpkgs brscan4 sets saneBackendNames now, drop the overlay in configs/br.nix";
        prev.brscan4.overrideAttrs (old: {
          passthru = (old.passthru or { }) // {
            saneBackendNames = [ "brother4" ];
          };
        });
    })
  ];

  hardware.sane = {
    enable = true;
    brscan4 = {
      enable = true;
      netDevices = {
        bra = {
          model = "MFCL2700DN";
          ip = "10.42.0.4";
        };
      };
    };
  };

  services.saned.enable = true;
  # fixed in nixpkgs' saned socket
  lass.ports."6566" = "saned";

  # usage: scanimage -d "$(find-scanner bra)" --batch --format=tiff --resolution 150  -x 211 -y 298
  environment.systemPackages = [
    (pkgs.writers.writeDashBin "find-scanner" ''
      set -efu
      name=$1
      ${pkgs.sane-backends}/bin/scanimage -f '%m %d
      ' \
      | ${pkgs.gawk}/bin/awk -v dev="*$name" '$1 == dev { print $2; exit }' \
      | ${pkgs.gnugrep}/bin/grep .
    '')
  ];

}
