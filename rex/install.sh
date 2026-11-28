#!/bin/sh

set -eu

rex_source_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
rex_config_home=${XDG_CONFIG_HOME:-"$HOME/.config"}
rex_target="$rex_config_home/rex"

# Reinstalling the same link is harmless. Preserve any other configuration.
if [ -L "$rex_target" ] && [ "$(readlink "$rex_target")" = "$rex_source_dir" ]; then
  exit 0
fi

if [ -e "$rex_target" ] || [ -L "$rex_target" ]; then
  printf 'error: %s already exists; merge its configuration into %s and move it aside first.\n' \
    "$rex_target" "$rex_source_dir" >&2
  exit 1
fi

mkdir -p "$rex_config_home"
ln -s "$rex_source_dir" "$rex_target"
