# nixbot (github.com/Mic92/nixbot, the successor of buildbot-nix): CI for
# git.lassul.us at ci.lassul.us. It builds the repositories its Gitea user
# `nixbot` is a collaborator (with admin rights, for the webhook) of, once an
# admin enabled them in its web UI; on the first discovery that finds any
# repository, those with the topic build-with-buildbot are enabled by
# themselves. Statuses go to Gitea: nixbot/nix-eval, nixbot/nix-build and one
# per failed attribute.
#
# This machine only evaluates (into its own store, as nixbot's nix-eval-jobs
# runs with --eval-store daemon). Every build, also of aarch64-linux and
# darwin derivations, runs in Mic92's nix-grpc-store on eve, which hands them
# to his tribuchet hub (atlas and hephaestus are workers there,
# configs/nix-farm/tribuchet-worker.nix), with an ID token nixbot mints per
# build (audience https://eve.thalheim.io, role write; Mic92/dotfiles
# machines/eve/modules/nix-grpc-store.nix). A post-build step copies each
# attribute's output back from eve's harmonia (cache.thalheim.io, signed
# with its key, which this machine trusts) and pushes it to cache.lassul.us
# through niks3, which runs here (configs/nix-cache.nix).
{
  config,
  lib,
  options,
  pkgs,
  self,
  ...
}:
let
  domain = "ci.lassul.us";
  gitea = config.services.gitea;
  # Gitea makes up a client id for a new OAuth2 app, nixbot takes it only as
  # a Nix string: nixbot-gitea pins the app's client id to this.
  clientId = "nixbot";
  secrets = "/var/lib/nixbot-gitea";
