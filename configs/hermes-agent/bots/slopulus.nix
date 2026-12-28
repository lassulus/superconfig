{
  self,
  config,
  lib,
  pkgs,
  ...
}:
let
  # The gateway's webhook platform (settings.platforms.webhook below),
  # loopback only.
  webhookPort = config.lass.servicePorts.hermes-webhook;

  # Post a message to Matrix through the running gateway: the
  # "notify" webhook route below hands it to the gateway's own Matrix adapter.
  # For the agent's shell scripts (phonetpm heads-ups, background deploys).
  # Posts into the calling session's room/thread, the home room otherwise.
  # `hermes send -t matrix` is no substitute: outside the gateway it opens a
  # second Matrix client on the gateway's device and crypto store, and the two
  # desync the Olm sessions until no client can decrypt slopulus any more.
  hermes-notify = pkgs.writeShellApplication {
    name = "hermes-notify";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.gnused
      pkgs.jq
      pkgs.openssl
    ];
    text = ''
      if [ $# -eq 0 ]; then
        echo "usage: hermes-notify <message>" >&2
        exit 2
      fi
      secret=$(sed -n 's/^WEBHOOK_SECRET=//p' "''${HERMES_HOME:-/var/lib/hermes/.hermes}/.env")
      # Reply into the current chat only from Matrix sessions; any other
      # session (desktop, voice) has a chat id the Matrix adapter cannot
      # send to, so it falls back to the home room.
      chat_id=""
      thread_id=""
      if [ "''${HERMES_SESSION_PLATFORM:-}" = matrix ]; then
        chat_id=''${HERMES_SESSION_CHAT_ID:-}
        thread_id=''${HERMES_SESSION_THREAD_ID:-}
      fi
      body=$(jq -cn --arg text "$*" \
        --arg chat_id "$chat_id" \
        --arg thread_id "$thread_id" \
        '{text: $text, chat_id: $chat_id, thread_id: $thread_id}')
      stamp=$(date +%s)
      signature=$(printf '%s.%s' "$stamp" "$body" | openssl dgst -sha256 -hmac "$secret" -r | cut -d' ' -f1)
      curl -fsS --max-time 30 -o /dev/null \
        -H 'Content-Type: application/json' \
        -H "X-Webhook-Timestamp: $stamp" \
        -H "X-Webhook-Signature-V2: $signature" \
        --data-binary "$body" \
        http://127.0.0.1:${toString webhookPort}/webhooks/notify
    '';
  };

  # pinentry for rbw: answers GETPIN with slopulus' vaultwarden master
  # password from the hermes-agent credential (LoadCredential below), so
  # rbw-agent unlocks without a prompt, also again after its lock_timeout.
  # Only works for an rbw-agent started inside hermes-agent.service.
  rbw-pinentry = pkgs.writeShellApplication {
    name = "rbw-pinentry";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnused
    ];
    text = ''
      echo "OK Pleased to meet you"
      while IFS= read -r line; do
        case $line in
          GETPIN*)
            pin=$(sed 's/%/%25/g' /run/credentials/hermes-agent.service/vaultwarden-password)
            printf 'D %s\nOK\n' "$pin"
            ;;
          BYE*)
            echo OK
            exit 0
            ;;
          *) echo OK ;;
        esac
      done
    '';
  };

