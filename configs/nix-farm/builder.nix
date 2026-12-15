{
  options,
  lib,
  self,
  ...
}:
# A builder of the build farm (common.nix): nix-grpc-daemon with only the
# builder role. It keeps a session with the scheduler on neoprism, which
# hands it builds and tells envoy where to send them, and publishes every
# output to cache.lassul.us through niks3, with its node certificate.
#
# The NixOS builders are desktops, so everything the farm runs there gets the
# lowest priority: the daemon itself (RPCs, the `niks3 push` it starts) and
# nix-daemon, which runs the builds as its children (the daemon submits them
# over nix-daemon's socket). That applies to the machine's own builds too.
# The nix-darwin builders (builder-darwin.nix) only build, at the normal
# priority.
#
# Builders don't use the farm as remote builder (client.nix): the scheduler
# can hand a build back to the machine that sent it, whose nix-daemon then
# hangs on the output lock its own build hook holds (atlas: 43 min).
let
  common = import ./common.nix;
  scheduler = self.inputs.kartei.hosts.${common.scheduler}.nets.retiolum.ip4.addr;
  lowest = {
    Nice = 19;
    CPUWeight = 1;
    IOWeight = 1;
  };
in
{
  imports = [ ./node.nix ];

  config = lib.mkMerge [
    {
      services.nix-grpc-daemon = {
        roles = [ "builder" ];
        scheduler = "${scheduler}:${toString common.nodePort}";
        niks3 = {
          url = common.niks3Url;
          # cache.nixos.org keeps serving what it signed
          pushFlags = [
            "--ignore-upstream-key"
            "cache.nixos.org-1"
          ];
        };
      };

      # every farm build fills this store: nix collects garbage while building
      # once less than 20 GiB are free
      nix.settings.min-free = 20 * 1024 * 1024 * 1024;
      nix.settings.max-free = 50 * 1024 * 1024 * 1024;
    }

    (lib.optionalAttrs (options ? systemd.tmpfiles) {
      systemd.services.nix-grpc-daemon.serviceConfig = lowest // {
        CPUSchedulingPolicy = "idle";
        IOSchedulingClass = "idle";
        # upstream's 2G assumes the unit only proxies, but `niks3 push` runs in
        # it too and got OOM-killed on large NARs, taking the daemon with it
        MemoryMax = "8G";
      };

      nix.daemonCPUSchedPolicy = "idle";
      nix.daemonIOSchedClass = "idle";
      systemd.services.nix-daemon.serviceConfig = lowest;
    })
  ];
}
