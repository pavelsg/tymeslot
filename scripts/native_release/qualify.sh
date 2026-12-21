#!/usr/bin/env bash
# Qualify exactly the supplied archive without rebuilding its contents.
set -euo pipefail

usage() {
  printf '%s\n' 'Usage: scripts/native_release/qualify.sh ARCHIVE' >&2
  exit 2
}

[[ $# == 1 && -f $1 ]] || usage
archive=$(cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root"

export RPC_BROWSER=${RPC_BROWSER:-1}
exec scripts/provisioning_rpc/run.sh --native "$archive"
