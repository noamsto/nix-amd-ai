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
  version = "1.0.14";

  __structuredAttrs = true;
  strictDeps = true;

  src = fetchFromGitHub {
    owner = "ROCm";
    repo = "FastFlowLM";
    tag = "v${finalAttrs.version}";
    hash = "sha256-Tr07spJwrazpKkGId2/ARInaNGGvfWk8U0mFIk/6amU=";
    # third_party/tokenizers-cpp is built below; third_party/xgrammar's
    # sources are compiled straight into flm.
    fetchSubmodules = true;
  };

  # flm serve's request handling has bugs, found by running OpenFlowLM-Next's
  # server-api conformance suite against it (#164, #171, #173), by review
  # (#175, #187), and by the conformance runs' startup probe (#178):
  #   - server-error-handling.patch: a malformed request body could throw
  #     twice while the server built its own error response (nlohmann's
  #     default dump() validates UTF-8, and e.what() quotes the request's
  #     bytes), escaping every catch before the NPU lock was released and
  #     wedging it permanently. v1.0.9 releases the lock through an RAII
  #     guard upstream, so the wedge is gone, and v1.0.13 dumps its own
  #     error bodies, 404 and 400 included, with the non-throwing
  #     dump_error_body() (what this patch used to add as safe_dump()) and
  #     ignores a non-string request_id. The patch keeps the two dumps that
  #     are left: a handler's streamed chunk and its send_response() body.
  #     error.code was mapped to an HTTP status only for an object with a
  #     numeric code, so a bare-string error (or an object with a string
  #     code, which model-identity.patch's errors carry) stayed HTTP 200 --
  #     supersedes #157, whose numeric-code mapping this keeps, plus a 400
  #     default for other shapes. (request-validation.patch, which checked
  #     the required fields of /api/show, /api/generate, /api/chat and the
  #     embeddings routes, is dropped: v1.0.13's http_guard.hpp does that.)
  #   - model-identity.patch (#173): a request naming a model tag the build
  #     does not know evicted the served model, loaded llama3.2:1b in its
  #     place, and answered under the requested tag. (/v1/embeddings did the
  #     same with its vectors; v1.0.13 loads the embedding model the request
  #     names and answers an unknown or non-embedding tag 400, so that part
  #     of the patch is dropped.) The tag is now resolved before anything is
  #     unloaded: unknown, empty, "model-faker" and non-chat tags get 400
  #     model_not_found, and a known model that fails to load gets 500 (a
  #     "server_error" type now maps to 500 in the status mapping above).
  #     v1.0.12 itself answers an unknown tag on /v1/chat/completions and
  #     /v1/completions with a 404 before the load (is_known_model), and a
  #     no-model request 400 and a failed load 500; the patch keeps that 404
  #     and routes the rest of those two handlers through its own checks, so
  #     there an unknown tag is 404, not 400. An omitted `model` is still
  #     served by the loaded chat model. A model_list.json entry with a
  #     missing or non-string `details.family` now fails the load as 500
  #     model_load_failed, not a 400 (#181). A per-request `backend` the
  #     family does not provide is refused 400 before anything is unloaded.
  #     v1.0.11's d3 decision models count as non-chat tags too, since
  #     get_auto_model() maps them to the same Llama substitution, and so do
  #     v1.0.13's extension embedding entries, which are refused the same way
  #     instead of evicting the served model on a failed chat load.
  #     v1.0.10's own swap (clear the tag and prompt cache, then download,
  #     resolve and load in one try) is kept as the step after these checks.
  #     v1.0.14 refuses an unknown or embedding tag before the load on all four
  #     generation routes (404 on /v1, 400 for a no-model request), so what is
  #     carried is the 400 model_not_found on /api/*, the non-chat and
  #     bad-backend gates, the malformed-entry 500, and the ModelLoad statuses
  #     the handlers answer from; its own already-loaded fast path and its
  #     early Incompatible check are dropped. Upstream's /v1 pre-check
  #     (generation_model_error) reads the entry too -- is_embedding_model
  #     dereferences details.family -- so the patch wraps it and answers a
  #     malformed entry there as the same 500 rather than a 400.
  #   - no-exception-text.patch (#175): handlers built client error bodies
  #     from a caught exception's e.what(), which for nlohmann errors
  #     reflects request bytes and library internals. Bodies now carry a
  #     fixed message and e.what() goes to the server log: a json::exception,
  #     or any exception from a catch around prompt processing (where a chat
  #     template rejects the conversation), gets 400 invalid_request_error
  #     "Invalid request", as those catches did before; anything else gets
  #     500 server_error "Internal error"; a ModelRequestError (phi4's and,
  #     since v1.0.12, llama3's fail_inference) keeps its curated fixed text
  #     and the inner exception text goes to the log. The SSE error event v1.0.10 sends when
  #     /v1/chat/completions or /v1/completions fails mid-stream goes through
  #     the same mapping, as do v1.0.13's /v1 handler catches (its
  #     OpenAIExceptionResponse carried e.what()) and the 500 bodies of
  #     WebServer::handle_request and HttpSession::handle_request. The
  #     embeddings handler keeps the curated text of a std::invalid_argument
  #     (unknown model, bad dimensions) and gives the rest the fixed message.
  #     Qwen2-VL's insert() put the chat-template exception's e.what() in
  #     meta_info.error_message, which /v1's PrefillFailedResponse sends to the
  #     client; it now carries a fixed message and the text stays in the log
  #     line beside it. v1.0.14's /v1/audio/transcriptions catch appends
  #     parse_multipart's e.what() (a fixed literal) to upstream's fixed
  #     "must be multipart/form-data" 400 message; the patch keeps the fixed
  #     message in the body and moves e.what() to the log.
  #     v1.0.11's /v1/systemone and /v1/decisions 500 body
  #     drops its appended e.what() and keeps the fixed text, and their 422
  #     for a body that is not JSON drops the parser's message (line, column
  #     and offending byte of the body). (A malformed
  #     max_prefill_len or model path entry in model_list.json failing the
  #     load as 500 model_load_failed, which this patch used to add, is
  #     upstream since v1.0.10.)
  #   - embed-task-prompt.patch: /v1/embeddings took its task prompt from
  #     `prompt_name` (alias `task_type`) and used the query prefix without
  #     either. v1.0.13 reads only `task` (the name Gemma_Embedding's prefix
  #     function takes), so those two fields would be ignored and the vector
  #     would silently carry the query prefix. handle_embeddings now resolves
  #     both fields before the model is touched, onto `task`, with the old
  #     names mapped to upstream's vocabulary (Retrieval-query and
  #     search_query are query, STS is sentence_similarity, ...); a value that
  #     is not a string, an unknown name, or two fields (or a `task`) that
  #     name different tasks is a 400 invalid_value. Names the old table
  #     accepted but the model has no prompt for (MultilabelClassification,
  #     BitextMining, search_result) are now a 400 as unknown instead of a
  #     query vector. A request with only `task` is untouched. v1.0.14 moved
  #     the task into the embedding provider's input item, so the fold now
  #     writes each item's `task` (a bare string input becomes {"text": ..., 
  #     "task": ...}) and the two-fields-disagree check reads the item's task.
  #   - ps-loaded-models.patch (#178): GET /api/ps built its entry from
  #     current_model_tag unconditionally, so with no chat model loaded (flm
  #     serve with no tag, a non-chat startup tag such as embed-gemma:300m,
  #     or after a failed load) it looked up the "model-faker" sentinel -- a
  #     missing-key read on a const json, undefined behavior that answered
  #     400 -- and since GET /api/ps isn't serialized by the NPU lock, the
  #     same UB was reachable mid-load, when the new engine is set before
  #     current_model_tag. It now lists the chat model only under a real tag
  #     ({"models": []} otherwise; since v1.0.14 the tag itself, not the engine
  #     pointer, is what says one is loaded -- see ps-serving-snapshot.patch,
  #     which this depends on), and like Ollama also lists the loaded embedding
  #     model (since v1.0.13 loads
  #     embedding models per request; ps-serving-snapshot.patch publishes its
  #     tag). Whisper (--asr) is not listed.
  #   - chat-decode-fault.patch (#180): non-streaming /api/chat ran
  #     generate_with_prompt() -- prefill then decode -- inside a catch that
  #     answered any exception 400 invalid_request_error, so a decode-time
  #     NPU/runtime fault was reported as a non-retryable client error. The
  #     catch now answers 400 only while meta_info.prompt_tokens is still 0
  #     (template/prefill) and 500 server_error after. v1.0.9 moved this
  #     route onto the insert()+generate() split the other handlers use,
  #     which the patch keeps: Qwen3, Qwen3.5 and Qwen3.6-MoE insert() holds
  #     back the tail of the generation prompt for generate() to feed, so the
  #     per-model generate_with_prompt() overrides are not a safe route to
  #     call (GPT-OSS content no longer carries the
  #     <|start|>assistant...<|end|> wrapper).
  #   - stream-chat-generate.patch (#187): streaming /api/chat ran insert()
  #     twice and never generate(), so every streaming /api/chat request
  #     segfaulted flm serve. v1.0.9 fixed that upstream (insert() then
  #     generate(), as streaming /api/generate and /v1/chat/completions do);
  #     the patch keeps the catch around that generate() classifying a decode
  #     fault as 500 server_error rather than the 400 invalid_request_error
  #     the shared insert() catch gives a template or prefill rejection.
  #   - ps-serving-snapshot.patch (#184): GET /api/ps is not serialised by
  #     the NPU lock, and read auto_chat_engine and current_model_tag while an
  #     NPU route's ensure_model_loaded reset and reassigned them -- a data
  #     race, undefined behavior. It now reads a tag ensure_model_loaded
  #     publishes under its own mutex, held only for the assignment (never
  #     across a load), so /api/ps does not wait on a load. The tag is
  #     cleared before the old engine is torn down and set once the new one
  #     has loaded, so during a swap /api/ps answers [] rather than the
  #     outgoing model. What the patch still carries is two reads: it drops
  #     ps-loaded-models' `auto_chat_engine &&` gate -- that pointer is reset
  #     and reassigned by ensure_model_loaded outside any lock -- in favour of
  #     the chat tag upstream now publishes under model_info_mutex, and it
  #     publishes the embedding tag from ensure_embed_model_loaded under its
  #     own mutex instead of reading current_embedding_tag, so the two patches
  #     are dropped or kept together. v1.0.13's handle_embeddings holds
  #     embedding_mutex for the whole request, model download included, so
  #     /api/ps reading current_embedding_tag under it would stall behind a
  #     pull. (POST /api/embeddings ran without the NPU lock; v1.0.13
  #     lists it in requires_npu_access itself. v1.0.9 now takes the lock in
  #     POST /v1/completions, which swapped models unlocked, and releases it
  #     when the handler returns, because handlers call clear_context() on the
  #     engine after sending.) v1.0.14 publishes the chat tag the same way
  #     itself -- model_info_mutex, cleared before the old engine is torn down
  #     and set once the new one has loaded -- so only the embedding tag's
  #     publication is carried.
  #   - accept-loop-rearm.patch (#202): a client that reset its connection
  #     while it sat in the accept queue made the HttpSession constructor
  #     throw: accept() still returns the socket, and remote_endpoint() on it
  #     fails with ENOTCONN. The throw escaped do_accept's handler after the
  #     slot was counted and before do_accept() re-armed, so the slot leaked,
  #     that I/O thread ended, and flm serve never accepted another connection
  #     until restart. The constructor now uses the error_code overloads (the
  #     session then ends through read_request's error path, which releases
  #     the slot), and do_accept catches a throw from session setup and still
  #     re-arms. It gives the slot back itself only when no session was
  #     constructed; a constructed one releases it from its destructor.
  #   - cancel-client-disconnect.patch (#191): /api/generate, streaming
  #     /api/chat and /v1/completions never passed the request's
  #     cancellation predicate to insert()/generate(), so a client that
  #     disconnected left flm serve decoding to its token limit. v1.0.9 passes
  #     the predicate in all of them, including non-streaming /api/chat, and
  #     v1.0.13 ends a cancelled /v1/completions prefill itself (a failed one
  #     now answers an error, not "Max length reached"), but answers the
  #     non-streaming one with a JSON null, where the patch makes it {} like
  #     the other non-streaming cancels. The patch keeps the
  #     rest for /api/generate and /api/chat: a cancelled prefill ends the
  #     request the way a cancelled decode does -- finalising the stream (or
  #     answering {} on the non-streaming branches) instead of "Max length
  #     reached" -- and, like
  #     /v1/chat/completions, resets the token only on the streaming branches
  #     (cancel-keep-early.patch drops those resets again): on a non-streaming
  #     one a reset erases the cancel of a client that left while queued, and
  #     nothing else would notice.
  #   - (model-list-download-check.patch (#181): ensure_model_loaded's
  #     pre-evict download check read the model_list.json entry's `name` and
  #     `flm_min_version`, and parsed the model's local config.json, outside
  #     any try, so an entry missing either reached the handler as a JSON error
  #     answered 400 invalid_request_error. Dropped as merged in v1.0.14:
  #     resolve_model_load() moved that check inside ensure_model_loaded's try
  #     and still ahead of the unload, so the same entry now fails the load as
  #     500 model_load_failed.)
  #   - cancel-keep-early.patch (#201): the streaming handlers called
  #     cancellation_token->reset() before insert(), so a cancel that landed
  #     before the handler -- a client that left while queued behind a busy
  #     NPU (the disconnect monitor fires as soon as the request is
  #     dequeued), during a model load, or a POST /api/cancel (which only
  #     reaches the target since cancel-request-id.patch) -- was erased and
  #     the whole prefill ran. Upstream added reset() in v0.9.24/v0.9.25,
  #     when the token was already created fresh per request and only
  #     /api/cancel or a failed chunk write could set it; the disconnect
  #     monitor came in April 2026 (4ffe631). On a fresh token it can only
  #     erase a real cancel, so the resets are dropped (moving them before
  #     the monitor is armed would be the same no-op). The reset did mask one
  #     monitor false positive, by thread race: a client that half-closes its
  #     socket (shutdown(SHUT_WR)) after sending reads as EOF, and a streaming
  #     request from one now is always cancelled (9 of 10 survived before),
  #     as on every non-streaming branch already. Read-side EOF cannot tell a
  #     half-close from a close; lemond (libcurl), curl, requests and httpx
  #     were checked and do not half-close.
  #   - qwen3-5-omni-prefill-cancel.patch (#209): Qwen3_5_Omni::insert checks
  #     the cancellation predicate between prefill chunks and, on a cancel,
  #     sets stop_reason = CANCEL_DETECTED and breaks -- but still sampled
  #     from last_thinker_result (only assigned on the last chunk, so stale on
  #     an early cancel), bumped total_tokens, checkpointed and returned true.
  #     The caller then ran generate(), whose forced  thinking block does four
  #     NPU forwards and samples a token before its first cancel check, so a
  #     request cancelled mid-prefill decoded one token from a truncated
  #     prompt. It now returns false right after meta_info.prompt_tokens, as
  #     AutoModel::_shared_insert and Qwen3VL_Flash::insert do: before
  #     total_tokens, sampling and checkpoint, so no KV/checkpoint state is
  #     left half-updated. No model_list.json entry selects this class, so
  #     the fix is build-verified only (#209).
  #   - accept-error-backoff.patch (#207): do_accept re-armed unconditionally
  #     after its handler ran, including when async_accept had failed. A
  #     persistent accept error such as EMFILE/ENFILE -- once the process is
  #     out of file descriptors -- fails again the instant the next accept is
  #     armed, so the I/O thread spun on it and never let a descriptor free
  #     up. The error branch now waits 100 ms on a steady_timer before
  #     re-arming; the success path (including the connection-cap reject) is
  #     unchanged, and the pending connection stays in the backlog, so it is
  #     accepted once a descriptor is available. Measured on halo under
  #     descriptor exhaustion: the process burned ~3 cores before and stayed
  #     idle after, and it accepts again once the limit is restored.
  #   - model-list-entry-validation.patch (#204, #205): two more malformed
  #     model_list.json paths in ensure_model_loaded broke the #181 contract.
  #     A bare tag (no ":size") whose size map is an empty object made
  #     rectify_model_tag() read end().key() (undefined behavior), and a
  #     non-object size map threw invalid_iterator answered 400. Upstream's
  #     untouched return for a missing or empty family is unreachable from a
  #     request, since apply_support_filter erases empty families at startup:
  #     a bare tag for one is refused 400 model_not_found. Only a non-object
  #     size map reaches the patch's throw (std::runtime_error, caught before
  #     anything is unloaded and answered 500 model_load_failed, #205). And an entry with a missing or non-array
  #     `files` had get_missing_files() swallow the type_error and report
  #     nothing missing, so a model not on disk reached
  #     LM_Config::_load_json's exit(1) and killed the process; the selected
  #     chat entry's `files` is now validated up front (a non-empty array of
  #     strings that lists config.json), so the same malformed entry is
  #     refused 500 model_load_failed without unloading (#204). d3 and
  #     embedding entries skip that check like the other non-chat families,
  #     which are refused.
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
  #   - stream-error-body.patch (#199): a non-deferred streaming handler whose
  #     generate() threw (or that otherwise reached its outer catch) after
  #     chunks were sent called send_response(error) and returned, but
  #     send_response only writes for a deferred session and handle_request
  #     skipped write_response() because is_streaming_ was already set, so the
  #     client got a truncated stream with no error. handle_request now emits
  #     the handler's pending res_ body in the stream's own framing (Ollama
  #     NDJSON {"error":"..."}, the string its clients read; OpenAI SSE
  #     data: {"error":{...}}) as the stream's final
  #     event, which terminates the chunked body, closes the connection and
  #     releases the slot; the body is the handler's existing generic error
  #     (no exception text, #175). v1.0.10 ends /v1/chat/completions and
  #     /v1/completions itself (an SSE error event, then [DONE]) when
  #     generate() or finalize() throws, so this now matters for /api/generate
  #     and /api/chat, and for any outer catch that still answers after the
  #     first chunk.
  #   - thread-safe-localtime.patch (#197): flm serve runs its handlers on 10
  #     I/O threads, and three served-path sites called the non-reentrant
  #     localtime()/gmtime(), which share one process-wide static struct tm.
  #     handle_ps (expires_at) called both into that same buffer, so local_tm
  #     and utc_tm aliased and its timezone offset was always +00:00; the
  #     request logger's get_current_time_string() and minja's strftime_now
  #     (from chat_template::apply) raced the same buffer. All three now use
  #     localtime_r with a caller-owned struct tm, and handle_ps takes the
  #     offset from tm_gmtoff (correct across DST and month ends), so no two
  #     threads share a time buffer.
  #   - cancel-queued-request.patch (#222): a request waiting in the NPU queue
  #     was registered only when process_task ran, so POST /api/cancel with its
  #     request_id answered "not found" and the request then ran in full (#221
  #     reached registered targets only). handle_request now parses the body
  #     once and creates and registers the cancellation token at accept time for
  #     the routes whose handler composes it into its generation loop
  #     (/api/generate, /api/chat, /v1/chat/completions, /v1/completions, and
  #     /v1/audio/transcriptions' self-ASR arms); a
  #     dequeued already-cancelled request answers through the handler's existing
  #     cancellation branch -- the same shape a client disconnect while queued
  #     produces -- and AutoModel::_shared_insert checks the predicate before any
  #     prefill, so the cancelled request never decodes. /api/cancel keeps its
  #     own random id and is not registered; unregister_active_request erases a
  #     slot only while it still holds that request's token, so a request that
  #     reuses an id after a cancel is not erased by the cancelled request's
  #     completion; embeddings has no cancellation path and keeps registering
  #     when it starts, while /v1/audio/transcriptions registers at accept for
  #     its self-ASR arms, which compose the token; a body that is not JSON is
  #     answered 400
  #     before the request is queued, and a non-string request_id gets a
  #     generated one, as upstream does since v1.0.13. A route that parses its
  #     own raw body (System One) takes no request_id from it, as upstream's
  #     own parse skips those routes.
  #   - lm-config-throw.patch (#220): LM_Config::_load_json() called exit(1)
  #     when a model directory had no config.json, so the fault was
  #     uncatchable and killed the process on every path that parsed a
  #     model's config -- `flm pull`, and the optional whisper-v3 /
  #     embed-gemma loads at `flm serve` startup. It now throws
  #     std::runtime_error and its callers handle it: ensure_model_loaded
  #     already answers the serve request path 500 model_load_failed
  #     (#204/#205, kept; after the unload, v1.0.10's own try covers it);
  #     pull_model's existing catch turns it into a clean CLI error and exit
  #     1; and the optional startup loads log the fault, drop ASR (and, for
  #     --embed, the embedding preload, which v1.0.13 makes throw out of the
  #     constructor instead of exiting) and keep serving chat models instead
  #     of aborting startup -- including v1.0.14's new r2t2 sidecar branch,
  #     whose own catch upstream made exit(EXIT_FAILURE).
  #   - cancel-chat-nonstream.patch: upstream's non-streaming /api/chat answers
  #     200 with content "" when the request is cancelled before the first
  #     token, while /api/generate and /v1/completions answer {} (see
  #     cancel-client-disconnect.patch). The patch answers {} here too.
  #   - cancel-queued-request-skip-load.patch (#243): the four handlers
  #     (/api/generate, /api/chat, /v1/chat/completions, /v1/completions)
  #     called ensure_model_loaded() before their cancellation branch, so a
  #     request cancelled while queued (POST /api/cancel, or a client that
  #     left while queued) loaded or swapped the model it names for nothing --
  #     the load was pure cost, because the request's insert() then returned
  #     immediately without prefilling or decoding. Three handlers (/api/generate,
  #     /api/chat, /v1/completions) plus the non-streaming
  #     /v1/chat/completions arm now check the cancellation predicate before
  #     the load and always answer cancelled without loading, with the
  #     endpoint's existing cancelled shape (the same body/shape the
  #     post-insert branch emits), so no model is touched. Only the streaming
  #     /v1/chat/completions arm needs a loaded chat engine, because its SSE
  #     cancel answer dereferences it, so when no chat engine is loaded that
  #     arm falls through to the load. AutoModel::_shared_insert's early
  #     check (cancel-queued-request.patch) had already made the post-load
  #     insert a no-op, so this patch only removes the cost. No context or
  #     prompt cache is reset, because nothing was inserted.
  # None of the patches carries attribution: model_error and the
  # model-identity checks and embed-task-prompt's name table are ported from
  # OpenFlowLM-Next (Vegard Berget), as were the since-dropped require_field
  # and safe_dump -- the Co-authored-by trailer for that is on the branch
  # commit per this repo's CLAUDE.md, not here.
  # Still unfixed on ROCm/FastFlowLM main as of v1.0.14; drop once upstream
  # fixes the throwing dump of a handler's streamed chunk and response body,
  # the status mapping, model substitution, leaking exception text, reporting
  # the no-model sentinel in /api/ps, classifying /api/chat decode faults as
  # client errors, /api/ps not listing the served embedding model, a
  # pre-accept reset killing the accept loop, answering a malformed
  # model_list.json entry as a
  # client error, ignoring a prefill cancel in Qwen3_5_Omni::insert and in the
  # /api/generate and /api/chat handlers, erasing a cancel that lands before a
  # streaming handler starts, exiting on a model_list.json entry with no
  # `files`, answering a pre-token cancel of non-streaming /api/chat with an
  # empty completion, a prefill cancel of non-streaming /v1/completions with a
  # JSON null, ignoring /v1/embeddings' prompt_name and task_type, and
  # /api/cancel cancelling itself instead of its target;
  # and leaving a truncated /api/generate or /api/chat stream instead of an
  # error when generate() fails after the first chunk (this repo's #199), and
  # racing libc's shared static struct tm in the served time formatting
  # (#197). (An insert() failure is pre-stream in all four handlers, so it
  # keeps the unchanged HTTP 4xx/5xx path.) v1.0.9 fixed the NPU-lock leak,
  # streaming /api/chat's double insert, the unlocked /v1/completions,
  # releasing the lock before a handler is done with the engine, and ignoring
  # a client disconnect outside /v1/chat/completions, which this series
  # carried before. v1.0.10 clears the serving tag and prompt cache before a
  # model swap, sizes prefill chunks per model, and ends a /v1 stream that
  # fails after its first chunk with an error event; the series is rebased
  # onto those. v1.0.11 validates the /v1 handlers' messages and prompt, and
  # adds the System One routes and the prefix cache; the series is rebased
  # onto those. v1.0.12 releases a connection's slot through an idempotent
  # release_connection(), also from the session destructor, which fixed the
  # leak when a streaming client disconnects and replaced
  # connection-slot-release.patch (#194); it also answers an unknown model on
  # /v1/chat/completions and /v1/completions itself (see model-identity.patch).
  # v1.0.13 hardens the server itself: http_guard.hpp refuses foreign
  # browser origins and checks the required fields of /api/show,
  # /api/generate, /api/chat and the embeddings routes (400 instead of
  # undefined behavior), every error body goes through dump_error_body(),
  # handler exceptions never escape into the I/O threads, a malformed JSON
  # body is a 400, a failed prefill on /v1 answers an error, and a connection
  # over the limit gets a 503 (ROCm/FastFlowLM#1003, #1014). It also moves
  # the embedding model behind a per-request handler that honours `model` and
  # `task` (#1005), and puts the chat engine behind flm::frontend. The series
  # is rebased onto those: request-validation.patch is dropped as merged,
  # embed-task-prompt.patch shrinks to the REST-field mapping (upstream reads
  # only `task`, so prompt_name and task_type are folded onto it in
  # handle_embeddings), model-identity drops its embeddings part,
  # ps-loaded-models lists the per-request embedding tag (published for
  # /api/ps by ps-serving-snapshot, since handle_embeddings holds
  # embedding_mutex across a download), no-exception-text also covers
  # Qwen2-VL's chat-template error text, cancel-client-disconnect keeps only
  # the non-streaming /v1/completions prefill-cancel {} body of its
  # /v1/completions hunks,
  # cancel-queued-request parses the body at accept time with upstream's own
  # 400 for bad JSON, and the patches that used safe_dump() call
  # dump_error_body().
  # v1.0.14 reworked the served error and chat paths: a failure is a chat_error
  # value that each protocol writes in its own shape (chat_core.hpp,
  # protocol_openai_chat.hpp), /v1/chat/completions runs on one shared
  # run_chat_turn core, and model selection goes through resolve_model_load()
  # (ROCm/FastFlowLM#1062, #1078, #1106). The series is rebased onto that:
  # model-list-download-check.patch is dropped as merged, ps-serving-snapshot
  # keeps the embedding tag and the unlocked-engine-pointer fix, no-exception-
  # text now fixes upstream's exception_error for /v1/chat/completions instead
  # of the per-handler catches upstream removed and also covers the new
  # /v1/audio/transcriptions multipart catch, cancel-keep-early drops the reset
  # in run_chat_turn's
  # streaming arm, and cancel-queued-request-skip-load answers its
  # /v1/chat/completions cancel through the sink.
  # A bump that breaks any patch fails the build rather than silently losing it.
  patches = [
    ./patches/server-error-handling.patch
    ./patches/model-identity.patch
    ./patches/no-exception-text.patch
    ./patches/embed-task-prompt.patch
    ./patches/ps-loaded-models.patch
    ./patches/chat-decode-fault.patch
    ./patches/stream-chat-generate.patch
    ./patches/ps-serving-snapshot.patch
    ./patches/accept-loop-rearm.patch
    ./patches/cancel-client-disconnect.patch
    ./patches/cancel-keep-early.patch
    ./patches/qwen3-5-omni-prefill-cancel.patch
    ./patches/accept-error-backoff.patch
    ./patches/model-list-entry-validation.patch
    ./patches/cancel-request-id.patch
    ./patches/stream-error-body.patch
    ./patches/thread-safe-localtime.patch
    ./patches/cancel-queued-request.patch
    ./patches/lm-config-throw.patch
    ./patches/cancel-chat-nonstream.patch
    ./patches/cancel-queued-request-skip-load.patch
    # Link libjpeg-turbo, libwebp's decoder, opus, ogg and vorbis from
    # nixpkgs instead of downloading and building pinned tarballs through
    # ExternalProject.
    ./patches/use-system-codecs.patch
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
  cmakeFlags = [
    (lib.cmakeFeature "FLM_VERSION" finalAttrs.version)
    (lib.cmakeFeature "CMAKE_XCLBIN_PREFIX" "${placeholder "out"}/share/flm")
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
