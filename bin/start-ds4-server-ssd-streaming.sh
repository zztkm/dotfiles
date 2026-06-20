#!/usr/bin/env bash
set -euo pipefail

DS4_ROOT="${DS4_ROOT:-$HOME/dev/github.com/antirez/ds4}"
DS4_DIR="${DS4_DIR:-$HOME/.ds4}"
LOG_FILE="${DS4_LOG_FILE:-$DS4_DIR/log}"
STATE_FILE="${DS4_STATE_FILE:-$DS4_DIR/server.json}"
BASE_URL="${DS4_BASE_URL:-http://127.0.0.1:8000/v1}"
READY_TIMEOUT_MS="${DS4_READY_TIMEOUT_MS:-600000}"

DS4_SERVER="${DS4_SERVER_BINARY:-$DS4_ROOT/ds4-server}"
DS4_MODEL_QUANT="${DS4_MODEL_QUANT:-q2-imatrix}"
DS4_CTX="${DS4_CTX:-100000}"
DS4_KV_DISK_SPACE_MB="${DS4_KV_DISK_SPACE_MB:-8192}"
DS4_HOST="${DS4_HOST:-127.0.0.1}"
DS4_PORT="${DS4_PORT:-8000}"
DS4_SSD_STREAMING_CACHE_EXPERTS="${DS4_SSD_STREAMING_CACHE_EXPERTS:-}"

FOREGROUND=0
WAIT_READY=0
EXTRA_ARGS=()

usage() {
  cat <<EOF
Usage: start-ds4-server-ssd-streaming.sh [options] [-- extra ds4-server args]

Start ds4-server with --ssd-streaming enabled. Detached by default, logs to
~/.ds4/log, and records state in ~/.ds4/server.json.

Options:
  -f, --foreground   Run in the foreground (do not detach)
  -w, --wait         Wait until GET /v1/models succeeds
  -h, --help         Show this help

Environment:
  DS4_ROOT, DS4_DIR, DS4_SERVER_BINARY, DS4_MODEL, DS4_MODEL_QUANT
  DS4_KV_DISK_DIR, DS4_LOG_FILE, DS4_STATE_FILE, DS4_READY_TIMEOUT_MS
  DS4_SSD_STREAMING_CACHE_EXPERTS   Optional cache budget (e.g. 32GB)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -f|--foreground)
      FOREGROUND=1
      shift
      ;;
    -w|--wait)
      WAIT_READY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      EXTRA_ARGS=("$@")
      break
      ;;
    *)
      EXTRA_ARGS+=("$1")
      shift
      ;;
  esac
done

model_path_for_quant() {
  case "$1" in
    q2-imatrix)
      echo "${DS4_MODEL:-$HOME/.pi/ds4/support/gguf/DeepSeek-V4-Flash-IQ2XXS-w2Q2K-AProjQ8-SExpQ8-OutQ8-chat-v2-imatrix.gguf}"
      ;;
    q2)
      echo "${DS4_MODEL:-$HOME/.pi/ds4/support/gguf/DeepSeek-V4-Flash-IQ2XXS-w2Q2K-AProjQ8-SExpQ8-OutQ8-chat-v2.gguf}"
      ;;
    q4)
      echo "${DS4_MODEL:-$HOME/.pi/ds4/support/gguf/DeepSeek-V4-Flash-Q4KExperts-F16HC-F16Compressor-F16Indexer-Q8Attn-Q8Shared-Q8Out-chat-v2-imatrix.gguf}"
      ;;
    *)
      echo "unsupported DS4_MODEL_QUANT=$1 (expected q2, q2-imatrix, or q4)" >&2
      return 1
      ;;
  esac
}

kv_dir_for_quant() {
  echo "${DS4_KV_DISK_DIR:-$HOME/.ds4/kv-disk}"
}

