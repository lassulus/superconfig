{ ... }:
{
  perSystem =
    { pkgs, ... }:
    {
      # `back`: list the reverse-tunnel call-homes registered on neoprism
      # (see configs/back) and ssh into one. Reads the registry at
      # $BACK_REGISTRY (default /run/back/registry); prunes entries whose
      # forced-command process is gone.
      packages.back =
        (pkgs.writeShellApplication {
          name = "back";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.gnugrep
            pkgs.openssh
          ];
          text = ''
            reg="''${BACK_REGISTRY:-/run/back/registry}"
            [ -f "$reg" ] || { echo "no tunnels"; exit 0; }

            # drop entries whose forced-command process is gone
            tmp="$reg.$$"; : > "$tmp"
            tab="$(printf '\t')"
            while IFS="$tab" read -r port host user ip ts pid comment; do
              if [ -n "''${pid:-}" ] && kill -0 "$pid" 2>/dev/null; then
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$port" "$host" "$user" "$ip" "$ts" "$pid" "$comment" >> "$tmp"
              fi
            done < "$reg"
            mv "$tmp" "$reg"

            if [ "''${1:-}" = "ssh" ]; then
              name="''${2:-}"
              [ -n "$name" ] || { echo "usage: back ssh <host> [ssh args...]" >&2; exit 1; }
              port="$(grep -F "$(printf '\t%s\t' "$name")" "$reg" | head -1 | cut -f1)"
              [ -n "$port" ] || { echo "no tunnel for '$name'" >&2; exit 1; }
              shift 2
              exec ssh -p "$port" -o StrictHostKeyChecking=accept-new "$@" root@127.0.0.1
            fi

            printf 'PORT\tHOST\tLOGIN\tFROM\tSINCE(UTC)\tFOR\n'
            cut -f1-5,7 "$reg"
          '';
        }).overrideAttrs
          { passthru.usage = builtins.readFile ./usage.kdl; };
    };
}
