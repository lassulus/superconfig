# NixOS test of configs/initrd-unlock (and tools/remote-unlock): a LUKS
# root unlocked over ssh from the initrd. hub is the DHCP server of the LAN
# and the machine lass unlocks from.
#
# Offline, so Tor cannot bootstrap: the test checks that the initrd's tor
# runs with the onion key from the vars (the onion name it derives is the
# public var) and serves the initrd sshd, which listens on 127.0.0.1 for
# it. To reach that sshd from hub the test adds a LAN ListenAddress, and a
# SOCKS5 proxy on hub (TOR_SOCKS) stands in for the Tor client: it resolves
# the onion name to the initrd's LAN address. remote-unlock's private tor
# is started and cleaned up (on its bootstrap timeout and on SIGTERM), but
# never bootstraps. Not tested: Tor bootstrapping and publishing the onion
# service, connections through the Tor network, wifi (QEMU has none, the
# initrd's wpa_supplicant never starts here). The keys in ./test are for
# this test only.
{ pkgs }:
let
  inherit (pkgs) lib;
  # what the DHCP server hands out, the initrd's address
  lease = "192.168.1.100";
  passphrase = "supersecret";
  onion = lib.fileContents ./test/onion-hostname;
in
pkgs.testers.runNixOSTest {
  name = "initrd-unlock";
  globalTimeout = 1800;

  nodes.hub =
    { pkgs, nodes, ... }:
    {
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          port = 0;
          interface = "eth1";
          bind-interfaces = true;
          dhcp-range = [ "${lease},${lease},1h" ];
        };
      };
      networking.firewall.allowedUDPPorts = [ 67 ];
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
        pkgs.netcat
        (pkgs.callPackage ../../tools/remote-unlock/package.nix { pass = pkgs.emptyDirectory; })
      ];
      # the flake checkout remote-unlock reads the onion and host keys from
      environment.etc = {
        "flake/vars/per-machine/machine/initrd-unlock-tor/hostname/value".source = ./test/onion-hostname;
        "flake/vars/per-machine/machine/initrd-unlock-ssh/ssh_host_ed25519_key.pub/value".source =
          ./test/initrd_ssh_host_ed25519_key.pub;
        "flake/vars/per-machine/machine/ssh/ssh.id_ed25519.pub/value".source =
          ./test/ssh_host_ed25519_key.pub;
      };
    };

  nodes.machine =
    { lib, ... }:
    {
      imports = [
        # clan vars without clan: the files are the test keys
        {
          options.clan.core.vars.generators = lib.mkOption {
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

      # see the top: hub's stand-in Tor client reaches the sshd on the LAN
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

      # plain files outside the store, like clan's activation secrets below
      # /etc/secret-vars: the bootloader install appends them to the initrd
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
          text = "";
          mode = "0400";
        };
      };
      clan.core.vars.generators = {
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

      ssh = (
          "ssh -o UserKnownHostsFile=/root/known_hosts -o StrictHostKeyChecking=yes "
          + "-o BatchMode=yes -o ConnectTimeout=10 root@${lease}"
      )
      ssh_booted = "ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@machine.r"
      pw = "${pw}"

      start_all()
      hub.wait_for_unit("socks.service")
      hub.succeed("mkdir -p /tmp/ru")
      hub.succeed(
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

      with subtest("the initrd's sshd is up, the LAN reaches it only through the test's extra ListenAddress"):
          hub.wait_until_succeeds("nc -z -w 3 ${lease} 22", timeout=300)

      with subtest("the initrd's clock comes from the RTC"):
          t = int(hub.succeed(f"{ssh} date +%s").strip())
          assert abs(t - time.time()) < 300, f"initrd clock {t}, host {time.time()}"

      with subtest("tor runs the onion service with the key from the vars"):
          hub.wait_until_succeeds(f"{ssh} systemctl is-active initrd-tor.service", timeout=60)
          hub.wait_until_succeeds(f"{ssh} cat /run/initrd-tor/onion/hostname", timeout=60)
          name = hub.succeed(f"{ssh} cat /run/initrd-tor/onion/hostname").strip()
          assert name == "${onion}", name
          hub.succeed(f"{ssh} journalctl -u initrd-tor | grep -F 'initrd clock:'")
          out = hub.succeed(f"{ssh} journalctl -u initrd-tor")
          assert "[err]" not in out, out
          # the onion's target: the initrd sshd on 127.0.0.1:22
          banner = hub.succeed(f"{ssh} \"bash -c 'exec 3<>/dev/tcp/127.0.0.1/22; head -c 8 <&3'\"")
          assert banner.startswith("SSH-2.0-"), banner

      with subtest("a wrong passphrase is rejected and leaves the prompt"):
          out = hub.fail(f"echo wrong | {ssh} initrd-unlock 2>&1")
          assert "passphrase rejected" in out, out

      with subtest("the right one boots"):
          status, out = hub.execute(f"echo ${passphrase} | {ssh} initrd-unlock 2>&1")
          assert status in (0, 255), out
          machine.wait_for_unit("multi-user.target")
          assert "/dev/mapper/cryptroot on / type ext4" in machine.succeed("mount")

      with subtest("stage 2 has neither the initrd's network nor tor nor the onion key"):
          machine.fail("ip addr | grep -F ${lease}")
          machine.fail("test -e /run/initrd-tor")
          machine.fail("pgrep -x tor")

      with subtest("remote-unlock's private tor: gone with its directory after the bootstrap timeout"):
          out = hub.fail(
              f"TMPDIR=/tmp/ru remote-unlock --flake /etc/flake --stdin --tor-timeout 5 machine <{pw} 2>&1"
          )
          assert "starting a private tor" in out and "tor did not bootstrap within 5s" in out, out
          hub.succeed("test -z \"$(ls -A /tmp/ru)\"")
          hub.fail("pgrep -x tor")

      with subtest("remote-unlock's private tor: gone with its directory after SIGTERM"):
          hub.succeed(
              f"systemd-run --unit ru-term -E TMPDIR=/tmp/ru -p StandardInput=file:{pw}"
              + " remote-unlock --flake /etc/flake --stdin machine"
          )
          hub.wait_until_succeeds("pgrep -x tor")
          hub.succeed("ls /tmp/ru/*/tor.log")
          # only the script gets the signal, its trap has to take tor down
          hub.succeed("systemctl kill -s TERM --kill-whom=main ru-term")
          hub.wait_until_fails("pgrep -x tor", timeout=30)
          hub.wait_until_succeeds("test -z \"$(ls -A /tmp/ru)\"", timeout=30)

      with subtest("remote-unlock with TOR_SOCKS: unlock after a reboot, wait for the booted system"):
          hub.succeed(
              f"systemd-run --unit remote-unlock -E TOR_SOCKS=127.0.0.1:9050 -p StandardInput=file:{pw}"
              + " remote-unlock --flake /etc/flake --stdin machine"
          )
          hub.wait_until_succeeds("journalctl -u remote-unlock | grep -F 'using the Tor SOCKS proxy 127.0.0.1:9050'")
          hub.execute(f"{ssh_booted} systemctl reboot")
          machine.connected = False
          machine.wait_for_unit("multi-user.target")
          hub.wait_until_succeeds("journalctl -u remote-unlock | grep -F 'machine is up'", timeout=300)
          hub.succeed("journalctl -u remote-unlock | grep -F 'answering: Please enter passphrase'")
          hub.fail("journalctl -u remote-unlock | grep -F '${passphrase}'")
          hub.fail("journalctl -u remote-unlock | grep -F 'starting a private tor'")
          assert "/dev/mapper/cryptroot on / type ext4" in machine.succeed("mount")
    '';
}
