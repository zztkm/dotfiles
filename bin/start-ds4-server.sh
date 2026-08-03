#!/usr/bin/env bash
# Diagnostic helper for ds4-server.
# Normal Pi usage is owned by ~/.pi/agent/extensions/ds4-provider.
# Prefer /ds4 and /model inside Pi. Use this script only for smoke tests
# outside Pi, and stop the process before returning to the extension.
set -euo pipefail

DS4_ROOT="${DS4_ROOT:-$HOME/dev/github.com/antirez/ds4}"
DS4_DIR="${DS4_DIR:-$HOME/.ds4}"
LOG_FILE="${DS4_LOG_FILE:-$DS4_DIR/log}"
STATE_FILE="${DS4_STATE_FILE:-$DS4_DIR/server.json}"
BASE_URL="${DS4_BASE_URL:-http://127.0.0.1:8000/v1}"
READY_TIMEOUT_MS="${DS4_READY_TIMEOUT_MS:-600000}"

DS4_SERVER="${DS4_SERVER_BINARY:-$DS4_ROOT/ds4-server}"
DS4_CTX="${DS4_CTX:-262144}"
DS4_KV_DISK_SPACE_MB="${DS4_KV_DISK_SPACE_MB:-8192}"
DS4_KV_DISK_DIR="${DS4_KV_DISK_DIR:-$HOME/.ds4/kv-disk}"
DS4_HOST="${DS4_HOST:-127.0.0.1}"
DS4_PORT="${DS4_PORT:-8000}"
DS4_SSD_STREAMING_CACHE_EXPERTS="${DS4_SSD_STREAMING_CACHE_EXPERTS:-}"

MODEL_NAME="${DS4_MODEL:-flash}"
SSD_STREAMING=0
DSPARK=0
FOREGROUND=0
WAIT_READY=0
SHOW_STATUS=0
DRY_RUN=0
EXTRA_ARGS=()

usage() {
  cat <<EOF
Usage: start-ds4-server.sh [--status] [--dry-run] [options] [-- extra ds4-server args]

Diagnostic launcher for ds4-server. Pi's zztkm-ds4-provider extension owns
normal startup/stop. This script marks state as managedBy=start-ds4-server.sh
and will conflict with the extension until the process is stopped.

Options:
  --status           Print listener/state summary and exit
  --dry-run          Print the would-be ds4-server command and exit
  --model flash|flash-mxfp4|flash-q128-ablit|pro
  --streaming        Enable SSD streaming mode
  --dspark           Enable DSpark (--mtp + --dspark)
  -f, --foreground   Run in the foreground
  -w, --wait         Wait until GET /v1/models succeeds
  -h, --help         Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --status) SHOW_STATUS=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --model)
      if [ $# -lt 2 ]; then
        echo "--model requires flash, flash-mxfp4, flash-q128-ablit, or pro" >&2
        exit 1
      fi
      MODEL_NAME=$2
      shift 2
      ;;
    --streaming) SSD_STREAMING=1; shift ;;
    --dspark) DSPARK=1; shift ;;
    -f|--foreground) FOREGROUND=1; shift ;;
    -w|--wait) WAIT_READY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; EXTRA_ARGS=("$@"); break ;;
    *) EXTRA_ARGS+=("$1"); shift ;;
  esac
done

model_path_for_name() {
  case "$1" in
    flash)
      [ -n "${DS4_MODEL_FLASH:-}" ] || { echo "DS4_MODEL_FLASH is not set" >&2; return 1; }
      echo "$DS4_MODEL_FLASH"
      ;;
    flash-mxfp4)
      [ -n "${DS4_MODEL_FLASH_MXFP4:-}" ] || { echo "DS4_MODEL_FLASH_MXFP4 is not set" >&2; return 1; }
      echo "$DS4_MODEL_FLASH_MXFP4"
      ;;
    flash-q128-ablit)
      [ -n "${DS4_MODEL_FLASH_Q128_ABLIT:-}" ] || { echo "DS4_MODEL_FLASH_Q128_ABLIT is not set" >&2; return 1; }
      echo "$DS4_MODEL_FLASH_Q128_ABLIT"
      ;;
    pro)
      [ -n "${DS4_MODEL_PRO:-}" ] || { echo "DS4_MODEL_PRO is not set" >&2; return 1; }
      echo "$DS4_MODEL_PRO"
      ;;
    *)
      echo "unsupported model=$1" >&2
      return 1
      ;;
  esac
}

mtp_path_for_name() {
  case "$1" in
    flash-q128-ablit)
      [ -n "${DS4_MODEL_FLASH_Q128_ABLIT_MTP:-}" ] || {
        echo "DS4_MODEL_FLASH_Q128_ABLIT_MTP is not set (required with --dspark)" >&2
        return 1
      }
      echo "$DS4_MODEL_FLASH_Q128_ABLIT_MTP"
      ;;
    *)
      echo "--dspark is not configured for model=$1" >&2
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

