{ self, inputs, ... }:
{
  perSystem =
    { pkgs, ... }:
    let
      pi = inputs.wrappers.lib.wrapModule {
        imports = [ self.wrapperModules.pi ];
        inherit pkgs;

        settings = {
          packages = [
            {
              source = "npm:pi-hooks";
              version = "1.0.3";
              hash = "sha256-jU3akfqsWgjvOG+8+Md2qEzkXp48LUaXVncpUMXxy7s=";
              deps = [
                {
                  source = "npm:shell-quote";
                  version = "1.8.3";
                  hash = "sha256-32QLNUuvjigj1scqLlCVFTfgS3MHm9dBjPk9iVB+IsE=";
                }
                {
                  source = "npm:vscode-languageserver-protocol";
                  version = "3.17.5";
                  hash = "sha256-dHPrLSFj8/i+oJZE+dgDeJoZXllrZdOUbEFX5YPjzMg=";
                  deps = [
                    {
                      source = "npm:vscode-jsonrpc";
                      version = "8.2.0";
                      hash = "sha256-PaRFMcOY8VRQdMtyjjWagi81ufiscXHIR/QvByi5x8s=";
                    }
                    {
                      source = "npm:vscode-languageserver-types";
                      version = "3.17.5";
                      hash = "sha256-1nP55/i75RNRvlHFjzLU3PqXpnDruGvGMzaDlMYJysA=";
                    }
                  ];
                }
              ];
            }
            {
              source = "npm:shitty-extensions";
              version = "1.0.9";
              hash = "sha256-g26MZ5x4HUcDai4SXPaOEhqgGGqzAI68znnsCbKJv7E=";
              extensions = [ "!extensions/resistance.ts" ];
            }
          ];
          extensions = [
            ./questionnaire.ts
            ./auto-theme.ts
            ./websearch.ts
            ./ollama.ts
          ];
          defaultProvider = "openrouter";
          defaultModel = "deepseek/deepseek-v4-pro";
          defaultThinkingLevel = "medium";
          permissionLevel = "low";
          permissionMode = "ask";
          permissionConfig.overrides.minimal = [
            "nix build *"
            "nix eval *"
            "nix fmt *"
          ];
        };

        extraPackages = [
          self.packages.${pkgs.stdenv.hostPlatform.system}.kagi-search
          pkgs.curl
        ];

        pluginOverrides = ''
          # Fix keybinding conflicts in extension source
          ${pkgs.gnused}/bin/sed -i 's/"ctrl+u"/"ctrl+shift+u"/' $out/lib/node_modules/shitty-extensions/extensions/ultrathink.ts
          ${pkgs.gnused}/bin/sed -i 's/"ctrl+r"/"ctrl+shift+r"/' $out/lib/node_modules/shitty-extensions/extensions/speedreading.ts

          # Remove a-nach-b skill
          rm -rf $out/lib/node_modules/shitty-extensions/skills/a-nach-b

          # Add hedgedoc skill
          ln -s ${
            self.legacyPackages.${pkgs.stdenv.hostPlatform.system}.skills.hedgedoc
          }/share/hedgedoc $out/lib/node_modules/shitty-extensions/skills/hedgedoc

          # Add reverse-engineering skill
          ln -s ${
            self.legacyPackages.${pkgs.stdenv.hostPlatform.system}.skills.reverse-engineering
          }/share/reverse-engineering $out/lib/node_modules/shitty-extensions/skills/reverse-engineering

          # Patch permission extension to use pw-play for peon sounds on Linux
          ${pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
            ${pkgs.python3}/bin/python3 ${./patch-permission-sound.py} \
              $out/lib/node_modules/pi-hooks/permission/permission.ts \
              ${pkgs.pipewire}/bin/pw-play
          ''}
        '';
      };
    in
    {
      packages.pi =
        let
          pinentry =
            if pkgs.stdenv.hostPlatform.isDarwin then
              "${pkgs.pinentry_mac}/${pkgs.pinentry_mac.binaryPath}"
            else
              "${self.packages.${pkgs.stdenv.hostPlatform.system}.pinentry-rofi}/bin/pinentry-rofi";
        in
        pkgs.writeShellApplication {
          name = "pi";
          runtimeInputs = [ pkgs.rbw ];
          text = ''
            if [ -z "''${OPENROUTER_API_KEY:-}" ]; then
              rbw config set pinentry ${pinentry}
              rbw unlock
              OPENROUTER_API_KEY=$(rbw get -f api_key openrouter.ai)
              export OPENROUTER_API_KEY
            fi
            exec ${pi.wrapper}/bin/pi "$@"
          '';
        };
    };
}
