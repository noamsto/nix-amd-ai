# The engine of the flake's clef2-service: strata-q4-lite (Niko1221/Strata v0.2.29) with pkgs/clef2/strata-hidden.patch,
# a `--hidden` mode that writes the final hidden state of every position (the input of the LM head) instead of logits.
#   nix-build experiments/clef2-strata/engine.nix --max-jobs 2 --cores 12 -o strata-hidden
let
  flake = import ../../default.nix;
in
  flake.packages.x86_64-linux.clef2-service.engine
