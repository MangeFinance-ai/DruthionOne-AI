#!/usr/bin/env bash
# Disposable SQL tests for the WFO project-timesheet backend, in a throwaway postgres container with NO network.
# Never touches Supabase. Needs docker.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
docker run --rm --network none -u postgres -v "$HERE/..:/ts:ro" postgres:16 bash /ts/tests/in_container.sh
