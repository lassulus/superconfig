# Remote disk unlock: the systemd initrd joins the wifi (or a cable / USB
# tethering) and publishes its sshd as a Tor onion service, so the machine
# is reachable from anywhere, without LAN or retiolum. The passphrase goes
# in with
#
#   remote-unlock <machine>                                (tools/remote-unlock)
#   torify ssh -o HostKeyAlias=<machine>-initrd root@<onion> initrd-unlock <<<"$passphrase"
#   torify ssh -t -o HostKeyAlias=<machine>-initrd root@<onion> systemd-tty-ask-password-agent
#
# <onion> is secret, the secrets.store file initrd-unlock-tor/hostname in the
# password store (pass show clan-vars/per-machine/<machine>/initrd-unlock-tor/hostname);
# the initrd host key is pinned as <machine>-initrd (known-hosts.nix).
# Both answer the same prompt the console shows
# (systemd-cryptsetup for LUKS, zfs-import's systemd-ask-password for ZFS);
# whichever answers first wins, so the console keeps working when the
# network or Tor does not come up.
#
# Machines add their wifi and NIC drivers to
# boot.initrd.availableKernelModules; the firmware the drivers name comes
# along from hardware.firmware.
#
# The initrd on /boot is not encrypted: its secrets (the onion key, the
# initrd ssh host key and the wifi key) can be read by anyone with the disk
# in hand. That is why the onion and the host key are the initrd's own, not
# stage 2's.
#
# Tor needs the time within hours to use the consensus. Stage 1 has no NTP:
# on x86 the kernel reads the CMOS RTC (UTC, time.hardwareClockInLocalTime
# is off) at boot, before any driver; the tor unit logs the time it starts
# with.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  store = config.secrets.store;
  systemd = config.boot.initrd.systemd.package;

  # Where initrd-nixos-copy-secrets puts the secrets (boot.initrd.secrets)
  wpaConf = "/etc/initrd-unlock/wpa_supplicant.conf";
  onionKey = "/etc/initrd-unlock/hs_ed25519_secret_key";
  # below /run, which survives into stage 2: the tor unit removes it
  torDir = "/run/initrd-tor";

  torrc = pkgs.writeText "initrd-torrc" ''
    DataDirectory ${torDir}/data
    SocksPort 0
    Log notice stdout
    HiddenServiceDir ${torDir}/onion
    HiddenServicePort 22 127.0.0.1:22
  '';

  # Answers the initrd's password prompts with the passphrase on stdin, the
  # protocol of systemd-tty-ask-password-agent without a tty. Each prompt
  # gets it once: a second prompt with the same Id (or Message, zfs' prompt
  # has no Id) means the passphrase was wrong, the remaining tries stay with
  # the console. Exit 0: root fs mounted (or the session dies in the switch
  # to stage 2 first), 1: rejected, 2: no passphrase or prompt, 3: timeout.
  unlock = pkgs.writeShellScript "initrd-unlock" ''
    set -u
    IFS= read -r pw || [ -n "$pw" ] || { echo "no passphrase on stdin" >&2; exit 2; }
    declare -A seen=() answered=()
    deadline=$((SECONDS + 120))
    while ((SECONDS < deadline)); do
      if systemctl is-active --quiet initrd-root-fs.target; then
        echo "root file system mounted, booting"
        exit 0
      fi
      for f in /run/systemd/ask-password/ask.*; do
        [ -e "$f" ] && [ -z "''${seen[$f]:-}" ] || continue
        seen[$f]=1
        id="" msg="" sock=""
        while IFS="=" read -r k v; do
          case $k in
          Id) id=$v ;;
          Message) msg=$v ;;
          Socket) sock=$v ;;
          esac
        done <"$f"
        key=''${id:-$msg}
        if [ -n "''${answered[$key]:-}" ]; then
          echo "passphrase rejected: $msg" >&2
          exit 1
        fi
        answered[$key]=1
        echo "answering: $msg"
        printf '%s\n' "$pw" | ${systemd}/lib/systemd/systemd-reply-password 1 "$sock"
      done
      sleep 1
    done
    if [ ''${#answered[@]} -eq 0 ]; then
      echo "no passphrase prompt within 120s" >&2
      exit 2
    fi
    echo "root file system not mounted within 120s" >&2
    exit 3
  '';

  # One wpa_supplicant per wifi link, polled from sysfs instead of started
  # by udev: a SYSTEMD_WANTS instance per interface never ran on aergia,
  # where udev renamed wlan0 to wlp1s0 after coldplug. Keyed by ifindex, so
  # a rename (or a supplicant that died) gets a fresh one on the current
  # name. The unit's cgroup takes all of them down on stop.
  wifi = pkgs.writeShellScript "initrd-wifi" ''
    declare -A pid=() name=()
    while :; do
      for w in /sys/class/net/*/phy80211; do
        [ -e "$w" ] || continue
        dev=''${w%/phy80211}
        n=''${dev##*/}
        idx=$(<"$dev/ifindex") || continue
        p=''${pid[$idx]:-}
        if [ -n "$p" ]; then
          [ "''${name[$idx]}" = "$n" ] && kill -0 "$p" 2>/dev/null && continue
          kill "$p" 2>/dev/null
          wait "$p" 2>/dev/null
        fi
        echo "starting wpa_supplicant on $n"
        ${pkgs.wpa_supplicant}/bin/wpa_supplicant -D nl80211 -i "$n" -c ${wpaConf} &
        pid[$idx]=$!
        name[$idx]=$n
      done
      sleep 2
    done
  '';

  # Stops after networkd, wpa_supplicant and tor on the way to stage 2
  # (initrd-switch-root.target isolates them away) and leaves every link
  # down and without addresses: NetworkManager and networkd start from
  # scratch, and stage 2's udev can rename the NICs (wl0, et0), which the
  # kernel refuses for a link that is up.
  teardown = pkgs.writeShellScript "initrd-network-teardown" ''
    for l in /sys/class/net/*; do
      n=''${l##*/}
      [ "$n" = lo ] && continue
      ip addr flush dev "$n" || :
      ip link set dev "$n" down || :
    done
  '';
