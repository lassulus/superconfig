# The router of the c3gsm staging instances (common.nix): a Caddy running as
# the bot's user, so the bot adds and removes instances by editing its
# Caddyfile; Caddy reloads on every save and keeps the old config when the
# new one does not parse. Reachable only from nginx on the proxy.
{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  common = import ./common.nix;
  bot = config.lass.hermes.instances.c3gsm;
  dir = "${bot.stateDir}/staging";
  caddyfile = "${dir}/Caddyfile";
  # written once; after that the file is the bot's
  seed = pkgs.writeText "c3gsm-staging-Caddyfile" ''
    {
    	http_port ${toString common.port}
    	auto_https off
    	admin off
    }

    # One block per staging instance, public as https://<name>.${common.domain}
    # (TLS and login on ${common.proxy}). Saving this file reloads Caddy.
    #
    # http://example.${common.domain} {
    # 	reverse_proxy 127.0.0.1:3000
    # }
  '';
in
{
  lass.ports.${toString common.port} = "c3gsm-staging";

  systemd.services.c3gsm-staging = {
    description = "Router of the staging instances on *.${common.domain}";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    # Caddy's storage and autosave.json
    environment = {
      XDG_DATA_HOME = "${dir}/.caddy";
      XDG_CONFIG_HOME = "${dir}/.caddy";
    };
    preStart = ''
      mkdir -p ${dir}
      [ -e ${caddyfile} ] || install -m 0644 ${seed} ${caddyfile}
    '';
    serviceConfig = {
      User = bot.user;
      Group = bot.group;
      ExecStart = "${lib.getExe pkgs.caddy} run --adapter caddyfile --config ${caddyfile} --watch";
      Restart = "always";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ bot.stateDir ];
    };
  };

  networking.firewall.extraInputRules = ''
    iifname "retiolum" ip saddr ${
      self.inputs.kartei.hosts.${common.proxy}.nets.retiolum.ip4.addr
    } tcp dport ${toString common.port} accept
  '';
}