pid_alive() {
  [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null
}

looks_like_ds4_server() {
  ps -p "$1" -o args= 2>/dev/null | grep -Eq '(^|[/[:space:]])ds4-server([[:space:]]|$)'
}

find_ds4_server_pid() {
  if command -v lsof >/dev/null 2>&1; then
    local pid
    for pid in $(lsof -nP -tiTCP:"$DS4_PORT" -sTCP:LISTEN 2>/dev/null); do
      if pid_alive "$pid" && looks_like_ds4_server "$pid"; then
        echo "$pid"
        return 0
      fi
    done
  fi
  return 1
}

write_state() {
  local pid=$1
  local model_path=$2
  local kv_dir=$3
  shift 3
  local -a server_args=("$@")
  local now started_at_iso args_json

  now=$(date +%s)000
  started_at_iso=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  args_json=$(printf '%s\n' "${server_args[@]}" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read().splitlines()))')

  mkdir -p "$DS4_DIR"
  cat >"$STATE_FILE" <<EOF
{
  "managedBy": "start-ds4-server-ssd-streaming.sh",
  "pid": $pid,
  "baseUrl": "$BASE_URL",
  "cwd": "$DS4_ROOT",
  "binary": "$DS4_SERVER",
  "args": $args_json,
  "startedAt": $now,
  "startedAtIso": "$started_at_iso",
  "modelQuant": "$DS4_MODEL_QUANT",
  "modelPath": "$model_path",
  "kvDir": "$kv_dir",
  "ssdStreaming": true
}
EOF
}

append_log() {
  mkdir -p "$DS4_DIR"
  printf '\n[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >>"$LOG_FILE"
}

wait_ready() {
  local started_ms now_ms elapsed
  started_ms=$(python3 -c 'import time; print(int(time.time() * 1000))')
  while :; do
    if curl -fsS --max-time 2 "${BASE_URL%/}/models" >/dev/null 2>&1; then
      return 0
    fi
    now_ms=$(python3 -c 'import time; print(int(time.time() * 1000))')
    elapsed=$((now_ms - started_ms))
    if [ "$elapsed" -ge "$READY_TIMEOUT_MS" ]; then
      echo "Timed out waiting for ds4-server at $BASE_URL; see $LOG_FILE" >&2
      return 1
    fi
    if ! pid_alive "$child_pid"; then
      echo "ds4-server exited before becoming ready; see $LOG_FILE" >&2
      return 1
    fi
    sleep 1
  done
}

MODEL_PATH=$(model_path_for_quant "$DS4_MODEL_QUANT")
KV_DIR=$(kv_dir_for_quant "$DS4_MODEL_QUANT")

if [ ! -x "$DS4_SERVER" ]; then
  echo "Cannot execute ds4-server at $DS4_SERVER" >&2
  exit 1
fi
if [ ! -f "$MODEL_PATH" ]; then
  echo "Model not found: $MODEL_PATH" >&2
  exit 1
fi

mkdir -p "$KV_DIR"

if existing_pid=$(find_ds4_server_pid); then
  echo "ds4-server already running (pid $existing_pid)"
  exit 0
fi

SERVER_ARGS=(
  --model "$MODEL_PATH"
  --ctx "$DS4_CTX"
  --kv-disk-space-mb "$DS4_KV_DISK_SPACE_MB"
  --kv-disk-dir "$KV_DIR"
  --host "$DS4_HOST"
  --port "$DS4_PORT"
  --ssd-streaming
)
if [ -n "$DS4_SSD_STREAMING_CACHE_EXPERTS" ]; then
  SERVER_ARGS+=(--ssd-streaming-cache-experts "$DS4_SSD_STREAMING_CACHE_EXPERTS")
fi
if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
  SERVER_ARGS+=("${EXTRA_ARGS[@]}")
fi

append_log "start ds4-server with ssd streaming ($DS4_MODEL_QUANT)"
append_log "\$ cd $(printf '%q' "$DS4_ROOT") && $(printf '%q ' "$DS4_SERVER" "${SERVER_ARGS[@]}")"

if [ "$FOREGROUND" -eq 1 ]; then
  cd "$DS4_ROOT"
  exec "$DS4_SERVER" "${SERVER_ARGS[@]}"
fi

cd "$DS4_ROOT"
nohup "$DS4_SERVER" "${SERVER_ARGS[@]}" >>"$LOG_FILE" 2>&1 &
child_pid=$!
disown "$child_pid" 2>/dev/null || true

write_state "$child_pid" "$MODEL_PATH" "$KV_DIR" "${SERVER_ARGS[@]}"

echo "ds4-server started with ssd streaming (pid $child_pid, quant $DS4_MODEL_QUANT)"
echo "log: $LOG_FILE"
echo "state: $STATE_FILE"

if [ "$WAIT_READY" -eq 1 ]; then
  echo "waiting for ds4-server to become ready..."
  wait_ready
  echo "ds4-server ready at $BASE_URL"
fi
