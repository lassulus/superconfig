#!/usr/bin/env bash
# Builds INSTALLABLE... on the build farm (configs/nix-farm) for ci.yml: it
# is evaluated here, the derivations go to the farm and are built by its
# builders, which push every output to cache.lassul.us. Nothing is
# downloaded here. Authenticates with the job's GitHub OIDC token (needs
# id-token: write); the farm gives tokens of ci.yml in lassulus/superconfig
# the role write (configs/nix-farm/node.nix). The farm reads the token file
# again for every call, it is renewed here every minute while the build runs.
# Usage: farm-build.sh NIX INSTALLABLE...
#   NIX: nix with the grpc:// plugin (.#nix-with-grpc)
set -euo pipefail
nix=$1
shift
token=$RUNNER_TEMP/farm-token

fetch() {
  curl -fsS --retry 4 --retry-all-errors \
    -H "Authorization: bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?needs id-token: write}" \
    "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=https://farm.lassul.us" | jq -re .value >"$token.new"
  mv "$token.new" "$token"
}

fetch
while sleep 60; do
  fetch || echo "::warning::renewing the farm token failed"
done &
renew=$!
trap 'kill "$renew"' EXIT

"$nix" build -L --no-link --keep-going --eval-store auto \
  --store "grpc://farm.lassul.us:50051?token-file=$token" "$@"
