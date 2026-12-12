# Strata's Qwen4 engine (Niko1221/Strata v0.2.29, MIT): the `strata` program compiled for the Qwen4-35B-A3B shape at
# -DSTRATA_GEOMETRY=q4_lite, with the Strix Halo speed paths built in (-DSTRATA_HALO_Q4_BUILD=ON). That switch is a
# *build* flag, not a runtime one: it only compiles the code in (engine/cmake/strata_geometry.cmake); the paths stay
# dormant until an operator sets STRATA_HALO_Q4=1 on a gfx1151 card (40 CUs, integrated), and STRATA_HALO_Q4_EXACT=1
# narrows them to the parts whose greedy output is bitwise identical to the switch-off engine. On any other card, or
# without the variable, the binary runs the text a build without the flag ran.
#
# This tree is v0.2.29, not the v0.2.15 pin the Flash-Next engine uses (./sources.nix keeps both), so the recipe differs
# from ./default.nix: the CMake project moved down to engine/ (cmakeDir), ggml is vendored at
# engine/third_party/strata-ggml (no STRATA_GGML_DIR argument any more), and the prefill-MMQ switches of v0.2.15 are gone.
#
# Engine program only: no strata-vision (the CPU image encoder; this build is the q4_lite text path), no strata-server
# (the Python HTTP server and its tools) and no share/strata — but the gfx1151 hipBLASLt tuning table does travel, beside
# the binary, where the engine looks for it on its own. The module wiring that starts it on halo is a follow-up step.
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
    pname = "strata-qwen4";
    version = "0.2.29";

    src = fetchFromGitHub {
      owner = "Niko1221";
      repo = "Strata";
      inherit (sources.strata-qwen4) rev hash;
    };

    nativeBuildInputs = [cmake ninja];

    # 0.2.29 keeps the CMake project under engine/.
    cmakeDir = "../engine";

    cmakeFlags = [
      "-DCMAKE_BUILD_TYPE=Release"
      "-DSTRATA_ENABLE_HIP=ON"
      "-DSTRATA_ENABLE_CUDA=OFF"
      "-DSTRATA_BUILD_TESTS=OFF"
      # The Qwen4-35B-A3B shape (include/strata/core/geometries/q4_lite.hpp), not the default flash_next.
      "-DSTRATA_GEOMETRY=q4_lite"
      # Compile the Strix Halo paths in; inert until STRATA_HALO_Q4=1 is set at run time.
      "-DSTRATA_HALO_Q4_BUILD=ON"
      # The SDK is the gfx1151-only TheRock tarball, so this package is gfx1151-only.
      "-DCMAKE_HIP_ARCHITECTURES=gfx1151"
      "-DCMAKE_HIP_COMPILER=${therock}/lib/llvm/bin/clang++"
      "-DCMAKE_HIP_COMPILER_ROCM_ROOT=${therock}"
      "-DCMAKE_PREFIX_PATH=${therock};${therock}/lib/rocm_sysdeps;${therock}/lib/llvm"
      "-DCMAKE_EXE_LINKER_FLAGS=-Wl,-rpath,${therock}/lib:${therock}/lib/rocm_sysdeps/lib"
    ];

    env = {
      # ggml is built with -march=native; the cc-wrapper drops that flag unless this is 0, which leaves the CPU paths
      # without AVX.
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

    # The `all` target also carries the helper executables (strata-gguf, strata-dequant, the qwen35 reference programs);
    # only the engine is used.
    ninjaFlags = ["strata"];

    installPhase = ''
      runHook preInstall
      install -Dm755 strata $out/bin/strata
      # Without STRATA_HIPBLASLT_TUNING the engine looks the table up itself, at
      # <directory of /proc/self/exe>/tuning/<gcnArchName>-hipblaslt-<hipBLASLt version>.txt (engine/src/prefill/gemm.cu),
      # which is why the file is installed under bin/tuning with exactly this name: gfx1151 is the card, and the
      # hipBLASLt version comes from the pinned TheRock (sources.therock.hipblaslt), so bumping the tarball moves this
      # path with it. The engine also accepts a V2 table whose version is >= 100500, but 100401 is the one this ROCm
      # ships. A table-less gfx1151 start falls back to plain hipBLAS and measures the prompt GEMMs materially slower.
      install -Dm644 "$src/terminal/tools/hip/gfx1151-hipblaslt-${sources.therock.hipblaslt}.txt" $out/bin/tuning/gfx1151-hipblaslt-${sources.therock.hipblaslt}.txt
      runHook postInstall
    '';

    passthru = {inherit therock python;};

    meta = {
      description = "Strata Qwen4-35B-A3B engine (q4_lite shape, Strix Halo gfx1151 speed paths) against pinned ROCm 7.14.1";
      homepage = "https://github.com/Niko1221/Strata";
      license = lib.licenses.mit;
      platforms = ["x86_64-linux"];
      mainProgram = "strata";
    };
  }
