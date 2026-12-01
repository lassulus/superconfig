{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Ternary Bonsai 2.5 27B (PrismML's 2-bit Qwen3.8-27B, fine-tuned for
  # agents) in the Q2_0 packing that upstream llama.cpp runs, plus
  # AtomicChat's LoRA that removes its refusals. 7.7 GB, so 128k context
  # fits the 16 GB of the RX 6800 XT.
  model = {
    name = "bonsai-2.5-27b-uncensored";
    weights = {
      file = "Ternary-Bonsai-2.5-27B-Q2_0.gguf";
      url = "https://huggingface.co/prism-ml/Ternary-Bonsai-2.5-27B-GGUF/resolve/28a7093cc25bc151cc2b284c5570f12ce343fdcf/Ternary-Bonsai-2.5-27B-Q2_0.gguf";
      sha256 = "84496171ca79d4d33fb45612a2afd8303ec494baf916281023b7dc9cb3b3b9fa";
    };
    lora = {
      file = "Ternary-Bonsai-2.5-27B-Uncensored-LoRA.gguf";
      url = "https://huggingface.co/AtomicChat/Ternary-Bonsai-2.5-27B-Uncensored-GGUF/resolve/500fdfc33ca0baaa2e59230b8d20a9062ab188fa/Ternary-Bonsai-2.5-27B-Uncensored-LoRA.gguf";
      sha256 = "0573a04fa75ffbf72282e5cff13ae95b05fe6598b653d296c6007cffdb82430d";
    };
  };
  files = [
    model.weights
    model.lora
  ];
  dir = "/var/lib/llm-models";
in
{
  # The model is too big for the nix store (CI would build and cache it), so
  # its files are downloaded once into the state dir and checked against
  # their hashes. Files of earlier models are removed.
  systemd.services.llm-model-download = {
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = [ pkgs.curl ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "llm-models";
      WorkingDirectory = dir;
    };
    script = ''
      find . -maxdepth 1 -type f ${
        lib.concatMapStringsSep " " (f: "! -name ${f.file} ! -name ${f.file}.part") files
      } -delete
    ''
    + lib.concatMapStrings (f: ''
      if [ ! -e ${f.file} ]; then
        curl -fsSL -C - --retry 5 -o ${f.file}.part ${f.url}
        if ! echo "${f.sha256}  ${f.file}.part" | sha256sum -c; then
          rm ${f.file}.part
          exit 1
        fi
        mv ${f.file}.part ${f.file}
      fi
    '') files;
  };

  # llama-swap starts llama-server on the first request and stops it after
  # 10 minutes without one, so the GPU is free for games in between.
  # Web UI and OpenAI-compatible API on http://atlas.r:8080 (retiolum only).
  services.llama-swap = {
    enable = true;
    listenAddress = "0.0.0.0";
    settings = {
      # loading the model into VRAM
      healthCheckTimeout = 300;
      models.${model.name} = {
        # One slot with 128k context: Hermes refuses models below 64k.
        # Measured on the 6800 XT: 12.5 GB VRAM, ~370 t/s prompt, ~44 t/s
        # generation with the LoRA.
        cmd = "${lib.getExe' pkgs.llama-cpp-vulkan "llama-server"} --port \${PORT} -m ${dir}/${model.weights.file} --lora-scaled ${dir}/${model.lora.file}:1.25 -fa on -np 1 -c 131072 -ctk q8_0 -ctv q8_0";
        ttl = 600;
      };
    };
  };
  systemd.services.llama-swap = {
    requires = [ "llm-model-download.service" ];
    after = [ "llm-model-download.service" ];
  };

  lass.ports.${toString config.services.llama-swap.port} = "llama-swap";
  networking.firewall.interfaces.retiolum.allowedTCPPorts = [
    config.lass.servicePorts.llama-swap
  ];
}
