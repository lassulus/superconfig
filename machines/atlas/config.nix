{
  self,
  config,
  pkgs,
  lib,
  ...
}:
{
  imports = [
    ../../configs
    ../../configs/desktops/sway/default.nix
    ../../configs/pipewire.nix
    ../../configs/bluetooth.nix
    ../../configs/network-manager.nix
    ../../configs/retiolum.nix
    # build farm (configs/nix-farm): builds for it, uses it as remote builder
    ../../configs/nix-farm/builder.nix
    # builds for Mic92's CI (tribuchet hub on eve)
    ../../configs/nix-farm/tribuchet-worker.nix
    # shared browser sessions (browser.lassul.us through neoprism)
    ../../configs/services/browser-sessions/host.nix
    ../../configs/steam.nix
    ./cast.nix
    ./llm.nix
    self.wrapperModules.workspace-manager
  ];

  # the root fs is xerxes', installed with 25.05
  system.stateVersion = "25.05";

  lass.workspace-manager.enable = true;

  # run in an Xbox Series game dump folder (the RX 6800 XT is RDNA 2)
  environment.systemPackages = [ self.packages.${pkgs.stdenv.hostPlatform.system}.victory-xmem ];

  nix.settings.trusted-users = [
    "root"
    "lass"
  ];

  # slopulus on coaxmetal manages atlas; merges with the keys from configs/default.nix
  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOdxrE1taDjoPXX5aoz63u9vy48avCmniEmGnkpb0y3C hermes@coaxmetal"
  ];

  # The desktop runs as a separate games user, not lass: no password (greetd
  # logs it in, there is nothing to unlock), not in wheel. It gets lass's ssh
  # keys, so `sunray games@atlas` can approve pairings in its session.
  users.users.games = {
    isNormalUser = true;
    extraGroups = [
      "audio"
      "bluetooth"
      "dialout"
      "fuse"
      "input"
      "networkmanager"
      "pipewire"
      "tor"
      "video"
    ];
    openssh.authorizedKeys.keys = config.users.users.mainUser.openssh.authorizedKeys.keys;
  };
  # Sunshine runs in the games session and reads its server key
  lass.sunshine.user = config.users.users.games.name;
  # no farm or tribuchet builds while someone plays
  lass.nix-farm.pauseWhileStreaming = true;

  # Autostart straight into sway: greetd logs the games user in on boot with no
  # prompt and execs sway (a login shell so the wrapped sway + session env from
  # programs.sway are on PATH). initial_session makes it a real user session
  # (logind class user, not greeter), so polkit treats processes of the user
  # (noctalia's shutdown button) as local and active. default_session runs
  # the same command after sway exits, so there is no greeter (that session
  # is class greeter again until the next boot).
  # Virtual screen: without any output sway aborts when a window maps (sway
  # issue 8811, TV off), and sunray needs a screen to stream.
  # GPU: wlroots renders on the first of WLR_DRM_DEVICES, so the RX 6800 XT
  # goes first. Otherwise sway picks the iGPU (boot VGA), clients default to
  # it too, and a game rendering there (Electron's GPU process) saturates
  # it, so the desktop and the Sunshine stream lag. The by-path names
  # contain colons, the list separator, hence resolved to cardN.
  services.greetd =
    let
      card = pci: "$(readlink -f /dev/dri/by-path/pci-${pci}-card)";
      session = {
        command = "${lib.getExe pkgs.bash} --login -c 'WLR_DRM_DEVICES=${card "0000:03:00.0"}:${card "0000:19:00.0"} WLR_BACKENDS=drm,libinput,headless WLR_HEADLESS_OUTPUTS=1 sway'";
        user = config.users.users.games.name;
      };
    in
    {
      enable = true;
      settings.initial_session = session;
      settings.default_session = session;
    };
  # 4K like lass's external monitor on ignavia (AORUS FO32U2), so the
  # Moonlight desktop is not upscaled from 1080p there
  environment.etc."sway/config.d/virtual-screen.conf".text = ''
    output HEADLESS-1 mode 3840x2160@60Hz
  '';

  # Always on (home gaming/build box, LAN via the fiber card): no idle lock,
  # suspend or poweroff
  systemd.user.services.swayidle.enable = false;
  # no screen lock either: not before sleep, on loginctl lock-session or via
  # the sway lock keybindings
  lass.noctalia.settings.lockscreen.enabled = false;
}
