{
  lib,
  stdenv,
  callPackage,
  fetchFromGitHub,
  cmake,
  ninja,
  pkg-config,
  python3,
  jq,
  nlohmann_json,
  cli11,
  curl,
  zstd,
  brotli,
  httplib,
  libwebsockets,
  mbedtls,
  openssl,
  systemd,
  libcap,
  libdrm,
  fastflowlm,
  llama-cpp-cpu,
  llama-cpp-rocm,
  llama-cpp-vulkan,
  whisper-cpp,
  whisper-cpp-vulkan,
  stable-diffusion-cpp,
  stable-diffusion-cpp-rocm,
  stable-diffusion-cpp-vulkan,
  # Default-on opt-out flags. Headless / server-only consumers can flip these
  # off via .override to skip the npm/Rust builds and shrink the closure.
  withWebApp ? true,
  withDesktopApp ? true,
}: let
  version = import ./version.nix;

  src = fetchFromGitHub {
    owner = "lemonade-sdk";
    repo = "lemonade";
    rev = "v${version}";
    hash = "sha256-t8RpMr7CBeMl9i/NlEm/K0Wox5CZaMn8IS3bDCvr4O4=";
  };

  web-app = callPackage ./web-app.nix {inherit src version;};
  tauri-frontend = callPackage ./tauri-frontend.nix {inherit src version;};
  tauri-app = callPackage ./tauri-app.nix {inherit src version tauri-frontend;};
