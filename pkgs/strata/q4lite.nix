# Strata's `.strata` pack engine (Niko1221/Strata v0.2.29, MIT): the `strata-q4-lite` program, the engine the Compact,
# Balanced and Ultra pack builds run (docs/QWEN4_35B.md §15), compiled for a HIP card with the Strix Halo paths built in
# (-DSTRATA_HALO_Q4_BUILD=ON). That switch is a *build* flag, not a runtime one: it only compiles the code in
# (engine/cmake/strata_geometry.cmake); the paths stay dormant until an operator sets STRATA_HALO_Q4=1 on a gfx1151 card,
# and STRATA_HALO_Q4_EXACT=1 narrows them to the parts whose greedy output is identical to the switch-off engine.
#
# engine/src/q4lite is its own CMake project (`cmake -S engine/src/q4lite`), so this recipe is not ./qwen4.nix's: it
# builds that directory as the top level and selects HIP and the card through its own Q4LITE_HIP / Q4LITE_HIP_ARCH, not
# through the engine's CMAKE_HIP_ARCHITECTURES. -DSTRATA_ENABLE_HIP=ON is still required, though:
# engine/cmake/strata_geometry.cmake gates STRATA_Q4_OPT and STRATA_HALO_Q4_BUILD on it, so without it the q4_lite
# geometry and the Strix Halo paths are compiled out. The project also declares the static libraries q4lite_core and
# q4lite_gpu and three test executables under enable_testing(), and there is no switch to skip the tests, so ninjaFlags
# names the engine target instead of building everything.
#
# Engine program only: no tuning table and no Python server. The server is terminal/serve/server.py from the same tree,
# which starts this binary with `--serve` and keeps the tokenizer, the chat template, the tool-call parsing and the HTTP
# APIs in Python — the engine takes token ids and returns token ids, and has no tokenizer and no HTTP of its own.
{
  lib,
  stdenv,
  fetchFromGitHub,
  callPackage,
  cmake,
  ninja,
  python3,
  glibc,
}: let
  sources = import ./sources.nix;
  therock = callPackage ./therock-sdk.nix {};
  python = python3.withPackages (ps: [ps.jinja2 ps.pyyaml ps.numpy ps.regex ps.requests ps.psutil ps.pillow ps.jsonschema ps.referencing ps.truststore ps.certifi]);
  gcc = stdenv.cc.cc;
  # TheRock's clang is not the Nix cc wrapper: it needs the host C++ and C library locations spelled out.
  hipHostFlags = lib.concatStringsSep " " [
    "--gcc-toolchain=${gcc}"
    "-idirafter ${lib.getDev glibc}/include"
    "-B${glibc}/lib"
    "-L${glibc}/lib"
    "-L${gcc.lib}/lib"
    "-Wl,-rpath,${glibc}/lib:${gcc.lib}/lib"
    "-Wl,--dynamic-linker=${stdenv.cc.bintools.dynamicLinker}"
  ];
in
  stdenv.mkDerivation {
    pname = "strata-q4lite";
    version = "0.2.29";

    src = fetchFromGitHub {
      owner = "Niko1221";
      repo = "Strata";
      inherit (sources.strata-qwen4) rev hash;
    };

    nativeBuildInputs = [cmake ninja];

    # The cmake hook runs cmake from the build dir, so this path is relative to that dir, not to the source root.
    cmakeDir = "../engine/src/q4lite";

    cmakeFlags = [
      "-DCMAKE_BUILD_TYPE=Release"
      # This directory's own switch: HIP instead of CUDA, and the gfx1151 card (the default there is gfx1201).
      "-DQ4LITE_HIP=ON"
      "-DQ4LITE_HIP_ARCH=gfx1151"
      # The engine's shared geometry switch: the Strix Halo paths need q4_lite *and* a HIP build to be compiled in.
      "-DSTRATA_ENABLE_HIP=ON"
      "-DSTRATA_GEOMETRY=q4_lite"
      "-DSTRATA_HALO_Q4_BUILD=ON"
      # The SDK is the gfx1151-only TheRock tarball, so this package is gfx1151-only.
      "-DCMAKE_HIP_COMPILER=${therock}/lib/llvm/bin/clang++"
      "-DCMAKE_HIP_COMPILER_ROCM_ROOT=${therock}"
      "-DCMAKE_PREFIX_PATH=${therock};${therock}/lib/rocm_sysdeps;${therock}/lib/llvm"
      "-DCMAKE_EXE_LINKER_FLAGS=-Wl,-rpath,${therock}/lib:${therock}/lib/rocm_sysdeps/lib"
    ];

    env = {
      # The CPU kernels are built with AVX2/FMA (and, optionally, a separate AVX-512 file); the cc-wrapper drops native
      # flags unless this is 0, which leaves the CPU paths without them.
      NIX_ENFORCE_NO_NATIVE = "0";
      ROCM_PATH = "${therock}";
      HIP_PATH = "${therock}";
      HIP_PLATFORM = "amd";
    };
    preConfigure = ''
      # One word per flag would split this value; cmakeFlagsArray keeps it whole. Without the device-lib path HIP cannot
      # reach the gfx1151 bitcode, and without hipHostFlags it cannot find libstdc++ or glibc's headers.
      cmakeFlagsArray+=("-DCMAKE_HIP_FLAGS=--rocm-path=${therock} --rocm-device-lib-path=${therock}/lib/llvm/amdgcn/bitcode ${hipHostFlags}")
      export PATH=${therock}/bin:${therock}/lib/llvm/bin:$PATH
      export LD_LIBRARY_PATH=${therock}/lib:${therock}/lib/rocm_sysdeps/lib:${therock}/lib/llvm/lib''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
    '';

    # The project also builds its vision-prompt test executable; only the engine is packaged.
    ninjaFlags = ["strata-q4-lite"];

    installPhase = ''
      runHook preInstall
      install -Dm755 strata-q4-lite $out/bin/strata-q4-lite
      runHook postInstall
    '';

    passthru = {inherit therock python;};

    meta = {
      description = "Strata .strata pack engine (Compact/Balanced/Ultra, q4_lite shape, Strix Halo gfx1151 speed paths) against pinned ROCm 7.14.1";
      homepage = "https://github.com/Niko1221/Strata";
      license = lib.licenses.mit;
      platforms = ["x86_64-linux"];
      mainProgram = "strata-q4-lite";
    };
  }
