{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  domain = "knot.lassul.us";
  # DID of the owner's account on pds.lassul.us
  ownerDid = "did:plc:6nk6tk76up7254wawocoekjr"; # lass.pds.lassul.us
  user = "tangled-knot";
  stateDir = "/var/lib/tangled-knot";
  listenAddr = "127.0.0.1:${toString config.lass.servicePorts.tangled-knot}";
  sshPort = 2222;
  package = self.packages.${pkgs.stdenv.hostPlatform.system}.tangled;

  # `knot-server config-template` lists the keys; upstream's defaults, except
  # where commented
  rendered = (pkgs.formats.toml { }).generate "knot.toml" {
    server = {
      hostname = domain;
      admins = [ ownerDid ];
      listen_addr = listenAddr;
      internal_listen_addr = "[::1]:${toString config.lass.servicePorts.tangled-knot-internal}";
      ssh_listen_addr = "[::]:${toString sshPort}";
      ssh_host_key_file = "${stateDir}/ssh_host_key";
    };
    atproto.plc_directory = "https://plc.directory";
    acl.admission = "closed";
    repo = {
      scan_path = "${stateDir}/repos";
      # knot members (our own accounts, e.g. agentd's slopulus) may open
      # issues and PRs and comment; the default lets only collaborators
      contribution_policy = "members";
    };
    # issue/PR attachments too, not only LFS
    lfs.store_path = "${stateDir}/lfs";
    contact.email = "lass@lassul.us";
    # sha256 repos can't exchange objects with sha1 ones (github, cgit)
    git.object_format = "sha1";
    secrets = {
      sealed_key_file = "${stateDir}/sealed-keys";
      master_key_env = "KNOT_MASTER_KEY";
    };
    tls = {
      http3 = true;
      acme_enabled = false;
      acme_cache_dir = "${stateDir}/acme";
      acme_staging = false;
      mtls_enabled = false;
    };
    xrpc = {
      trusted_proxy_header = "x-forwarded-for";
      trusted_proxies = [
        "127.0.0.1"
        "::1"
      ];
    };
  };
  configFile = pkgs.runCommandLocal "knot-config.toml" { nativeBuildInputs = [ package ]; } ''
    knot-server validate --config-only --config ${rendered}
    ln -s ${rendered} $out
  '';
in
{
  lass.ports = {
    "5555" = "tangled-knot";
    "5444" = "tangled-knot-internal";
    ${toString sshPort} = "tangled-knot-ssh";
  };

  # Tangled knot 2 (knot-rs): git hosting, with tangled.org as the web UI
  # (git.lassul.us redirects there) until upstream supports self-hosting its
  # new frontend. Issues and PRs live on the knot too. Following
  # tangled's nix/modules/knot-rs.nix without its flake (the module files are
  # in a fetched source, importing them would be IFD): plain HTTP behind
  # nginx, unprivileged ports, keys in stateDir. The Go knot's unit and user
  # are both named knot, which the DNS server already uses.
  # Knot 2 serves ssh itself on [::]:2222 (it binds a single address, and
  # sshd keeps 22). Port 22 on the public addresses is redirected to it, so
  # git@knot.lassul.us:<owner>/<repo> works as tangled.org shows it. Admin
  # ssh stays on 22 via retiolum/wiregrill and on public 45621
  # (ssh-redirect.nix).

  secrets.store.tangled-knot = {
    files."knot.env" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "tangled-knot";
          runtimeInputs = [ pkgs.openssl ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            echo "KNOT_MASTER_KEY=$(openssl rand -base64 32)" > "$out/knot.env"
          '';
        }
      );
  };

  environment.systemPackages = [ package ];
  environment.etc."knot/config.toml".source = configFile;

  users.users.${user} = {
    isSystemUser = true;
    home = stateDir;
    group = user;
  };
  users.groups.${user} = { };

  systemd.tmpfiles.settings."10-knot-rs" = {
    ${stateDir}.d = {
      mode = "0750";
      inherit user;
      group = user;
    };
    "${stateDir}/repos".d = {
      mode = "0750";
      inherit user;
      group = user;
    };
    "${stateDir}/lfs".d = {
      mode = "0750";
      inherit user;
      group = user;
    };
  };

  systemd.services.knot-rs = {
    description = "knot git server";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    restartTriggers = [ configFile ];
    startLimitIntervalSec = 60;
    startLimitBurst = 5;
    serviceConfig = {
      User = user;
      Group = user;
      UMask = "0077";
      WorkingDirectory = stateDir;
      EnvironmentFile = config.secrets.store.tangled-knot.files."knot.env".path;
      ExecStart = "${lib.getExe package} --config /etc/knot/config.toml";
      Restart = "on-failure";
      RestartSec = 5;
      TimeoutStopSec = 120;
      LimitNOFILE = 65536;
      # without a cgroup limit the knot budgets for MemTotal and refuses
      # pushes whose base cache (40% of it) exceeds MemAvailable
      MemoryMax = "4G";
      CapabilityBoundingSet = [ ];
      ReadWritePaths = [
        stateDir
        "${stateDir}/repos"
        "${stateDir}/lfs"
      ];
      NoNewPrivileges = true;
      ProtectProc = "invisible";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      PrivateUsers = true;
      ProtectHostname = true;
      ProtectClock = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_NETLINK"
        "AF_UNIX"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      RemoveIPC = true;
      PrivateMounts = true;
      SystemCallFilter = [
        "@system-service"
        "~@privileged @resources"
      ];
      SystemCallArchitectures = "native";
    };
  };

  networking.firewall.allowedTCPPorts = [ sshPort ];

  # The knot asks the public relays to crawl it on start, but not
  # tangled.org's indexer, which feeds the web UI
  systemd.services.knot-request-crawl = {
    wantedBy = [ "knot-rs.service" ];
    after = [ "knot-rs.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      ${pkgs.curl}/bin/curl -fsS --retry 10 \
        -H 'Content-Type: application/json' -d '{"hostname":"${domain}"}' \
        https://index.tangled.network/xrpc/com.atproto.sync.requestCrawl
    '';
  };

  networking.nftables.tables.knot-ssh = {
    family = "inet";
    content = ''
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        ip daddr 95.217.192.59 tcp dport 22 redirect to :${toString sshPort}
        ip6 daddr 2a01:4f9:4a:4f1a::2 tcp dport 22 redirect to :${toString sshPort}
      }
    '';
  };

  # repos (with the ACL data), sealed keys and ssh host key; the master key
  # is in vars
  lass.backup.state.tangled-knot.folders = [ stateDir ];

  services.nginx.virtualHosts.${domain} = {
    enableACME = true;
    forceSSL = true;
    locations."/" = {
      proxyPass = "http://${listenAddr}";
      recommendedProxySettings = true;
      # /xrpc/com.atproto.sync.subscribeRepos
      proxyWebsockets = true;
      extraConfig = ''
        proxy_read_timeout 1d;
        client_max_body_size 0;
        proxy_request_buffering off;
      '';
    };
  };
}
