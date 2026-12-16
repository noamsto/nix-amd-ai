# Clef 2 decision service (README.md): Strata's quantized Clef 2 backbone on the iGPU under
# Cloudflare's BF16 JointSchemaHead on the CPU, behind a small HTTP API.
#
# The engine is the flake's strata-q4lite with strata-hidden.patch: a `--hidden` mode that writes the final hidden
# state of every position instead of logits. gfx1151-only, like strata-q4lite, and built against the TheRock SDK, so
# CI does not build this package. Weights are not part of it: clef2-server is pointed at a Xylolabs/clef-2-Strata
# snapshot and at the safetensors shard of Cloudflare/clef-2 that holds lm_head.weight.
{
  lib,
  runCommand,
  makeWrapper,
  python3,
  fetchPypi,
  strata-q4lite,
}: let
  engine = strata-q4lite.overrideAttrs (old: {
    pname = "strata-q4lite-hidden";
    patches = (old.patches or []) ++ [./strata-hidden.patch];
  });

  # transformers 5.27.1 is the first release with Qwen4 (the pinned nixpkgs has 5.22.1); the weights' tokenizer
  # subclasses its PreTrainedTokenizer. `kernels` is only for the GPU model path, which this service never takes.
  python = python3.override {
    packageOverrides = _: prev: {
      transformers = prev.transformers.overridePythonAttrs (_: rec {
        version = "5.27.1";
        src = fetchPypi {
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
  env = python.withPackages (ps: [ps.torch ps.transformers ps.safetensors ps.numpy ps.tiktoken]);
in
  runCommand "clef2-service" {
    nativeBuildInputs = [makeWrapper];
    passthru = {inherit engine python env;};
    meta = {
      description = "Clef 2 decisions on Strix Halo: Strata backbone and Cloudflare's BF16 decision head behind /v1/systemone";
      license = lib.licenses.mit;
      platforms = ["x86_64-linux"];
      mainProgram = "clef2-server";
    };
  } ''
    install -Dm644 ${./server.py} $out/share/clef2/server.py
    install -Dm644 ${./check.py} $out/share/clef2/check.py
    install -Dm644 ${./sample-request.json} $out/share/clef2/sample-request.json
    makeWrapper ${env}/bin/python $out/bin/clef2-server \
      --add-flags "-I $out/share/clef2/server.py" \
      --set-default CLEF2_ENGINE ${engine}/bin/strata-q4-lite \
      --set-default STRATA_HALO_Q4 1 \
      --set HF_HUB_OFFLINE 1 \
      --set TRANSFORMERS_OFFLINE 1 \
      --set HF_HUB_DISABLE_TELEMETRY 1
    makeWrapper ${python3.interpreter} $out/bin/clef2-check \
      --add-flags "-I $out/share/clef2/check.py"
  ''
