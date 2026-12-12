# NixOS test of configs/initrd-unlock (and tools/remote-unlock): a LUKS
# root unlocked over ssh from the initrd, which reaches the unlocking host
# over wifi only.
#
# Wifi: mac80211_hwsim radios in ap and in machine's initrd, joined across
# the VMs by vwifi (air runs its server, the radios' frames go over the
# wired test LAN). ap runs hostapd (WPA2-PSK) and the DHCP server of the
# wifi; the initrd joins it with the wpa_supplicant.conf that the
# initrd-wifi generator makes from a test SSID and passphrase, at the same
# path as on the real machines, and the test renames the link under
# initrd-wifi's feet as udev did on aergia. ap is also the machine lass
# unlocks from; it reaches the initrd's address only on the wifi.
#
# Offline, so Tor cannot bootstrap: the test checks that the initrd's tor
# runs with the onion key from the secrets (the onion name it derives is
# ./test/onion-hostname, which a stand-in pass hands to remote-unlock as the
# secret initrd-unlock-tor/hostname) and serves the initrd sshd, which
# listens on 127.0.0.1 for it. To reach that sshd from ap the test adds a
# ListenAddress 0.0.0.0, and a SOCKS5 proxy on ap (TOR_SOCKS) stands in for
# the Tor client: it resolves the onion name to the initrd's wifi address.
# remote-unlock's private tor is started and cleaned up (on its bootstrap
# timeout and on SIGTERM), but never bootstraps. Not tested: Tor
# bootstrapping and publishing the onion service, connections through the
# Tor network, real wifi drivers and firmware. The keys in ./test are for
# this test only.
{ pkgs }:
let
  inherit (pkgs) lib;
  ssid = "initrd-unlock-test";
  psk = "test-wifi-passphrase";
  # the wifi's subnet, and what its DHCP server hands out to the initrd
  apAddress = "10.77.0.1";
  lease = "10.77.0.100";
  passphrase = "supersecret";
  onion = lib.fileContents ./test/onion-hostname;
  # the password store remote-unlock reads: logs each entry and whether the
  # bulk key was in use
  pass = pkgs.writeShellScriptBin "pass" ''
    [ "$1" = show ] || exit 1
    echo "$2 bulk=''${PASS_BULK_KEY_FILE:-}" >>/tmp/pass.log
    case $2 in
    bulk-operations/age-key) echo AGE-SECRET-KEY-TEST ;;
    clan-vars/per-machine/machine/initrd-unlock-tor/hostname) cat ${./test/onion-hostname} ;;
    admin/machine/luks) echo ${passphrase} ;;
    *) exit 1 ;;
    esac
  '';
  vwifiPort = 8212;