in
{
  lass.ports = {
    "8642" = "hermes-api";
    "8644" = "hermes-webhook";
  };

  imports = [
    ./..
    # Phone-approved ssh for the agent: the phonetpm user service runs in the
    # hermes user manager (the module sets linger), see SSH_AUTH_SOCK below.
    ../../phonetpm.nix
    # BROWSER_SESSIONS_TOKEN in hermes-env: create and kill browser sessions
    # over the gateway's API (tools/browser-sessions/api.go)
    ../../services/browser-sessions/api-tokens.nix
  ];

  # slopulus: Hermes Agent (Nous Research), an autonomous agent run as a
  # native systemd gateway, reachable over Matrix (@slopulus:lassul.us).
  services.hermes-agent = {
    enable = true;

    # Put the Claude Code CLI on the agent's PATH so its bundled "claude-code"
    # skill can delegate coding via `terminal(command="claude -p '...'")`.
    # extraPackages lands in both the systemd service PATH and the hermes
    # user's profile. Auth is separate (run `claude` once as the hermes user).
    extraPackages = [
      self.legacyPackages.${pkgs.stdenv.hostPlatform.system}.llm.claude-code
      # CalDAV (calendar skill) is plain HTTP; curl is not otherwise on
      # the gateway PATH.
      pkgs.curl
      # ssh through the phonetpm agent (SSH_AUTH_SOCK below).
      pkgs.openssh
      hermes-notify
      # tangled.org PRs on superconfig (instead of crit reviews)
      self.packages.${pkgs.stdenv.hostPlatform.system}.tg
      # GitHub PRs and CI logs for the cron scripts (heartbeat, update-PR fixer)
      pkgs.gh
      # slopulus@lassul.us on vault.lassul.us (configs/vaultwarden.nix):
      # `rbw get <name>` for the logins lass shares into the clankulus org's
      # "hermes" collection; unlocks through rbw-pinentry.
      pkgs.rbw
    ];

    # Home Assistant (acheron, configs/hass) left hermes core for the
    # `homeassistant` catalog plugin: the ha_* tools plus a gateway platform
    # for state-change events. Pinned to the sha plugin-catalog/homeassistant.yaml
    # ships; its only Python dependency, aiohttp, is already in the venv via
    # the "matrix" group. HASS_TOKEN comes from hermes-env.
    #
    # The flake builds hermes as version 0.0.0 (pyproject.toml; no release
    # version is stamped), so the plugin's `requires_hermes: ">=0.21.5"` gate
    # refused to load it. The pinned hermes-agent input already has Home
    # Assistant moved out of core (hermes_cli/left_core_migration.py), so the
    # gate is met in substance; drop it.
    extraPlugins = [
      (pkgs.applyPatches {
        name = "homeassistant";
        src = pkgs.fetchFromGitHub {
          owner = "NousResearch";
          repo = "hermes-homeassistant";
          rev = "ba30cb0cf86c52bdb5cde98974bc062e97966529";
          hash = "sha256-Pg4smvkiVpmcmUola0rziMBfq5V7UjzX8864Dem76pI=";
        };
        postPatch = ''
          sed -i '/^requires_hermes:/d' plugin.yaml
        '';
      })
      # Time-based session resets (session_reset below); core stopped
      # rotating gateway conversations, so a room session grew for weeks and
      # compression lost the details agents then failed to re-check.
      (pkgs.fetchFromGitHub {
        name = "session-reset-policy";
        owner = "fastfinge";
        repo = "hermes-session-reset-policy";
        rev = "88b0a7ba5807d16a3ee3bd63cef425f2385083a7";
        hash = "sha256-beiO7Gs7NcWTvXH0t0kyJN6p5011AGdG1ULYZdVDAuM=";
      })
    ];
    # Fresh session after 8 h without a message, or on the first message
    # after 05:00 once the chat was quiet for 2 h. The new session gets the
    # last turns plus the old session id to look up.
    settings.session_reset = {
      mode = "both";
      idle_minutes = 480;
      at_hour = 5;
      daily_min_idle_minutes = 120;
      carry_over.enabled = true;
    };
    # Above the provider default: more thinking before an agent reports a
    # state (lass: agents too often don't check things).
    settings.agent.reasoning_effort = "high";
    # No command approval prompts (lass): the classifier flagged routine
    # commands (sed -e, heredocs, worktree rm) and blocked them outright in
    # turns started by background results. Secret redaction stays on.
    settings.approvals.mode = "off";
    # Non-bundled plugins are opt-in. The module links the plugin as
    # plugins/nix-managed-homeassistant, but the left-core migration only
    # recognizes plugins/homeassistant: without the marker it would see
    # HASS_TOKEN, call the plugin missing, and warn on every start that it
    # cannot fetch it (lazy installs are off in the sealed venv).
    # settings does not merge lists, so slopulus-voice.nix's plugin is enabled
    # here as well.
    settings.plugins.enabled = [
      "homeassistant"
      "slopulus-voice"
      "hermes-session-reset-policy"
    ];
    settings._left_core_installed = [ "homeassistant" ];

    settings.model = {
      # Claude Opus 5.6 on lass's Claude subscription: the anthropic provider
      # takes the `claude setup-token` OAuth token (sk-ant-oat…) from
      # ANTHROPIC_TOKEN (hermes-anthropic generator below) and sends it as a
      # Bearer token. Anthropic bills third-party apps on subscription tokens
      # as extra usage; hermes renames some tools on the OAuth wire to avoid
      # that classification (agent/anthropic_adapter.py), which goes against
      # Anthropic's usage policies and risks the account. Chosen knowingly.
      #
      # Context (1M) and output (128k) limits come from hermes's own model
      # tables, so nothing is pinned here.
      provider = "anthropic";
      default = "claude-opus-5-6";
    };

    # Answers the turn when Opus can't: Anthropic's cyber filter refuses some
    # of the infra work here. Rate limits and outages end up here too. The next
    # turn starts on Opus again. Paid from lass's OpenRouter credit
    # (OPENROUTER_API_KEY in hermes-env).
    settings.fallback_providers = [
      {
        provider = "openrouter";
        model = "z-ai/glm-5.4";
      }
    ];
    # The fallback gets the whole conversation: only OpenRouter hosts that
    # don't collect prompts.
    settings.provider_routing.data_collection = "deny";

    settings.custom_providers = [
      # Qwen4 35B-A3B on the chair's GPUs through Mic92's gateway, which needs
      # no key from retiolum and falls back to p0's Qwen when they are down.
      {
        name = "ai";
        base_url = "http://ai.r:4000/v1";
        api_mode = "chat_completions";
        context_length = 131072;
      }
    ];
    # `/model qwen` switches the session to it.
    settings.model_aliases.qwen = {
      model = "qwen";
      provider = "custom:ai";
      base_url = "http://ai.r:4000/v1";
    };
    # Qwen4 has no "medium" (Hermes' default): the gateway would answer from p0.
    settings.agent.reasoning_overrides.qwen = "high";

    # Live voice is GPT-Live in the Webapp (slopulus-webapp.nix): pressing the
    # voice button opens a WebRTC session from the browser to OpenAI's
    # gpt-live-1, which hands real work to slopulus as normal turns. The key
    # (VOICE_TOOLS_OPENAI_KEY in hermes-env) stays here; the gateway creates
    # the session. slopulus-voice (assist.lassul.us, slopulus-voice.nix) runs
    # beside it for now.
    settings.voice.voice_chat_mode = "gpt-live";
    settings.voice.gpt_live.voice = "marin";
    settings.voice.gpt_live.model = "gpt-live-1.2";
    # Voice turns (GPT-Live delegations) on the main model (Opus). Set
    # explicitly: the activation merges settings into the existing
    # config.yaml, so dropping the old Sonnet pin left it in place.
    settings.auxiliary.voice_chat = {
      provider = "main";
      model = "";
    };
    # In lass's first calls the voice invented mails Hermes never sent and
    # said "marking it read" without delegating, so nothing happened.
    settings.voice.gpt_live.instructions = ''
      Facts come only from Hermes: never invent mails, names, numbers or
      results, and never fill in an item Hermes has not given you. When you
      run out of what Hermes said, delegate for the next one.
      Delegate every request to do something, even one word like "read" or
      "next". Never say something is done or being done unless Hermes
      reported it; until then say you are passing it on.
      Speak German titles and names as they are; summarize what a mail is
      about in English instead of translating its subject.
      When asked how a running request is going, answer from Hermes' latest
      "current step" for it and name that step, e.g. which command it runs.
    '';
    # No spoken replies otherwise.
    # Without a tts section hermes falls back to its default provider "edge",
    # whose edge-tts ships in the venv and would send the text to Microsoft,
    # so the text_to_speech tool is off and the gateway never speaks on its
    # own.
    settings.agent.disabled_toolsets = [ "tts" ];
    settings.voice.auto_tts = false;

    # In rooms Hermes requires an @mention by default; DMs always respond.
    settings.matrix.session_scope = "room";

    # A restart waits for running turns before it stops the gateway, and
    # refuses every new chat message during that wait. The default (1800 s)
    # let one turn waiting on an unanswered clarify block all chats for
    # 13 minutes. After 5 minutes the remaining turns are interrupted and
    # resume on the next message.
    settings.agent.restart_after_turn_timeout = 300;

    # Upstream lowered the clarify wait to 90 s. On Matrix that is shorter
    # than reading the question, so it timed out and the agent re-asked it as
    # plain text: every question showed up twice. Typing a reply instead of
    # picking an option still cancels the question at once.
    settings.agent.clarify_timeout = 3600;

    # Matrix is a Tier-2 platform whose default tool-progress preview caps
    # commands at 40 chars (so a `terminal` call shows only `curl -X POST -H
    # "Content-Type: applic...`). "verbose" makes the gateway render the FULL
    # command — multi-line — as a fenced code block instead of the truncated
    # one-liner. Trade-off: verbose also prints full JSON args for every other
    # tool call, so the channel is chattier.
    settings.display.platforms.matrix.tool_progress = "verbose";

    # The EMAIL_* credentials below are for mail-sending skills only. Hermes
    # turns the email gateway on by itself once all four of EMAIL_ADDRESS,
    # EMAIL_PASSWORD, EMAIL_IMAP_HOST and EMAIL_SMTP_HOST are set
    # (gateway/config_env.py); only an explicit `enabled: false` stops that.
    settings.platforms.email.enabled = false;

    # deliver_only routes post their rendered prompt to the Matrix home room
    # through the gateway, no agent turn. Signed with WEBHOOK_SECRET, the API
    # server key again (hermes-env). slopulus-voice.nix adds voice-approval.
    settings.platforms.webhook = {
      enabled = true;
      extra = {
        host = "127.0.0.1";
        port = webhookPort;
        routes.notify = {
          deliver = "matrix";
          deliver_only = true;
          prompt = "{text}";
          deliver_extra = {
            chat_id = "{chat_id}";
            thread_id = "{thread_id}";
          };
        };
      };
    };

    # Non-secret connection + SECURITY gate. Invites are auto-accepted and that
    # cannot be disabled, so the agent may join any room it's invited to. Joining
    # is harmless on its own — what matters is who can *trigger* the agent, which
    # on this host has terminal / filesystem / web tools (chat-driven RCE).
    # MATRIX_ALLOWED_USERS is the universal trigger gate (applies even in DMs);
    # only these MXIDs can make the agent act, in any room it's joined.
    environment = {
      MATRIX_HOMESERVER = "https://matrix.lassul.us";
      MATRIX_USER_ID = "@slopulus:lassul.us";
      MATRIX_ALLOWED_USERS = "@lassulus:lassul.us";
      # The DM with lassulus: default target for deliver=matrix (cron jobs,
      # the voice-approval webhook and the matrix_dm_send tool of
      # slopulus-voice.nix). Without it cron delivery fails with "no delivery
      # target resolved for deliver=matrix".
      MATRIX_HOME_ROOM = "!QSmQTYGdeExThpCqNh:lassul.us";
      # lass's push rules leave messages from slopulus unread without a
      # phone push unless they mention him; clarify and approval prompts
      # mention him so decisions still ping (hermes-matrix-mention-on-prompts.patch).
      MATRIX_MENTION_ON_PROMPTS = "true";

      # lass's calendar on neoprism (configs/stalwart/calendar.nix), shared
      # with slopulus' account, for the calendar skill; CALDAV_PASSWORD (its
      # app password `caldav`) comes from hermes-env.
      CALDAV_USER = "slopulus@lassul.us";
      CALDAV_CALENDAR_URL = "https://cal.lassul.us/dav/cal/lass%40lassul.us/calendar/";
      # Stalwart shows a sharee only its own reminders: Hermes reads lass's
      # and adds events with reminders for him as lass, with an app password
      # limited to calendar events (CALDAV_LASS_PASSWORD
      # from hermes-env).
      CALDAV_LASS_USER = "lass@lassul.us";

      # Home Assistant on acheron, over retiolum (configs/hass opens 8123 there).
      HASS_URL = "http://acheron.r:8123";

      # Element makes DMs end-to-end encrypted by default, so the bot must do
      # E2EE or it can't read messages. The `matrix` dep group already bundles
      # mautrix[encryption] (python-olm); "optional" initializes E2EE when those
      # deps are present (they are) and keeps the crypto store under
      # /var/lib/hermes/.hermes/platforms/matrix/store/.
      MATRIX_E2EE_MODE = "optional";

      # The OpenAI-compatible API server, on its 127.0.0.1 default: only
      # slopulus-voice on this host uses it. API_SERVER_KEY comes from
      # secrets.store via environmentFiles.
      API_SERVER_ENABLED = "true";
      API_SERVER_PORT = toString config.lass.servicePorts.hermes-api;

      # Mailbox slopulus@lassul.us on neoprism (configs/stalwart).
      # EMAIL_PASSWORD comes from the slopulus-stalwart secret via hermes-env.
      # 993 is implicit-TLS IMAP, 465 is implicit-TLS submission (smtps).
      EMAIL_ADDRESS = "slopulus@lassul.us";
      EMAIL_IMAP_HOST = "mail.lassul.us";
      EMAIL_IMAP_PORT = "993";
      EMAIL_SMTP_HOST = "mail.lassul.us";
      EMAIL_SMTP_PORT = "465";
    };

    # Secrets (MATRIX_ACCESS_TOKEN, API_SERVER_KEY,
    # EMAIL_PASSWORD, HASS_TOKEN) come from secrets.store below,
    # merged into $HERMES_HOME/.env at activation. WEBHOOK_SECRET is the API
    # server key again: slopulus-voice signs its webhook posts with it
    # (slopulus-voice.nix).
    environmentFiles = [
      config.secrets.store.hermes-env.files."hermes.env".path
    ];
  };

  # ssh as hermes signs with the phone key (keys/ssh/phonetpm_massulus.pub,
  # authorized on all hosts): every login asks for a fingerprint on the phone.
  # The daemon only starts once paired:
  #   sudo -u hermes phonetpm pair <endpoint id>
  #   systemctl --user -M hermes@ start phonetpm
  # The hermes user manager's %t/phonetpm/agent.sock. Not %U: in a system
  # unit that is the manager's uid (0), so every tool got /run/user/0/... and
  # ssh never reached the agent. The uid is pinned to the one hermes has.
  users.users.hermes.uid = 982;
  systemd.services.hermes-agent.environment.SSH_AUTH_SOCK =
    "/run/user/${toString config.users.users.hermes.uid}/phonetpm/agent.sock";

  systemd.services.hermes-agent.serviceConfig.ExecStartPre = [
    # Bundled skills are copied out of the Nix store with shutil.copytree,
    # which keeps the store's r-x/r-- modes, so skill_manage could not patch
    # them ("Permission denied: skills/productivity/maps/.tmp_…"). Seed them
    # here instead of at gateway start, then make them writable; the gateway's
    # own sync then finds nothing to copy (its hash is content-only, so the
    # chmod does not mark them user-modified). `opt-in` only drops the
    # .no-bundled-skills marker, which this host never sets.
    "${pkgs.writeShellScript "hermes-skills-writable" ''
      set -eu
      hermes skills opt-in --sync
      ${pkgs.findutils}/bin/find ${config.services.hermes-agent.stateDir}/.hermes/skills \
        ! -perm -u+w -exec ${pkgs.coreutils}/bin/chmod u+w {} +
    ''}"
    # rbw keeps its config in ~/.config/rbw; point it at the vaultwarden
    # account and the credential pinentry.
    "${pkgs.writeShellScript "hermes-rbw-config" ''
      set -eu
      ${lib.getExe pkgs.rbw} config set email slopulus@lassul.us
      ${lib.getExe pkgs.rbw} config set base_url https://vault.lassul.us
      ${lib.getExe pkgs.rbw} config set pinentry ${lib.getExe rbw-pinentry}
    ''}"
  ];
  systemd.services.hermes-agent.serviceConfig.LoadCredential = [
    "vaultwarden-password:${config.secrets.store.hermes-vaultwarden.files.master-password.path}"
  ];

  # Master password of slopulus@lassul.us on vault.lassul.us (member of the
  # clankulus org, "hermes" collection read-only), entered at the prompt.
  secrets.store.hermes-vaultwarden = {
    prompts.master-password.description = "vault.lassul.us master password of slopulus@lassul.us";
    files.master-password = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-vaultwarden";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            tr -d '\n' < "$prompts/master-password" > "$out/master-password"
          '';
        }
      );
  };

  # Matrix bot access token for @slopulus:lassul.us (minted against the neoprism
  # Synapse). The prompt value is stored once as a file.
  secrets.store.hermes-matrix = {
    prompts.matrix-access-token.description = "Matrix access token for @slopulus:lassul.us";
    files.matrix-access-token = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-matrix";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/matrix-access-token" > "$out/matrix-access-token"
          '';
        }
      );
  };

  # Bearer token for the API server. Generated, not prompted, and kept in a
  # separate file as well so it can be read back out for the phone:
  #   pass show clan-vars/per-machine/coaxmetal/hermes-api/api_key
  secrets.store.hermes-api = {
    files."api_key" = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-api";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.openssl
          ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            openssl rand -hex 32 | tr -d '\n' > "$out/api_key"
          '';
        }
      );
  };

  # slopulus' app passwords `mail` and `caldav` from neoprism's Stalwart
  # (/var/lib/stalwart-tokens/slopulus@lassul.us-{mail,caldav}, made by
  # stalwart-reconcile), entered at the prompts; only hermes-env reads them.
  secrets.store.slopulus-stalwart = {
    prompts.mail.description = "neoprism:/var/lib/stalwart-tokens/slopulus@lassul.us-mail";
    prompts.caldav.description = "neoprism:/var/lib/stalwart-tokens/slopulus@lassul.us-caldav";
    files."mail".deploy = false;
    files."caldav".deploy = false;
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "slopulus-stalwart";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            tr -d '\n' < "$prompts/mail" > "$out/mail"
            tr -d '\n' < "$prompts/caldav" > "$out/caldav"
          '';
        }
      );
  };

  # lass's calendar-only app password `hermes` from neoprism's Stalwart
  # (configs/stalwart), entered at the prompt.
  secrets.store.slopulus-lass-calendar = {
    prompts.token.description = "neoprism:/var/lib/stalwart-tokens/lass@lassul.us-hermes";
    files."token".deploy = false;
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "slopulus-lass-calendar";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            tr -d '\n' < "$prompts/token" > "$out/token"
          '';
        }
      );
  };

  # Claude subscription OAuth token for the anthropic provider: run
  # `claude setup-token` (long-lived, sk-ant-oat…) and paste it at the
  # prompt. Stored as a file, so it is asked once.
  secrets.store.hermes-anthropic = {
    prompts.oauth-token.description = "Claude subscription OAuth token from `claude setup-token` (sk-ant-oat…)";
    files.oauth-token = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-anthropic";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/oauth-token" > "$out/oauth-token"
          '';
        }
      );
  };

  # Home Assistant long-lived access token for the homeassistant plugin
  # (HA profile -> Security -> Long-lived access tokens). The prompt value is
  # stored once as a file.
  secrets.store.hermes-homeassistant = {
    prompts.token.description = "Home Assistant long-lived access token for slopulus";
    files.token = { };
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-homeassistant";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat "$prompts/token" > "$out/token"
          '';
        }
      );
  };

  # OpenRouter API key for the fallback model. The prompt value is stored once
  # as a file.
  secrets.store.hermes-openrouter = {
    prompts.api-key.description = "OpenRouter API key for slopulus' fallback model";
    files.api-key.deploy = false;
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-openrouter";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            tr -d '\n' < "$prompts/api-key" > "$out/api-key"
          '';
        }
      );
  };

  # Assemble the .env Hermes reads from the secrets above.
  secrets.store.hermes-env = {
    dependencies = [
      "hermes-matrix"
      "hermes-api"
      "slopulus-stalwart"
      "slopulus-lass-calendar"
      "hermes-anthropic"
      "hermes-homeassistant"
      "agentd"
      "browser-sessions-api"
      "hermes-webapp-oidc"
      "hermes-voice-openai"
      "hermes-openrouter"
    ];
    files."hermes.env" = { };
    # regenerated when a dependency is; after only editing the script run
    # nixos-secrets generate -g hermes-env
    generate =
      { pkgs, ... }:
      lib.getExe (
        pkgs.writeShellApplication {
          name = "hermes-env";
          runtimeInputs = [ pkgs.coreutils ];
          excludeShellChecks = [ "SC2154" ];
          text = ''
            cat > "$out/hermes.env" <<EOF
            MATRIX_ACCESS_TOKEN=$(cat "$in"/hermes-matrix/matrix-access-token)
            API_SERVER_KEY=$(cat "$in"/hermes-api/api_key)
            WEBHOOK_SECRET=$(cat "$in"/hermes-api/api_key)
            CALDAV_PASSWORD=$(cat "$in"/slopulus-stalwart/caldav)
            CALDAV_LASS_PASSWORD=$(cat "$in"/slopulus-lass-calendar/token)
            ANTHROPIC_TOKEN=$(cat "$in"/hermes-anthropic/oauth-token)
            EMAIL_PASSWORD=$(cat "$in"/slopulus-stalwart/mail)
            HASS_TOKEN=$(cat "$in"/hermes-homeassistant/token)
            AGENTD_TOKEN=$(cat "$in"/agentd/hermes-token)
            BROWSER_SESSIONS_URL=https://${(import ../../services/browser-sessions/common.nix).domain}
            BROWSER_SESSIONS_TOKEN=$(cat "$in"/browser-sessions-api/hermes-token)
            HERMES_DASHBOARD_OIDC_CLIENT_ID=$(cat "$in"/hermes-webapp-oidc/client-id)
            VOICE_TOOLS_OPENAI_KEY=$(cat "$in"/hermes-voice-openai/api-key)
            OPENROUTER_API_KEY=$(cat "$in"/hermes-openrouter/api-key)
            EOF
          '';
        }
      );
  };

  # The home without caches, toolchains and git clones; the SQLite databases
  # under .hermes are dumped consistently instead of copied.
  lass.backup.state.hermes =
    let
      home = config.services.hermes-agent.stateDir;
    in
    {
      folders = [ home ];
      exclude = [
        "${home}/.cache"
        "${home}/.cargo"
        "${home}/.gradle"
        "${home}/go"
        "${home}/.hermes/cache"
        "${home}/workspace"
        "${home}/.local/share/Trash"
        "${home}/*/node_modules"
        "${home}/*/target"
        "${home}/.hermes/*.db"
        "${home}/.hermes/*.db-wal"
        "${home}/.hermes/*.db-shm"
      ];
      preBackup = ''
        rm -rf /var/backup/hermes
        cd ${home}/.hermes
        ${pkgs.findutils}/bin/find . -path ./cache -prune -o -type f -name '*.db' -printf '%P\n' |
          while read -r db; do
            mkdir -p "/var/backup/hermes/$(dirname "$db")"
            ${pkgs.sqlite}/bin/sqlite3 -cmd ".timeout 60000" "$db" ".backup '/var/backup/hermes/$db'"
          done
      '';
      # WAL-mode SQLite readers need to write the -shm file
      readWritePaths = [ "${home}/.hermes" ];
    };
}
