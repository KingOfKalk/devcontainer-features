#!/usr/bin/env bash
# Installs the firewall feature at build time (root). Currently validates the
# options only; the install steps are added in later tasks.
set -eu

FEATURE_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=src/firewall/lib.sh
. "$FEATURE_DIR/lib.sh"

fw_load_options
fw_validate
