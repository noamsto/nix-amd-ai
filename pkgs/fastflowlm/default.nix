{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
  ninja,
  pkg-config,
  jq,
  boost,
  curl,
  libdrm,
  libedit,
  libjpeg_turbo,
  libogg,
  libopus,
  libuuid,
  libvorbis,
  libwebp,
  cargo,
  rustc,
  rustPlatform,
  autoPatchelfHook,
  versionCheckHook,
  # Not plain xrt: the plugin has to sit next to the libxrt_coreutil flm
  # loads, see pkgs/xrt-combined.
  xrt-combined,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "fastflowlm";
  version = "1.0.16";

  __structuredAttrs = true;
  strictDeps = true;

  src = fetchFromGitHub {
    owner = "ROCm";
    repo = "FastFlowLM";
    tag = "v${finalAttrs.version}";
    hash = "sha256-znc+oGvvZkc+S94l0hjj6tSo0dOFDqnVF6lL5jHMA0I=";
    # third_party/tokenizers-cpp is built below; third_party/xgrammar's
    # sources are compiled straight into flm.
    fetchSubmodules = true;
  };

  # flm serve's request handling has bugs, found by running OpenFlowLM-Next's
  # server-api conformance suite against it (#164, #171, #173), by review
  # (#175, #187), and by the conformance runs' startup probe (#178). The series,
  # in the order the patches apply:
  #   - use-system-codecs.patch: see the note above the patch.
  #   - qwen3-5-omni-prefill-cancel.patch (#209): Qwen3_5_Omni::insert checks
  #     the cancellation predicate between prefill chunks and, on a cancel,
  #     sets stop_reason = CANCEL_DETECTED and breaks -- but still sampled
  #     from last_thinker_result (only assigned on the last chunk, so stale on
  #     an early cancel), bumped total_tokens, checkpointed and returned true.
  #     The caller then ran generate(), whose forced thinking block does four
  #     NPU forwards and samples a token before its first cancel check, so a
  #     request cancelled mid-prefill decoded one token from a truncated
  #     prompt. It now returns false right after meta_info.prompt_tokens, as
  #     AutoModel::_shared_insert and Qwen3VL_Flash::insert do: before
  #     total_tokens, sampling and checkpoint, so no KV/checkpoint state is
  #     left half-updated. No model_list.json entry selects this class, so
  #     the fix is build-verified only (#209).
  #   - thread-safe-localtime.patch (#197): flm serve runs its handlers on I/O
  #     threads, and minja's strftime_now (from chat_template::apply) called the
  #     non-reentrant localtime(), which shares one process-wide static struct
  #     tm, so concurrent chat requests raced it. It now uses localtime_r with a
  #     caller-owned struct tm. (v1.0.16 already uses localtime_r in the request
  #     logger, server.cpp get_current_time_string(), and in handle_ps, which
  #     keeps separate local and UTC buffers and compares (year, day-of-year),
  #     so those two sites of the original patch are dropped.)
  #   - accept-error-backoff.patch (#207): do_accept re-armed unconditionally
  #     after its handler ran, including when async_accept had failed. A
  #     persistent accept error such as EMFILE/ENFILE -- once the process is
  #     out of file descriptors -- fails again the instant the next accept is
  #     armed, so the I/O thread spun on it and never let a descriptor free
  #     up. The error branch now waits 100 ms on a steady_timer before
  #     re-arming; the success path (including the connection-cap reject) is
  #     unchanged, and the pending connection stays in the backlog, so it is
  #     accepted once a descriptor is available. The accept result is read
  #     before remote_endpoint(ec), which overwrites ec, so a client that reset
  #     before the endpoint lookup is not delayed. Measured on halo under
  #     descriptor exhaustion (against v1.0.14): the process burned ~3 cores
  #     before and stayed idle after, and it accepts again once the limit is
  #     restored.
  #   - lm-config-throw.patch (#220): LM_Config::_load_json() called exit(1)
  #     when a model directory had no config.json, so the fault was
  #     uncatchable and killed the process on every path that parsed a
  #     model's config -- `flm pull`, and the optional whisper-v3 /
  #     cohere-transcribe2 / r2t2 / embed-gemma loads at `flm serve` startup.
  #     It now throws std::runtime_error and its callers handle it:
  #     ensure_model_loaded answers the serve request path 500 through its own
  #     try; pull_model's existing catch turns it into a clean CLI error and
  #     exit 1; and the optional startup loads log the fault, drop ASR (every
  #     ASR engine ensure_asr_model_loaded can create, now including v1.0.16's
  #     Cohere Transcribe) and, for --embed, the embedding preload, and keep
  #     serving chat models instead of aborting startup.
  #   - model-identity.patch (#173): a request naming a model tag the build
  #     does not know evicted the served model, loaded llama3.2:1b in its
  #     place, and answered under the requested tag. v1.0.16 refuses an unknown
  #     or embedding tag before the load on every generation route
  #     (generation_model_error: 404 for an unknown tag, 400 for an embedding
  #     tag, and 400 for a no-model request), so that part of the patch is
  #     dropped. What is carried: /api/generate, /api/chat and /v1/completions
  #     refused only embedding tags, so a whisper, d3 or d1 tag still reached
  #     resolve_model_load(), which substitutes llama3.2:1b for those families
  #     and loaded it under the requested tag -- they now go through
  #     chat_model_error() like /v1/chat/completions, answering 400 before any
  #     load; a per-request `backend` the family does not provide is refused
  #     400 in generation_model_error() (resolve_model_load() would report it
  #     only as a failed 500 load); and a model_list.json entry with no or a
  #     non-string `details.family`, or a size map that is not an object, is a
  #     server-side fault answered 500 instead of the 400 a json::exception
  #     would become. Status codes are integers: a string code (the patch's
  #     old "model_not_found") no longer maps to a status in v1.0.16's error
  #     extraction and would answer 200. Not carried: an explicit
  #     `"model": "model-faker"` or "" is served by the loaded chat model, as
  #     upstream does.
  #   - model-list-entry-validation.patch (#204, #205): two more malformed
  #     model_list.json paths broke the #181 contract. A bare tag whose size
  #     map is not an object made rectify_model_tag() read begin().key() on it
  #     (invalid_iterator, answered 400); it now throws std::runtime_error,
  #     caught inside ensure_model_loaded's try before anything is unloaded and
  #     answered 500 model_load_failed (#205). (An empty size map is handled by
  #     v1.0.16, and its try around resolve_model_load() already covers a
  #     throwing rectify_model_tag().) And an entry with a missing or non-array
  #     `files` had get_missing_files() swallow the type_error and report
  #     nothing missing, so a model not on disk reached
  #     LM_Config::_load_json; the chat entry's `files` is validated up front
  #     (a non-empty array of strings that lists config.json), so the same
  #     malformed entry is refused 500 model_load_failed without unloading
  #     (#204).
  #   - embed-task-prompt.patch: /v1/embeddings took its task prompt from
  #     `prompt_name` (alias `task_type`) and used the query prefix without
  #     either. v1.0.16 reads only each input item's `task` (the name
  #     Gemma_Embedding's prefix function takes), so those two fields would be
  #     ignored and the vector would silently carry the query prefix.
  #     handle_embeddings resolves both fields before the model is touched,
  #     writing each item's `task` (a bare string input becomes {"text": ...,
  #     "task": ...}), with the old names mapped to upstream's vocabulary
  #     (Retrieval-query and search_query are query, STS is
  #     sentence_similarity, ...); a value that is not a string, an unknown
  #     name, or two fields (or an item's `task`) that name different tasks is a
  #     400. Names the old table accepted but the model has no prompt for
  #     (MultilabelClassification, BitextMining, search_result) are a 400 as
  #     unknown instead of a query vector. A request with only `task` is
  #     untouched.
  #   - ps-loaded-models.patch (#178, #184): GET /api/ps never listed the
  #     loaded embedding model. v1.0.16 builds /api/ps from each chat slot's
  #     published entry under model_info_mutex (which also fixes the sentinel
  #     lookup of #178 and the unlocked read of auto_chat_engine of #184), but
  #     lists no embedding model. The patch adds it, like Ollama, from a tag
  #     ensure_embed_model_loaded publishes under its own mutex rather than
  #     reading current_embedding_tag, because handle_embeddings holds
  #     embedding_mutex for the whole request, model download included, so
  #     /api/ps would stall behind a pull. Whisper (--asr) is not listed.
  #     v1.0.16 keeps a `model-faker` placeholder entry for a single-slot
  #     server with nothing loaded (1.0.14 answered an empty list); that is
  #     upstream's choice and stays.
  #   - cancel-request-id.patch (#210): every route, POST /api/cancel
  #     included, registered its own cancellation token under the body's
  #     request_id. A cancel therefore overwrote its target's registry slot,
  #     cancelled itself, answered {"cancelled": true} and erased the slot:
  #     it never stopped any request, and left the target uncancellable.
  #     /api/cancel's request_id is now only the target. Fixing that alone
  #     would have made a request without a request_id cancellable by anyone
  #     guessing its id, "req_" + a global counter that every route, even a
  #     readiness poll, advanced; default ids are now 128 random bits from
  #     getrandom(2), hex, req_ prefix kept. They are never returned to the
  #     client, so such a request is cancellable only by client disconnect.
  #     A caller-supplied request_id is still used verbatim, and anyone who
  #     knows it can cancel it: /api/cancel has no ownership check.
  #   - cancel-queued-request.patch (#222): a request waiting in the NPU queue
  #     was registered only when process_task ran, so POST /api/cancel with its
  #     request_id answered "not found" and the request then ran in full (#221
  #     reached registered targets only). handle_request now registers the
  #     request's cancellation token under its request_id at accept time for
  #     the routes whose handler composes it into its generation loop
  #     (/api/generate, /api/chat, /v1/chat/completions, /v1/completions,
  #     /v1/messages, /v1/responses), from the body the session already parsed;
  #     a body that does not parse registers nothing and is answered 400 when it
  #     runs. A guard in the queued task unregisters the entry when the task
  #     runs or is dropped from the queue, register_active_request returns the
  #     token it displaced and a request refused for a full queue puts it back,
  #     and unregister_active_request erases a slot only while it still holds
  #     that request's token. v1.0.16 drops a cancelled request from the queue,
  #     or closes its connection once dequeued, without answering; that stays
  #     for a client that left, but a request cancelled with POST /api/cancel is
  #     still connected, so it is admitted and runs into the handler's own
  #     cancellation branch, which answers it with the cancelled shape. AutoModel::_shared_insert checks the predicate
  #     before any prefill, so the cancelled request never decodes. /api/cancel
  #     keeps its own random id and is not registered. Routes without a
  #     cancellation path (embeddings, System One, transcriptions) keep
  #     registering when they start.
  #   - cancel-client-disconnect.patch (#191): /api/generate and streaming
  #     /api/chat ended a cancelled prefill with "Max length reached" instead
  #     of finalising the stream (or answering {} on the non-streaming
  #     branch), and non-streaming /v1/completions answered a JSON null. v1.0.16
  #     passes the cancellation predicate in every handler and ends a cancelled
  #     prefill of /v1/chat/completions, /v1/messages, /v1/responses and
  #     streaming /v1/completions itself; the patch keeps the rest: a cancelled
  #     prefill ends the request the way a cancelled decode does, and
  #     non-streaming /v1/completions answers {} like the other non-streaming
  #     cancels. v1.0.16 no longer resets the token before insert() (see
  #     cancel-keep-early below).
  #   - cancel-chat-nonstream.patch: upstream's non-streaming /api/chat answers
  #     200 with content "" when the request is cancelled before the first
  #     token, while /api/generate and /v1/completions answer {} (see
  #     cancel-client-disconnect.patch). The patch answers {} here too.
  #   - cancel-queued-request-skip-load.patch (#243): the handlers called
  #     ensure_model_loaded() before their cancellation branch, so a request
  #     cancelled while queued (POST /api/cancel, or a client that left while
  #     queued) loaded or swapped the model it names for nothing -- the load
  #     was pure cost, because the request's insert() then returned
  #     immediately without prefilling or decoding. /api/generate, /api/chat,
  #     /v1/completions and run_chat_turn (/v1/chat/completions, /v1/messages,
  #     /v1/responses) now check the cancellation predicate before the load and
  #     answer cancelled without loading, in the endpoint's existing cancelled
  #     shape, so no model is touched. Only the streaming run_chat_turn arm
  #     reports the context of a loaded chat engine, so when none is loaded that
  #     arm falls through to the load. The batch-chat route (run_chat_batch,
  #     `batch_messages`) does not check before its load. No context or prompt
  #     cache is reset, because nothing was inserted.
  #   - no-exception-text.patch (#175): handlers built client error bodies
  #     from a caught exception's e.what(), which for nlohmann errors
  #     reflects request bytes and library internals. Bodies now carry a
  #     fixed message and e.what() goes to the server log: error_model's
  #     new public_exception_error() maps a json::exception caught while the
  #     request is read to 400 "Invalid request", anything else to 500
  #     "Internal error", and keeps the text only of a std::invalid_argument,
  #     which engines and handlers throw with a message written for the client
  #     (an unknown model, a bad dimension). It is used for every
  #     ExceptionResponse/EngineExceptionResponse of rest_handler.cpp and the
  #     500 bodies of WebServer::handle_request and HttpSession::handle_request;
  #     a ModelRequestError keeps its curated fixed text and the inner
  #     exception text of llama3's and phi4's fail_inference goes to the log.
  #     The embeddings handler, /v1/models, the multipart-parse 400 of
  #     /v1/audio/transcriptions and System One's 500 do the same. Qwen2-VL's
  #     insert() put the chat-template exception's e.what() in
  #     meta_info.error_message, which /v1's PrefillFailedResponse sends to the
  #     client; it now carries a fixed message and the text stays in the log
  #     line beside it. A model that fails to load answers 500 "Failed to
  #     load <model> model!"; v1.0.16 appended the exception text, which the
  #     log keeps. System One's 422 for a body that is not JSON drops the
  #     parser's message (line, column and offending byte of the body) in both
  #     decision models; test/d3_contract pins the old text and is not built
  #     here. v1.0.16 answers a chat-template rejection raised inside insert()
  #     as a 500 (error_model's Stage::Engine), where v1.0.14 answered 400; the
  #     patch keeps upstream's status.
  #   - server-error-handling.patch: POST /api/cancel without a request_id
  #     answered a bare-string {"error": ...} body, which has no code to map to
  #     a status and so went out as HTTP 200; it is now a 400. v1.0.16 dumps
  #     its own error bodies and a streamed chunk through the non-throwing
  #     error_model::dump_json (invalid UTF-8 replaced), which is what this
  #     patch used to add as safe_dump(), maps only an integer error.code in
  #     400..599 to a status, and ends a stream that fails after its first
  #     chunk with an error event (see below), so the rest of the patch is
  #     dropped. A few other bare-string errors remain 200 on purpose upstream
  #     (/api/pull and the other unimplemented Ollama routes, "Max length
  #     reached", which closes the connection after the reply).
  # None of the patches carries attribution: model_error and the
  # model-identity checks and embed-task-prompt's name table are ported from
  # OpenFlowLM-Next (Vegard Berget), as were the since-dropped require_field
  # and safe_dump -- the Co-authored-by trailer for that is on the branch
  # commit per this repo's CLAUDE.md, not here.
  # Still unfixed on ROCm/FastFlowLM main as of v1.0.16; drop once upstream
  # fixes a /api/generate, /api/chat or /v1/completions request naming a
  # non-chat model (whisper, d3, d1) loading llama3.2:1b under its tag, a
  # per-request backend the family lacks being answered as a failed load,
  # leaking exception text, /api/ps not listing the served embedding model,
  # answering a malformed model_list.json entry as a client error, ignoring a
  # prefill cancel in Qwen3_5_Omni::insert and in the /api/generate and
  # /api/chat handlers, answering a pre-token cancel of non-streaming /api/chat
  # with an empty completion, a prefill cancel of non-streaming /v1/completions
  # with a JSON null, exiting on a model_list.json entry with no `files`,
  # ignoring /v1/embeddings' prompt_name and task_type, /api/cancel cancelling
  # itself instead of its target, a request cancelled while queued being
  # unreachable by /api/cancel and loading its model first, racing libc's
  # shared static struct tm in minja's strftime_now, and spinning on a
  # persistent accept error.
  # Dropped as merged in v1.0.16 (what to check in the v1.0.16 source):
  #   - accept-loop-rearm.patch (#202): HttpSession's constructor passes `ec`
  #     to both set_option calls and the do_accept handler reads
  #     socket.remote_endpoint(ec), so a connection reset in the accept queue no
  #     longer throws; the slot is released by an owns_slot_ flag and
  #     release_slot() from the HttpSession destructor, so the leak is gone, and
  #     the patch's catch around session setup would double-release it (all in
  #     src/server/server.cpp).
  #   - cancel-keep-early.patch (#201): v1.0.16 has no
  #     cancellation_token->reset() anywhere; the per-request token is created
  #     at accept (WebServer::handle_request) and completed with
  #     cancellation_token->complete(), so a cancel that lands before a
  #     streaming handler starts is no longer erased.
  #   - chat-decode-fault.patch (#180) and stream-chat-generate.patch (#187):
  #     the generate() and generate_with_prompt() catches of /api/generate and
  #     /api/chat answer through EngineExceptionResponse, whose Stage::Engine
  #     maps a decode fault to 500 server_error (error_model.hpp
  #     exception_error), and streaming /api/chat runs insert() then generate().
  #   - stream-error-body.patch (#199): HttpSession::abort_open_stream
  #     (src/server/server.cpp) writes error_model::stream_abort_frames as the last
  #     event of a stream that failed after its first chunk -- an error event
  #     then [DONE] on OpenAI routes, one {"error": "<message>"} line on Ollama
  #     routes, the string the old patch wrote -- and send_response and the
  #     handler-exception paths of handle_request call it for a streaming
  #     session.
  #   - ps-serving-snapshot.patch (#184), chat half: handle_ps reads each chat
  #     slot's published ps_entry under model_info_mutex (rest_handler.cpp
  #     handle_ps), so it no longer reads auto_chat_engine or
  #     current_model_tag unlocked; the embedding half moved into
  #     ps-loaded-models.patch.
  # v1.0.9 fixed the NPU-lock leak, streaming /api/chat's double insert, the
  # unlocked /v1/completions, releasing the lock before a handler is done with
  # the engine, and ignoring a client disconnect outside /v1/chat/completions.
  # v1.0.12 releases a connection's slot through an idempotent
  # release_connection(). v1.0.13 hardens the server itself: http_guard.hpp
  # refuses foreign browser origins and checks the required fields of
  # /api/show, /api/generate, /api/chat and the embeddings routes, every error
  # body goes through dump_error_body(), a malformed JSON body is a 400, and the
  # embedding model moves behind a per-request handler that honours `model` and
  # `task`. v1.0.14 reworked the served error and chat paths: a failure is a
  # chat_error value that each protocol writes in its own shape, and model
  # selection goes through resolve_model_load(). v1.0.16 refactored the server
  # again (ROCm/FastFlowLM server/http_server.hpp, server_routes.cpp,
  # accelerator_queue.hpp, error_model.hpp, protocol_*.hpp: a typed error
  # model with an integer status, a per-slot chat model inventory, an NPU/GPU
  # request coordinator, Anthropic and Responses routes). The series is rebased
  # onto it: the patches above are re-derived against those files, the dropped
  # ones are listed above, and the patch order is the order they apply.
  # A bump that breaks any patch fails the build rather than silently losing it.
  patches = [
    # Link libjpeg-turbo, libwebp's decoder, opus, ogg and vorbis from
    # nixpkgs instead of downloading and building pinned tarballs through
    # ExternalProject.
    ./patches/use-system-codecs.patch
    ./patches/qwen3-5-omni-prefill-cancel.patch
    ./patches/thread-safe-localtime.patch
    ./patches/accept-error-backoff.patch
    ./patches/lm-config-throw.patch
    ./patches/model-identity.patch
    ./patches/model-list-entry-validation.patch
    ./patches/embed-task-prompt.patch
    ./patches/ps-loaded-models.patch
    ./patches/cancel-request-id.patch
    ./patches/cancel-queued-request.patch
    ./patches/cancel-client-disconnect.patch
    ./patches/cancel-chat-nonstream.patch
    ./patches/cancel-queued-request-skip-load.patch
    ./patches/no-exception-text.patch
    ./patches/server-error-handling.patch
  ];

  cargoDeps = rustPlatform.importCargoLock {
    lockFile = ./Cargo.lock;
  };

  cargoRoot = "third_party/tokenizers-cpp/rust";

  nativeBuildInputs = [
    cmake
    jq
    ninja
    pkg-config
    cargo
    rustc
    rustPlatform.cargoSetupHook
    autoPatchelfHook
  ];

  buildInputs = [
    boost
    curl
    libdrm
    libedit
    libjpeg_turbo
    libogg
    libopus
    libuuid
    libvorbis
    libwebp
    stdenv.cc.cc.lib
    xrt-combined
  ];

  postPatch = ''
    # Cargo.lock is not committed upstream; inject our copy
    cp ${./Cargo.lock} third_party/tokenizers-cpp/rust/Cargo.lock
  '';

  # nixpkgs' cargoSetupHook now exports RUSTONIG_SYSTEM_LIBONIG=1, which makes
  # the tokenizers crate's onig_sys link the system oniguruma. Nothing passes
  # -lonig to CMake's final link of the staticlib, so it fails with undefined
  # onig_* symbols; keep building the bundled copy.
  preBuild = ''
    export RUSTONIG_SYSTEM_LIBONIG=0
  '';

  # The source root stays at the top of the checkout for cargoRoot and the
  # patches; the CMake project is in src/.
  cmakeDir = "../src";

  # XRT is found through its pkg-config file, so no XRT_INCLUDE_DIR/XRT_LIB_DIR.
  # FLM_ENABLE_OGA_HIPEP builds the oga-hipep backend (FLM v1.0.16 onward): OGA
  # models on the GPU through a hip-ep package installed at run time. It is a
  # FastFlowLM cmake option, not an XRT one; Linux only needs it on an XRT
  # build (FLM_USE_HRX=OFF, the default here). The runtime libraries
  # (libhipblaslt) stay a host concern: hip-ep and the ROCm HIP/hipBLASLt it
  # needs are found and loaded at run time, not linked into flm.
  cmakeFlags = [
    (lib.cmakeFeature "FLM_VERSION" finalAttrs.version)
    (lib.cmakeFeature "CMAKE_XCLBIN_PREFIX" "${placeholder "out"}/share/flm")
    (lib.cmakeFeature "FLM_ENABLE_OGA_HIPEP" "ON")
    # The cmake setup hook passes these as absolute paths, but CMakeLists.txt
    # joins CMAKE_INSTALL_LIBDIR onto $ORIGIN/.. for flm's RPATH. Single output,
    # so the relative forms are equivalent.
    # See https://github.com/NixOS/nixpkgs/issues/144170
    (lib.cmakeFeature "CMAKE_INSTALL_BINDIR" "bin")
    (lib.cmakeFeature "CMAKE_INSTALL_LIBDIR" "lib")
  ];

  # NPU_VERSION is the minimum AMD NPU driver version, kept in
  # src/CMakePresets.json upstream. Currently only used on Windows.
  preConfigure = ''
    cmakeFlagsArray+=(
      "-DNPU_VERSION=$(jq -er '
        .configurePresets[]
        | select(.name == "common-default")
        | .cacheVariables.NPU_VERSION
      ' src/CMakePresets.json)"
    )
  '';

  nativeInstallCheckInputs = [
    versionCheckHook
  ];
  doInstallCheck = true;

  meta = {
    description = "NPU-optimized LLM runtime for AMD Ryzen AI";
    homepage = "https://github.com/ROCm/FastFlowLM";
    changelog = "https://github.com/ROCm/FastFlowLM/releases/tag/${finalAttrs.src.tag}";
    # Source is MIT; the NPU kernels in share/flm are proprietary (see TERMS.md).
    license = [lib.licenses.mit lib.licenses.unfree];
    # The prebuilt engine libraries (src/lib/xrt/*.so) are host code; the
    # xclbins are NPU firmware.
    sourceProvenance = with lib.sourceTypes; [fromSource binaryNativeCode binaryFirmware];
    platforms = ["x86_64-linux"];
    mainProgram = "flm";
  };
})
