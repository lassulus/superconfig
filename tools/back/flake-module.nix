{ ... }:
{
  perSystem =
    { pkgs, lib, ... }:
    let
      # Where the relay terminates. Must match the `back` user set up on that
      # machine in configs/back (same keypair: the public half is authorized
      # there, the private half is baked into the client script below).
      relayHost = "neoprism.lassul.us";
      relayPort = 45621; # public ssh (configs/ssh-redirect.nix); 22 is VPN-only
      relayUser = "back";
      keysUrl = "https://lassul.us/ssh.pub";
      relayKeyB64 = lib.strings.trim (builtins.readFile ./backkey.b64);

      # The portable, dependency-light POSIX call-home script. Served verbatim
      # at lassul.us/back.sh (configs/back) for `curl ... | sh`, and wrapped
      # below for `nix run`. It locates ssh/sshd/curl on the host itself.
      clientScript = pkgs.runCommand "back.sh" { } ''
        substitute ${./back.sh.in} $out \
          --replace-fail @RELAY_HOST@ ${relayHost} \
          --replace-fail @RELAY_PORT@ ${toString relayPort} \
          --replace-fail @RELAY_USER@ ${relayUser} \
          --replace-fail @KEYS_URL@ ${keysUrl} \
          --replace-fail @RELAY_KEY_B64@ ${relayKeyB64}
      '';
    in
    {
      # `back`: list the reverse-tunnel call-homes registered on the relay
      # (see configs/back) and ssh into one. Reads the registry at
      # $BACK_REGISTRY (default /run/back/registry); prunes entries whose
      # forced-command process is gone. Runs on the relay (needs the registry).
      packages.back =
        (pkgs.writeShellApplication {
          name = "back";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.gnugrep
            pkgs.netcat
            pkgs.openssh
          ];
          text = ''
            reg="''${BACK_REGISTRY:-/run/back/registry}"
            [ -f "$reg" ] || { echo "no tunnels" >&2; exit 0; }

            # newest tunnel of a host
            port_of() { grep -F "$(printf '\t%s\t' "$1")" "$reg" | tail -1 | cut -f1; }

            # an ssh ProxyCommand; other users run it, so it only reads the registry
            if [ "''${1:-}" = "connect" ]; then
              port="$(port_of "''${2:-}" || true)"
              [ -n "$port" ] || { echo "no tunnel for ''${2:-that host}" >&2; exit 1; }
              exec nc 127.0.0.1 "$port"
            fi

            # drop entries whose forced-command process is gone
            tmp="$reg.$$"; : > "$tmp"
            tab="$(printf '\t')"
            while IFS="$tab" read -r port host user ip ts pid comment; do
              if [ -n "''${pid:-}" ] && kill -0 "$pid" 2>/dev/null; then
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$port" "$host" "$user" "$ip" "$ts" "$pid" "$comment" >> "$tmp"
              fi
            done < "$reg"
            # keep the file itself: it belongs to the relay user, a root-owned
            # replacement would lock out every later call-home
            cat "$tmp" > "$reg"
            rm "$tmp"

            if [ "''${1:-}" = "ssh" ]; then
              name="''${2:-}"
              [ -n "$name" ] || { echo "usage: back ssh <host> [ssh args...]" >&2; exit 1; }
              port="$(port_of "$name" || true)"
              [ -n "$port" ] || { echo "no tunnel for '$name'" >&2; exit 1; }
              shift 2
              exec ssh -p "$port" -o StrictHostKeyChecking=accept-new "$@" root@127.0.0.1
            fi

            printf 'PORT\tHOST\tLOGIN\tFROM\tSINCE(UTC)\tFOR\n'
            cut -f1-5,7 "$reg"
          '';
        }).overrideAttrs
          { passthru.usage = builtins.readFile ./usage.kdl; };

      # `back-home`: run the call-home on a host that has nix:
      #   nix run git+https://git.lassul.us/lass/superconfig#back-home -- <note>
      # Same script as the curl path, with its deps provided. passthru.script
      # is the raw file configs/back serves at lassul.us/back.sh.
      packages.back-home =
        (pkgs.writeShellApplication {
          name = "back-home";
          runtimeInputs = [
            pkgs.openssh
            pkgs.curl
            pkgs.coreutils
          ];
          text = ''exec ${clientScript} "$@"'';
        }).overrideAttrs
          { passthru.script = clientScript; };
    };
}
