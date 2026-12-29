#!/usr/bin/env bash
set -euo pipefail
cd "${1:-$(dirname "$0")/..}"
for script in marzban-node.sh migrate_nodes.sh; do
    bash -n "$script"
    if grep -inE 'tblocker|xray[-_]torrent[-_](botnet[-_])?blocker' "$script"; then
        echo "Unexpected legacy blocker integration in $script" >&2
        exit 1
    fi
done
