#!/usr/bin/env bash
# Runs bundle test scenarios on this Linux Docker host (tests/in-dind.sh wraps it for any other host).
# Usage: tests/run.sh <scenario>... | all
#   Scenarios, in the order "all" runs them: see SCENARIOS below and tests/README.md.
#   Prints "PASS <name>" or "FAIL <name>" per scenario, the wall time, and ends with "ALL PASS" (exit 0)
#   or exits 1.
# Env:
#   PP_TEST_WORK       reuse this work directory instead of a new temp dir; kept afterwards. Its images are
#                      reused while current (same backend commits, licence valid > 1 day); bundles always rebuilt
#   PP_TEST_SKIP_BUILD 1 = never rebuild the images: stop when the work directory's images aren't current
#   BACKEND_DIR, BACKEND_REF, BACKEND_LEGACY_REF   see tests/build-images.sh
set -euo pipefail

SCENARIOS=(fresh-install monitoring offline-install upgrade-from-1.7 rollback auto-rollback migrate-failure restore backup dead-server)

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  sed -n '/^set -euo/q; 2,$p' "$0" | sed 's/^# \{0,1\}//'
  echo "Scenarios: ${SCENARIOS[*]}"
}

[ $# -gt 0 ] || { usage >&2; exit 1; }
selected=()
for arg in "$@"; do
  case "$arg" in
    -h | --help) usage; exit 0 ;;
    all) selected=("${SCENARIOS[@]}") ;;
    *)
      [ -f "${HARNESS_DIR}/scenarios/${arg}.sh" ] || { echo "Unknown scenario: ${arg}" >&2; usage >&2; exit 1; }
      selected+=("$arg")
      ;;
  esac
done

[ "$(uname -s)" = Linux ] || { echo "run.sh needs a Linux Docker host; on this machine use tests/in-dind.sh $*" >&2; exit 1; }
for t in docker git curl jq openssl tar sha256sum unzip timeout; do
  command -v "$t" >/dev/null 2>&1 || { echo "missing tool: $t (tests/in-dind.sh brings every tool)" >&2; exit 1; }
done
docker compose version >/dev/null 2>&1 || { echo "the docker compose plugin is missing" >&2; exit 1; }

KEEP_WORK=0
if [ -n "${PP_TEST_WORK:-}" ]; then
  mkdir -p "$PP_TEST_WORK"
  KEEP_WORK=1
else
  PP_TEST_WORK="$(mktemp -d "${TMPDIR:-/tmp}/pp-test.XXXXXX")"
fi
PP_TEST_WORK="$(cd "$PP_TEST_WORK" && pwd)"
export PP_TEST_WORK

# Anything a scenario left behind, by label value: compose projects and harness containers named pp-test-*.
leftovers() {
  local label
  for label in com.docker.compose.project pp-test.project; do
    docker ps -a --filter "label=${label}" --format "{{.Label \"${label}\"}} container {{.Names}}"
    docker volume ls --filter "label=${label}" --format "{{.Label \"${label}\"}} volume {{.Name}}"
    docker network ls --filter "label=${label}" --format "{{.Label \"${label}\"}} network {{.Name}}"
  done | awk '$1 ~ /^pp-test-/ { print $2, $3 }' | sort -u
}

finish() {
  local rc=$?
  if [ "$KEEP_WORK" = 0 ]; then
    rm -rf "${PP_TEST_WORK:?}"
  else
    # scenario directories are always removed; the build is kept for the next run
    find "$PP_TEST_WORK" -maxdepth 1 -name 'pp-test-*' -exec rm -rf {} + 2>/dev/null || true
  fi
  exit "$rc"
}
trap finish EXIT

# Preflight refuses any architecture but amd64 (the published images are amd64-only). The harness builds its
# images for this host, so on an arm64 host `uname -m` answers x86_64 to the scripts under test.
if [ "$(uname -m)" != x86_64 ]; then
  mkdir -p "${PP_TEST_WORK}/bin"
  real_uname="$(command -v uname)"
  cat >"${PP_TEST_WORK}/bin/uname" <<EOF
#!/bin/sh
[ "\$*" = "-m" ] && { echo x86_64; exit 0; }
exec ${real_uname} "\$@"
EOF
  chmod 755 "${PP_TEST_WORK}/bin/uname"
  export PATH="${PP_TEST_WORK}/bin:${PATH}"
  echo "note: this host is $("$real_uname" -m); the scripts under test see x86_64 (test-only shim)"
fi

STARTED="$SECONDS"
# build-images.sh reuses the images of an earlier build in PP_TEST_WORK only while they are current, and
# rebuilds the bundles (the scripts under test) every time.
if ! bash "${HARNESS_DIR}/build-images.sh"; then
  echo "FAIL build"
  exit 1
fi

failed=()
for s in "${selected[@]}"; do
  if bash "${HARNESS_DIR}/scenarios/${s}.sh"; then
    echo "PASS ${s}"
  else
    echo "FAIL ${s}"
    failed+=("$s")
  fi
done

left="$(leftovers)"
if [ -n "$left" ]; then
  echo "FAIL cleanup: left behind:"
  printf '%s\n' "$left"
  failed+=(cleanup)
fi

elapsed=$((SECONDS - STARTED))
echo "Wall time: $((elapsed / 60))m $((elapsed % 60))s"
if [ "${#failed[@]}" -gt 0 ]; then
  echo "FAILED: ${failed[*]}"
  exit 1
fi
echo "ALL PASS"