in
{
  boot.initrd.network = {
    enable = true;
    # networkd drops its addresses and routes when it stops (KeepConfiguration=no)
    flushBeforeStage2 = true;
    ssh = {
      enable = true;
      port = 22;
      authorizedKeys = config.users.users.root.openssh.authorizedKeys.keys;
      hostKeys = [ store.initrd-unlock-ssh.files.ssh_host_ed25519_key.path ];
      # only for tor, nothing on the LAN or the wifi
      extraConfig = ''
        ListenAddress 127.0.0.1
      '';
    };
  };

  boot.initrd.availableKernelModules = [
    # USB tethering (Android: rndis/ncm, iPhone: ipheth) and USB NICs
    "cdc_ether"
    "cdc_ncm"
    "rndis_host"
    "ipheth"
    "r8152"
    # The ciphers mac80211 installs the WPA keys with (CCMP, GCMP, BIP);
    # it sets up the software cipher for every key, also when the card
    # encrypts itself. The kernel loads them on demand (crypto-ccm etc.);
    # without them in the initrd the 4-way handshake fails with "Failed to
    # set PTK to the driver" (found by the VM test).
    "ccm"
    "gcm"
    "cmac"
  ]
  # Where the rest lives moved: 6.18 has ghash and michael_mic (TKIP) as
  # modules and AES built in, 7.3 has ghash built in, no michael_mic
  # module and AES as a module. A wrong name fails the initrd build.
  ++ (
    if lib.versionOlder config.boot.kernelPackages.kernel.version "7.0" then
      [
        "ghash-generic"
        "michael_mic"
      ]
    else
      [ "aes" ]
  );

  boot.initrd.secrets = {
    ${wpaConf} = store.initrd-wifi.files."wpa_supplicant.conf".path;
    ${onionKey} = store.initrd-unlock-tor.files.hs_ed25519_secret_key.path;
  };

  boot.initrd.systemd.network.networks = {
    # no machine-id in the initrd: keep the lease stable across boots
    "10-ether" = {
      matchConfig.Type = "ether";
      DHCP = "ipv4";
      dhcpV4Config.ClientIdentifier = "mac";
    };
    "10-wlan" = {
      matchConfig.Type = "wlan";
      DHCP = "ipv4";
      dhcpV4Config.ClientIdentifier = "mac";
    };
  };

  boot.initrd.systemd.extraBin = {
    initrd-unlock = unlock;
    ip = "${pkgs.iproute2}/bin/ip";
  };
  boot.initrd.systemd.storePaths = [
    wifi
    # not pulled in as a reference of the script: make-initrd-ng copies
    # store paths and their ELF dependencies only
    "${pkgs.wpa_supplicant}/bin/wpa_supplicant"
    "${pkgs.tor}/bin/tor"
    torrc
    teardown
    "${systemd}/lib/systemd/systemd-reply-password"
  ];

  boot.initrd.systemd.services = {
    initrd-network-teardown = {
      description = "Take down the initrd's network before stage 2";
      wantedBy = [ "initrd.target" ];
      before = [
        "systemd-networkd.service"
        "initrd-wifi.service"
        "initrd-tor.service"
      ];
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "/bin/true";
        ExecStop = teardown;
      };
    };

    initrd-wifi = {
      description = "WPA supplicant on every wifi link (initrd)";
      wantedBy = [ "initrd.target" ];
      after = [
        "systemd-modules-load.service"
        "initrd-nixos-copy-secrets.service"
        "initrd-network-teardown.service"
      ];
      before = [
        "network-online.target"
        "shutdown.target"
      ];
      conflicts = [ "shutdown.target" ];
      unitConfig = {
        DefaultDependencies = false;
        StartLimitIntervalSec = 0;
      };
      serviceConfig = {
        ExecStart = wifi;
        Restart = "always";
        RestartSec = 3;
      };
    };

    # Waits for the network by itself (and keeps retrying the directory
    # authorities until it has one), so no network-online.target and no
    # start timeout: bootstrapping over a slow wifi takes minutes.
    initrd-tor = {
      description = "Tor onion service of the initrd's sshd";
      wantedBy = [ "initrd.target" ];
      after = [
        "systemd-networkd.service"
        "initrd-nixos-copy-secrets.service"
      ];
      before = [ "shutdown.target" ];
      conflicts = [ "shutdown.target" ];
      unitConfig = {
        DefaultDependencies = false;
        StartLimitIntervalSec = 0;
      };
      serviceConfig = {
        ExecStartPre = [
          # tor refuses consensuses from the wrong time; the journal shows
          # what the RTC said
          "/bin/date --utc '+initrd clock: %%F %%T UTC'"
          "/bin/install -d -m 0700 ${torDir} ${torDir}/data ${torDir}/onion"
          "/bin/install -m 0600 ${onionKey} ${torDir}/onion/hs_ed25519_secret_key"
        ];
        ExecStart = "${pkgs.tor}/bin/tor -f ${torrc}";
        # the onion key copy would outlive the initrd in /run
        ExecStopPost = "/bin/rm -rf ${torDir}";
        TimeoutStartSec = "infinity";
        Restart = "always";
        RestartSec = 5;
      };
    };
  };

  # Keys of its own, they lie unencrypted in the initrd on /boot. The
  # secrets are activation files: plain files below the pass location that
  # deploy uploads before the switch, so they are there when the bootloader
  # install appends them to the initrd (/run/secrets is filled after that),
  # and out of the store.
  secrets.store.initrd-unlock-ssh = {
    files.ssh_host_ed25519_key.activation = true;
    files."ssh_host_ed25519_key.pub".backend = "in_repo";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "initrd-unlock-ssh";
          runtimeInputs = [ pkgs.openssh ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            ssh-keygen -t ed25519 -N "" -C "" -f "$out"/ssh_host_ed25519_key
          '';
        }
      );
  };

  # hostname is secret too, it is not needed on the machine: only
  # tools/remote-unlock reads it from the password store
  secrets.store.initrd-unlock-tor = {
    files.hs_ed25519_secret_key.activation = true;
    files.hostname.deploy = false;
    # tor writes the key and hostname of a new onion service, then exits
    # on the timeout (it never gets a network here)
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "initrd-unlock-tor";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.tor
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            mkdir -p data
            printf '%s\n' "DataDirectory ./data" "SocksPort 0" "HiddenServiceDir ./hs" "HiddenServicePort 22 127.0.0.1:22" >torrc
            timeout 5 tor -f torrc >/dev/null || :
            mv hs/hs_ed25519_secret_key "$out"/hs_ed25519_secret_key
            mv hs/hostname "$out"/hostname
          '';
        }
      );
  };

  # The networks the initrd may join, the same for every machine
  secrets.store.initrd-wifi = {
    backend = "pass-shared";
    prompts.ssid.description = "SSID of the wifi the initrd joins to be unlocked over ssh";
    prompts.psk.description = "WPA passphrase of that wifi";
    prompts.extra-networks.description = "More wifis for the initrd as wpa_supplicant.conf network={...} blocks, empty for none";
    files."wpa_supplicant.conf".activation = true;
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "initrd-wifi";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.gnugrep
            pkgs.wpa_supplicant
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            set -o pipefail
            # wpa_passphrase checks the passphrase (8-63 chars) and stores only
            # the derived key; drop its comments, one of them is the passphrase
            wpa_passphrase "$(cat "$prompts/ssid")" <"$prompts/psk" | grep -v '^[[:space:]]*#' >"$out/wpa_supplicant.conf"
            cat "$prompts/extra-networks" >>"$out/wpa_supplicant.conf"
          '';
        }
      );
  };
}
