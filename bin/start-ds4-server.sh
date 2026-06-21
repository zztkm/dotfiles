#!/usr/bin/env bash
set -euo pipefail

DS4_ROOT="${DS4_ROOT:-$HOME/dev/github.com/antirez/ds4}"
DS4_DIR="${DS4_DIR:-$HOME/.ds4}"
LOG_FILE="${DS4_LOG_FILE:-$DS4_DIR/log}"
STATE_FILE="${DS4_STATE_FILE:-$DS4_DIR/server.json}"
BASE_URL="${DS4_BASE_URL:-http://127.0.0.1:8000/v1}"
READY_TIMEOUT_MS="${DS4_READY_TIMEOUT_MS:-600000}"

DS4_SERVER="${DS4_SERVER_BINARY:-$DS4_ROOT/ds4-server}"
DS4_CTX="${DS4_CTX:-100000}"
DS4_KV_DISK_SPACE_MB="${DS4_KV_DISK_SPACE_MB:-8192}"
DS4_KV_DISK_DIR="${DS4_KV_DISK_DIR:-$HOME/.ds4/kv-disk}"
DS4_HOST="${DS4_HOST:-127.0.0.1}"
DS4_PORT="${DS4_PORT:-8000}"
DS4_SSD_STREAMING_CACHE_EXPERTS="${DS4_SSD_STREAMING_CACHE_EXPERTS:-}"

MODEL_NAME="${DS4_MODEL:-flash}"
SSD_STREAMING=0
FOREGROUND=0
WAIT_READY=0
EXTRA_ARGS=()

usage() {
  cat <<EOF
Usage: start-ds4-server.sh [options] [-- extra ds4-server args]

Start ds4-server: detached by default, logs to ~/.ds4/log,
and records state in ~/.ds4/server.json.

Options:
  --model flash|pro  Model to serve (default: flash)
  --streaming        Enable SSD streaming mode
  -f, --foreground   Run in the foreground (do not detach)
  -w, --wait         Wait until GET /v1/models succeeds
  -h, --help         Show this help

Environment:
  DS4_MODEL_FLASH, DS4_MODEL_PRO   GGUF paths for each model variant
  DS4_ROOT, DS4_DIR, DS4_SERVER_BINARY, DS4_MODEL
  DS4_KV_DISK_DIR, DS4_LOG_FILE, DS4_STATE_FILE, DS4_READY_TIMEOUT_MS
  DS4_SSD_STREAMING_CACHE_EXPERTS  Optional cache budget (e.g. 32GB)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --model)
      if [ $# -lt 2 ]; then
        echo "--model requires flash or pro" >&2
        exit 1
      fi
      MODEL_NAME=$2
      shift 2
      ;;
    --streaming)
      SSD_STREAMING=1
      shift
      ;;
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

model_path_for_name() {
  case "$1" in
    flash)
      if [ -z "${DS4_MODEL_FLASH:-}" ]; then
        echo "DS4_MODEL_FLASH is not set" >&2
        return 1
      fi
      echo "$DS4_MODEL_FLASH"
      ;;
    pro)
      if [ -z "${DS4_MODEL_PRO:-}" ]; then
        echo "DS4_MODEL_PRO is not set" >&2
        return 1
      fi
      echo "$DS4_MODEL_PRO"
      ;;
    *)
      echo "unsupported model=$1 (expected flash or pro)" >&2
      return 1
      ;;
  esac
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
  local model_name=$2
  local model_path=$3
  local kv_dir=$4
  local streaming=$5
  shift 5
  local -a server_args=("$@")
  local now started_at_iso args_json streaming_json

  now=$(date +%s)000
  started_at_iso=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  args_json=$(printf '%s\n' "${server_args[@]}" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read().splitlines()))')
  if [ "$streaming" -eq 1 ]; then
    streaming_json="true"
  else
    streaming_json="false"
  fi

  mkdir -p "$DS4_DIR"
  cat >"$STATE_FILE" <<EOF
{
  "managedBy": "start-ds4-server.sh",
  "pid": $pid,
  "baseUrl": "$BASE_URL",
  "cwd": "$DS4_ROOT",
  "binary": "$DS4_SERVER",
  "args": $args_json,
  "startedAt": $now,
  "startedAtIso": "$started_at_iso",
  "model": "$model_name",
  "modelPath": "$model_path",
  "kvDir": "$kv_dir",
  "ssdStreaming": $streaming_json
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

MODEL_PATH=$(model_path_for_name "$MODEL_NAME")

if [ ! -x "$DS4_SERVER" ]; then
  echo "Cannot execute ds4-server at $DS4_SERVER" >&2
  exit 1
fi
if [ ! -f "$MODEL_PATH" ]; then
  echo "Model not found: $MODEL_PATH" >&2
  exit 1
fi

mkdir -p "$DS4_KV_DISK_DIR"

if existing_pid=$(find_ds4_server_pid); then
  echo "ds4-server already running (pid $existing_pid)"
  exit 0
fi

SERVER_ARGS=(
  --model "$MODEL_PATH"
  --ctx "$DS4_CTX"
  --kv-disk-space-mb "$DS4_KV_DISK_SPACE_MB"
  --kv-disk-dir "$DS4_KV_DISK_DIR"
  --host "$DS4_HOST"
  --port "$DS4_PORT"
)
if [ "$SSD_STREAMING" -eq 1 ]; then
  SERVER_ARGS+=(--ssd-streaming)
  if [ -n "$DS4_SSD_STREAMING_CACHE_EXPERTS" ]; then
    SERVER_ARGS+=(--ssd-streaming-cache-experts "$DS4_SSD_STREAMING_CACHE_EXPERTS")
  fi
fi
if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
  SERVER_ARGS+=("${EXTRA_ARGS[@]}")
fi

mode_label="$MODEL_NAME"
if [ "$SSD_STREAMING" -eq 1 ]; then
  mode_label="$MODEL_NAME, ssd streaming"
fi

append_log "start ds4-server ($mode_label)"
append_log "\$ cd $(printf '%q' "$DS4_ROOT") && $(printf '%q ' "$DS4_SERVER" "${SERVER_ARGS[@]}")"

if [ "$FOREGROUND" -eq 1 ]; then
  cd "$DS4_ROOT"
  exec "$DS4_SERVER" "${SERVER_ARGS[@]}"
fi

cd "$DS4_ROOT"
nohup "$DS4_SERVER" "${SERVER_ARGS[@]}" >>"$LOG_FILE" 2>&1 &
child_pid=$!
disown "$child_pid" 2>/dev/null || true

write_state "$child_pid" "$MODEL_NAME" "$MODEL_PATH" "$DS4_KV_DISK_DIR" "$SSD_STREAMING" "${SERVER_ARGS[@]}"

if [ "$SSD_STREAMING" -eq 1 ]; then
  echo "ds4-server started (pid $child_pid, model $MODEL_NAME, ssd streaming)"
else
  echo "ds4-server started (pid $child_pid, model $MODEL_NAME)"
fi
echo "log: $LOG_FILE"
echo "state: $STATE_FILE"

if [ "$WAIT_READY" -eq 1 ]; then
  echo "waiting for ds4-server to become ready..."
  wait_ready
  echo "ds4-server ready at $BASE_URL"
fi