if [ "$SHOW_STATUS" -eq 1 ]; then
  if existing_pid=$(find_ds4_server_pid); then
    echo "ds4-server listening on port $DS4_PORT (pid $existing_pid)"
    ps -p "$existing_pid" -o pid=,args= 2>/dev/null || true
  else
    echo "no ds4-server listening on port $DS4_PORT"
  fi
  if [ -f "$STATE_FILE" ]; then
    echo "state: $STATE_FILE"
    python3 -m json.tool "$STATE_FILE" 2>/dev/null || cat "$STATE_FILE"
  else
    echo "state: (missing) $STATE_FILE"
  fi
  exit 0
fi

MODEL_PATH=$(model_path_for_name "$MODEL_NAME")
MTP_PATH=""
if [ "$DSPARK" -eq 1 ]; then
  MTP_PATH=$(mtp_path_for_name "$MODEL_NAME")
fi

if [ ! -x "$DS4_SERVER" ]; then
  echo "Cannot execute ds4-server at $DS4_SERVER" >&2
  exit 1
fi
if [ ! -f "$MODEL_PATH" ]; then
  echo "Model not found: $MODEL_PATH" >&2
  exit 1
fi
if [ "$DSPARK" -eq 1 ] && [ ! -f "$MTP_PATH" ]; then
  echo "MTP model not found: $MTP_PATH" >&2
  exit 1
fi

mkdir -p "$DS4_KV_DISK_DIR"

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
if [ "$DSPARK" -eq 1 ]; then
  SERVER_ARGS+=(--mtp "$MTP_PATH" --dspark)
fi
if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
  SERVER_ARGS+=("${EXTRA_ARGS[@]}")
fi

if [ "$DRY_RUN" -eq 1 ]; then
  printf 'cd %q && %q' "$DS4_ROOT" "$DS4_SERVER"
  printf ' %q' "${SERVER_ARGS[@]}"
  printf '\n'
  exit 0
fi

if existing_pid=$(find_ds4_server_pid); then
  echo "ds4-server already running (pid $existing_pid)"
  echo "Use --status for details. Prefer Pi /ds4 for managed lifecycle."
  exit 0
fi

echo "warning: starting a diagnostic ds4-server outside Pi." >&2
echo "warning: stop it before using zztkm-ds4-provider (/ds4)." >&2

write_state() {
  local pid=$1
  local model_name=$2
  local model_path=$3
  local mtp_path=$4
  local kv_dir=$5
  local streaming=$6
  local dspark=$7
  shift 7
  local -a server_args=("$@")
  local now started_at_iso args_json streaming_json dspark_json mtp_json

  now=$(date +%s)000
  started_at_iso=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  args_json=$(printf '%s\n' "${server_args[@]}" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read().splitlines()))')
  if [ "$streaming" -eq 1 ]; then streaming_json="true"; else streaming_json="false"; fi
  if [ "$dspark" -eq 1 ]; then dspark_json="true"; else dspark_json="false"; fi
  if [ -n "$mtp_path" ]; then
    mtp_json=$(printf '%s' "$mtp_path" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')
  else
    mtp_json="null"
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
  "mtpPath": $mtp_json,
  "kvDir": "$kv_dir",
  "ssdStreaming": $streaming_json,
  "dspark": $dspark_json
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

mode_label="$MODEL_NAME"
[ "$SSD_STREAMING" -eq 1 ] && mode_label="$mode_label, ssd streaming"
[ "$DSPARK" -eq 1 ] && mode_label="$mode_label, dspark"

append_log "diagnostic start ds4-server ($mode_label)"
append_log "\$ cd $(printf '%q' "$DS4_ROOT") && $(printf '%q ' "$DS4_SERVER" "${SERVER_ARGS[@]}")"

if [ "$FOREGROUND" -eq 1 ]; then
  cd "$DS4_ROOT"
  exec "$DS4_SERVER" "${SERVER_ARGS[@]}"
fi

cd "$DS4_ROOT"
nohup "$DS4_SERVER" "${SERVER_ARGS[@]}" >>"$LOG_FILE" 2>&1 &
child_pid=$!
disown "$child_pid" 2>/dev/null || true

write_state "$child_pid" "$MODEL_NAME" "$MODEL_PATH" "$MTP_PATH" "$DS4_KV_DISK_DIR" "$SSD_STREAMING" "$DSPARK" "${SERVER_ARGS[@]}"

echo "ds4-server started (pid $child_pid, $mode_label) [diagnostic]"
echo "log: $LOG_FILE"
echo "state: $STATE_FILE"

if [ "$WAIT_READY" -eq 1 ]; then
  echo "waiting for ds4-server to become ready..."
  wait_ready
  echo "ds4-server ready at $BASE_URL"
fi
