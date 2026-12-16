{
  config,
  lib,
  pkgs,
  self,
  ...
}:
let
  port = config.lass.servicePorts.slopulus-voice;
  # The gateway's webhook platform (slopulus.nix), loopback only.
  webhookPort = config.services.hermes-agent.settings.platforms.webhook.extra.port;
  # "Voice calls" in the Hermes space: every call's transcript, and a thread
  # for every task of a call.
  voiceCallsRoom = "!Thd1S8q0NG33XpPn1ZMgw_ahLowb3adgt7_sIy7Hw2E";
in
{
  imports = [ ../../slopulus-voice-vars.nix ];

  lass.ports."8790" = "slopulus-voice";

  # slopulus-voice (tools/slopulus-voice): live voice conversations with slopulus
  # through OpenAI's gpt-live-1. Runs next to slopulus so its API key never
  # leaves this host; reachable over retiolum and publicly as
  # https://assist.lassul.us through neoprism (configs/slopulus-proxy.nix).
  #
  # SECURITY: the page drives slopulus, which has terminal tools and code
  # execution as lass (configs/hermes-agent/bots/slopulus.nix). The access token
  # (configs/slopulus-voice-vars.nix) and the Android app's token
  # (hermes-voice-app below) are the gates on every API route; treat both
  # like the hermes-api key. The app takes calls from the headset button with
  # the phone locked, approvals by voice included.
  systemd.services.hermes-voice = {
    description = "slopulus-voice: live voice conversations with slopulus";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "hermes-agent.service"
    ];
    serviceConfig = {
      ExecStart = lib.escapeShellArgs [
        (lib.getExe self.packages.${pkgs.stdenv.hostPlatform.system}.slopulus-voice)
        "--listen"
        "[::]:${toString port}"
        # The API server binds the retiolum address (slopulus.nix), not
        # loopback; traffic to the host's own address goes through lo.
        "--hermes-url"
        "http://127.0.0.1:${toString config.lass.servicePorts.hermes-api}"
        "--hermes-key-file"
        "%d/hermes-key"
        "--openai-key-file"
        "%d/openai-key"
        "--access-token-file"
        "%d/access-token"
        "--app-token-file"
        "%d/app-token"
        "--matrix-webhook"
        "http://127.0.0.1:${toString webhookPort}/webhooks/voice-approval"
        "--transcript-webhook"
        "http://127.0.0.1:${toString webhookPort}/webhooks/voice-transcript"
        "--task-webhook"
        "http://127.0.0.1:${toString webhookPort}/webhooks/voice-task"
      ];
      LoadCredential = [
        "hermes-key:${config.secrets.store.hermes-api.files."api_key".path}"
        "openai-key:${config.secrets.store.hermes-voice-openai.files."api-key".path}"
        "access-token:${config.secrets.store.hermes-voice.files."access-token".path}"
        "app-token:${config.secrets.store.hermes-voice-app.files.token.path}"
      ];
      DynamicUser = true;
      Restart = "on-failure";
      CapabilityBoundingSet = "";
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      RestrictNamespaces = true;
      LockPersonality = true;
      SystemCallArchitectures = "native";
    };
  };

  # Only retiolum: neoprism's proxy and devices on the mesh. Every other
  # interface keeps the default DROP (configs/default.nix).
  networking.firewall.interfaces.retiolum.allowedTCPPorts = [ port ];

  # slopulus-voice's side in the gateway (tools/slopulus-voice/hermes-plugin): the
  # matrix_dm_send, end_call, voice_tasks, voice_task_stop and voice_list tools,
  # on for every platform like any plugin toolset (the voice ones refuse outside voice
  # sessions), /assist, which answers approvals asked in Matrix through
  # slopulus-voice (authenticated with API_SERVER_KEY), and the hooks that
  # give every task of a call its own thread in the "Voice calls" room, bound
  # to the task's session so replies there continue it.
  services.hermes-agent.extraPlugins = [
    (pkgs.runCommand "slopulus-voice" { } ''
      cp -r ${../../../tools/slopulus-voice/hermes-plugin} $out
    '')
  ];
  services.hermes-agent.environment = {
    SLOPULUS_VOICE_URL = "http://localhost:${toString port}";
    SLOPULUS_VOICE_TASK_ROOM = voiceCallsRoom;
  };

  # How slopulus-voice asks for an approval when no call can hear it, and
  # where it posts each call's transcript after the hang-up: a
  # deliver_only route on the gateway's webhook platform (slopulus.nix) posts
  # the text to the Matrix home room, no agent turn.
  services.hermes-agent.settings.platforms.webhook.extra.routes.voice-approval = {
    deliver = "matrix";
    deliver_only = true;
    prompt = "{text}";
  };
  # every call's transcript goes to its own room "Voice calls" in the
  # Hermes space instead of the DM
  services.hermes-agent.settings.platforms.webhook.extra.routes.voice-transcript = {
    deliver = "matrix";
    deliver_only = true;
    prompt = "{text}";
    deliver_extra.chat_id = voiceCallsRoom;
  };
  # A task's result and the approvals no call can answer, into the task's
  # thread in "Voice calls" (thread_id from the payload; empty posts to the
  # room itself). Not mirrored: the task session has the result already.
  services.hermes-agent.settings.platforms.webhook.extra.routes.voice-task = {
    deliver = "matrix";
    deliver_only = true;
    prompt = "{text}";
    deliver_extra = {
      chat_id = voiceCallsRoom;
      thread_id = "{thread_id}";
    };
  };

  # OpenAI project key with GPT-Live access; billed per second of open voice
  # session. The prompt value is stored once as a file.
  secrets.store.hermes-voice-openai = {
    prompts.api-key.description = "OpenAI API key for slopulus-voice (gpt-live-1)";
    files.api-key = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-voice-openai";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/api-key" > "$out/api-key"
          '';
        }
      );
  };

  # Bearer token of the old native Assist app (before tools/assist), checked by
  # slopulus-voice next to the page's access token; the proxy passes it through
  # on assist.lassul.us/app/ without the web login (configs/slopulus-proxy.nix).
  # Paste it into the app once:
  #   pass show clan-vars/per-machine/coaxmetal/hermes-voice-app/token
  secrets.store.hermes-voice-app = {
    files.token = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-voice-app";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 32 | tr -d '\n' > "$out/token"
          '';
        }
      );
  };

  # Signing key of the Android app Assist (packages.assist-android); only read
  # when signing, so nothing is deployed.
  secrets.store.hermes-voice-android-signing = {
    files.keystore.deploy = false;
    files.password.deploy = false;
    files.fingerprint.backend = "in_repo";
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-voice-android-signing";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.jdk17_headless
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 32 | tr -d '\n' > "$out/password"
            keytool -genkeypair -noprompt -storetype PKCS12 -keystore "$out/keystore" \
              -storepass:file "$out/password" -alias assist -dname CN=Assist \
              -keyalg RSA -keysize 4096 -validity 36500
            keytool -exportcert -rfc -keystore "$out/keystore" -storepass:file "$out/password" -alias assist |
              openssl x509 -noout -fingerprint -sha256 | cut -d= -f2 > "$out/fingerprint"
          '';
        }
      );
  };
}