in
{
  imports = [
    self.inputs.nixbot.nixosModules.nixbot
    # the grpc:// store plugin (nix.settings.plugin-files), for the farm
    "${self.inputs.nix-grpc-store}/nixos/client.nix"
  ];

  programs.nix-grpc-store.enable = true;

  # the copies of the outputs from eve's harmonia (postBuildSteps)
  nix.settings.extra-trusted-public-keys = [
    "cache.thalheim.io-1:R7msbosLEZKrxk/lKxf9BTjOOH7Ax3H0Qj0/6wiHOgc="
  ];

  services.nixbot = {
    enable = true;
    inherit domain;
    # with the starlette fix (overlays/security/cve-2026-155725.nix)
    packages.python = pkgs.nixbotPython;
    # nixbot's default builds nixpkgs' nix-eval-jobs against Nix 2.35, but
    # nix-eval-jobs 2.36 needs Nix 2.36 (nix/store/derivation/full-inputs.hh).
    # nixpkgs' own package pairs them, and 2.36 has all the Nix patches
    # nixbot adds to older ones.
    packages.nix-eval-jobs =
      let
        default = options.services.nixbot.packages.nix-eval-jobs.default;
        minor = p: lib.versions.majorMinor p.version;
      in
      assert lib.assertMsg (
        minor default != minor default.nixComponents
      ) "nixbot's nix-eval-jobs matches its Nix again; drop services.nixbot.packages.nix-eval-jobs";
      pkgs.nix-eval-jobs;
    nginx.enableACME = true;
    # slopulus (Hermes) restarts builds that failed for transient reasons
    admins = [
      "gitea:lass"
      "gitea:slopulus"
    ];
    gitea = {
      enable = true;
      instanceUrl = "https://git.lassul.us";
      tokenFile = "${secrets}/token";
      oauthId = clientId;
      oauthSecretFile = "${secrets}/oauth-secret";
      topic = "build-with-buildbot";
    };
    buildStore = {
      # grpc:// is TLS unless ?insecure=true
      url = "grpc://eve.thalheim.io:50051";
      oidcAudience = "https://eve.thalheim.io";
    };
    # what eve's nix-grpc-daemon offers (its system and extraSystems)
    buildSystems = [
      "x86_64-linux"
      "aarch64-linux"
      "aarch64-darwin"
    ];
    # the output stays on eve; a failed push only warns
    postBuildSteps = [
      {
        name = "cache.lassul.us";
        warnOnly = true;
        environment = {
          OUT_PATH = self.inputs.nixbot.lib.interpolate "%(prop:out_path)s";
          NIKS3_SERVER_URL = "https://niks3.lassul.us";
          NIKS3_AUTH_TOKEN_FILE = "/run/credentials/nixbot.service/niks3-auth-token";
        };
        command = [
          (lib.getExe (
            pkgs.writeShellApplication {
              name = "push-to-cache-lassul-us";
              runtimeInputs = [
                config.nix.package
                self.inputs.niks3.packages.${pkgs.stdenv.hostPlatform.system}.niks3
              ];
              text = ''
                nix --extra-experimental-features nix-command copy --from https://cache.thalheim.io "$OUT_PATH"
                niks3 push "$OUT_PATH"
              '';
            }
          ))
        ];
      }
    ];
    # nixbot passes --max-silent-time (default 20 min) down to eve's
    # workers; the stalwart check died there 20-26 min in, while compiling
    # stalwart's main crate
    buildMaxSilentTime = 60 * 60;
    # Matrix, mail, Gitea and the farm scheduler run here too
    evalWorkerCount = 2;
    evalMaxMemorySize = 4096;
  };

  systemd.services.nixbot = {
    wants = [ "nixbot-gitea.service" ];
    after = [ "nixbot-gitea.service" ];
    # the whole service with its evaluations; the kernel kills in here
    # before it touches the rest of the machine
    serviceConfig = {
      # for the push to cache.lassul.us (postBuildSteps)
      LoadCredential = [ "niks3-auth-token:${config.secrets.store.niks3.files."api-token".path}" ];
      MemoryHigh = "10G";
      MemoryMax = "12G";
      CPUWeight = 20;
      IOWeight = 20;
    };
  };

  # The Gitea user nixbot, its API token (the scopes nixbot's docs/GITEA.md
  # asks for) and the OAuth2 app of the login, made once and again when one
  # is lost. Gitea's API needs a login for tokens and apps: a random password
  # set for the moment, replaced by another unknown one afterwards. Statuses,
  # webhooks (one secret per repository) and the projects are nixbot's own,
  # in its database.
  systemd.services.nixbot-gitea = {
    wants = [ "gitea.service" ];
    after = [ "gitea.service" ];
    path = [
      gitea.package
      config.services.postgresql.package
      pkgs.curl
      pkgs.jq
      pkgs.openssl
      pkgs.util-linux
    ];
    environment = {
      GITEA_WORK_DIR = gitea.stateDir;
      GITEA_CUSTOM = gitea.customDir;
      HOME = gitea.stateDir;
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "nixbot-gitea";
      StateDirectoryMode = "0700";
      UMask = "0077";
      WorkingDirectory = secrets;
    };
    script = ''
      api=http://127.0.0.1:${toString gitea.settings.server.HTTP_PORT}/api/v1
      as_gitea() { runuser -u ${gitea.user} -- "$@"; }
      sql() { as_gitea psql -tA ${gitea.database.name} -c "$1"; }

      for _ in $(seq 120); do
        curl -fsS -o /dev/null "$api/version" && break
        sleep 1
      done

      if [ "$(sql "select count(*) from \"user\" where lower_name = 'nixbot'")" = 0 ]; then
        as_gitea gitea admin user create --username nixbot --email nixbot@${domain} \
          --random-password --must-change-password=false > /dev/null
      fi

      password=
      login() {
        if [ -z "$password" ]; then
          password=$(openssl rand -hex 32)
          as_gitea gitea admin user change-password --username nixbot \
            --password "$password" --must-change-password=false
        fi
      }
      gitea_api() {
        curl -fsS -K <(printf 'user = "nixbot:%s"\n' "$password") \
          -H 'Content-Type: application/json' "$@"
      }

      if [ ! -s token ] ||
        ! curl -fsS -o /dev/null -H @<(printf 'Authorization: token %s\n' "$(cat token)") "$api/user"; then
        login
        gitea_api -X DELETE "$api/users/nixbot/tokens/nixbot" || true
        gitea_api -d '{"name": "nixbot", "scopes": ["write:repository", "write:issue", "read:user"]}' \
          "$api/users/nixbot/tokens" | jq -re .sha1 > token.new
        mv token.new token
      fi

      if [ ! -s oauth-secret ] ||
        [ "$(sql "select count(*) from oauth2_application where client_id = '${clientId}'")" != 1 ]; then
        login
        for id in $(gitea_api "$api/user/applications/oauth2" | jq -r '.[] | select(.name == "nixbot") | .id'); do
          gitea_api -X DELETE "$api/user/applications/oauth2/$id"
        done
        app=$(gitea_api -d '{"name": "nixbot", "confidential_client": true, "skip_secondary_authorization": true, "redirect_uris": ["https://${domain}/auth/gitea/callback"]}' \
          "$api/user/applications/oauth2")
        sql "update oauth2_application set client_id = '${clientId}' where id = $(jq -re .id <<< "$app")"
        jq -re .client_secret <<< "$app" > oauth-secret.new
        mv oauth-secret.new oauth-secret
      fi

      if [ -n "$password" ]; then
        as_gitea gitea admin user change-password --username nixbot \
          --password "$(openssl rand -hex 32)" --must-change-password=false
      fi
    '';
  };

  # projects, builds and statuses; logs and clones in /var/lib/nixbot are
  # left out, the outputs are in cache.lassul.us
  lass.backup.state.nixbot.preBackup = ''
    mkdir -p /var/backup/postgresql
    ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/pg_dump \
      nixbot | ${pkgs.gzip}/bin/gzip > /var/backup/postgresql/nixbot.sql.gz
  '';
}
