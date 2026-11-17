{
  config,
  lib,
  pkgs,
  ...
}:
{
  imports = [
    ./zigbee.nix
    ./monitoring.nix
    ./atlas-cast.nix
    ./oidc.nix
  ];

  lass.ports = {
    # fixed in the home-assistant image, it runs with --network=host
    "8123" = "home-assistant";
    ${toString (lib.head config.services.mosquitto.listeners).port} = "mosquitto";
  };

  # Runs on the gg23 router: the LAN (int0) is a trusted interface there
  # (configs/gg23.nix), et0 is the WAN and stays closed.
  networking.firewall.interfaces = {
    retiolum.allowedTCPPorts = [
      config.lass.servicePorts.home-assistant
      config.lass.servicePorts.zigbee2mqtt
      # the car's AI box (zs-companion) publishes from anywhere over tincr
      config.lass.servicePorts.mosquitto
    ];
    wiregrill.allowedTCPPorts = [ config.lass.servicePorts.home-assistant ];
    zttzibeakb.allowedTCPPorts = [ config.lass.servicePorts.home-assistant ];
  };

  systemd.services.hass-update = {
    startAt = "daily";
    path = [ pkgs.podman ];
    script = ''
      image=${config.virtualisation.oci-containers.containers.homeassistant.image}
      podman pull "$image"
      # restart only when the running container is not on the pulled image
      if [ "$(podman inspect --format '{{.Image}}' homeassistant || true)" != "$(podman image inspect --format '{{.Id}}' "$image")" ]; then
        systemctl restart podman-homeassistant.service
      fi
      podman system prune -a --volumes -f
    '';
  };

  virtualisation.oci-containers = {
    backend = "podman";
    containers.homeassistant = {
      volumes = [ "home-assistant:/config" ];
      environment.TZ = "Europe/Berlin";
      image = "ghcr.io/home-assistant/home-assistant:stable"; # Warning: if the tag does not change, the image will not be updated
      extraOptions = [
        "--network=host"
        # HA often needs more than podman's default 10 s to shut down; on
        # timeout it is SIGKILLed (exit 137, unit failed, unclean recorder DB)
        "--stop-timeout=60"
      ];
    };
  };

  services.mosquitto = {
    enable = true;
    listeners = [
      {
        acl = [ ];
        users.gg23 = {
          acl = [ "readwrite #" ];
          password = "gg23-mqtt";
        };
        # zs-companion on the car's AI box: its own telemetry and the HA
        # discovery configs for it, nothing else
        users.car = {
          acl = [
            "readwrite zs-companion/#"
            "readwrite homeassistant/+/zs-companion/#"
          ];
          # read by the module through LoadCredential
          passwordFile = config.secrets.store.mosquitto-car.files.password.path;
        };
      }
    ];
  };

  secrets.store.mosquitto-car = {
    files.password = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "mosquitto-car";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            head -c 24 /dev/urandom | basenc --base64url | tr -d '\n' > "$out/password"
          '';
        }
      );
  };

  environment.systemPackages = [ pkgs.mosquitto ];

  # retained messages; mosquitto.db is replaced atomically on every save
  lass.backup.state.mosquitto.folders = [ config.services.mosquitto.dataDir ];

  # The container's /config: config entries and the rest of .storage (UI
  # setup, dashboards, users), HACS and what it installed, automations. The
  # recorder database is dumped consistently instead of copied live; logs,
  # caches and TTS files are left out.
  lass.backup.state.homeassistant =
    let
      dir = "/var/lib/containers/storage/volumes/home-assistant/_data";
    in
    {
      folders = [ dir ];
      exclude = [
        "${dir}/home-assistant_v2.db*"
        "${dir}/home-assistant.log*"
        "${dir}/.cache"
        "${dir}/tts"
      ];
      preBackup = ''
        rm -rf /var/backup/homeassistant
        mkdir -p /var/backup/homeassistant
        ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" ${dir}/home-assistant_v2.db ".backup '/var/backup/homeassistant/home-assistant_v2.db'"
      '';
      # sqlite needs the -shm next to the WAL database
      readWritePaths = [ dir ];
    };
}
