{
  lib,
  pkgs,
  ...
}:
# "back": a published, forward-only call-home relay.
#
# An external host runs `curl -fsSL https://lassul.us/back.sh | sh` (see
# back.sh.in). That starts a throwaway sshd in tmpfs and opens a reverse SSH
# tunnel to the `back` user here, so we can reach the host behind NAT until it
# reboots. The tunnel's remote port binds to this box's loopback only
# (GatewayPorts stays at its default `no`), so nothing is exposed publicly -
# you reach a host by sshing into neoprism first.
#
# The relay key is PUBLIC on purpose (it ships inside back.sh): `restrict`
# plus the forced command below mean it can do nothing but hold a loopback
# port-forward and append a line to the registry. Worst case is someone
# opening junk tunnels (loopback-only), so treat `back list` entries as
# untrusted labels and trust the host key you get, not the claimed name.
let
  relayHost = "neoprism.lassul.us";
  relayPort = 45621; # public ssh (configs/ssh-redirect.nix); 22 is VPN-only
  relayUser = "back";
  relayPubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIyanBBkvbeeZCXvblcFhOcp9ewFWCKQ0vJsXurUGYnq back@lassul.us";
  relayKeyB64 = lib.strings.trim (builtins.readFile ./backkey.b64);
  registry = "/run/back/registry";

  # Forced command for the `back` user: register the tunnel, hold it open,
  # deregister on disconnect. SSH_ORIGINAL_COMMAND carries "host user port".
  register = pkgs.writeShellScript "back-register" ''
    set -eu
    reg=${registry}
    # shellcheck disable=SC2086
    set -- ''${SSH_ORIGINAL_COMMAND:-}
    host=''${1:-unknown}; user=''${2:-unknown}; port=''${3:-0}
    if [ $# -gt 3 ]; then shift 3; comment="$*"; else comment=""; fi
    ip=''${SSH_CONNECTION%% *}
    printf '%s	%s	%s	%s	%s	%s	%s\n' "$port" "$host" "$user" "$ip" "$(${pkgs.coreutils}/bin/date -u +%FT%TZ)" "$$" "$comment" >> "$reg"
    dereg() { ${pkgs.gawk}/bin/awk -F'	' -v p=$$ '$6!=p' "$reg" > "$reg.$$" 2>/dev/null && mv "$reg.$$" "$reg" || true; }
    trap dereg EXIT INT TERM HUP
    while :; do sleep 3600; done
  '';

  # `back` (root): list live tunnels, pruning dead ones; `back ssh HOST` jumps in.
  backCmd = pkgs.writeShellApplication {
    name = "back";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.openssh
    ];
    text = ''
      reg=${registry}
      [ -f "$reg" ] || { echo "no tunnels"; exit 0; }
      # prune entries whose forced-command process is gone
      tmp="$reg.$$"; : > "$tmp"
      tab="$(printf '\t')"
      while IFS="$tab" read -r port host user ip ts pid comment; do
        if [ -n "''${pid:-}" ] && kill -0 "$pid" 2>/dev/null; then
          printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$port" "$host" "$user" "$ip" "$ts" "$pid" "$comment" >> "$tmp"
        fi
      done < "$reg"
      mv "$tmp" "$reg"

      if [ "''${1:-}" = "ssh" ]; then
        name=''${2:-}
        [ -n "$name" ] || { echo "usage: back ssh <host> [ssh args...]" >&2; exit 1; }
        port=$(grep -F "$(printf '\t%s\t' "$name")" "$reg" | head -1 | cut -f1)
        [ -n "$port" ] || { echo "no tunnel for '$name'" >&2; exit 1; }
        shift 2
        exec ssh -p "$port" -o StrictHostKeyChecking=accept-new "$@" root@127.0.0.1
      fi

      printf 'PORT\tHOST\tLOGIN\tFROM\tSINCE(UTC)\tFOR\n'
      cut -f1-5,7 "$reg"
    '';
  };

  backScript = pkgs.runCommand "back.sh" { } ''
    substitute ${./back.sh.in} $out \
      --replace-fail @RELAY_HOST@ ${relayHost} \
      --replace-fail @RELAY_PORT@ ${toString relayPort} \
      --replace-fail @RELAY_USER@ ${relayUser} \
      --replace-fail @KEYS_URL@ https://lassul.us/ssh.pub \
      --replace-fail @RELAY_KEY_B64@ ${relayKeyB64}
  '';
in
{
  users.groups.${relayUser} = { };
  users.users.${relayUser} = {
    isSystemUser = true;
    group = relayUser;
    home = "/var/lib/back";
    createHome = true;
    useDefaultShell = true; # forced command runs via the login shell
    openssh.authorizedKeys.keys = [
      ''restrict,port-forwarding,command="${register}" ${relayPubKey}''
    ];
  };

  # Registry lives in tmpfs: tunnels die on the client's reboot anyway, and a
  # relay reboot invalidates every entry too.
  systemd.tmpfiles.rules = [
    "d /run/back 0755 ${relayUser} ${relayUser} -"
  ];

  # Reap dead tunnels promptly so `back list` and bound loopback ports stay
  # accurate (mkDefault: a global value set elsewhere wins).
  services.openssh.settings.ClientAliveInterval = lib.mkDefault 30;
  services.openssh.settings.ClientAliveCountMax = lib.mkDefault 3;

  environment.systemPackages = [ backCmd ];

  services.nginx.virtualHosts."lassul.us".locations."= /back.sh".extraConfig = ''
    alias ${backScript};
    default_type text/x-shellscript;
  '';
}
