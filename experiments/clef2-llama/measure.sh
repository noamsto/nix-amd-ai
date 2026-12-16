#!/usr/bin/env bash
# One configuration end to end: start llama-server, wait for health, answers + agreement, bench, stop.
#   measure.sh <llama-cpp-package-dir> <backend> <quant-file-name> <label>
#   measure.sh /nix/store/...-llama-cpp-vulkan vulkan Clef-2-Q8_0.gguf q8_0
set -euo pipefail
pkg=$1 backend=$2 file=$3 quant=$4
here=$(cd "$(dirname "$0")" && pwd)
rev=0f829642292033e265c970c513f618e83ae95078
model=${XDG_CACHE_HOME:-$HOME/.cache}/huggingface/hub/models--ggml-org--Clef-2-GGUF/snapshots/$rev/$file
card=${DRM_CARD:-card1}
gtt() { cat "/sys/class/drm/$card/device/mem_info_gtt_used"; }
before=$(gtt)
log=${TMPDIR:-/tmp}/clef2-llama-$quant-$backend.log
"$pkg/bin/llama-server" -m "$model" --host 127.0.0.1 --port 13330 \
    -ngl 99 -c 4096 -b 4096 -ub 4096 >"$log" 2>&1 &
pid=$!
cleanup() {
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 120); do
    curl -sf http://127.0.0.1:13330/health >/dev/null && break
    kill -0 "$pid" 2>/dev/null || { echo "llama-server exited early; see $log" >&2; exit 1; }
    sleep 5
done
curl -sf http://127.0.0.1:13330/health >/dev/null || { echo "llama-server not healthy after 10 min; see $log" >&2; exit 1; }
echo "gtt_delta_mib_after_load=$((($(gtt) - before) / 2 ** 20))"
python3 "$here/run.py" --label "$quant-$backend"
python3 "$here/compare.py" --label "$quant-$backend"
python3 "$here/bench.py" --label "$quant-$backend" --server-pid "$pid"
