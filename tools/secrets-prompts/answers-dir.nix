# machine: the dir of <machine>'s prompt answers, as a shell expression
# (TMPDIR on macOS, which has no XDG_RUNTIME_DIR). secrets-prompts stores
# them there, the answer backend (modules/secrets/answer.nix) reads them,
# its fixup removes them after a successful generate.
machine: "\${XDG_RUNTIME_DIR:-\${TMPDIR:-/tmp}}/secrets-prompts/${machine}"
