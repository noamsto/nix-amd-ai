{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkEnableOption mkOption mkIf mkDefault types optionalString optional optionals optionalAttrs versionAtLeast concatStringsSep any;
  cfg = config.hardware.amd-npu;

  # Declarative Strata artifacts. `pack` and the MTP runtime derive from the runtime GGUF shards and a 4.9 GiB
  # range-read download, so they are built by the `strata-prepare` unit outside the store; mmproj is a plain
  # 0.9 GiB download and is a fixed output. `strataProvision` is the module's decision to run that unit: an explicit
  # `true`/`false` wins, and `null` (auto) runs it only when `pack`/`mtp` are left at their default outputs, so a host
  # with explicit paths (today's only consumer) keeps its runConfig byte-for-byte and never downloads anything.
  strataSources = import ../pkgs/strata/sources.nix;
  # One implementation of "what this host serves", shared with clients that render their own model list
  # (flake output `lib.modelCatalog`). See ../lib/model-catalog.nix.
  modelCatalog = import ../lib/model-catalog.nix {inherit lib;};
  strataCatalogEntry = (modelCatalog.modelCatalog {strata = cfg.strata;}).${cfg.strata.modelName};
  strataStateDir = "/var/lib/strata";
  strataPackDefault = "${strataStateDir}/pack";
  strataMtpDefault = "${strataStateDir}/mtp/rt";
  strataMmproj = pkgs.fetchurl {
    name = strataSources.mmproj.file;
    url = "https://huggingface.co/${strataSources.mmproj.repo}/resolve/${strataSources.mmproj.rev}/${strataSources.mmproj.file}";
    hash = strataSources.mmproj.hash;
  };
  # The selected quant's snapshot path in lemond's Hugging Face cache, which only `lemonade.cacheDir` makes known at
  # eval time.
  strataQuant = strataSources.model.quants.${cfg.strata.quant};
  strataModelSnapshot = "models--${lib.replaceStrings ["/"] ["--"] strataQuant.repo}/snapshots/${strataQuant.rev}";
  strataModelDefault =
    if cfg.lemonade.cacheDir == null
    then null
    else "${cfg.lemonade.cacheDir}/hf/hub/${strataModelSnapshot}/${strataQuant.file}";
  strataModelFetch = with strataQuant;
    "hf download ${repo} --revision ${rev} --include '${dirOf file}/*' --cache-dir ${cfg.lemonade.cacheDir}/hf/hub";
  strataPackExplicit = cfg.strata.pack != strataPackDefault;
  strataMtpExplicit = cfg.strata.mtp != strataMtpDefault;
  strataProvision =
    cfg.strata.enable
    && (
      if cfg.strata.prepare.enable != null
      then cfg.strata.prepare.enable
      else !strataPackExplicit && !strataMtpExplicit
    );
  strataPrepare = pkgs.callPackage ../pkgs/strata/prepare.nix {
    strataPkg = cfg.strata.package;
    strataRev = strataSources.strata.rev;
    ggmlRev = strataSources.ggml.rev;
  };

  # The Tauri desktop app is the only part of lemonade that pulls a Rust/npm
  # build (and a crates.io cargo-vendor fetch). Headless/server hosts can drop
  # it via withDesktopApp = false so `enableLemonade` doesn't drag in that
  # build path. See noamsto/nix-amd-ai#28.
  lemonadePackage = cfg.lemonade.package.override {withDesktopApp = cfg.lemonade.desktopApp.enable;};

  vllmPkg = cfg.vllmPackage.override {gpuTarget = cfg.vllmGpuTarget;};

  # `null` is the overlay's build, whose target list flake.nix owns and CI
  # caches -- spelling that list out again here is what would drift.
  #
  # Both rocm packages are thin `pkg.override {rocmSupport = true;}` wrappers,
  # so the target list is overridden a level down. llama-cpp-cpu goes through the
  # wrapper on purpose: that keeps the overlay's `overrideAttrs` on it -- the
  # NoWebUi build (and the pinned llama.cpp version underneath it). sd-cpp
  # carries no such overrideAttrs, so its pinned `stable-diffusion-cpp-cpu` base
  # is overridden directly, keeping the CPU and ROCm builds on one source.
  llamaCppRocm =
    if cfg.rocmGpuTargets == null
    then cfg.llamaCppRocmPackage
    else cfg.llamaCppRocmPackage.override {
      llama-cpp = cfg.llamaCppCpuPackage.override {rocmGpuTargets = cfg.rocmGpuTargets;};
    };
  stableDiffusionCppRocm =
    if cfg.rocmGpuTargets == null
    then cfg.stableDiffusionCppRocmPackage
    else cfg.stableDiffusionCppCpuPackage.override {
      rocmSupport = true;
      rocmGpuTargets = cfg.rocmGpuTargets;
    };

  # 4096-byte pages: pages = GiB * 1024^3 / 4096 = GiB * 262144.
  gttPages = gib: gib * 262144;

  # Optional " page_pool_size=…" clause appended to the ttm modprobe line.
  ttmPagePoolClause =
    optionalString (cfg.gpuMemory.pagePoolSizeGiB != null)
    " page_pool_size=${toString (gttPages cfg.gpuMemory.pagePoolSizeGiB)}";

  xrt-combined = cfg.xrtPackage;

  # XRT looks for the amdxdna plugin next to the libxrt_coreutil it was loaded
  # from, so pkgs.fastflowlm and pkgs.openflowlm link against xrt-combined and
  # need no LD_LIBRARY_PATH: no wrapper, and nothing set on lemond, whose
  # other backends would inherit it (#148, #215).
  flmExe = lib.getExe cfg.fastflowlm.package;

  pathList =
    optional cfg.enableNPU xrt-combined
    ++ optional cfg.enableFastFlowLM cfg.fastflowlm.package;

  # Strata (Qwen3.8-Flash-Next) behind lemond's strata-nix recipe. Referenced
  # only under strata.enable, so an option-off host never forces pkgs.strata.
  strataPkg = cfg.strata.package;
  strataVision = cfg.strata.vision.enable;
  strataProfileArgs =
    {
      defaults = ["--prefill" "auto" "--spec" "4" "--spec-min-p" "0.5"];
      fast = ["--prefill" "16384" "--spec" "4" "--spec-min-p" "0.5" "--mtp-q4" "all"];
    }
    .${cfg.strata.profile};
  strataProfileEnv =
    {
      defaults = {};
      fast = {
        STRATA_PF_FUSED = "1";
        STRATA_PF_GEMM = "1";
        STRATA_HC_UPMIX = "1";
        STRATA_PA_FAST = "1";
        STRATA_HIP_WMMA = "1";
        STRATA_SELECT_WMMA = "1";
        STRATA_HC_Q8 = "1";
        STRATA_PF_SWITCH_MIN_T = "4096";
      };
    }
    .${cfg.strata.profile};
  strataSampling = lib.filterAttrs (_: v: v != null) cfg.strata.sampling;
  strataSettings = {
    model = cfg.strata.model;
    context = cfg.strata.contextSize;
    config =
      {
        exe = "${strataPkg}/bin/strata";
        cwd = "${strataPkg}/share/strata";
        tokenizer = "${cfg.strata.pack}/tokenizer";
        model_name = cfg.strata.modelName;
        backend = "hip";
        # Upstream's default "auto" picks the DFlash2 drafter once its pack is on disk; this module provisions only the MTP layer.
        drafting = "mtp";
        env = strataProfileEnv;
        args =
          ["--pack" cfg.strata.pack "--native" cfg.strata.model "--mtp" cfg.strata.mtp]
          ++ optional strataVision "--vision"
          ++ strataProfileArgs
          ++ [
            "--kv" "int8"
            "--mmap-experts"
            "--expert-profile" "${strataPkg}/share/strata/data/expert-profile.bin"
            "--expert-cache" (toString cfg.strata.expertCache)
            "--vram-reserve-mib" "700"
          ]
          ++ cfg.strata.extraArgs;
      }
      // optionalAttrs (strataSampling != {}) {sampling = strataSampling;}
      // optionalAttrs strataVision {
        vision = {
          exe = "${strataPkg}/bin/strata-vision";
          mmproj = cfg.strata.vision.mmproj;
          model = cfg.strata.model;
          max_tokens = 300;
        };
      };
  }
  // optionalAttrs strataProvision {
    # The shim refuses a load until these stamps exist, so a load racing `strata-prepare` gets a clear message.
    prepare = {
      pack = "${strataStateDir}/pack.stamp";
      mtp = "${strataStateDir}/mtp.stamp";
    };
  };
  strataServer = pkgs.callPackage ../pkgs/strata/lemond-server.nix {} strataPkg;
  strataShim = pkgs.callPackage ../pkgs/strata/lemond-shim.nix {} {
    server = "${strataServer}/bin/strata-server";
    settings = strataSettings;
  };

  # Stable /etc indirection for lemonade's backend binaries. v10.7.0 reads bin
  # paths only from config.json (it dropped the LEMONADE_*_BIN env→config
  # migration), and a cached config.json overrides our seed — so a raw
  # /nix/store path would dangle after a backend bump + GC. These /etc symlinks
  # retarget each generation; config.json caches the stable path, the symlink
  # follows the store.
  lemonadeBackendBin = name: "/etc/lemonade/backends/${name}";
  lemonadeBackendEtc =
    optionalAttrs cfg.enableLemonade {
      "lemonade/backends/llamacpp-cpu".source = "${cfg.llamaCppCpuPackage}/bin/llama-server";
      "lemonade/backends/whispercpp-cpu".source = "${cfg.whisperCppCpuPackage}/bin/whisper-server";
    }
    // optionalAttrs (cfg.enableLemonade && cfg.enableImageGen) {
      "lemonade/backends/sdcpp-cpu".source = "${cfg.stableDiffusionCppCpuPackage}/bin/sd-server";
    }
    // optionalAttrs (cfg.enableLemonade && cfg.enableROCm) {
      "lemonade/backends/llamacpp-rocm".source = "${llamaCppRocm}/bin/llama-server";
    }
    // optionalAttrs (cfg.enableLemonade && cfg.enableROCm && cfg.enableImageGen) {
      "lemonade/backends/sdcpp-rocm".source = "${stableDiffusionCppRocm}/bin/sd-server";
    }
    // optionalAttrs (cfg.enableLemonade && cfg.enableROCm && cfg.enableVllm) {
      "lemonade/backends/vllm-rocm".source = "${vllmPkg}/bin/vllm-server";
    }
    // optionalAttrs (cfg.enableLemonade && cfg.enableVulkan) {
      "lemonade/backends/llamacpp-vulkan".source = "${cfg.llamaCppVulkanPackage}/bin/llama-server";
      "lemonade/backends/whispercpp-vulkan".source = "${cfg.whisperCppVulkanPackage}/bin/whisper-server";
    }
    // optionalAttrs (cfg.enableLemonade && cfg.enableVulkan && cfg.enableImageGen) {
      "lemonade/backends/sdcpp-vulkan".source = "${cfg.stableDiffusionCppVulkanPackage}/bin/sd-server";
    }
    // optionalAttrs (cfg.enableLemonade && cfg.enableFastFlowLM) {
      "lemonade/backends/flm-npu".source = flmExe;
    }
    // optionalAttrs (cfg.enableLemonade && cfg.strata.enable) {
      "lemonade/backends/strata-rocm".source = "${strataShim}/bin/strata-lemond-shim";
    };

  # defaults.json seed that lemonade's get_defaults() merges over its packaged
  # defaults (via LEMONADE_DEFAULTS_PATH, which lemond reads itself). Carries
  # the backend bin paths plus global_timeout / flash-attn, all of which lost
  # their env hook when v10.7.0 removed migrate_from_env.
  lemonadeDefaults =
    {
      # 0 disables lemond's 300s request cutoff for llama.cpp (lemonade#1364).
      # But vLLM passes this same value as its startup-readiness timeout, where
      # 0 means "0 attempts" and the server never gets time to boot — so give it
      # a large finite window instead. See noamsto/nix-amd-ai#63. The Strata
      # backend carries its own readiness timeout, so it no longer forces this.
      global_timeout =
        if cfg.enableVllm
        then 3600
        else 0;
      llamacpp =
        {
          args = "--flash-attn ${cfg.lemonade.flashAttn}";
          cpu_bin = lemonadeBackendBin "llamacpp-cpu";
        }
        // optionalAttrs cfg.enableROCm {rocm_bin = lemonadeBackendBin "llamacpp-rocm";}
        // optionalAttrs cfg.enableVulkan {vulkan_bin = lemonadeBackendBin "llamacpp-vulkan";};
      whispercpp =
        {cpu_bin = lemonadeBackendBin "whispercpp-cpu";}
        // optionalAttrs cfg.enableVulkan {vulkan_bin = lemonadeBackendBin "whispercpp-vulkan";};
    }
    // optionalAttrs cfg.enableFastFlowLM {
      # v10.10.0 gates FLM-on-PATH discovery behind this flag; without it lemond
      # ignores the flm we put on its PATH and reports the NPU backend as "not
      # installed", so no FLM models list. See noamsto/nix-amd-ai#62.
      flm.prefer_system = true;
      # flm.npu_bin outranks PATH discovery, so a swapped fastflowlm.package
      # (whose binary needn't be called `flm`) is found. A path-valued *_bin
      # also clears lemonade's expected version, so backend_versions.json's
      # pin to pkgs.fastflowlm cannot mark a different runtime update_required.
      flm.npu_bin = lemonadeBackendBin "flm-npu";
    }
    // optionalAttrs cfg.enableImageGen {
      sdcpp =
        {cpu_bin = lemonadeBackendBin "sdcpp-cpu";}
        // optionalAttrs cfg.enableROCm {rocm_bin = lemonadeBackendBin "sdcpp-rocm";}
        // optionalAttrs cfg.enableVulkan {vulkan_bin = lemonadeBackendBin "sdcpp-vulkan";};
    }
    // optionalAttrs (cfg.enableROCm && cfg.enableVllm) {
      vllm.rocm_bin = lemonadeBackendBin "vllm-rocm";
    }
    // optionalAttrs cfg.strata.enable {
      stratanix.rocm_bin = lemonadeBackendBin "strata-rocm";
    };
  lemonadeDefaultsFile =
    (pkgs.formats.json {}).generate "lemonade-defaults.json"
    (lib.recursiveUpdate lemonadeDefaults cfg.lemonade.settings);

  lemonadeCustomModelsFile =
    (pkgs.formats.json {}).generate "lemonade-user-models.json"
    cfg.lemonade.customModels;

  # recipe_options.json has no packager defaults layer -- lemond loads it as
  # bare user state (load_optional_json) -- so there is nothing to merge under;
  # the module adds the entries directly. Known keys default to null and are
  # pruned here so an unset one never overwrites a UI value at merge time.
  lemonadeRecipeOptionsFile =
    (pkgs.formats.json {}).generate "lemonade-recipe-options.json"
    (lib.mapAttrs (_: lib.filterAttrs (_: v: v != null)) cfg.lemonade.recipeOptions);

  # LEMONADE_DEFAULTS_PATH only seeds config.json on lemond's first run — after
  # that the persisted file wins for every key it holds, so module-declared
  # values rot. Re-apply ours each start. See noamsto/nix-amd-ai#67 and #68.
  lemonadeReconcile = pkgs.writeShellApplication {
    name = "lemond-reconcile-config";
    runtimeInputs = [pkgs.jq pkgs.coreutils];
    text = ''
      # 11.8.0 moved config.json out of the cache dir: ConfigFile::load reads it
      # only from config_dir, which lemond resolves as
      # $XDG_CONFIG_HOME/lemonade with a $HOME/.config fallback. Reconciling the
      # old cache path writes a file nothing reads, and module keys go inert the
      # moment lemond persists anything of its own.
      configDir="''${XDG_CONFIG_HOME:-''${HOME:-}/.config}/lemonade"

      config="$configDir/config.json"
      if [ -f "$config" ]; then
        tmp="$config.nix-reconcile"
        # The merge never deletes keys, so a host from a generation that seeded
        # ds4.rocm_bin keeps it, while this generation no longer defines the
        # /etc symlink it named. Drop only that stale value, or a later real
        # ds4 load fails validating a path that no longer exists. Likewise
        # strata.rocm_bin, seeded before the shim moved to the strata-nix
        # recipe: that key now belongs to upstream's own strata recipe, which
        # must not be pointed at our shim.
        if jq -s '
          .[0] * .[1]
          | if (.ds4.rocm_bin // "") == "/etc/lemonade/backends/ds4-rocm"
            then del(.ds4.rocm_bin) else . end
          | if (.strata.rocm_bin // "") == "/etc/lemonade/backends/strata-rocm"
            then del(.strata.rocm_bin) else . end
        ' "$config" ${lemonadeDefaultsFile} >"$tmp"; then
          # lemond may have tightened the mode; rename would silently widen it back.
          chmod --reference="$config" "$tmp"
          mv "$tmp" "$config"
        else
          rm -f "$tmp"
          echo "lemond: $config is unreadable, leaving it untouched" >&2
        fi
      fi
    ''
    + optionalString (cfg.lemonade.customModels != {}) ''

      # Unlike config.json, this file is ours to create: lemond treats a missing
      # user_models.json as an empty registry rather than seeding one, so nothing
      # else makes it exist on a host that never opened the web UI.
      models="$configDir/user_models.json"
      mkdir -p "$configDir"
      [ -f "$models" ] || echo '{}' >"$models"

      tmp="$models.nix-reconcile"
      if jq -s '.[0] * .[1]' "$models" ${lemonadeCustomModelsFile} >"$tmp"; then
        chmod --reference="$models" "$tmp"
        mv "$tmp" "$models"
      else
        rm -f "$tmp"
        echo "lemond: $models is unreadable, leaving it untouched" >&2
      fi
    ''
    + optionalString (cfg.lemonade.recipeOptions != {}) ''

      # recipe_options.json is the highest-precedence layer of a model's recipe
      # options and lemond treats it as bare user state, so a declared pin is
      # gone the moment the web UI saves over the file. Re-apply ours each start.
      # Merge per key so a UI-set ctx_size/args for the same model survives;
      # module keys win on conflict. Like user_models.json, this file is ours to
      # create -- lemond treats a missing one as empty.
      recipeOptions="$configDir/recipe_options.json"
      mkdir -p "$configDir"
      [ -f "$recipeOptions" ] || echo '{}' >"$recipeOptions"

      tmp="$recipeOptions.nix-reconcile"
      if jq -s '.[0] * .[1]' "$recipeOptions" ${lemonadeRecipeOptionsFile} >"$tmp"; then
        chmod --reference="$recipeOptions" "$tmp"
        mv "$tmp" "$recipeOptions"
      else
        rm -f "$tmp"
        echo "lemond: $recipeOptions is unreadable, leaving it untouched" >&2
      fi
    '';
  };

  # `lemonade pull` is an HTTP client for lemond, so models can only be
  # reconciled against a running server — an activation script can't do it.
  lemonadeModelSync = pkgs.writeShellApplication {
    name = "lemond-sync-models";
    runtimeInputs = [lemonadePackage pkgs.gawk pkgs.coreutils];
    text = ''
      declared=(${lib.escapeShellArgs cfg.lemonade.models})

      # Unit ordering only guarantees lemond's process started, not that its
      # port answers.
      for _ in $(seq 60); do
        if lemonade status >/dev/null 2>&1; then break; fi
        sleep 2
      done
      if ! lemonade status >/dev/null 2>&1; then
        echo "lemond unreachable after 120s; leaving models alone" >&2
        exit 1
      fi

      # Column 1 of the `list` table, minus its header and rule lines.
      downloaded() {
        lemonade list --downloaded \
          | awk 'NR > 2 && NF && $1 !~ /^-+$/ {print $1}'
      }

      have=$(downloaded)
      for model in "''${declared[@]}"; do
        if grep -qxF "$model" <<<"$have"; then
          continue
        fi
        echo "pulling $model"
        lemonade pull "$model" || echo "failed to pull $model" >&2
      done
    ''
    + optionalString cfg.lemonade.pruneUnlistedModels ''

      for model in $(downloaded); do
        keep=false
        for want in "''${declared[@]}"; do
          if [ "$model" = "$want" ]; then
            keep=true
            break
          fi
        done
        if [ "$keep" = true ]; then continue; fi
        echo "deleting unlisted $model"
        lemonade delete "$model" || echo "failed to delete $model" >&2
      done
    '';
  };
in {
  options.hardware.amd-npu = {
    enable = mkEnableOption "AMD NPU (AI Engine) support";

    enableNPU = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether to wire the XDNA-2 NPU stack (amdxdna kernel module, XRT,
        IOMMU/udev/memlock). Set false for GPU-only hosts — e.g. RDNA3 iGPUs
        (Radeon 780M / Phoenix / Hawk Point) that lack an XDNA-2 NPU — to keep
        the Vulkan/ROCm backends without pulling in the XRT closure.
      '';
    };

    enableFastFlowLM = mkOption {
      type = types.bool;
      default = true;
      description = "Whether to install FastFlowLM NPU inference runtime.";
    };

    fastflowlm.package = mkOption {
      type = types.package;
      default = pkgs.fastflowlm;
      defaultText = lib.literalExpression "pkgs.fastflowlm";
      description = ''
        The flm-compatible runtime installed by `enableFastFlowLM` and handed to
        lemonade as `flm.npu_bin`. Its `meta.mainProgram` must be set and need not
        be called `flm`. `pkgs.openflowlm` (OpenFlowLM-Next's `oflm`) has also
        been tested on hardware; see the README's OpenFlowLM-Next section.

        It must link against the XRT in `xrtPackage` (default `pkgs.xrt-combined`), not `pkgs.xrt`: XRT loads the
        NPU driver plugin from next to its own libraries, and plain `xrt` has
        none, so a runtime built against it sees no NPU. The module does not set
        `LD_LIBRARY_PATH` to make up for it.
      '';
    };

    enableLemonade = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether to enable the Lemonade AI server. Also enables nix-ld
        (overridable via `programs.nix-ld.enable`) so runtime-downloaded omni
        backends — e.g. the kokoro TTS ELF — can find a dynamic loader.
      '';
    };

    enableROCm = mkOption {
      type = types.bool;
      default = false;
      description = "Whether to add ROCm libraries for GPU offload.";
    };

    enableVulkan = mkEnableOption "declarative Vulkan backend wiring for lemonade";

    enableImageGen = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether to wire stable-diffusion.cpp recipes (sd-cpp:cpu, plus
        sd-cpp:rocm when enableROCm and sd-cpp:vulkan when enableVulkan) into
        lemonade. Disable to drop ~150 MB CPU-only / ~1.5 GB with ROCm from
        the closure if you only use lemonade for LLM inference.
      '';
    };

    enableVllm = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Whether to wire the vLLM ROCm backend (vllm:rocm) into lemonade,
        repackaged from the upstream lemonade-sdk/vllm-rocm prebuilt. Requires
        enableROCm. Experimental — see noamsto/nix-amd-ai#63.
      '';
    };

    gpuTarget = mkOption {
      type = types.enum ["gfx1150" "gfx1151"];
      default = "gfx1150";
      description = ''
        The host's actual iGPU: gfx1150 (Strix Point) or gfx1151 (Strix
        Halo). Drives the gfx1151 CWSR-kernel warning and the default for
        vllmGpuTarget, so a llamacpp/sd-cpp-only host still declares its
        chip without touching a vLLM option.
      '';
    };

    rocmGpuTargets = mkOption {
      type = types.nullOr (types.listOf types.str);
      default = null;
      defaultText = lib.literalMD "the shipped `llama-cpp-rocm` / `sd-cpp-rocm`, built for gfx1150 and gfx1151";
      example = ["gfx1103"];
      description = ''
        clr targets to compile the ROCm backends (llama-cpp-rocm,
        sd-cpp-rocm) for. Unset takes this flake's own build, which covers
        Strix Point and Strix Halo in one derivation - the entry its CI
        pushes, so both kinds of host substitute rather than compile.

        Set it to compile for a GPU that pair does not cover, such as a
        Radeon 780M on `["gfx1103"]`. The value is part of the derivation,
        so any list here is a store path no substituter has: it buys native
        kernels for your chip with a local llama.cpp and sd.cpp build.
      '';
    };

    llamaCppCpuPackage = mkOption {
      type = types.package;
      default = pkgs.llama-cpp-cpu;
      defaultText = lib.literalExpression "pkgs.llama-cpp-cpu";
      description = ''
        The llama.cpp CPU build behind `/etc/lemonade/backends/llamacpp-cpu`; also the base `rocmGpuTargets` overrides when it rebuilds the ROCm backend.
      '';
    };

    whisperCppCpuPackage = mkOption {
      type = types.package;
      default = pkgs.whisper-cpp-cpu;
      defaultText = lib.literalExpression "pkgs.whisper-cpp-cpu";
      description = ''
        The whisper.cpp CPU build behind `/etc/lemonade/backends/whispercpp-cpu`; it must provide `bin/whisper-server`.
      '';
    };

    whisperCppVulkanPackage = mkOption {
      type = types.package;
      default = pkgs.whisper-cpp-vulkan;
      defaultText = lib.literalExpression "pkgs.whisper-cpp-vulkan";
      description = ''
        The whisper.cpp Vulkan build behind `/etc/lemonade/backends/whispercpp-vulkan`; it must provide `bin/whisper-server`.
      '';
    };

    stableDiffusionCppCpuPackage = mkOption {
      type = types.package;
      default = pkgs.stable-diffusion-cpp-cpu;
      defaultText = lib.literalExpression "pkgs.stable-diffusion-cpp-cpu";
      description = ''
        The stable-diffusion.cpp CPU build behind `/etc/lemonade/backends/sdcpp-cpu`; it must provide `bin/sd-server`. `rocmGpuTargets` overrides it (`rocmSupport = true`) to build the ROCm backend.
      '';
    };

    stableDiffusionCppRocmPackage = mkOption {
      type = types.package;
      default = pkgs.stable-diffusion-cpp-rocm;
      defaultText = lib.literalExpression "pkgs.stable-diffusion-cpp-rocm";
      description = ''
        The stable-diffusion.cpp ROCm build behind `/etc/lemonade/backends/sdcpp-rocm`; ignored when `rocmGpuTargets` is set, which rebuilds it from `stableDiffusionCppCpuPackage`.
      '';
    };

    stableDiffusionCppVulkanPackage = mkOption {
      type = types.package;
      default = pkgs.stable-diffusion-cpp-vulkan;
      defaultText = lib.literalExpression "pkgs.stable-diffusion-cpp-vulkan";
      description = ''
        The stable-diffusion.cpp Vulkan build behind `/etc/lemonade/backends/sdcpp-vulkan`; it must provide `bin/sd-server`.
      '';
    };

    vllmPackage = mkOption {
      type = types.package;
      default = pkgs.vllm-rocm;
      defaultText = lib.literalExpression "pkgs.vllm-rocm";
      description = ''
        The vLLM ROCm bundle behind `/etc/lemonade/backends/vllm-rocm`; it must accept `.override {gpuTarget = ...;}`, which `vllmGpuTarget` applies.
      '';
    };

    xrtPackage = mkOption {
      type = types.package;
      default = pkgs.xrt-combined;
      defaultText = lib.literalExpression "pkgs.xrt-combined";
      description = ''
        The XRT build (with the amdxdna plugin) that `enableNPU` installs and points `XILINX_XRT`/`XRT_PATH` at. NPU runtimes such as `fastflowlm.package` must link against it.
      '';
    };

    llamaCppRocmPackage = mkOption {
      type = types.package;
      default = pkgs.llama-cpp-rocm;
      defaultText = lib.literalExpression "pkgs.llama-cpp-rocm";
      example = lib.literalExpression "pkgs.llama-cpp-rocm-gsqhalo";
      description = ''
        The llama.cpp ROCm build behind `/etc/lemonade/backends/llamacpp-rocm`.
        Set it to `pkgs.llama-cpp-rocm-gsqhalo` to serve llama.cpp ROCm models
        with the Aristo94/GSQHalo.cpp fork, which measured faster on Strix
        Halo (gfx1151) than stock llama.cpp on Vulkan, and than stock ROCm at
        long context. The fork takes flags stock llama.cpp rejects (`-lzm`), so
        pass them per model.
        `rocmGpuTargets` applies to whichever package is chosen; it must be a
        llama-cpp-rocm build that accepts `.override {llama-cpp = ...;}`.
      '';
    };

    llamaCppVulkanPackage = mkOption {
      type = types.package;
      default = pkgs.llama-cpp-vulkan;
      defaultText = lib.literalExpression "pkgs.llama-cpp-vulkan";
      example = lib.literalExpression "pkgs.llama-cpp-vulkan-unsloth";
      description = ''
        The llama.cpp Vulkan build behind `/etc/lemonade/backends/llamacpp-vulkan`.
        Set it to `pkgs.llama-cpp-vulkan-unsloth` to serve llama.cpp Vulkan
        models with the unslothai/llama.cpp fork, which Unsloth built its
        Qwen3.8-Flash-Next GGUF against. A user reported (#259) that it gives
        that model vision (the mmproj projector) and serves its MTP head. Decode speed and the GTT
        cost of the projector are unmeasured here. A user reported it working
        on a nixpkgs llama-cpp overlay; it has not been measured on this
        flake's build.
      '';
    };

    vllmGpuTarget = mkOption {
      type = types.enum ["gfx1150" "gfx1151"];
      default = cfg.gpuTarget;
      defaultText = lib.literalExpression "config.hardware.amd-npu.gpuTarget";
      description = ''
        Which lemonade-sdk/vllm-rocm prebuilt to install: gfx1150 (Strix Point)
        or gfx1151 (Strix Halo). Each bundles a TheRock ROCm built for that
        exact target. Defaults to gpuTarget; override only if vLLM needs a
        different target than the host's real chip (e.g. testing). gfx1151
        needs a kernel with the CWSR fix, backported or not, or ROCm can
        crash any ROCm backend, not just vLLM (see the eval-time warning
        this module emits when enableROCm is also set).
      '';
    };

    exclusiveInference = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Make `lemond` and `ds4-server` mutually exclusive: starting either one
        stops the other, via systemd `Conflicts=`. No-op unless both are
        enabled.

        Off by default, because whether the two fit side by side is a property
        of the host rather than of the module — the sum of their resident models
        against physical RAM and the GTT pool they both draw from. Turn it on
        where they do not fit. Measured on a 128 GB Strix Halo at
        `ttmSizeGiB = 104`: an 80.76 GiB DeepSeek-V4-Flash under ds4 answers in
        1.3 s on its own, but with a 4B model also resident under lemond there
        is nothing left for page cache — lemond fell from 53 tok/s to 0.11, and
        then both endpoints stopped answering. Stopping either restores the
        other immediately.

        Pair it with `autoStart` to choose which server owns the box at boot.
      '';
    };

    lemonade = {
      package = mkOption {
        type = types.package;
        default = pkgs.lemonade;
        defaultText = lib.literalExpression "pkgs.lemonade";
        description = ''
          The lemonade package providing `lemond`. `desktopApp.enable` is applied
          on top as `.override {withDesktopApp = ...;}`, so the package must accept it.
        '';
      };

      autoStart = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether `lemond` (and the `lemond-models` puller, which requires it)
          start at boot.

          Set false to leave lemond built and available but idle, started on
          demand with `systemctl start lemond`. Useful with
          `exclusiveInference`, where only one server can own the box.
        '';
      };

      port = mkOption {
        type = types.port;
        default = 13305;
        description = "Port for the Lemonade server.";
      };

      host = mkOption {
        type = types.str;
        default = "localhost";
        description = "Host address for the Lemonade server to bind to.";
      };

      user = mkOption {
        type = types.str;
        description = "User account to run the Lemonade server as.";
      };

      cacheDir = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/var/lib/models";
        description = ''
          Root for lemond's two model caches, relocating them off the service
          user's home: `HF_HOME` becomes `''${cacheDir}/hf` (weights land in
          `hf/hub`, per the Hugging Face convention lemonade's `models_dir =
          "auto"` follows) and `LEMONADE_CACHE_DIR` becomes
          `''${cacheDir}/lemonade`.

          Worth setting on any host with storage tuned for weights, because
          both caches get large — 147 GB and 9.9 GB respectively on a host that
          has been serving for a while — and `$HOME` is rarely the subvolume you
          want them on.

          A runtime path, deliberately a string so it is not copied into the Nix
          store. The `hf` and `lemonade` subdirectories must exist and be
          writable by `user`; the unit does not create them, since this is
          typically a mountpoint the host manages.

          Setting `settings.models_dir` explicitly overrides the `HF_HOME` half.
        '';
      };

      desktopApp.enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether to build and install the Lemonade desktop app (the Tauri
          shell around the web UI). This is the only part of lemonade that
          requires a Rust + npm build and a crates.io cargo-vendor fetch.
          Set false on headless/server hosts to skip that build path entirely
          and ship only the `lemond` server + CLI.
        '';
      };

      flashAttn = mkOption {
        type = types.enum ["auto" "on" "off"];
        default = "on";
        description = ''
          Value passed as `--flash-attn` to lemond-spawned llama-server. Defaults to "on"
          because upstream lemonade doesn't enable FA for llama-cpp despite enabling it
          for vLLM (see vllm_server.cpp:202); measured ~5% decode / ~10% prefill gain on
          gfx1150 + Gemma. Set "auto" or "off" to override.
        '';
      };

      settings = mkOption {
        type = (pkgs.formats.json {}).type;
        default = {};
        example = lib.literalExpression ''
          {
            max_loaded_models = -1;
            auto_evict = true;
          }
        '';
        description = ''
          Extra keys merged into lemond's runtime config, overriding the values
          this module computes. Accepts anything `RuntimeConfig` validates —
          e.g. `max_loaded_models` (-1 for unlimited, so a small NPU model and a
          large GPU model can stay resident together instead of taking turns),
          and `auto_evict` (opt-in idle/VRAM-pressure eviction, off by default)
          with its `auto_evict_threshold_pct`.

          These keys are re-applied on every `lemond` start, so they stay
          declarative; keys not listed here are left to whatever the web UI
          persisted in `''${XDG_CONFIG_HOME:-~/.config}/lemonade/config.json`.
        '';
      };

      recipeOptions = mkOption {
        type = types.attrsOf (types.submodule {
          freeformType = types.json;
          options = {
            pinned = mkOption {
              type = types.nullOr types.bool;
              default = null;
              description = "Exempt the model from auto-eviction and downsize entirely (lemonade default false). Unset takes lemonade's default.";
            };
            auto_evict = mkOption {
              type = types.nullOr types.bool;
              default = null;
              description = "Per-model auto-eviction override; null (unset) falls back to the global `lemonade.settings.auto_evict`.";
            };
            evict_idle_timeout = mkOption {
              type = types.nullOr types.ints.unsigned;
              default = null;
              description = "Seconds a model may sit idle before it is unloaded (lemonade default 300).";
            };
            downsize_idle_timeout = mkOption {
              type = types.nullOr types.ints.unsigned;
              default = null;
              description = "Seconds a model may sit idle before it is downsized (lemonade default 60).";
            };
            evict_weight_factor = mkOption {
              type = types.nullOr types.numbers.nonnegative;
              default = null;
              description = "Eviction-protection weight; higher protects the model from pressure eviction (lemonade default 1.0).";
            };
          };
        });
        default = {};
        example = lib.literalExpression ''
          {
            "builtin.Gemma4-2B-FLM" = { pinned = true; };
            "builtin.Qwen3.6-30B-GGUF" = { evict_idle_timeout = 900; };
          }
        '';
        description = ''
          Per-model recipe options, keyed by canonical model ID: `builtin.<name>`
          for the built-in registry, `user.<name>` for a model registered through
          the web UI or `lemonade.customModels`. `lemonade list` prints the bare
          `<name>`; prefix it yourself, since a bare key matches nothing.
          Merged into
          `''${XDG_CONFIG_HOME:-~/.config}/lemonade/recipe_options.json` -- the
          file the web UI writes -- so these are the highest-precedence layer:
          a key here wins over both a built-in's registry default and
          `customModels.<name>.recipe_options` (which already covers the lower
          layer for `user.` models; the gap this closes is built-ins, plus a
          pin that does not require listing the model in `customModels`).

          Re-applied on every `lemond` start, because `recipe_options.json` has
          no packaged defaults layer and a web UI save would otherwise drop a
          declared pin. The merge is per key, so a UI-set `ctx_size` or args for
          the same model survive alongside the declared option.

          The eviction keys above are typed, so a wrong type fails at eval.
          Every other recipe option (`ctx_size`, `llamacpp_args`, …) passes
          through unchanged, which means a typo of a known key is treated as an
          unknown option and ignored by lemonade rather than rejected. A key set
          to `null` is pruned, not written.
        '';
      };

      allowedOrigins = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["https://app.example.com" "http://192.168.1.10:3000"];
        description = ''
          Origins allowed to make cross-origin browser requests, emitted as
          `LEMONADE_ALLOWED_ORIGINS`. Env-only upstream — there is no
          config.json key, so `lemonade.settings` cannot reach it.

          Loopback and non-http(s) desktop schemes (tauri://, file://) are
          always allowed, so this is only needed for browsers on other
          machines reaching a non-loopback `lemonade.host`. `["*"]` allows
          any origin, which without an API key leaves the server open to any
          site the browser visits.
        '';
      };

      customModels = mkOption {
        type = (pkgs.formats.json {}).type;
        default = {};
        example = lib.literalExpression ''
          {
            "gpt-oss-120b-MXFP4-GGUF" = {
              checkpoints.main = "ggml-org/gpt-oss-120b-GGUF:gpt-oss-120b-MXFP4.gguf";
              recipe = "llamacpp";
              recipe_options.ctx_size = 131072;
              labels = ["chat" "reasoning" "tool-calling"];
              size = 63.4;
            };
          }
        '';
        description = ''
          Models registered by checkpoint rather than by registry name, merged
          into `''${XDG_CONFIG_HOME:-~/.config}/lemonade/user_models.json`.
          Reaches quantizations and repos the built-in registry doesn't carry.

          Re-applied on every `lemond` start, so these stay declarative; models
          registered through the web UI are left alone. An entry's
          `recipe_options` block is that model's default — `recipe_options.json`
          still layers the UI's per-model overrides on top of it.

          A built-in of the same name is not replaced: lemond keys built-ins
          bare and these as `user.<name>`, so both show in `lemonade list`.
        '';
      };

      models = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["Qwen3.5-4B-MTP-GGUF" "llama3.2-1b-FLM"];
        description = ''
          Models to keep downloaded, named as `lemonade list` reports them.
          Missing ones are pulled by a `lemond-models` unit; models already on
          disk are left alone, so re-activating costs nothing.

          The pull runs in the background — the unit is `Type=simple`, so
          systemd calls it started the moment it forks and `nixos-rebuild
          switch` returns without waiting on multi-GiB downloads. Follow it
          with `journalctl -fu lemond-models`. A model that fails to pull is
          logged and skipped rather than failing the unit, so one bad name
          can't block the rest.
        '';
      };

      pruneUnlistedModels = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Also delete downloaded models that `lemonade.models` does not list,
          making the set on disk exactly the declared one.

          Off by default: models are large and slow to re-fetch, and anything
          pulled by hand for an experiment would disappear on the next
          activation. Requires a non-empty `lemonade.models`.
        '';
      };
    };

    ds4 = {
      enable = mkEnableOption "the ds4-server DeepSeek V4 inference server as a systemd unit";

      autoStart = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether `ds4-server` starts at boot.

          Set false on a host where ds4 serves a model too large to keep
          resident all the time — the unit stays built and startable with
          `systemctl start ds4-server`, but the machine comes up without 80+
          GiB of weights loaded. See `exclusiveInference`.
        '';
      };

      package = mkOption {
        type = types.package;
        default = pkgs.ds4;
        defaultText = lib.literalExpression "pkgs.ds4";
        description = ''
          ds4 package providing `ds4-server`. Override to retarget the ROCm
          backend, e.g. `pkgs.ds4.override { gpuTarget = "gfx1103"; }`.
        '';
      };

      model = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/var/lib/ds4/DeepSeek-V4-Flash.gguf";
        description = ''
          Path to the DeepSeek V4 GGUF served by ds4-server. A runtime path,
          deliberately a string so it is not copied into the Nix store.
          Required when `ds4.enable` is set.
        '';
      };

      ctx = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = "Allocated context tokens (`--ctx`). null leaves the ds4-server default.";
      };

      host = mkOption {
        type = types.str;
        default = "127.0.0.1";
        description = "Bind address for ds4-server (`--host`).";
      };

      port = mkOption {
        type = types.port;
        default = 8000;
        description = "Bind port for ds4-server (`--port`).";
      };

      user = mkOption {
        type = types.str;
        description = ''
          User account to run ds4-server as. Needs no group setup: the unit
          grants `render` and `video` itself via `SupplementaryGroups`, unlike
          lemond, whose `user` must be in them already.
        '';
      };

      extraArgs = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["--ssd-streaming" "--kv-disk-dir" "/var/lib/ds4/server-kv"];
        description = ''
          Extra arguments appended to the ds4-server command line — e.g.
          `--ssd-streaming` with its `--kv-disk-*` flags, or `--threads`. The
          unit provides a writable `/var/lib/ds4` via StateDirectory.
        '';
      };
    };

    strata = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Whether to serve Qwen3.8-Flash-Next through Strata behind lemond, via
          the `strata-nix` recipe this flake patches into lemonade. gfx1151 only. Costs an 8.9 GiB
          closure built with `-march=native`, so it is host-specific and not
          built by CI. See
          the README section "Opt-in Strata backend (Strix Halo)" and
          bench-logs/qwen38-flash-next-strata-2026-10-06/README.md.
        '';
      };

      package = mkOption {
        type = types.package;
        default = pkgs.strata;
        defaultText = lib.literalExpression "pkgs.strata";
        description = "Strata package providing `strata`, `strata-server` and `strata-vision`.";
      };

      prepare = {
        enable = mkOption {
          type = types.nullOr types.bool;
          default = null;
          description = ''
            Whether to run the `strata-prepare` unit, which builds
            `pack` and the MTP runtime from `model` in `/var/lib/strata`.

            `null` (the default) runs it only when `pack` and `mtp` are both
            left at their defaults; a host that sets either path explicitly
            gets no unit, so existing explicit-path configurations are
            unchanged. `true` forces it on (then `pack`/`mtp` must stay at
            their defaults), `false` disables it (then set both paths
            explicitly).
          '';
        };
        user = mkOption {
          type = types.str;
          default = config.hardware.amd-npu.lemonade.user;
          defaultText = lib.literalExpression "config.hardware.amd-npu.lemonade.user";
          description = ''
            User that runs `strata-prepare` and owns `/var/lib/strata`. The
            engine runs as this same user under lemond, so it can read the
            artifacts.
          '';
        };
      };

      quant = mkOption {
        type = types.enum (lib.attrNames strataSources.model.quants);
        default = "UD-IQ4_XS-v31";
        description = ''
          Quant whose pinned Hugging Face snapshot `model` defaults to
          (`${strataSources.model.quants."UD-IQ4_XS-v31".repo}` for
          `UD-IQ4_XS-v31` and `UD-IQ4_XS`,
          `${strataSources.model.quants."GSQ-RCO-IQ3_S".repo}` for
          `GSQ-RCO-IQ3_S`). Only files Strata's setup lists as runnable are
          offered. `UD-IQ4_XS-v31` is Unsloth's 2026-11-04 "Dynamic v3.1"
          re-upload of IQ4_XS (four shards) and is the default; this
          repository benched its speed, memory and KL against the Q8_0
          reference on Strix Halo (gfx1151). `UD-IQ4_XS` is the September
          file, measured in the earlier quality run.
          `GSQ-RCO-IQ3_S` is upstream's recommended size since 0.1.44 (needs
          64 GB RAM) and has not been benched on Strix Halo.
        '';
      };

      model = mkOption {
        type = types.nullOr types.str;
        default = strataModelDefault;
        defaultText = lib.literalMD ''
          the pinned snapshot's `quant` shards in
          lemond's Hugging Face cache (`''${lemonade.cacheDir}/hf/hub`), or
          `null` when `lemonade.cacheDir` is unset
        '';
        example = "/var/lib/models/strata/model-00001-of-00003.gguf";
        description = ''
          First shard of the Flash-Next GGUF. A runtime path, deliberately a
          string so it is not copied into the Nix store. The default reuses the
          shards lemond keeps for the same checkpoint; `strata-prepare` fails
          with the download command if that snapshot is missing. Set it
          explicitly for a GGUF kept elsewhere, or when `lemonade.cacheDir` is
          unset.
        '';
      };

      pack = mkOption {
        type = types.nullOr types.str;
        default =
          if cfg.strata.prepare.enable == false
          then null
          else strataPackDefault;
        defaultText = lib.literalExpression "\"\${strataStateDir}/pack\"";
        example = "/var/lib/models/strata/pack";
        description = ''
          Strata `iq_pack` directory (runtime path). Defaults to the
          `strata-prepare` unit's output, unless `strata.prepare.enable` is
          `false`. Set it explicitly to use a pack you built yourself.
        '';
      };

      mtp = mkOption {
        type = types.nullOr types.str;
        default =
          if cfg.strata.prepare.enable == false
          then null
          else strataMtpDefault;
        defaultText = lib.literalExpression "\"\${strataStateDir}/mtp/rt\"";
        example = "/var/lib/models/strata/mtp/rt";
        description = ''
          Strata MTP runtime directory (runtime path). Defaults to the
          `strata-prepare` unit's output, unless `strata.prepare.enable` is
          `false`. Set it explicitly to use an MTP runtime you built yourself.
        '';
      };

      modelName = mkOption {
        type = types.str;
        default = modelCatalog.defaults.modelName;
        description = "Name the model is registered under in lemonade's `customModels`.";
      };

      profile = mkOption {
        type = types.enum ["defaults" "fast"];
        default = "defaults";
        description = ''
          Strata tuning profile. `fast` adds the prefill WMMA/fused kernels and
          `--mtp-q4 all`; see the bench README for what each was measured to
          buy on gfx1151.
        '';
      };

      contextSize = mkOption {
        type = types.ints.positive;
        default = modelCatalog.defaults.contextSize;
        description = "Context tokens passed as `--max-context`. lemond's `ctx_size` for the model overrides it per load.";
      };

      expertCache = mkOption {
        type = types.ints.positive;
        default = 20000;
        description = ''
          Expert cache size (`--expert-cache`), an explicit count and always
          paired with `--mmap-experts`. Strata's `auto` sizes from MemAvailable,
          which is unsafe on unified memory, so it is rejected.
        '';
      };

      sampling = let
        key = type: default: mkOption {
          type = types.nullOr type;
          inherit default;
        };
      in
        mkOption {
          type = types.submodule {
            options = {
              temperature = key types.numbers.nonnegative 0.6;
              top_p = key (types.addCheck types.number (x: x > 0 && x <= 1)) 0.95;
              top_k = key (types.ints.between 1 64) 20;
              min_p = key (types.numbers.between 0 1) null;
              presence_penalty = key types.numbers.nonnegative null;
              frequency_penalty = key types.numbers.nonnegative null;
              repetition_penalty = key types.numbers.positive null;
              penalty_last_n = key types.ints.unsigned null;
              seed = key types.ints.positive null;
            };
          };
          default = {};
          example = {
            temperature = 0.7;
            top_p = 0.8;
            top_k = 20;
            presence_penalty = 1.5;
          };
          description = ''
            Sampling defaults for requests that send none (the run config's `sampling` block; strata-server decodes
            greedily without it). A request's own fields always win, so `temperature = 0` stays greedy. strata-server
            takes one set, not one per thinking mode; the defaults are Qwen's recommended thinking set (temperature
            0.6, top_p 0.95, top_k 20), which matches how lemond serves the model (thinking on unless a request turns
            it off). Each key is set on its own; `null` leaves a key to the engine, so all keys `null` restores greedy
            decoding.
          '';
        };

      vision = {
        enable = mkOption {
          type = types.bool;
          default = modelCatalog.defaults.vision;
          description = "Serve image input through `strata-vision`. Requires `vision.mmproj`. Behind lemond, images must be sent as `data:` URLs.";
        };

        mmproj = mkOption {
          type = types.nullOr types.str;
          default = "${strataMmproj}";
          defaultText = lib.literalExpression "the pinned Qwen3.8-Flash-Next BF16 mmproj (fetchurl)";
          example = "/var/lib/models/strata/mmproj.gguf";
          description = ''
            Path to the vision projector GGUF (runtime path). Defaults to the
            pinned `mmproj-Qwen3.8-Flash-Next-BF16.gguf` fixed-output fetch;
            set it to use a projector of your own (e.g. a Q8_0 one).
          '';
        };
      };

      extraArgs = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "Extra arguments appended to the Strata command line. `--expert-cache` and `--max-context` are rejected; use `expertCache` and `contextSize`.";
      };

      runConfig = mkOption {
        type = types.attrs;
        internal = true;
        readOnly = true;
        description = "The settings baked into the lemond shim. Read by the flake checks.";
      };
    };

    gpuMemory = {
      ttmSizeGiB = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = ''
          GTT pool ceiling in GiB, emitted as the `ttm` `pages_limit` modprobe
          option (page count is computed for you: GiB * 262144).

          null (default) leaves the kernel default untouched. No-op on Strix
          Point / 64 GB — the default (~27 GB addressable) already covers
          17-22 GB models. This is the lever a Strix Halo / 128 GB host needs
          to expose its large unified pool. See the README "GPU memory
          headroom" section for recommended Halo values.
        '';
      };

      pagePoolSizeGiB = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = ''
          Pre-cached GTT pool size in GiB, emitted as the `ttm` `page_pool_size`
          modprobe option (pages kept warm rather than freed back). Requires
          ttmSizeGiB and must be <= it. null (default) leaves the kernel
          default untouched.
        '';
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.enableNPU || versionAtLeast config.boot.kernelPackages.kernel.version "6.14";
        message = "AMD NPU (amdxdna) requires kernel >= 6.14.";
      }
      {
        assertion =
          !cfg.enableNPU
          || !(any (p: builtins.elem p ["amd_iommu=off" "iommu=off"]) config.boot.kernelParams);
        message = "hardware.amd-npu.enableNPU needs the IOMMU, but boot.kernelParams disables it. amdxdna uses PASID/SVA and aborts at probe with 'aie2_init: Running without IOMMU not supported', leaving the NPU unbound and no /dev/accel. Remove amd_iommu=off / iommu=off (note another module may be contributing it), or set enableNPU = false.";
      }
      {
        assertion = !cfg.enableFastFlowLM || cfg.enableNPU;
        message = "hardware.amd-npu.enableFastFlowLM requires enableNPU = true (FastFlowLM runs on the NPU).";
      }
      {
        assertion = !cfg.enableVllm || (cfg.enableROCm && cfg.enableLemonade);
        message = "hardware.amd-npu.enableVllm requires enableROCm and enableLemonade = true (vLLM runs on the ROCm GPU under lemonade).";
      }
      {
        assertion = cfg.gpuMemory.pagePoolSizeGiB == null || cfg.gpuMemory.ttmSizeGiB != null;
        message = "hardware.amd-npu.gpuMemory.pagePoolSizeGiB requires ttmSizeGiB to be set.";
      }
      {
        assertion = !cfg.ds4.enable || cfg.ds4.model != null;
        message = "hardware.amd-npu.ds4.enable requires hardware.amd-npu.ds4.model (path to a DeepSeek V4 GGUF).";
      }
      {
        assertion = cfg.lemonade.models == [] || cfg.enableLemonade;
        message = "hardware.amd-npu.lemonade.models requires enableLemonade = true (models are pulled through a running lemond).";
      }
      {
        assertion = !cfg.lemonade.pruneUnlistedModels || cfg.lemonade.models != [];
        message = "hardware.amd-npu.lemonade.pruneUnlistedModels requires a non-empty lemonade.models; against an empty list it would delete every downloaded model.";
      }
      {
        assertion =
          cfg.gpuMemory.pagePoolSizeGiB
          == null
          || cfg.gpuMemory.ttmSizeGiB == null
          || cfg.gpuMemory.pagePoolSizeGiB <= cfg.gpuMemory.ttmSizeGiB;
        message = "hardware.amd-npu.gpuMemory.pagePoolSizeGiB must be <= ttmSizeGiB.";
      }
      {
        assertion = !cfg.strata.enable || cfg.enableLemonade;
        message = "hardware.amd-npu.strata.enable requires enableLemonade = true (Strata is served through lemond's strata-nix recipe).";
      }
      {
        assertion = !cfg.strata.enable || cfg.gpuTarget == "gfx1151";
        message = "hardware.amd-npu.strata.enable requires gpuTarget = \"gfx1151\" (Strata is measured and tuned for Strix Halo only).";
      }
      {
        assertion = !cfg.strata.enable || (cfg.strata.model != null && cfg.strata.pack != null && cfg.strata.mtp != null);
        message = "hardware.amd-npu.strata.enable requires strata.model (set it, or set lemonade.cacheDir to use the pinned snapshot in lemond's cache), strata.pack and strata.mtp.";
      }
      {
        # The unit writes ${strataStateDir}, but the engine reads pack/mtp: a
        # forced-on unit beside explicit paths, or an auto-mode partial
        # override, would silently point one at a directory nothing builds.
        assertion =
          !cfg.strata.enable
          || (
            if cfg.strata.prepare.enable == false
            then true
            else if cfg.strata.prepare.enable == true
            then !strataPackExplicit && !strataMtpExplicit
            else strataPackExplicit == strataMtpExplicit
          );
        message = "hardware.amd-npu.strata: with strata.prepare.enable = true, strata.pack/strata.mtp must stay at their defaults (set prepare.enable = false to use your own paths). In the default mode, set either both or neither of strata.pack/strata.mtp; a partial override would leave the other pointing at a directory nothing provisions.";
      }
      {
        assertion = !cfg.strata.enable || !cfg.strata.vision.enable || cfg.strata.vision.mmproj != null;
        message = "hardware.amd-npu.strata.vision.enable requires strata.vision.mmproj (or set vision.enable = false).";
      }
      {
        assertion =
          !cfg.strata.enable
          || !(any (a: a == "--expert-cache" || lib.hasPrefix "--expert-cache=" a) cfg.strata.extraArgs);
        message = "hardware.amd-npu.strata.extraArgs must not contain --expert-cache; set strata.expertCache (an explicit count; Strata's `auto` is unsafe on unified memory).";
      }
      {
        assertion =
          !cfg.strata.enable
          || !(any (a: a == "--max-context" || lib.hasPrefix "--max-context=" a) cfg.strata.extraArgs);
        message = "hardware.amd-npu.strata.extraArgs must not contain --max-context; set strata.contextSize.";
      }
    ];

    hardware.amd-npu.lemonade.customModels = mkIf cfg.strata.enable {
      ${cfg.strata.modelName} = {
        checkpoint = cfg.strata.model;
        source = "local_path";
        recipe = "strata-nix";
        inherit (strataCatalogEntry) labels;
        recipe_options.ctx_size = strataCatalogEntry.contextWindow;
      };
    };

    hardware.amd-npu.strata.runConfig = mkIf cfg.strata.enable strataSettings;

    warnings =
      optional
      (cfg.enableLemonade && cfg.lemonade.allowedOrigins == [] && !builtins.elem cfg.lemonade.host ["localhost" "127.0.0.1" "::1"])
      "hardware.amd-npu.lemonade.host is non-loopback but lemonade.allowedOrigins is empty; browsers on other machines will get a 403 'Origin not allowed' error. Set lemonade.allowedOrigins to the origins that should reach it."
      # Checks gpuTarget as well as vllmGpuTarget: the CWSR bug crashes every
      # ROCm backend, so a llamacpp-only gfx1151 host must warn too.
      # A warning rather than an assertion — the fix can be backported to an
      # older kernel, which a version check cannot detect.
      ++ optional
      (cfg.enableLemonade
        && cfg.enableROCm
        && (cfg.gpuTarget == "gfx1151" || cfg.vllmGpuTarget == "gfx1151")
        && !versionAtLeast config.boot.kernelPackages.kernel.version "6.18.4")
      "A gfx1151 target is selected (hardware.amd-npu.gpuTarget / vllmGpuTarget), which needs Linux kernel >= 6.18.4 (or the CWSR fix backported) or ROCm can miscalculate VGPR counts and crash llamacpp:rocm, sd-cpp:rocm, and vllm:rocm. Kernel ${config.boot.kernelPackages.kernel.version} is below that; if it carries a backported fix, verify on the host with: grep -E \"cwsr_size|ctl_stack_size\" /sys/class/kfd/kfd/topology/nodes/*/properties"
      # Gated on enableNPU because gpuTarget's enum is Strix-only: a GPU-only
      # host may be on some other AMD GPU, where leaving gpuTarget out of the
      # list is precisely what it asked for.
      ++ optional
      (cfg.enableNPU
        && cfg.enableROCm
        && cfg.rocmGpuTargets != null
        && !(builtins.elem cfg.gpuTarget cfg.rocmGpuTargets))
      "hardware.amd-npu.rocmGpuTargets (${concatStringsSep ", " cfg.rocmGpuTargets}) does not include gpuTarget (${cfg.gpuTarget}), so no ROCm backend is compiled for this host's iGPU and llama-server / sd-server will fail to load kernels for it. Add ${cfg.gpuTarget} to the list, or leave rocmGpuTargets unset to take the shipped build, which covers it.";

    # Kernel configuration (NPU-only)
    boot.kernelModules = optionals cfg.enableNPU ["amdxdna"];

    # GTT pool sizing (opt-in). Raises what's *addressable*, not consumed — no
    # power cost. Needed on Strix Halo / 128 GB for large models; no-op on
    # Strix Point / 64 GB. modprobe.d form matches the Strix Halo wiki verbatim.
    boot.extraModprobeConfig = mkIf (cfg.gpuMemory.ttmSizeGiB != null) ''
      options ttm pages_limit=${toString (gttPages cfg.gpuMemory.ttmSizeGiB)}${ttmPagePoolClause}
    '';

    # Udev rules for NPU device access
    services.udev.extraRules = optionalString cfg.enableNPU ''
      # AMD NPU (amdxdna) — accel subsystem
      SUBSYSTEM=="accel", DRIVERS=="amdxdna", GROUP="video", MODE="0660"
      # AMD NPU — misc device fallback
      KERNEL=="accel*", SUBSYSTEM=="misc", ATTRS{driver}=="amdxdna", GROUP="video", MODE="0660"
    '';

    # PAM limits — unlimited memlock for NPU buffer allocation (video/render groups)
    security.pam.loginLimits = optionals cfg.enableNPU [
      {
        domain = "@video";
        type = "-";
        item = "memlock";
        value = "unlimited";
      }
      {
        domain = "@render";
        type = "-";
        item = "memlock";
        value = "unlimited";
      }
    ];

    # Environment variables for XRT plugin discovery
    environment.sessionVariables =
      optionalAttrs cfg.enableNPU {
        XILINX_XRT = "${xrt-combined}";
        XRT_PATH = "${xrt-combined}";
      }
      // optionalAttrs cfg.enableFastFlowLM {
        # nix manages the version; FLM's auto-update probe on every run/serve
        # is noise on a read-only nix-store binary. New in FLM 0.9.41.
        FLM_DISABLE_UPDATE_CHECK = "1";
        # OpenFlowLM-Next's oflm reads only its own name (upstream update.hpp:62).
        OFLM_DISABLE_UPDATE_CHECK = "1";
      }
      // optionalAttrs cfg.enableLemonade {
        # v10.7.0 reads backend bin paths + tuning only from config.json; point
        # the lemonade CLI / desktop app at our generated seed via the
        # LEMONADE_DEFAULTS_PATH, which lemonade reads itself.
        LEMONADE_DEFAULTS_PATH = lemonadeDefaultsFile;
      }
      // optionalAttrs (cfg.enableLemonade && cfg.enableROCm) {
        # Keeps the ROCm llamacpp backend offered: read directly by
        # is_ggml_hip_plugin_available()'s env probe (upstreamed in #2044).
        # Same package as the llamacpp-rocm backend above: the probe dlopens
        # this into the llama-server it sits beside.
        LEMONADE_GGML_HIP_PATH = "${llamaCppRocm}/lib/libggml-hip.so";
      };

    # Stable indirection symlinks lemonade's config.json bin paths point at.
    environment.etc = lemonadeBackendEtc;

    # System packages.
    #
    # The llama-cpp / whisper-cpp / stable-diffusion-cpp engines are deliberately
    # NOT installed here. Each ships its ggml backend .so files in $out/bin, and
    # putting those on the system PATH makes glib's GIO module loader dlopen them
    # as plugins and spam "Failed to load module" on every glib app. Nothing needs
    # them on PATH: lemond reads its backends from the /etc/lemonade/backends/*
    # symlinks below, and other consumers reference them by store path directly.
    environment.systemPackages =
      [
        pkgs.pciutils
        pkgs.lshw
      ]
      ++ optional cfg.enableNPU xrt-combined
      ++ optional cfg.enableFastFlowLM cfg.fastflowlm.package
      ++ optional cfg.enableLemonade lemonadePackage
      ++ optional cfg.enableROCm pkgs.rocmPackages.clr;

    # koko (kokoro TTS) is a runtime-downloaded prebuilt ELF that asks for
    # /lib64/ld-linux-x86-64.so.2; nix-ld swaps the stub for a real loader, and
    # its default libraries already cover koko's needs (openssl, gcc-libs).
    # mkDefault so hosts managing nix-ld themselves can still opt out.
    programs.nix-ld.enable = mkIf cfg.enableLemonade (mkDefault true);

    # The openmoss TTS backends need more than that base set. Both moss-tts-server
    # builds exit 127 without these, and lemond reports "openmoss-server failed to
    # start or become ready". Seen by running the binaries directly: the vulkan
    # build stops at libvulkan.so.1, rocm-stable at libomp.so and then
    # libhipblas.so.3. ldd is not a usable check here -- it does not go through
    # nix-ld, so it prints "not found" for libraries that do resolve at runtime.
    #
    # libraries is a listOf, so definitions from every module concatenate: this
    # adds to the nixpkgs base set rather than replacing it.
    programs.nix-ld.libraries = mkIf cfg.enableLemonade (
      [pkgs.vulkan-loader]
      ++ optionals cfg.enableROCm (with pkgs.rocmPackages; [llvm.openmp clr rocblas hipblas])
    );

    # Lemonade systemd service
    systemd.services.lemond = mkIf cfg.enableLemonade {
      description = "Lemonade AI Server";
      after = ["network-online.target"];
      wants = ["network-online.target"];
      wantedBy = optional cfg.lemonade.autoStart "multi-user.target";
      path = pathList ++ ["/run/current-system/sw"];
      environment =
        {
          # Backend bin paths plus global_timeout (0 disables lemond's 300s
          # upstream timeout — see lemonade-sdk/lemonade#1364) and the
          # flash-attn arg now live in the generated defaults.json; v10.7.0
          # dropped their env hooks. lemond reads LEMONADE_DEFAULTS_PATH itself.
          LEMONADE_DEFAULTS_PATH = lemonadeDefaultsFile;
        }
        // optionalAttrs cfg.enableNPU {
          XILINX_XRT = "${xrt-combined}";
          XRT_PATH = "${xrt-combined}";
        }
        // optionalAttrs cfg.enableROCm {
          LEMONADE_GGML_HIP_PATH = "${llamaCppRocm}/lib/libggml-hip.so";
        }
        // optionalAttrs cfg.enableFastFlowLM {
          # Suppress FLM's auto-update probe in the lemond-spawned subprocess.
          # New in FLM 0.9.41.
          FLM_DISABLE_UPDATE_CHECK = "1";
          # OpenFlowLM-Next's oflm reads only its own name (upstream update.hpp:62).
          OFLM_DISABLE_UPDATE_CHECK = "1";
        }
        // optionalAttrs config.programs.nix-ld.enable {
          # nix-ld exports these only as session vars; the unit doesn't inherit
          # them, so koko's loader can't find them without re-exporting here.
          NIX_LD = config.environment.sessionVariables.NIX_LD;
          NIX_LD_LIBRARY_PATH = config.environment.sessionVariables.NIX_LD_LIBRARY_PATH;
        }
        // optionalAttrs (cfg.lemonade.cacheDir != null) {
          HF_HOME = "${cfg.lemonade.cacheDir}/hf";
          LEMONADE_CACHE_DIR = "${cfg.lemonade.cacheDir}/lemonade";
        }
        // optionalAttrs (cfg.lemonade.allowedOrigins != []) {
          # env-only in lemonade >=11.5.0 — no config.json key to route this
          # through lemonade.settings.
          LEMONADE_ALLOWED_ORIGINS = concatStringsSep "," cfg.lemonade.allowedOrigins;
        };
      serviceConfig = {
        Type = "simple";
        User = cfg.lemonade.user;
        ExecStartPre = "${lemonadeReconcile}/bin/lemond-reconcile-config";
        ExecStart = "${lemonadePackage}/bin/lemond --port ${toString cfg.lemonade.port} --host ${cfg.lemonade.host}";
        Restart = "on-failure";
        RestartSec = "5s";
        KillSignal = "SIGINT";
        # A wedged GPU leaves the server in D state, which SIGKILL can't end;
        # the 90s default applies to both the stop signal and the kill.
        TimeoutStopSec = mkDefault "30s";
        LimitMEMLOCK = "infinity";
        # WhisperServer resolves its writable runtime dir from RUNTIME_DIRECTORY.
        RuntimeDirectory = "lemond";
      };
    };

    # systemd calls a Type=simple unit started as soon as it forks, so
    # `nixos-rebuild switch` returns instead of waiting out multi-GiB pulls.
    # A oneshot would make activation block on them.
    systemd.services.lemond-models = mkIf (cfg.enableLemonade && cfg.lemonade.models != []) {
      description = "Reconcile downloaded lemonade models";
      after = ["lemond.service"];
      requires = ["lemond.service"];
      # Requires= would otherwise pull lemond back up at boot behind autoStart.
      wantedBy = optional cfg.lemonade.autoStart "multi-user.target";
      serviceConfig = {
        Type = "simple";
        User = cfg.lemonade.user;
        ExecStart = "${lemonadeModelSync}/bin/lemond-sync-models";
        Restart = "no";
      };
    };

    # ds4-server: OpenAI-compatible DeepSeek V4 server. The package is
    # self-contained (rpath covers the ROCm libs), so it needs no LD_LIBRARY_PATH
    # like lemond — only GPU device access (render/video) and a writable state
    # dir for the optional SSD-streaming KV cache.
    systemd.services.ds4-server = mkIf cfg.ds4.enable {
      description = "ds4 DeepSeek V4 inference server";
      after = ["network-online.target"];
      wants = ["network-online.target"];
      wantedBy = optional cfg.ds4.autoStart "multi-user.target";
      # Declared on one side only: systemd derives the inverse, so starting
      # either unit stops the other.
      conflicts = optional (cfg.exclusiveInference && cfg.enableLemonade) "lemond.service";
      # Nothing provisions ds4.model - lemonade.models has its reconcile units,
      # this has no equivalent - so an absent GGUF is the expected first-boot
      # state on a new host. Without this the unit retries forever: RestartSec=5s
      # against systemd's default 5-starts-per-10s limiter never trips it, so it
      # spins silently rather than failing. The condition makes systemd skip it
      # and say why.
      unitConfig.ConditionPathExists = cfg.ds4.model;
      serviceConfig = {
        Type = "simple";
        User = cfg.ds4.user;
        SupplementaryGroups = ["video" "render"];
        ExecStart = concatStringsSep " " (
          [
            "${cfg.ds4.package}/bin/ds4-server"
            "--model ${cfg.ds4.model}"
            "--host ${cfg.ds4.host}"
            "--port ${toString cfg.ds4.port}"
          ]
          ++ optional (cfg.ds4.ctx != null) "--ctx ${toString cfg.ds4.ctx}"
          ++ cfg.ds4.extraArgs
        );
        Restart = "on-failure";
        RestartSec = "5s";
        KillSignal = "SIGINT";
        # Same wedged-GPU D-state stall as lemond: cap the 90s-twice default.
        TimeoutStopSec = mkDefault "30s";
        LimitMEMLOCK = "infinity";
        StateDirectory = "ds4";
      };
    };

    # Strata's pack and MTP runtime derive from the runtime GGUF shards and a
    # 4.9 GiB range-read download, so they cannot be store paths. This unit
    # builds them (or no-ops when the stamps match) into /var/lib/strata; the
    # shim refuses a load until the stamps exist, so nothing has to order lemond
    # after it and other backends are not delayed. Runs as the lemond user, so
    # the engine can read the outputs.
    #
    # exec, not oneshot: a oneshot's start job lasts until it exits, so
    # `nixos-rebuild switch` would wait out the first download. RemainAfterExit
    # keeps it active afterwards; a caller that needs the outputs waits for
    # SubState=exited (still `running` while it builds).
    systemd.services.strata-prepare = mkIf strataProvision {
      description = "Prepare Strata pack and MTP runtime from strata.model";
      after = ["network-online.target" "local-fs.target"];
      wants = ["network-online.target"];
      wantedBy = ["multi-user.target"];
      environment =
        {
          STRATA_MODEL = cfg.strata.model;
          STRATA_STATE_DIR = strataStateDir;
        }
        // optionalAttrs (strataModelDefault != null && cfg.strata.model == strataModelDefault) {
          STRATA_MODEL_FETCH = strataModelFetch;
        };
      serviceConfig = {
        Type = "exec";
        RemainAfterExit = true;
        User = cfg.strata.prepare.user;
        StateDirectory = "strata";
        ExecStart = "${strataPrepare}/bin/strata-prepare";
      };
    };
  };
}
