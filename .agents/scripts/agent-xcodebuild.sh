#!/bin/bash
# Build local Debug products in a checkout-specific DerivedData directory.
set -euo pipefail
script_dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd -P)
exec /usr/bin/python3 -B "$script_dir/agent-xcodebuild.py" "$@"
