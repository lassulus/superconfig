# Helios (pkgs/helios-server) at vote.lassul.us, for polls in the Nix
# community, starting with the NixOS SC election 2026: voters log in with
# GitHub and are matched against the election's voter list, which
# helios-voters builds at upload time from a source (the eligible voter
# list, the committers, a nixpkgs or GitHub team). Runs on the machine with
# the public name, listening on localhost only; mail goes out through the
# local Stalwart.
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  domain = "vote.lassul.us";
  # `helios-voters eligible`'s default, read when run; only the githubId
  # column is used
  votersUrl = "https://raw.githubusercontent.com/NixOS/SC-election-2026/main/eligible.csv";
  vars = config.secrets.store;
  port = toString config.lass.servicePorts.helios;
  voters = pkgs.writers.writePython3Bin "helios-voters-csv" {
    libraries = with pkgs.python3Packages; [
      pyjwt
      cryptography
    ];
    flakeIgnore = [ "E501" ];
  } ./voters.py;
in
{
  imports = [
    (import ./server.nix {
      package = self.packages.${pkgs.stdenv.hostPlatform.system}.helios-server;
      url = "https://${domain}";
      listen = "127.0.0.1:${port}";
      # GitHub logins that may create elections (and administer all of them)
      admins = [ "Lassulus" ];
      environmentFiles = [
        vars.helios-secret.files.env.path
        vars.helios-github.files.env.path
      ];
      environment = {
        EMAIL_HOST = "localhost";
        EMAIL_PORT = "25";
        DEFAULT_FROM_EMAIL = "vote@lassul.us";
        DEFAULT_FROM_NAME = "Helios";
        HELP_EMAIL_ADDRESS = "vote@lassul.us";
        SITE_TITLE = "Helios at lassul.us";
        WELCOME_MESSAGE = "Elections with GitHub logins.";
      };
    })
  ];

  lass.ports."9132" = "helios";

  secrets.store.helios-secret = {
    files.env = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "helios-secret";
          runtimeInputs = [ pkgs.openssl ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            {
              echo "SECRET_KEY=$(openssl rand -hex 32)"
              echo "EMAIL_OPTOUT_SECRET=$(openssl rand -hex 32)"
            } > "$out"/env
          '';
        }
      );
  };
  # The GitHub App, registered by hand with the callback
  # https://<domain>/auth/after/: Helios' login.
  secrets.store.helios-github = {
    prompts.client-id.description = "Client ID of the GitHub App of Helios";
    prompts.client-secret.description = "Client secret of the GitHub App of Helios";
    files.env = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "helios-github";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            {
              echo "GH_CLIENT_ID=$(cat "$prompts"/client-id)"
              echo "GH_CLIENT_SECRET=$(cat "$prompts"/client-secret)"
            } > "$out"/env
          '';
        }
      );
  };
  # its id and private key: helios-voters' lookups, as the app's
  # installation on lass's account. The prompt values are stored once as
  # files.
  secrets.store.helios-github-app = {
    prompts.app-id.description = "App ID of the GitHub App of Helios";
    prompts.private-key.description = "Private key (PEM) of the GitHub App of Helios";
    files.app-id = { };
    files.private-key = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "helios-github-app";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/app-id" > "$out/app-id"
            cat "$prompts/private-key" > "$out/private-key"
          '';
        }
      );
  };

  # `helios-voters SOURCE > voters.csv` (as root, for the app's key;
  # GITHUB_TOKEN set instead takes that): an election's voter list for the
  # upload; `helios-voters` alone lists the sources
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "helios-voters" ''
      GITHUB_APP_ID=$(cat ${vars.helios-github-app.files.app-id.path})
      export GITHUB_APP_ID
      export GITHUB_APP_KEY_FILE=${vars.helios-github-app.files.private-key.path}
      export HELIOS_VOTERS_ELIGIBLE_URL=${votersUrl}
      # nixpkgs-team evaluates nixpkgs' lib.teams
      export PATH=${config.nix.package}/bin:$PATH
      exec ${voters}/bin/helios-voters-csv "$@"
    '')
  ];

  services.nginx.virtualHosts.${domain} = {
    enableACME = true;
    forceSSL = true;
    locations."/" = {
      proxyPass = "http://127.0.0.1:${port}";
      recommendedProxySettings = true;
      # voter files
      extraConfig = "client_max_body_size 10m;";
    };
  };

  # elections, voters, votes and keys are all in the database
  lass.backup.state.helios.preBackup = ''
    mkdir -p /var/backup/postgresql
    ${pkgs.sudo}/bin/sudo -u postgres ${config.services.postgresql.package}/bin/pg_dump \
      helios | ${pkgs.gzip}/bin/gzip > /var/backup/postgresql/helios.sql.gz
  '';
}
