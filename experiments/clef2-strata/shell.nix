# Throwaway experiment shell for the Clef 2 on Strata spike (#401). Not a flake output: nothing under pkgs/,
# modules/, or flake.nix references this. Weights (Cloudflare/clef-2 BF16, ~112 GB; Xylolabs/clef-2-Strata
# packs) land in the ambient HF cache, never in the repo.
#
# transformers is overridden to 5.27.1, the first release with `qwen4_moe` (the pinned nixpkgs has 5.22.1).
# Its `kernels>=0.19.1` requirement is dropped: Clef loads with use_kernels=False and the CPU path uses the torch
# fallbacks.
let
  flake = import ../../default.nix;
  pkgs = import flake.inputs.nixpkgs {};

  python = pkgs.python3.override {
    packageOverrides = _: prev: {
      transformers = prev.transformers.overridePythonAttrs (_: rec {
        version = "5.27.1";
        src = pkgs.fetchPypi {
          pname = "transformers";
          inherit version;
          hash = "sha256-hWvoCJoJAsD15P3q3RtFziFNkbGkreT7etmdJi5ODE8=";
        };
        patches = [];
        pythonRemoveDeps = ["kernels"];
        doCheck = false;
      });
    };
  };

  env = python.withPackages (ps:
    with ps; [
      torch
      transformers
      safetensors
      huggingface-hub
      numpy
      tiktoken
      # tokenization_qwen4.py imports it lazily, but trust_remote_code's import check requires it.
      xgrammar
      psutil
    ]);
in
  pkgs.mkShell {
    packages = [env pkgs.jq];
    HF_HUB_DISABLE_TELEMETRY = "1";
    HF_HUB_OFFLINE = "1";
  }