in stdenv.mkDerivation {
  pname = "lemonade";
  inherit version src;

  # Native `strata` recipe: registers a Strata shim backend so a custom model
  # with `recipe = "strata"` starts the shim, instead of taking over the
  # `ds4` recipe and its real DeepSeek V4 models. A patch file rather than an
  # inline substituteInPlace because it adds three source files plus a
  # LEMON_BACKENDS entry. Drop once upstream ships a per-model custom backend
  # (lemonade-sdk/lemonade#3583) or accepts this recipe. See noamsto/nix-amd-ai#285.
  patches = [./patches/strata-recipe.patch];

  nativeBuildInputs = [
    cmake
    ninja
    pkg-config
    python3
    jq
  ];

  buildInputs = [
    nlohmann_json
    cli11
    curl
    zstd
    brotli
    httplib
    libwebsockets
    mbedtls
    openssl
    systemd
    libcap
    libdrm
  ];

  cmakeFlags = [
    (lib.cmakeFeature "CMAKE_BUILD_TYPE" "Release")
    # Web app and Tauri are built as separate derivations and merged in
    # postInstall, so the C++ build never runs npm or cargo itself.
    (lib.cmakeBool "BUILD_WEB_APP" false)
    (lib.cmakeBool "BUILD_TAURI_APP" false)
    (lib.cmakeBool "REQUIRE_LINUX_TRAY" false)
  ];

  postPatch = ''
    # Since 2026.x the version is derived from git state (tools/version.py); a
    # tarball has no .git, so it would fall back to a date-stamped
    # YYYY.WW.0~0.nogit dev version. .version is the script's own override.
    echo -n "${version}" > .version

    # Two install(CODE ...) blocks in cli and the top-level CMakeLists try
    # to symlink binaries / units into /usr/bin and /usr/lib/systemd/system
    # via $ENV{DESTDIR} — designed for Debian's DESTDIR-staged build. In
    # Nix, DESTDIR is unset and CMAKE_INSTALL_PREFIX is $out, so
    # $ENV{DESTDIR}/usr/bin resolves to /usr/bin, which the sandbox refuses.
    # Drop those symlink blocks; the binaries and unit live at
    # $out/{bin,lib/systemd/system}/ and the NixOS module wires them in.
    sed -i '/Create symlink in standard bin path only if not installing to/,/^endif()$/d' \
      src/cpp/cli/CMakeLists.txt
    # singular/plural tolerant: v10.8.1 pluralized the comment ("symlinks ... search paths").
    sed -i '/Create symlinks\? in standard systemd search paths\? only if not installing to/,/^    endif()$/d' CMakeLists.txt

    # secrets.conf install rule writes to an absolute /etc path (11.8.0 moved it
    # from /etc/lemonade/conf.d to /etc/default, loaded via
    # EnvironmentFile=-/etc/default/lemond). The NixOS module is what owns /etc,
    # not us — relocate the template under $out so it ships with the derivation
    # but doesn't try to populate /etc.
    substituteInPlace CMakeLists.txt \
      --replace-fail \
        'DESTINATION /etc/default' \
        'DESTINATION share/lemonade/conf.d.example'

    # Don't abort downloads when the SSE progress stream's TCP socket goes
    # away. WebKitGTK suspends the network process for backgrounded windows
    # (different workspace, minimized) at ~60-90s, killing the SSE stream and
    # losing GBs of partial download. Upstream's DownloadManager::stream
    # (services/download_manager.cpp) sets `disconnected` and returns false on
    # a failed write, which cancels the transfer; here a failed write does
    # neither, so the download finishes in the background and the next client
    # poll sees it as installed. See noamsto/nix-amd-ai#5.
    #
    # progress_cb fires per progress tick, not per disconnect, so logging on
    # every failed write buries the journal once the socket is gone: 149998 of
    # 150010 lines in a 3-minute window during one download, with journald
    # dropping up to 529815 more per 30s. Latch it to one line per stream.
    substituteInPlace src/cpp/server/services/download_manager.cpp \
      --replace-fail \
        'bool complete_sent = false;
            auto disconnected = std::make_shared<std::atomic<bool>>(false);
            DownloadProgressCallback progress_cb =
                [&sink, &complete_sent, disconnected](const DownloadProgress& p) -> bool {' \
        'bool complete_sent = false;
            bool disconnect_logged = false;
            auto disconnected = std::make_shared<std::atomic<bool>>(false);
            DownloadProgressCallback progress_cb =
                [&sink, &complete_sent, &disconnect_logged](const DownloadProgress& p) -> bool {' \
      --replace-fail \
        'if (!write_sse_event(sink, p.complete ? "complete" : "progress", event_data)) {
                    LOG(INFO, "Server") << "Client disconnected, cancelling download" << std::endl;
                    disconnected->store(true);
                    return false;
                }
                return true;' \
        'if (!write_sse_event(sink, p.complete ? "complete" : "progress", event_data) && !disconnect_logged) {
                    disconnect_logged = true;
                    LOG(INFO, "Server") << "Client disconnected; download continues in background" << std::endl;
                }
                return true;' \
      --replace-fail \
        '// A failed socket write kills the update channel and the transfer: the
            // token answers on curl'"'"'s next tick.' \
        '// `disconnected` is never set (see above), so this token never
            // cancels the transfer.'

    # Same disconnect fix for the Ollama /api/pull route: its progress callback
    # cancelled the download on a failed write. Log the disconnect once per stream.
    substituteInPlace src/cpp/server/routes/ollama/pull.cpp \
      --replace-fail \
        '                        DownloadProgressCallback progress_cb = [&sink](const DownloadProgress& p) -> bool {' \
        '                        bool disconnect_logged = false;
                            DownloadProgressCallback progress_cb = [&sink, &disconnect_logged](const DownloadProgress& p) -> bool {' \
      --replace-fail \
        '                            if (!sink.write(ndjson.c_str(), ndjson.size())) {
                                    return false;
                                }
                                return true;' \
        '                            if (!sink.write(ndjson.c_str(), ndjson.size()) && !disconnect_logged) {
                                    disconnect_logged = true;
                                    LOG(INFO, "Server") << "Client disconnected; download continues in background" << std::endl;
                                }
                                return true;'

    # The HF-variant pull path gates GGUF architectures through this static
    # allowlist (#367): GET /api/v1/pull/variants refuses a repo whose GGUF
    # architecture is missing from it, so an absent entry is a runtime
    # `lemonade pull` refusal nothing else in this derivation would notice.
    # Upstream generates the list from the llama.cpp refs it ships and names
    # them in the header's banner; the llama.cpp we build is the one
    # `llamaCppPin` in flake.nix names, so check that banner on every bump.
    # If this guard fires, re-add the entry byte-wise sorted — the lookup is
    # std::binary_search — with the declared array size bumped to match. Only
    # the variant-browsing route is gated; a plain POST /api/v1/pull with an
    # explicit checkpoint is not (#367).
    grep -q '"inkling2_loop"' src/cpp/include/lemon/llamacpp_architectures_generated.h \
      || { echo "ERROR: lemonade's llama.cpp architecture allowlist lacks inkling2_loop, which our llama-cpp pin serves; re-add the allowlist injection (sorted, array size bumped). See noamsto/nix-amd-ai#367." >&2; exit 1; }

    # Never fetch lemonade's downloaded "TheRock" ROCm runtime: it prepends its
    # lib/ to LD_LIBRARY_PATH for rocm-stable, shadowing our nix sd-server /
    # llama-server's own ROCm libs (same sonames) with TheRock copies that need
    # libatomic.so.1 — absent on NixOS, so the loader exits 127 (#57). Forcing
    # will_install_therock() false skips the download; with no TheRock dir,
    # get_therock_lib_path() returns "" and every injection site falls back to
    # the binary's RUNPATH. Keep the therock key so get_therock_version() lookups
    # don't throw.
    substituteInPlace src/cpp/server/backend_manager.cpp \
      --replace-fail \
        'bool will_install_therock(const std::string& os, const json& backend_versions) {' \
        'bool will_install_therock(const std::string& os, const json& backend_versions) {
    return false;  // nix-amd-ai#57: ship self-contained ROCm binaries, never fetch TheRock'

    # Pin backend_versions.json to whatever fastflowlm / llama-cpp /
    # whisper-cpp / sd-cpp builds we ship, so lemonade's "installed vs
    # needs update" check stays satisfied and it doesn't try to download
    # backends at runtime. sd-cpp.cpu uses the vanilla nixpkgs version
    # (master-NNN-HASH); ROCm/Vulkan variants share the same upstream
    # commit so one version covers all three sd-cpp keys.
    if [ -f src/cpp/resources/backend_versions.json ]; then
      jq '.flm.npu = "v${fastflowlm.version}"
          | .llamacpp.cpu = "b${llama-cpp-cpu.version}"
          | .llamacpp."rocm-stable" = "b${llama-cpp-rocm.version}"
          | .llamacpp.vulkan = "b${llama-cpp-vulkan.version}"
          | .whispercpp.cpu = "v${whisper-cpp.version}"
          | .whispercpp.vulkan = "v${whisper-cpp-vulkan.version}"
          | ."sd-cpp".cpu = "${stable-diffusion-cpp.version}"
          | ."sd-cpp"."rocm-stable" = "${stable-diffusion-cpp-rocm.version}"
          | ."sd-cpp".vulkan = "${stable-diffusion-cpp-vulkan.version}"' \
        src/cpp/resources/backend_versions.json > src/cpp/resources/backend_versions.json.tmp
      mv src/cpp/resources/backend_versions.json.tmp src/cpp/resources/backend_versions.json
    fi
  '';

  # lemond looks for resources/ adjacent to its own binary (it tries
  # ${argv0_dir}/resources first, then /opt/share/lemonade-server/resources).
  # Neither matches our store layout, so the bin/resources symlink satisfies
  # the relative lookup. The web UI lives where BUILD_WEB_APP=ON would have
  # produced it (share/lemonade-server/resources/web-app/), as a symlink to
  # the buildNpmPackage output to avoid duplicating ~3 MB into our closure.
  postInstall = ''
    ln -s ../share/lemonade-server/resources $out/bin/resources
  ''
  + lib.optionalString withWebApp ''
    ln -s ${web-app} $out/share/lemonade-server/resources/web-app
  ''
  + lib.optionalString withDesktopApp ''
    ln -s ${tauri-app}/bin/lemonade-app $out/bin/lemonade-app
    install -d $out/share/applications $out/share/pixmaps
    ln -s ${tauri-app}/share/applications/lemonade-app.desktop $out/share/applications/lemonade-app.desktop
    ln -s ${tauri-app}/share/pixmaps/lemonade-app.svg $out/share/pixmaps/lemonade-app.svg
  '';

  # Surface the inner staging derivations so each can be built independently
  # for hash refresh and debugging:
  #   nix build .#lemonade.web-app
  #   nix build .#lemonade.tauri-frontend
  #   nix build .#lemonade.tauri-app
  passthru = {
    inherit web-app tauri-frontend tauri-app;
  };

  meta = {
    description = "Local AI server with OpenAI-compatible API for NPU/GPU inference";
    homepage = "https://github.com/lemonade-sdk/lemonade";
    license = lib.licenses.asl20;
    platforms = ["x86_64-linux"];
    mainProgram = "lemond";
  };
}
