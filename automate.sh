#!/bin/zsh
set -euo pipefail
TASK_ROOT="${0:A:h}"
NETWORK_PYTHON="$HOME/Library/Application Support/HymnalMusic/engines/network/bin/python"
if [[ ! -x "$NETWORK_PYTHON" ]]; then
  NETWORK_PYTHON="$(command -v python3)"
fi
exec "$NETWORK_PYTHON" "$TASK_ROOT/Scripts/hymnal_batch.py" "$@"
