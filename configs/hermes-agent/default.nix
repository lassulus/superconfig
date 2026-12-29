{
  self,
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  # The package's override arguments do not reach its uv2nix python set, only
  # the uv2nix it is built with: wrap loadWorkspace so the workspace overlay
  # patches the hermes-agent wheel source. A patch that stops applying fails
  # the build.
  patchHermesWheel =
    uv2nix:
    lib.recursiveUpdate uv2nix {
      lib.workspace.loadWorkspace =
        args:
        let
          workspace = uv2nix.lib.workspace.loadWorkspace args;
        in
        workspace
        // {
          mkPyprojectOverlay =
            overlayArgs:
            lib.composeExtensions (workspace.mkPyprojectOverlay overlayArgs) (
              _final: prev:
              # pm-runtime.nix loads a second workspace without hermes-agent.
              lib.optionalAttrs (prev ? hermes-agent) {
                hermes-agent = prev.hermes-agent.overrideAttrs (old: {
                  patches = (old.patches or [ ]) ++ [
                    ./hermes-cron-matrix-dm-seed.patch
                    ./hermes-oauth-alias-bridge-args.patch
                    (hermesPatch ./hermes-voice-parallel-turns.patch "wheel"
                      "^b/(agent|gateway|hermes_cli|tui_gateway)/"
                    )
                    (hermesPatch ./hermes-voice-call-in-chat.patch "wheel"
                      "^b/(agent|gateway|hermes_cli|speech|tui_gateway)/"
                    )
                    (hermesPatch ./hermes-voice-call-tasks.patch "wheel" "^b/(agent|gateway|hermes_cli|tui_gateway)/")
                    (hermesPatch ./hermes-matrix-mention-on-prompts.patch "wheel" "^b/(gateway|plugins)/")
                    (hermesPatch ./hermes-sethome-managed.patch "wheel" "^b/gateway/")
                    (hermesPatch ./hermes-matrix-single-client.patch "wheel" "^b/(cron|gateway)/")
                    # Opus/Sonnet 5.6 (mandatory thinking, pricing): agent/ and tests/ of
                    # upstream f586bcb2; stops applying once the input has it.
                    (hermesPatch ./hermes-opus-5-6.patch "wheel" "^b/agent/")
                  ];
                });
              }
            );
        };
    };

  # The Webapp bundle (hermes-webapp) is its own derivation, which the package
  # builds with its callPackage argument from nix/webapp.nix: patch it there.
  patchHermesWebapp =
    callPackage: fn: args:
    let
      drv = callPackage fn args;
    in
    if builtins.isPath fn && baseNameOf fn == "webapp.nix" then
      drv.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          (hermesPatch ./hermes-voice-parallel-turns.patch "webapp" "^b/apps/")
          (hermesPatch ./hermes-assist-hooks.patch "webapp" "^b/apps/")
          (hermesPatch ./hermes-voice-start-chime.patch "webapp" "^b/apps/")
          (hermesPatch ./hermes-voice-call-in-chat.patch "webapp" "^b/apps/")
          (hermesPatch ./hermes-voice-call-tasks.patch "webapp" "^b/apps/")
          (hermesPatch ./hermes-assist-call-screen.patch "webapp" "^b/apps/")
        ];
      })
    else
      drv;

  # A change on the hermes tree, tests and docs included; the wheel takes its
  # Python files and the Webapp its renderer files (by the b/ path of each
  # `diff --git` header). Neither source has the test files.
  hermesPatch =
    patch: part: pathRegex:
    pkgs.runCommand "${lib.removeSuffix ".patch" (baseNameOf patch)}-${part}.patch" { } ''
      awk '/^diff --git /{keep = $4 ~ "${pathRegex}" && $4 !~ "[.]test[.]"} keep' \
        ${patch} > $out
    '';

  # Matrix DM cron briefs are seeded under the group session key, so the
  # in-thread reply never sees the brief (hermes-agent#141429); drop once
  # upstream fixes #141429.
  # On Anthropic OAuth the tool catalog names session_search by its wire
  # alias chat_history_lookup, which tool_describe/tool_call did not map
  # back (local fix, not upstream).
  # GPT-Live voice chat in the Webapp ran each delegation as a turn on the
  # open chat, on the session's model (Opus): one-word requests took 4-15 s,
  # a new delegation interrupted the running one ("Operation interrupted",
  # its answer lost), and a minute of browser work held up the conversation.
  # Each delegation now runs as its own side agent (prompt.voice, the /bg
  # machinery) on auxiliary.voice_chat with reasoning off, in parallel with
  # the chat and with each other; after 2 s the voice quietly learns that it
  # continues in the background (spoken, that notice held up the result
  # behind it) and speaks the result, error or question when it lands.
  # Every delegation (with whether a turn was started, and a pending line
  # when its outcome is 10 s late), every Live data-channel error and server
  # event type the renderer does not handle, what the user and the voice
  # said (from their first word), every result handed to the voice (whether
  # it went out, and when it reached the model), every background notice and
  # every call end gets one line in the gateway's log, so a stalled call can
  # be diagnosed (local, not upstream).
  # The Assist Android app (tools/assist) hosts the Webapp: a GPT-Live call
  # tells it to keep the app in the foreground, and its assist gesture starts
  # a call (hermes-assist-hooks.patch, local). A rising chime marks the
  # moment a GPT-Live call listens (hermes-voice-start-chime.patch, local).
  # A call is saved into its chat: a fresh draft's chat is created when the
  # call starts, every delegation's request and answer and every settled
  # spoken line become rows of the chat (between its turns), switching
  # chats no longer ends the call, the assist gesture (headset button)
  # during a call hangs it up, and so does a spoken "hang up" once the
  # voice has said goodbye (hermes-voice-call-in-chat.patch, local;
  # upstream PR 157882 records calls server-side instead, only its row shape
  # is taken).
  # A call's delegations share one task list: each records what it starts
  # (itself, delegate_task, background processes with their handles) and
  # every later one gets the list, so none claims nothing runs or starts a
  # duplicate; a background process outlives its delegation (upstream's
  # persist_on_release) and its end is spoken or lands in the chat
  # (hermes-voice-call-tasks.patch, local).
  # The Assist app's call screen shows the call's state and mute, which the
  # page reports, and mutes and hangs up through the page; its hang-up never
  # starts a call (hermes-assist-call-screen.patch, local).
  # Clarify and approval prompts on Matrix mention the room's allowed users
  # when MATRIX_MENTION_ON_PROMPTS is set, so a user whose push rules only
  # push mentions from the bot still gets pinged for decisions; the clarify
  # card is marked as a decision prompt like its text fallback already was
  # (hermes-matrix-mention-on-prompts.patch, local).
  # /sethome on a NixOS-managed instance replied "home set" but save_config
  # refuses in managed mode, so the home channel was gone after the next
  # restart; it now writes just platforms.<p>.home_channel into config.yaml,
  # which the activation's deep merge keeps (hermes-sethome-managed.patch,
  # local).
  # `hermes cron run` and `hermes send` beside the running gateway opened a
  # second Matrix client on its device and crypto store, after which nobody
  # could decrypt the gateway's messages: cron deliveries now go through the
  # gateway's delivery queue, any other Matrix send outside it is refused
  # (hermes-matrix-single-client.patch, local; drop once upstream fixes
  # hermes-agent#102181).
  package =
    self.inputs.hermes-agent.packages.${pkgs.stdenv.hostPlatform.system}.default.override
      (old: {
        uv2nix = patchHermesWheel old.uv2nix;
        callPackage = patchHermesWebapp old.callPackage;
      });

  # The gateway exits 1 on any SIGTERM it was not told about beforehand, so
  # every systemctl stop/restart (each deploy) ended as "Failed with result
  # 'exit-code'" and fired SystemdUnitFailed. `hermes gateway stop` announces
  # itself with a planned-stop marker first; systemd runs ExecStop before it
  # sends SIGTERM, so write the same marker for $MAINPID here. Real crashes
  # still exit 1. Drop once upstream ships it (NousResearch/hermes-agent
  # issue 42517, PR 24351) and the NixOS module uses it.
  plannedStop =
    package:
    "${pkgs.writeShellScript "hermes-planned-stop" ''
      [ -n "''${MAINPID:-}" ] || exit 0
      exec ${package.passthru.hermesVenv}/bin/python3 -c \
        'import os; from gateway.status import write_planned_stop_marker; write_planned_stop_marker(int(os.environ["MAINPID"]))'
    ''}";

  upstreamModule =
    let
      # flake-parts wraps the module function in nested { imports = [ … ]; }.
      unwrap =
        m:
        if lib.isFunction m then
          m
        else
          assert lib.length m.imports == 1;
          unwrap (lib.head m.imports);
    in
    unwrap self.inputs.hermes-agent.nixosModules.default;

  # services.hermes-agent is a singleton (unit hermes-agent, activation script
  # hermes-agent-setup, everything read off config.services.hermes-agent). An
  # instance calls the upstream module function with its own config and
  # options in place of services.hermes-agent, so it has every upstream option
  # and default, and `output` holds the NixOS config upstream produces for it
  # (properties resolved). The config below copies that out, with the unit
  # and the activation script renamed.
  instanceModule =
    {
      name,
      config,
      options,
      ...
    }:
    let
      upstream = upstreamModule {
        inherit lib pkgs;
        config = nixos.config // {
          services = nixos.config.services // {
            hermes-agent = config;
          };
        };
        options = nixos.options // {
          services = nixos.options.services // {
            hermes-agent = options;
          };
        };
      };
    in
    {
      options = upstream.options.services.hermes-agent // {
        initialSettings = lib.mkOption {
          type = lib.types.nullOr (pkgs.formats.json { }).type;
          default = null;
          description = ''
            Non-null lets the bot own its config.yaml: these settings are
            written once, after that it changes them itself with `hermes
            config set` and someone in its chat sends /restart. Keys in
            `settings` and variables in `environment` still win on every
            deploy, so they only hold what must stay in Nix. Without any
            `environment` and `environmentFiles` the bot owns its .env too.
          '';
        };
        output = lib.mkOption {
          type = lib.types.lazyAttrsOf lib.types.anything;
          internal = true;
          readOnly = true;
        };
      };
      config = {
        enable = lib.mkDefault true;
        package = lib.mkDefault package;
        user = lib.mkDefault "hermes-${name}";
        group = lib.mkDefault "hermes-${name}";
        stateDir = lib.mkDefault "/var/lib/hermes-${name}";
        # upstream merges mcpServers into services.hermes-agent.settings
        settings = lib.mkIf (config.output ? services) config.output.services.hermes-agent.settings;
        output = upstream.config;
      };
    };

  # Adds the keys of initialSettings that config.yaml does not have, once: the
  # stamp file keeps later deploys from bringing back a key the bot removed.
  addInitialSettings = pkgs.writers.writePython3 "hermes-initial-settings" {
    libraries = [ pkgs.python3Packages.ruamel-yaml ];
  } ./initial-settings.py;

  nixos = { inherit config options; };
  forInstances = f: lib.mkMerge (lib.mapAttrsToList f config.lass.hermes.instances);

  # The parts of an instance's output copied below; `true` copies the subtree.
  copied = {
    assertions = true;
    environment = true;
    services.hermes-agent.settings = true;
    system.activationScripts.hermes-agent-setup = true;
    systemd = {
      services.hermes-agent = true;
      services.hermes-backend = true;
      tmpfiles = true;
    };
    users = true;
    virtualisation = true;
    warnings = true;
  };
  notCopied =
    copied: output:
    lib.concatLists (
      lib.mapAttrsToList (
        n: v:
        if !copied ? ${n} then
          [ n ]
        else if copied.${n} == true then
          [ ]
        else
          map (p: "${n}.${p}") (notCopied copied.${n} v)
      ) output
    );