in
pkgs.testers.runNixOSTest {
  name = "initrd-unlock";
  globalTimeout = 1800;

  nodes.air = {
    services.vwifi.server = {
      enable = true;
      ports.tcp = vwifiPort;
      openFirewall = true;
    };
  };

  nodes.ap =
    { pkgs, nodes, ... }:
    {
      services.vwifi = {
        module = {
          enable = true;
          macPrefix = "74:F8:F6:00:01";
        };
        client = {
          enable = true;
          serverAddress = nodes.air.networking.primaryIPAddress;
          serverPort = vwifiPort;
        };
      };
      services.hostapd = {
        enable = true;
        radios.wlan0 = {
          band = "2g";
          channel = 1;
          networks.wlan0 = {
            inherit ssid;
            authentication = {
              mode = "wpa2-sha1";
              wpaPassword = psk;
            };
          };
        };
      };
      networking.interfaces.wlan0.ipv4.addresses = [
        {
          address = apAddress;
          prefixLength = 24;
        }
      ];
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          port = 0;
          interface = "wlan0";
          bind-dynamic = true;
          dhcp-range = [ "${lease},${lease},1h" ];
        };
      };
      networking.firewall.interfaces.wlan0.allowedUDPPorts = [ 67 ];
      # the "Tor client": a SOCKS5 proxy on Tor's port that finds the onion
      # in /etc/hosts
      networking.hosts = {
        ${lease} = [ onion ];
        # where remote-unlock awaits the booted system
        ${nodes.machine.networking.primaryIPAddress} = [ "machine.r" ];
      };
      systemd.services.socks = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${lib.getExe pkgs.microsocks} -i 127.0.0.1 -p 9050";
      };
      environment.systemPackages = [
        pkgs.iw
        pkgs.netcat
        (pkgs.callPackage ../../tools/remote-unlock/package.nix { inherit pass; })
      ];
      # the flake checkout remote-unlock reads the host keys from
      environment.etc = {
        "flake/vars/per-machine/machine/initrd-unlock-ssh/ssh_host_ed25519_key.pub/value".source =
          ./test/initrd_ssh_host_ed25519_key.pub;
        "flake/vars/per-machine/machine/ssh/ssh.id_ed25519.pub/value".source =
          ./test/ssh_host_ed25519_key.pub;
      };
    };

  nodes.machine =
    {
      config,
      lib,
      nodes,
      ...
    }:
    let
      # the initrd-wifi generator, run on the test's prompts
      wifiConf = pkgs.runCommand "initrd-wifi-test" { } ''
        mkdir -p $out prompts
        printf %s ${lib.escapeShellArg ssid} >prompts/ssid
        printf '%s\n' ${lib.escapeShellArg psk} >prompts/psk
        : >prompts/extra-networks
        export prompts=$PWD/prompts
        ${config.secrets.store.initrd-wifi.generate { inherit pkgs; }}
      '';
      vwifi = pkgs.vwifi;
    in
    {
      imports = [
        # secrets.store without its backends: the files are the test keys
        {
          options.secrets.store = lib.mkOption {
            type = lib.types.attrsOf (
              lib.types.submodule {
                freeformType = lib.types.attrsOf lib.types.anything;
                options.files = lib.mkOption {
                  type = lib.types.attrsOf (
                    lib.types.submodule {
                      freeformType = lib.types.attrsOf lib.types.anything;
                      options.path = lib.mkOption { type = lib.types.str; };
                    }
                  );
                };
              }
            );
          };
        }
        ./default.nix
      ];

      virtualisation = {
        emptyDiskImages = [ 512 ];
        useBootLoader = true;
        # Booting off the encrypted disk requires an available init script
        mountHostNixStore = true;
        useEFIBoot = true;
      };
      boot.loader.systemd-boot.enable = true;
      environment.systemPackages = [ pkgs.cryptsetup ];

      specialisation.boot-luks.configuration = {
        boot.initrd.luks.devices = lib.mkVMOverride {
          cryptroot.device = "/dev/vdb";
        };
        virtualisation.rootDevice = "/dev/mapper/cryptroot";
      };

      # The initrd's wifi: a hwsim radio, its frames relayed by vwifi-client
      # to air over eth1, which gets a static address and no DHCP (it must
      # not be a way to the initrd). The radio comes from vwifi, not from
      # the module's default radios: those would have the MACs of ap's.
      boot.initrd.kernelModules = [ "mac80211_hwsim" ];
      boot.kernelParams = [ "mac80211_hwsim.radios=0" ];
      boot.initrd.systemd.network.networks."05-eth1" = {
        matchConfig.Name = "eth1";
        address = [ "${nodes.machine.networking.primaryIPAddress}/24" ];
        linkConfig.RequiredForOnline = "no";
      };
      boot.initrd.systemd.storePaths = [
        "${vwifi}/bin/vwifi-add-interfaces"
        "${vwifi}/bin/vwifi-client"
      ];
      boot.initrd.systemd.services = {
        test-vwifi-radio = {
          wantedBy = [ "initrd.target" ];
          after = [ "systemd-modules-load.service" ];
          unitConfig.DefaultDependencies = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${vwifi}/bin/vwifi-add-interfaces 1 74:F8:F6:00:02";
          };
        };
        test-vwifi-client = {
          wantedBy = [ "initrd.target" ];
          after = [
            "test-vwifi-radio.service"
            "systemd-networkd.service"
          ];
          unitConfig = {
            DefaultDependencies = false;
            StartLimitIntervalSec = 0;
          };
          serviceConfig = {
            ExecStart = "${vwifi}/bin/vwifi-client ${nodes.air.networking.primaryIPAddress} --port ${toString vwifiPort}";
            Restart = "always";
            RestartSec = 1;
          };
        };
        # what udev did on aergia: rename the wifi link after
        # initrd-wifi has started a wpa_supplicant on it
        test-rename-wifi = {
          wantedBy = [ "initrd.target" ];
          after = [
            "initrd-wifi.service"
            "test-vwifi-radio.service"
          ];
          unitConfig.DefaultDependencies = false;
          serviceConfig.Type = "oneshot";
          script = ''
            sleep 5
            for _ in $(seq 20); do
              ip link set dev wlan0 down && ip link set dev wlan0 name wlrenamed0 && exit 0
              sleep 0.5
            done
            exit 1
          '';
        };
      };

      # see the top: ap's stand-in Tor client reaches the sshd directly
      boot.initrd.network.ssh.extraConfig = ''
        ListenAddress 0.0.0.0
      '';

      users.users.root.openssh.authorizedKeys.keys = [ (lib.fileContents ./test/client_ed25519.pub) ];
      services.openssh = {
        enable = true;
        hostKeys = [
          {
            path = "/etc/ssh/test_host_ed25519_key";
            type = "ed25519";
          }
        ];
      };
      environment.etc."ssh/test_host_ed25519_key" = {
        source = ./test/ssh_host_ed25519_key;
        mode = "0600";
      };

      # plain files outside the store, like the activation secrets below
      # /etc/secrets: the bootloader install appends them to the initrd
      # (a mode makes them copies, not symlinks into /etc/static)
      environment.etc = {
        "test-secrets/initrd_ssh_host_ed25519_key" = {
          source = ./test/initrd_ssh_host_ed25519_key;
          mode = "0400";
        };
        "test-secrets/hs_ed25519_secret_key" = {
          source = ./test/hs_ed25519_secret_key;
          mode = "0400";
        };
        "test-secrets/wpa_supplicant.conf" = {
          source = "${wifiConf}/wpa_supplicant.conf";
          mode = "0400";
        };
      };
      secrets.store = {
        initrd-unlock-ssh.files.ssh_host_ed25519_key.path = "/etc/test-secrets/initrd_ssh_host_ed25519_key";
        initrd-unlock-tor.files.hs_ed25519_secret_key.path = "/etc/test-secrets/hs_ed25519_secret_key";
        initrd-wifi.files."wpa_supplicant.conf".path = "/etc/test-secrets/wpa_supplicant.conf";
      };
    };

  testScript =
    { nodes, ... }:
    let
      boot-luks = nodes.machine.specialisation.boot-luks.configuration.system.build.toplevel;
      pw = pkgs.writeText "pw" passphrase;
    in
    ''
      import time

      # ServerAlive: the initrd can drop its wifi before sshd-session dies,
      # then no FIN arrives and ssh would wait for the 900 s driver timeout
      ssh = (
          "ssh -o UserKnownHostsFile=/root/known_hosts -o StrictHostKeyChecking=yes "
          + "-o BatchMode=yes -o ConnectTimeout=10 "
          + "-o ServerAliveInterval=2 -o ServerAliveCountMax=3 root@${lease}"
      )
      ssh_booted = "ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@machine.r"
      pw = "${pw}"

      air.start()
      air.wait_for_unit("vwifi-server.service")
      air.wait_for_open_port(${toString vwifiPort})
      ap.start()
      machine.start()
      ap.wait_for_unit("vwifi-client.service")
      ap.wait_for_unit("hostapd.service")
      ap.wait_for_unit("socks.service")
      ap.succeed("mkdir -p /tmp/ru")
      ap.succeed(
          "install -D -m 600 ${./test/client_ed25519} /root/.ssh/id_ed25519",
          "echo '${lease} '$(cat ${./test/initrd_ssh_host_ed25519_key.pub}) >/root/known_hosts",
      )

      with subtest("set up the LUKS root"):
          machine.wait_for_unit("multi-user.target")
          machine.succeed(
              "echo -n ${passphrase} | cryptsetup luksFormat -q --iter-time=1 /dev/vdb -",
              "echo -n ${passphrase} | cryptsetup luksOpen -q /dev/vdb cryptroot",
              "mkfs.ext4 -q /dev/mapper/cryptroot",
              # a generation of the system profile, as deploy makes it: the
              # bootloader install appends the initrd secrets to those
              "nix-env -p /nix/var/nix/profiles/system --set ${boot-luks}",
              "${boot-luks}/bin/switch-to-configuration boot",
              "sync",
          )
          machine.crash()
          machine.start(allow_reboot=True)

      with subtest("the console still asks"):
          machine.wait_for_console_text("Please enter passphrase for disk cryptroot")

      with subtest("the initrd joins the wifi and gets its address by DHCP there"):
          ap.wait_until_succeeds("ping -c1 -W2 ${lease}", timeout=300)
          assert "dev wlan0" in ap.succeed("ip route get ${lease}")
          ap.succeed("iw dev wlan0 station dump | grep -i 'Station 74:f8:f6:00:02'")
          ap.wait_until_succeeds("nc -z -w 3 ${lease} 22", timeout=60)

      with subtest("initrd-wifi followed the rename"):
          out = ap.succeed(f"{ssh} journalctl -u initrd-wifi")
          assert "starting wpa_supplicant on wlan0" in out, out
          assert "starting wpa_supplicant on wlrenamed0" in out, out
          ap.succeed(f"{ssh} ip -4 addr show dev wlrenamed0 | grep -F ${lease}")

      with subtest("the initrd's clock comes from the RTC"):
          t = int(ap.succeed(f"{ssh} date +%s").strip())
          assert abs(t - time.time()) < 300, f"initrd clock {t}, host {time.time()}"

      with subtest("tor runs the onion service with the key from the vars"):
          ap.wait_until_succeeds(f"{ssh} systemctl is-active initrd-tor.service", timeout=60)
          ap.wait_until_succeeds(f"{ssh} cat /run/initrd-tor/onion/hostname", timeout=60)
          name = ap.succeed(f"{ssh} cat /run/initrd-tor/onion/hostname").strip()
          assert name == "${onion}", name
          ap.succeed(f"{ssh} journalctl -u initrd-tor | grep -F 'initrd clock:'")
          # grep on ap: once the test driver never returned from taking the
          # whole tor journal as output (cause not found)
          ap.fail(f"{ssh} journalctl -u initrd-tor | grep -F '[err]'")
          # the onion's target: the initrd sshd on 127.0.0.1:22
          banner = ap.succeed(f"{ssh} \"bash -c 'exec 3<>/dev/tcp/127.0.0.1/22; head -c 8 <&3'\"")
          assert banner.startswith("SSH-2.0-"), banner

      with subtest("a wrong passphrase is rejected and leaves the prompt"):
          out = ap.fail(f"echo wrong | {ssh} initrd-unlock 2>&1")
          assert "passphrase rejected" in out, out

      with subtest("the right one boots"):
          status, out = ap.execute(f"echo ${passphrase} | {ssh} initrd-unlock 2>&1")
          assert status in (0, 255), out
          machine.wait_for_unit("multi-user.target")
          assert "/dev/mapper/cryptroot on / type ext4" in machine.succeed("mount")

      with subtest("stage 2 has neither the initrd's network nor wpa_supplicant nor tor nor the onion key"):
          machine.fail("ip addr | grep -F ${lease}")
          # the initrd left the wifi link down (the test VM's stage 2
          # dhcpcd brings it up again, so check the initrd's networkd)
          machine.succeed("journalctl -b -o cat -t systemd-networkd | grep -F 'wlrenamed0: Link DOWN'")
          machine.fail("pgrep -x wpa_supplicant")
          machine.fail("test -e /run/initrd-tor")
          machine.fail("pgrep -x tor")

      with subtest("remote-unlock's private tor: gone with its directory after the bootstrap timeout"):
          out = ap.fail(
              f"TMPDIR=/tmp/ru remote-unlock --flake /etc/flake --stdin --tor-timeout 5 machine <{pw} 2>&1"
          )
          assert "starting a private tor" in out and "tor did not bootstrap within 5s" in out, out
          assert "${onion}" not in out, out
          ap.succeed("test -z \"$(ls -A /tmp/ru)\"")
          ap.fail("pgrep -x tor")

      with subtest("remote-unlock's private tor: gone with its directory after SIGTERM"):
          ap.succeed(
              f"systemd-run --unit ru-term -E TMPDIR=/tmp/ru -p StandardInput=file:{pw}"
              + " remote-unlock --flake /etc/flake --stdin machine"
          )
          ap.wait_until_succeeds("pgrep -x tor")
          ap.succeed("ls /tmp/ru/*/tor.log")
          # only the script gets the signal, its trap has to take tor down
          ap.succeed("systemctl kill -s TERM --kill-whom=main ru-term")
          ap.wait_until_fails("pgrep -x tor", timeout=30)
          ap.wait_until_succeeds("test -z \"$(ls -A /tmp/ru)\"", timeout=30)

      with subtest("remote-unlock with TOR_SOCKS and pass: unlock over the wifi after a reboot, wait for the booted system"):
          ap.succeed("rm -f /tmp/pass.log")
          ap.succeed(
              "systemd-run --unit remote-unlock -E TOR_SOCKS=127.0.0.1:9050"
              + " remote-unlock --flake /etc/flake machine"
          )
          ap.wait_until_succeeds("journalctl -u remote-unlock | grep -F 'using the Tor SOCKS proxy 127.0.0.1:9050'")
          ap.execute(f"{ssh_booted} systemctl reboot")
          machine.connected = False
          machine.wait_for_unit("multi-user.target")
          ap.wait_until_succeeds("journalctl -u remote-unlock | grep -F 'machine is up'", timeout=300)
          ap.succeed("journalctl -u remote-unlock | grep -F 'waiting for the initrd onion of machine'")
          ap.succeed("journalctl -u remote-unlock | grep -F 'answering: Please enter passphrase'")
          ap.fail("journalctl -u remote-unlock | grep -F '${passphrase}'")
          ap.fail("journalctl -u remote-unlock | grep -F '${onion}'")
          ap.fail("journalctl -u remote-unlock | grep -F 'starting a private tor'")
          # one decrypt: the bulk key first, the onion and the passphrase with it
          calls = ap.succeed("cat /tmp/pass.log").splitlines()
          assert calls[0] == "bulk-operations/age-key bulk=", calls
          assert len(calls) == 3 and all(c.split(" bulk=")[1] for c in calls[1:]), calls
          assert {c.split()[0] for c in calls[1:]} == {
              "clan-vars/per-machine/machine/initrd-unlock-tor/hostname",
              "admin/machine/luks",
          }, calls
          assert "/dev/mapper/cryptroot on / type ext4" in machine.succeed("mount")
    '';
}
