{
  pkgs,
  self,
  ...
}:

{
  users.users.mainUser.packages = with pkgs; [
    self.packages.${pkgs.stdenv.hostPlatform.system}.passmenu
    self.packages.${pkgs.stdenv.hostPlatform.system}.pass
    gnupg
    # disk passphrases from admin/<host>/luks into the initrd (configs/initrd-unlock)
    self.packages.${pkgs.stdenv.hostPlatform.system}.remote-unlock
  ];

  programs.gnupg.agent.enable = true;
  systemd.tmpfiles.rules = [
    "L+ /home/lass/.password-store - - - - sync/pwstore"
  ];

  # native messaging host of the passkey-firefox add-on (installed in our
  # firefox by tools/firefox): passkeys of this store, through pass. A user
  # tmpfiles rule, so a missing ~/.mozilla is created as lass, not root.
  systemd.user.tmpfiles.users.mainUser.rules = [
    "L+ %h/.mozilla/native-messaging-hosts/passkey_firefox.json - - - - ${
      self.packages.${pkgs.stdenv.hostPlatform.system}.passkey-firefox-host
    }/lib/mozilla/native-messaging-hosts/passkey_firefox.json"
  ];
}
