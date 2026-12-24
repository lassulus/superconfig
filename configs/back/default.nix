{
  self,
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
  relayUser = "back";
  # Public half of the forward-only relay key; the private half is baked into
  # the client script (tools/back). Same keypair.
  relayPubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIyanBBkvbeeZCXvblcFhOcp9ewFWCKQ0vJsXurUGYnq back@lassul.us";
  registry = "/run/back/registry";
  backPkgs = self.packages.${pkgs.stdenv.hostPlatform.system};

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
    trap dereg EXIT
    trap 'exit 0' INT TERM HUP
    # sshd sends no signal when the client goes away, so watch our sshd process
    while kill -0 "$PPID" 2>/dev/null; do sleep 10; done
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

  environment.systemPackages = [ backPkgs.back ];

  services.nginx.virtualHosts."lassul.us".locations."= /back.sh".extraConfig = ''
    alias ${backPkgs.back-home.script};
    default_type text/x-shellscript;
  '';
}
