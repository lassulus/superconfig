# The prompt backend "answer": no terminal I/O, a prompt is answered
# beforehand with secrets-prompts (tools/secrets-prompts), which stores the
# value in <tools/secrets-prompts/answers-dir.nix machine>/<secret>/<prompt>, i.e.
# ${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/secrets-prompts/<machine>/<secret>/<prompt>.
# ask copies it to $out and keeps it; fixup, which the CLI runs after a
# successful generate (not after a failure, not on --dry-run), removes the
# machine's answers, so a failed run keeps them. A missing answer fails
# with the command that stores it.
{ config, lib, ... }:
let
  inherit (config.secrets.settings) machine;
  answers = import ../../tools/secrets-prompts/answers-dir.nix machine;
in
{
  secrets.backends.prompt.answer = {
    ask =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "secrets-prompt-answer";
          runtimeInputs = [ pkgs.coreutils ];
          # $out is set by the CLI
          excludeShellChecks = [ "SC2154" ];
          text = ''
            # $1 secret, $2 prompt, $3 label, $4 description (optional)
            answer=${answers}/$1/$2
            if [ -f "$answer" ]; then
              exec cp "$answer" "$out"
            fi
            # one line, also for multi-line descriptions
            what=$(printf %s "''${4:-$3}" | tr -s '[:space:]' ' ')
            what=''${what# }
            cmd="secrets-prompts ${machine} $1/$2"
            echo "no answer for ${machine} $1/$2 (''${what% }): $cmd <value>   (or pipe it: ... | $cmd)" >&2
            exit 1
          '';
        }
      );
    # $1: the "<secret> <prompt>" lines of all of the machine's prompts; the
    # answers are in the store now, all of them go
    fixup =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "secrets-prompt-answer-fixup";
          runtimeInputs = [ pkgs.coreutils ];
          text = ''
            rm -rf "${answers}"
          '';
        }
      );
  };
}
