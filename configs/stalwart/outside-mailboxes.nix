# Two-way sync of mailboxes at an outside provider with folder trees in a
# Stalwart account (mbsync, every two minutes): new mail, the flags mbsync
# knows (seen, flagged, answered, draft, deleted) and expunges in both
# directions, all of the provider's folders, created on both sides (a move
# is an expunge and a new mail). Keywords (tags) stay on their side.
# Sending as them is Stalwart's (outsideMailboxes in ./server.nix).
#
# The addresses are only in their credential files: every run writes
# mbsync's config from them (and says so when it changed). A mailbox
# <local>@<domain> is the tree <domain without its TLD>/<local>/ in the
# account (e.g. <name>/<local>/INBOX for <local>@<name>.<tld>).
#
# mbsync's SyncState (the UIDs paired on both sides, per address) is in
# the state directory; without it mbsync copies everything again, and from
# an older copy than Stalwart's store it takes the difference for
# expunges, so it is backed up together with that store (./default.nix).
{
  # { account, mailboxes = { <key> = { host, imapPort, addressFile,
  # passwordFile, ... }; } }: the same as for ./server.nix
  outsideMailboxes,
  # app password of account, limited to what mbsync does over IMAP
  tokenFile,
  # the certificate Stalwart presents (the first one of the file), trusted
  # as it is: mbsync logs in on 127.0.0.1, not on the name in it
  certFile,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  unit = "outside-mailboxes";
  inherit (outsideMailboxes) mailboxes;

  sync = pkgs.writeShellApplication {
    name = unit;
    runtimeInputs = [
      pkgs.coreutils
      pkgs.diffutils
      pkgs.isync
    ];
    text = ''
      creds=$CREDENTIALS_DIRECTORY
      state=$STATE_DIRECTORY

      # KEY HOST PORT: its stores and channels
      mailbox() {
        local key=$1 host=$2 port=$3 address
        address=$(tr -d '[:space:]' < "$creds/$key-address" | tr '[:upper:]' '[:lower:]')
        if [[ ! $address =~ ^[a-z0-9._%+-]+@[a-z0-9-]+(\.[a-z0-9-]+)+$ ]]; then
          echo "$key: not a mail address" >&2
          exit 1
        fi
        local domain=''${address#*@}
        local folder=''${domain%.*}/''${address%@*}
        cat <<EOF

      IMAPAccount $key
      Host $host
      Port $port
      User $address
      PassCmd "cat $creds/$key-password"
      TLSType IMAPS

      IMAPStore $key
      Account $key

      # a channel of its own: mbsync takes an INBOX in a channel's folder
      # list for there on both sides and never creates it
      Channel $key-inbox
      Far :$key:INBOX
      Near :stalwart:$folder/INBOX
      Create Both
      Expunge Both
      Sync All
      CopyArrivalDate yes
      SyncState $state/$address/inbox/

      Channel $key
      Far :$key:
      Near :stalwart:$folder/
      Patterns * !INBOX
      Create Both
      Expunge Both
      Sync All
      CopyArrivalDate yes
      SyncState $state/$address/folders/
      EOF
      }

      {
        cat <<EOF
      IMAPAccount stalwart
      Host 127.0.0.1
      Port ${toString config.lass.servicePorts.stalwart-imaps}
      User ${outsideMailboxes.account}
      PassCmd "cat $creds/token"
      TLSType IMAPS
      CertificateFile $creds/cert
      SystemCertificates no

      IMAPStore stalwart
      Account stalwart
      EOF
      ${lib.concatStrings (
        lib.mapAttrsToList (key: box: ''
          mailbox ${key} ${box.host} ${toString box.imapPort}
        '') mailboxes
      )}
      } > "$state/mbsyncrc.new"

      if ! cmp -s "$state/mbsyncrc.new" "$state/mbsyncrc"; then
        echo "new mbsync config:"
        grep -E '^(User|Far|Near) ' "$state/mbsyncrc.new"
      fi
      mv "$state/mbsyncrc.new" "$state/mbsyncrc"
      exec mbsync --config "$state/mbsyncrc" --all
    '';
  };
in
{
  systemd.services.${unit} = {
    description = "mbsync of the outside mailboxes with Stalwart";
    after = [
      "stalwart.service"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    # mbsync refuses to start without one
    environment.HOME = "/var/lib/${unit}";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe sync;
      LoadCredential = [
        "token:${tokenFile}"
        "cert:${certFile}"
      ]
      ++ lib.concatLists (
        lib.mapAttrsToList (key: box: [
          "${key}-address:${box.addressFile}"
          "${key}-password:${box.passwordFile}"
        ]) mailboxes
      );
      DynamicUser = true;
      StateDirectory = unit;
      StateDirectoryMode = "0700";
      UMask = "0077";
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
    };
  };

  systemd.timers.${unit} = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitInactiveSec = "2min";
    };
  };
}
