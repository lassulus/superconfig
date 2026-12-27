{
  config,
  lib,
  self,
  ...
}:
# Remote desktop for dbalan: macOS Screen Sharing (VNC, port 5900) with a
# macOS account of his own. He logs in as dbalan with the generated password
# (`pass show clan-vars/per-machine/hephaestus/dbalan-password/password`),
# which gives him a session of his own next to lassulus'. ssh with his kartei
# key works too, e.g. for tunnelling 5900.
let
  password = config.secrets.store.dbalan-password.files.password.path;
in
{
  users.knownUsers = [ "dbalan" ];
  users.users.dbalan = {
    # lassulus is 501
    uid = 502;
    description = "dbalan";
    home = "/Users/dbalan";
    createHome = true;
    shell = "/bin/zsh";
    # shown in the login window, Screen Sharing logs in as him
    isHidden = false;
    # kartei keeps several keys per user in one string
    openssh.authorizedKeys.keys = lib.splitString "\n" (
      lib.removeSuffix "\n" self.inputs.kartei.users.dbalan.pubkey
    );
  };

  # an activation file on nix-darwin (modules/secrets/pass.nix)
  secrets.store.dbalan-password = {
    files.password = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "dbalan-password";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -base64 18 | tr -d '\n' > "$out/password"
          '';
        }
      );
  };

  # After the users activation created the account. The password is set only
  # when it differs: dscl -passwd does not update the login keychain.
  system.activationScripts.postActivation.text = ''
    echo "setting up remote desktop for dbalan..." >&2
    if ! dscl . -authonly dbalan "$(cat ${password})" > /dev/null 2>&1; then
      dscl . -passwd /Users/dbalan "$(cat ${password})"
    fi
    # the Screen Sharing ACL, otherwise only admins may log in
    if ! dseditgroup -o checkmember -m dbalan com.apple.access_screensharing > /dev/null; then
      dseditgroup -o edit -a dbalan -t user com.apple.access_screensharing
    fi
    launchctl enable system/com.apple.screensharing
    if ! launchctl print system/com.apple.screensharing > /dev/null 2>&1; then
      launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist
    fi
  '';
}
