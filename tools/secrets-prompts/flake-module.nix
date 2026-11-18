{ self, ... }:
{
  perSystem =
    { pkgs, system, ... }:
    {
      # secrets-prompts [--flake PATH | --json FILE] [machine...]
      # secrets-prompts [--flake PATH | --json FILE] <machine> <secret>/<prompt> [value]
      #
      # Prompts of secrets.store use the answer backend (modules/secrets/answer.nix):
      # nixos-secrets generate asks nothing, it takes the answer stored here
      # and fails with this command when there is none. Without a
      # <secret>/<prompt>, lists every prompt a generate run would ask, on
      # all machines by default, marked missing or answered, from
      # nixos-secrets generate --dry-run on the secrets JSON tools/deploy
      # builds (nothing is decrypted). With one, stores the value (or
      # stdin) as that prompt's answer in
      # ${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/secrets-prompts/<machine>/<secret>/<prompt>
      # (answers-dir.nix); the answer backend's fixup removes
      # <machine>'s answers after a successful generate.
      packages.secrets-prompts =
        (pkgs.writeShellApplication {
          name = "secrets-prompts";
          runtimeInputs = [
            self.packages.${system}.nixos-secrets
            pkgs.coreutils
            pkgs.gawk
            pkgs.jq
          ];
          text = ''
            usage() {
              echo "usage: secrets-prompts [--flake PATH | --json FILE] [machine...]" >&2
              echo "       secrets-prompts [--flake PATH | --json FILE] <machine> <secret>/<prompt> [value]" >&2
              exit 1
            }

            flake=.
            json=
            while [ $# -gt 0 ]; do
              case $1 in
              --flake | --json)
                [ $# -ge 2 ] || usage
                if [ "$1" = --flake ]; then flake=$2; else json=$2; fi
                shift 2
                ;;
              -*) usage ;;
              *) break ;;
              esac
            done

            # answers <machine>: its answers dir
            answers() {
              echo "${import ./answers-dir.nix "$1"}"
            }

            tmp=$(mktemp -d)
            trap 'rm -rf "$tmp"' EXIT

            # secrets_json <machine>: the machine's secrets JSON, evaluated
            # like tools/deploy does (for this host's system)
            secrets_json() {
              if [ -n "$json" ]; then
                echo "$json"
                return
              fi
              nix eval --json "$flake#clanInternals.machines.${system}.$1" \
                --apply "c: ($(<${self.inputs.nixos-secrets}/pkgs/by-name/ni/nixos-secrets/src/nixos_secrets/nix/jsonify.nix)) { configuration = c; }" \
                >"$tmp/$1.json"
              echo "$tmp/$1.json"
            }

            if [ $# -ge 2 ] && [[ $2 == */* ]]; then
              [ $# -le 3 ] || usage
              machine=$1 secret=''${2%%/*} prompt=''${2#*/}
              if [ -z "$json" ] && ! nix eval --json "$flake#nixosConfigurations" --apply builtins.attrNames |
                jq -e --arg m "$machine" 'index($m)' >/dev/null; then
                echo "secrets-prompts: no machine '$machine' in $flake" >&2
                exit 1
              fi
              if ! jq -e --arg s "$secret" --arg p "$prompt" '.store[$s].prompts[$p]' "$(secrets_json "$machine")" >/dev/null; then
                echo "secrets-prompts: $machine has no prompt $secret/$prompt in secrets.store" >&2
                exit 1
              fi
              umask 077
              mkdir -p "$(answers "$machine")/$secret"
              f=$(answers "$machine")/$secret/$prompt
              if [ $# -eq 3 ]; then
                printf %s "$3" >"$f.new"
              else
                cat >"$f.new"
              fi
              mv "$f.new" "$f"
              exit
            fi

            if [ $# -eq 0 ]; then
              [ -z "$json" ] || usage
              mapfile -t machines < <(nix eval --json "$flake#nixosConfigurations" --apply builtins.attrNames | jq -r '.[]')
            else
              [ -z "$json" ] || [ $# -eq 1 ] || usage
              machines=("$@")
            fi

            for machine in "''${machines[@]}"; do
              file=$(secrets_json "$machine")
              # what a generate run would ask: "- '<prompt>'" lines below
              # "Evaluating prompts for '<secret>':"
              SECRETS_REPO=$flake nixos-secrets generate --dry-run --no-sandbox --json "$file" >"$tmp/dry-run"
              awk -F"'" '
                /^Evaluating prompts for / { s = $2; next }
                /^- / && s != "" { print s "/" $2; next }
                { s = "" }
              ' "$tmp/dry-run" |
                while IFS= read -r p; do
                  state=missing
                  [ ! -e "$(answers "$machine")/$p" ] || state=answered
                  jq -r --arg m "$machine" --arg s "''${p%%/*}" --arg p "''${p#*/}" --arg state "$state" '
                    .store[$s].prompts[$p] as $q
                    | "\($m) \($s)/\($p)  \($state)  \($q.description // $q.label | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" "))"
                  ' "$file"
                done
            done
          '';
        }).overrideAttrs
          { passthru.usage = builtins.readFile ./usage.kdl; };
    };
}
