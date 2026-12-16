# The flake's strata-q4-lite (Niko1221/Strata v0.2.29) with strata-hidden.patch: a `--hidden` mode that writes the
# final hidden state of every position (the input of the LM head) instead of logits. Throwaway: not a flake output,
# and pkgs/strata is untouched.
#   nix-build experiments/clef2-strata/engine.nix --max-jobs 2 --cores 12 -o /tmp/strata-q4lite-hidden
let
  flake = import ../../default.nix;
in
  flake.packages.x86_64-linux.strata-q4lite.overrideAttrs (old: {
    pname = "strata-q4lite-hidden";
    patches = (old.patches or []) ++ [./strata-hidden.patch];
  })