in
{
  imports = [ upstreamModule ];

  options.lass.hermes.instances = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule instanceModule);
    default = { };
    description = ''
      Hermes gateways, any number per host, each with the options of
      services.hermes-agent. Defaults: user and group hermes-<name>,
      stateDir /var/lib/hermes-<name>; the unit is hermes-<name>.service.
    '';
  };

  config = lib.mkMerge [
    {
      services.hermes-agent.package = package;
      systemd.services.hermes-agent = lib.mkIf config.services.hermes-agent.enable {
        serviceConfig.ExecStop = plannedStop config.services.hermes-agent.package;
      };
    }
    {
      users = forInstances (_: i: i.output.users or { });
      environment = forInstances (_: i: i.output.environment or { });
      virtualisation = forInstances (_: i: i.output.virtualisation or { });
      warnings = forInstances (_: i: i.output.warnings or [ ]);
      assertions = forInstances (
        name: i:
        i.output.assertions or [ ]
        ++ [
          {
            # its container is always named hermes-agent
            assertion = !i.container.enable;
            message = "lass.hermes.instances.${name}: container mode is not supported";
          }
          {
            assertion = notCopied copied i.output == [ ];
            message = "lass.hermes.instances.${name}: configs/hermes-agent does not copy ${toString (notCopied copied i.output)} from the upstream module";
          }
        ]
      );
      systemd.tmpfiles = forInstances (_: i: i.output.systemd.tmpfiles or { });
      # Names fixed here, not mapped from the output: upstream reads
      # system.activationScripts and users.users back, so neither their key
      # sets nor the merge that computes them may evaluate the output.
      systemd.services = forInstances (
        name: i: {
          "hermes-${name}" = lib.mkIf i.enable (
            lib.mkMerge [
              i.output.systemd.services.hermes-agent
              {
                serviceConfig.ExecStop = plannedStop i.package;
                # /restart in the chat exits with 75 for systemd to restart it
                serviceConfig.SuccessExitStatus = 75;
                # not "managed": hermes config set may write config.yaml
                environment = lib.mkIf (i.initialSettings != null) {
                  HERMES_MANAGED = lib.mkForce "false";
                };
                preStart = lib.mkIf (i.initialSettings != null) ''
                  rm -f "$HERMES_HOME/.managed"
                  ${addInitialSettings} ${
                    (pkgs.formats.json { }).generate "hermes-${name}-initial-settings.json" i.initialSettings
                  }
                '';
                # The activation script writes config.yaml and .env, so a
                # settings-only change would not touch the unit and the
                # running gateway would keep the old config.
                restartTriggers = [ i.output.system.activationScripts.hermes-agent-setup.text ];
              }
            ]
          );
          "hermes-${name}-backend" = lib.mkIf (
            i.enable && i.backend.mode != "none"
          ) i.output.systemd.services.hermes-backend;
        }
      );
      system.activationScripts = forInstances (
        name: i: {
          "hermes-${name}-setup" = lib.mkIf i.enable {
            inherit (i.output.system.activationScripts.hermes-agent-setup) deps text;
          };
        }
      );
    }
  ];
}
