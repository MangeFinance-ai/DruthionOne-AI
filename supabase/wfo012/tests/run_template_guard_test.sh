#!/usr/bin/env bash
# Disposable check for 03's immutability trigger: fixture + 01 + 03 + 20_template_guard.sql in a throwaway
# postgres container with NO network. Never touches Supabase.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
docker run --rm --network none -u postgres -v "$HERE/..:/wfo:ro" postgres:16 bash /wfo/tests/in_container_template_guard.sh
