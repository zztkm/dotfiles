#!/usr/bin/env zsh

# git-diff-open — pick a git diff hunk with fzf and open it in nvim

set -euo pipefail

usage() {
  cat <<'EOF'
git-diff-open — open a selected git diff hunk in nvim

USAGE:
    git-diff-open.zsh [git diff options...]

EXAMPLES:
    git-diff-open.zsh
    git-diff-open.zsh --cached
    git-diff-open.zsh HEAD~3..HEAD

Any arguments are passed through to git diff.
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "git-diff-open: not inside a git repository" >&2
  exit 1
fi

cd "$(git rev-parse --show-toplevel)"

tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/git-diff-open.XXXXXX")
trap 'rm -rf "$tmpdir"' EXIT INT TERM

diff_file="$tmpdir/diff"
hunks_dir="$tmpdir/hunks"
mkdir -p "$hunks_dir"

git diff --no-color "$@" > "$diff_file"

if [[ ! -s "$diff_file" ]]; then
  echo "git-diff-open: no diff" >&2
  exit 0
fi

awk -v hunks_dir="$hunks_dir" '
function trim_summary(text,    len) {
  sub(/^[ +\-]/, "", text)
  gsub(/[\t\r\n]/, " ", text)
  len = length(text)
  if (len > 80) {
    text = substr(text, 1, 77) "..."
  }
  return text
}

function write_hunk(hunk_id,    hunk_file, i) {
  hunk_file = sprintf("%s/%04d", hunks_dir, hunk_id)
  for (i = 1; i <= hunk_len; i++) {
    print hunk_lines[i] >> hunk_file
  }
  close(hunk_file)
}

function flush_hunk(    summary, hunk_file) {
  if (file == "" || hunk_len == 0) {
    return
  }

  hunk_id++
  hunk_file = sprintf("%s/%04d", hunks_dir, hunk_id)
  write_hunk(hunk_id)

  summary = hunk_lines[1]
  if (hunk_len >= 2) {
    summary = hunk_lines[2]
  }
  summary = trim_summary(summary)
  printf "%s\t%s:%s\t%s\n", hunk_file, file, line, summary
}

function reset_hunk(    i) {
  hunk_len = 0
  line = 0
  for (i in hunk_lines) {
    delete hunk_lines[i]
  }
}

BEGIN {
  file = ""
  hunk_id = 0
  hunk_len = 0
  line = 0
}

/^diff --git / {
  flush_hunk()
  reset_hunk()
  file = ""
  next
}

/^\+\+\+ / {
  flush_hunk()
  reset_hunk()
  if ($2 == "/dev/null") {
    file = ""
  } else {
    path = $2
    sub(/^.\//, "", path)
    file = path
  }
  next
}

/^--- / {
  next
}

/^@@ / {
  flush_hunk()
  reset_hunk()

  if (file == "") {
    next
  }

  if (match($0, /\+[0-9]+/)) {
    line = substr($0, RSTART + 1, RLENGTH - 1)
  } else {
    line = 1
  }

  hunk_len = 1
  hunk_lines[1] = $0
  next
}

file != "" && hunk_len > 0 && ($0 ~ /^ / || $0 ~ /^\+/ || $0 ~ /^-/) {
  hunk_len++
  hunk_lines[hunk_len] = $0
  next
}

END {
  flush_hunk()
}
' "$diff_file" > "$tmpdir/entries"

if [[ ! -s "$tmpdir/entries" ]]; then
  echo "git-diff-open: no openable hunks in diff" >&2
  exit 0
fi

preview_cmd='bat --style=numbers --color=always --line-range :500 {1} 2>/dev/null || cat {1}'

selected=$(
  FZF_DEFAULT_OPTS= \
  <"$tmpdir/entries" fzf \
    --ansi \
    --delimiter=$'\t' \
    --with-nth=2,3 \
    --preview "$preview_cmd" \
    --preview-window 'right:60%' \
    --height 100% \
    --layout reverse \
    --border \
    --prompt="Git Diff > "
)

if [[ -z "$selected" ]]; then
  exit 0
fi

hunk_file=${selected%%$'\t'*}
location=${selected#*$'\t'}
location=${location%%$'\t'*}

file=${location%%:*}
line=${location#*:}

editor=${EDITOR:-nvim}
exec "$editor" "+$line" "$file"
