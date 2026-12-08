#!/usr/bin/env bash
# Builds what the scenarios need, into $PP_TEST_WORK/build and $PP_TEST_WORK/bundles (run.sh calls it once per
# run). Steps 1-5 (the images) are reused from an earlier build in the same work directory only while they are
# current: the same backend commits, a licence valid for more than a day, the images still on this Docker.
# Step 6 (the bundles, which carry install.sh, update.sh and the compose file) is rebuilt on every run.
#   1. a throwaway licence keypair (cmd/license keygen) and a 30-day licence signed with it: kept in memory and
#      in the run's secrets file only, never printed
#   2. the backend image from $BACKEND_DIR at ${BACKEND_REF:-dev} (git archive, no worktree), tagged
#      …/player-pulse-backend-on-premise:1.8.0-test, with the test public key
#   3. the 1.7-era backend from ${BACKEND_LEGACY_REF:-origin/release/1.6.0}, tagged …:1.6.0 (the tag the
#      1.7.0 compose runs) and …:1.6.0-test
#   4. the later test releases. The image declares which migrations stop the app and which are single-transaction
#      (database/migrations/manifest.go, read by `player-pulse migrate status`), so each declaration is its own
#      build of a copy of the source with extra migrations (extra1 = the highest migration + 1, extra2 = + 2):
#        1.8.1-live        extra1 valid, SingleTx                          (a live update that migrates)
#        1.8.1-livepart    extra1 valid SingleTx, sleeps 4 s; extra2 valid SingleTx + stop (the live part, then the stop)
#        1.8.1-brokenstop  extra1 valid, SingleTx + stop; healthcheck always fails
#        1.8.1-managed     the same base, healthy (the managed-database update)
#        1.8.1-badmig      extra1 invalid SQL, SingleTx                    (the binary marks it clean)
#        1.8.1-badmigundecl extra1 invalid SQL, MultiStep                  (stays dirty)
#        1.8.1-badmigstop  extra1 invalid SQL, MultiStep + stop
#        1.8.1-badmigsingle extra1 invalid SQL, SingleTx + stop
#        1.8.1-badmigbelow extra1 invalid SQL SingleTx; extra2 valid SingleTx + stop
#      and, with the migrations of 1.8.0-test: 1.8.1-next (a retag), 1.8.1-broken (healthcheck always fails),
#      1.8.1-silent (worker only sleeps and its healthcheck passes: player-pulse verify fails it)
#   5. the public frontend 1.6.0 and super-admin 1.3.0 images retagged for every test version; the
#      third-party images from third-party.lock (by digest) under the names the compose file uses
#   6. the test bundles: release/package.sh 1.8.0-test --offline on a copy of the working tree (the full
#      bundle), plus "thin" variants whose images.tar holds only their own product images. package.sh writes
#      images.lock from the images on this Docker (every one is local, so none is pulled): the harness's own lock,
#      which install.sh and update.sh check the loaded images against
#
# Usage: PP_TEST_WORK=<dir> tests/build-images.sh      (tests/run.sh sets it)
# Env:   BACKEND_DIR (default ../player-pulse), BACKEND_REF (default dev),
#        BACKEND_LEGACY_REF (default origin/release/1.6.0)
#        PP_TEST_SKIP_BUILD=1: never rebuild the images; stop when the earlier build isn't current
set -euo pipefail
umask 077

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ -n "${PP_TEST_WORK:-}" ] && [ -d "$PP_TEST_WORK" ] || fail "set PP_TEST_WORK to the run's work directory (tests/run.sh does)"
need_tools docker git curl jq openssl tar sha256sum unzip
export DOCKER_BUILDKIT=1

BACKEND_DIR="${BACKEND_DIR:-${REPO_DIR}/../player-pulse}"
BACKEND_REF="${BACKEND_REF:-dev}"
BACKEND_LEGACY_REF="${BACKEND_LEGACY_REF:-origin/release/1.6.0}"
[ -d "$BACKEND_DIR" ] || fail "BACKEND_DIR=${BACKEND_DIR} doesn't exist: set it to a player-pulse checkout"
BACKEND_DIR="$(cd "$BACKEND_DIR" && pwd)"
git -C "$BACKEND_DIR" rev-parse --verify -q "${BACKEND_REF}^{commit}" >/dev/null || fail "${BACKEND_REF} is not a commit in ${BACKEND_DIR}"
git -C "$BACKEND_DIR" rev-parse --verify -q "${BACKEND_LEGACY_REF}^{commit}" >/dev/null || fail "${BACKEND_LEGACY_REF} is not a commit in ${BACKEND_DIR} (git fetch origin release/1.6.0)"
BACKEND_COMMIT="$(git -C "$BACKEND_DIR" rev-parse "${BACKEND_REF}^{commit}")"
LEGACY_COMMIT="$(git -C "$BACKEND_DIR" rev-parse "${BACKEND_LEGACY_REF}^{commit}")"

mkdir -p "$BUILD_DIR" "$BUNDLE_DIR"
LOG="${BUILD_DIR}/build.log"
# every bundle's package.sh takes the Grafana plugin zips from here after the first download (sha256-checked)
export PP_PLUGIN_CACHE="${BUILD_DIR}/plugin-cache"
: >"$LOG"
STARTED="$SECONDS"
# every product version the harness builds (the backend, frontend and super-admin images of each)
VARIANT_VERSIONS=("$TEST_VERSION" 1.8.1-broken 1.8.1-silent 1.8.1-next 1.8.1-live 1.8.1-livepart 1.8.1-brokenstop 1.8.1-managed
  1.8.1-badmig 1.8.1-badmigundecl 1.8.1-badmigstop 1.8.1-badmigsingle 1.8.1-badmigbelow)

# Runs a build command with its output in the build log; stops with the log's tail on failure.
b() {
  "$@" >>"$LOG" 2>&1 || fail "build step failed: $*" "$LOG"
}

# Refuses to tag $1 over an image this harness didn't build (a real image of that name on this Docker).
guard_tag() {
  local label
  if docker image inspect "$1" >/dev/null 2>&1; then
    label="$(docker image inspect -f '{{index .Config.Labels "pp-test.harness"}}' "$1")"
    [ "$label" = "1" ] || fail "$1 already exists on this Docker and wasn't built by the harness; run tests/in-dind.sh, or remove it first"
  fi
}

# label_tag <source ref> <target>: <target> is <source> with the harness label (a one-line FROM build), never a
# bare retag, so guard_tag and offline-install know it as the harness's own.
label_tag() {
  local platform
  guard_tag "$2"
  platform="$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$1")"
  printf 'FROM %s\n' "$1" | b docker build --platform "$platform" --label "$HARNESS_LABEL" -t "$2" -
}

# images_current: the finished image build in $BUILD_DIR can be reused. Otherwise it sets STALE to why not.
images_current() {
  local facts="${BUILD_DIR}/facts.env" expires v
  STALE=""
  if [ ! -f "${BUILD_DIR}/done" ] || [ ! -f "$facts" ] || [ ! -f "${BUILD_DIR}/secrets.env" ]; then
    STALE="no finished image build in ${BUILD_DIR}"
  elif [ "$(env_value BACKEND_COMMIT "$facts")" != "$BACKEND_COMMIT" ]; then
    STALE="${BACKEND_REF} is now ${BACKEND_COMMIT:0:12}, the images were built from $(env_value BACKEND_COMMIT "$facts" | cut -c1-12)"
  elif [ "$(env_value LEGACY_COMMIT "$facts")" != "$LEGACY_COMMIT" ]; then
    STALE="${BACKEND_LEGACY_REF} moved since the images were built"
  else
    expires="$(env_value LICENSE_EXPIRES_EPOCH "$facts")"
    if ! [[ "$expires" =~ ^[0-9]+$ ]] || ((expires < $(date +%s) + 86400)); then
      STALE="the test licence expires within a day"
    fi
  fi
  if [ -z "$STALE" ]; then
    for v in "${VARIANT_VERSIONS[@]}" "$LEGACY_BACKEND_TAG"; do
      docker image inspect "${BACKEND_REPO}:${v}" >/dev/null 2>&1 || { STALE="${BACKEND_REPO}:${v} is no longer on this Docker"; break; }
    done
  fi
  [ -z "$STALE" ]
}

backend_source() { # <ref> <dir>
  rm -rf "$2"
  mkdir -p "$2"
  git -C "$BACKEND_DIR" archive --format=tar "$1" | tar -x -C "$2"
}

backend_build() { # <src dir> <tag> <version> <public key>
  guard_tag "$2"
  b docker build --target production --label "pp-test.harness=1" \
    --build-arg "LICENSE_PUBLIC_KEY=$4" --build-arg "VERSION=$3" \
    -t "$2" -f "$1/docker/Dockerfile" "$1"
}

add_migration() { # <src dir> <number> <up sql> <down sql>
  printf '%s\n' "$3" >"$1/database/migrations/$2_pp_test_marker_$2.up.sql"
  printf '%s\n' "$4" >"$1/database/migrations/$2_pp_test_marker_$2.down.sql"
}
add_valid_migration() { # <src dir> <number> [sleep s]: creates a marker table; its down step drops it
  local up="CREATE TABLE pp_test_marker_$2 (id int);"
  # The sleep keeps the migration running long enough for the harness's watcher to see it (one poll can take ~1 s)
  [ -z "${3:-}" ] || up="SELECT pg_sleep($3); ${up}"
  add_migration "$1" "$2" "$up" "DROP TABLE IF EXISTS pp_test_marker_$2;"
}
add_bad_migration() { # <src dir> <number>: invalid SQL, so `migrate up` fails on it
  add_migration "$1" "$2" "SELECT no_such_column FROM pp_test_no_such_table;" "SELECT 1;"
}

# manifest_add <src dir> <SingleTx|MultiStep|StopAppMigrations> <version>: declares migration <version> in the
# copy's manifest (database/migrations/manifest.go) through an extra file of the same package whose init() appends
# it to that list, so the edit doesn't depend on how manifest.go is formatted. A stop migration's roles stay empty
# (every app role). Only a copy under $BUILD_DIR is ever changed, never the checkout in $BACKEND_DIR.
manifest_add() {
  local dir="$1/database/migrations" stmt
  [[ "$1" == "${BUILD_DIR}/"* ]] || fail "manifest_add: $1 is not a copy under ${BUILD_DIR}"
  [ -f "${dir}/manifest.go" ] || fail "manifest_add: ${dir}/manifest.go is missing: the backend has no migration manifest"
  case "$2" in
    SingleTx | MultiStep) stmt="$2 = append($2, $3)" ;;
    StopAppMigrations) stmt="StopAppMigrations = append(StopAppMigrations, StopApp{Version: $3, Note: \"is a stop migration of the test harness\"})" ;;
    *) fail "manifest_add: unknown list $2" ;;
  esac
  printf 'package migrations\n\nfunc init() {\n\t%s\n}\n' "$stmt" >"${dir}/pp_test_manifest_$2_$3.go"
}

# ── 6. test bundles (every run) ──────────────────────────────────────────────
# tree_for <label> <version> <MIGRATE_STOP_ROLES>: a copy of $TREE that is bundle <version>. Which migrations stop
# the app, and which are single-transaction, comes from the image; release.env keeps only the operator override
# MIGRATE_STOP_ROLES.
tree_for() {
  local t="${BUILD_DIR}/tree-$1" v="$2"
  rm -rf "$t"
  cp -a "$TREE" "$t"
  sed -i -E "s/^BUNDLE_VERSION=\"[^\"]*\"$/BUNDLE_VERSION=\"${v}\"/" "$t/install.sh"
  sed -i -E "s/^SCRIPT_BUNDLE_VERSION=\"[^\"]*\"$/SCRIPT_BUNDLE_VERSION=\"${v}\"/" "$t/update.sh"
  sed -i -E -e "s/^BUNDLE_VERSION=.*/BUNDLE_VERSION=${v}/" -e "s/^MIGRATE_STOP_ROLES=.*/MIGRATE_STOP_ROLES=\"$3\"/" "$t/release.env"
  grep -qx "MIGRATE_STOP_ROLES=\"$3\"" "$t/release.env" || fail "release.env has no MIGRATE_STOP_ROLES line to set"
  sed -i -E "s#(/player-pulse-[a-z-]+-on-premise):[0-9][^[:space:]\"]*#\1:${v}#" "$t/docker-compose.on-premise.yml"
  grep -qx "BUNDLE_VERSION=\"${v}\"" "$t/install.sh" || fail "install.sh has no BUNDLE_VERSION line to set"
  grep -qx "SCRIPT_BUNDLE_VERSION=\"${v}\"" "$t/update.sh" || fail "update.sh has no SCRIPT_BUNDLE_VERSION line to set"
  [ "$(grep -c "/player-pulse-[a-z-]*-on-premise:${v}\$" "$t/docker-compose.on-premise.yml")" -ge 3 ] \
    || fail "docker-compose.on-premise.yml: the product images didn't take the tag ${v}"
  printf '%s' "$t"
}

# full_bundle <label> <version> <stop roles>: release/package.sh --offline (every image)
full_bundle() {
  local t
  t="$(tree_for "$1" "$2" "$3")"
  rm -rf "${BUNDLE_DIR:?}/$1"
  b bash "$t/release/package.sh" "$2" --offline --out "${BUNDLE_DIR}/$1"
  say "bundle $1: ${BUNDLE_DIR}/$1/player-pulse-$2-offline.tar"
}

# thin_bundle <label> <version> <stop roles> [roles]: the archive from release/package.sh, and an images.tar with
# only this version's product images (the others are already on this Docker). A fourth argument "roles" appends a
# comment to postgres/roles.sql, so an update to this bundle sees changed roles.
thin_bundle() {
  local t out stage v="$2"
  t="$(tree_for "$1" "$2" "$3")"
  if [ "${4:-}" = roles ]; then
    printf '\n-- pp-test: roles.sql differs from the installed version\n' >>"$t/postgres/roles.sql"
  fi
  out="${BUNDLE_DIR}/$1"
  rm -rf "$out"
  stage="${BUILD_DIR}/stage-$1"
  rm -rf "$stage"
  b bash "$t/release/package.sh" "$v" --out "$stage"
  b docker save -o "$stage/images.tar" "${BACKEND_REPO}:${v}" "${FRONTEND_REPO}:${v}" "${SUPERADMIN_REPO}:${v}"
  (cd "$stage" && sha256sum "player-pulse-${v}.tar.gz" images.tar >SHA256SUMS)
  mkdir -p "$out"
  (cd "$stage" && tar -cf "${out}/player-pulse-${v}-offline.tar" "player-pulse-${v}.tar.gz" images.tar SHA256SUMS)
  rm -rf "$stage"
  say "bundle $1 (thin): ${out}/player-pulse-${v}-offline.tar"
}

# The bundles from the working tree as it is now (uncommitted edits included, tracked files only), so a
# re-run always tests the current install.sh, update.sh and compose file. The labels are what the scenarios pass
# to bundle_path; nextlive is the bundle of 1.8.1-live (live is the full 1.8.0-test bundle).
build_bundles() {
  local t0="$SECONDS"
  step "build: test bundles"
  # A checkout's file modes (0644 / 0755), as on the release runner: the archive carries them, and update.sh
  # copies files from it with their modes (postgres must read postgres/pg_hba.conf).
  umask 022
  TREE="${BUILD_DIR}/tree"
  rm -rf "$TREE" "${BUNDLE_DIR:?}"/*
  mkdir -p "$TREE"
  (cd "$REPO_DIR" && git ls-files -z | tar --null -T - -cf -) | tar -xp -C "$TREE"
  (cd "$TREE" && git init -q && git add -A)

  # 1.8.0-test: the image's own manifest (stop at 49 and 52), so an update from 1.7.0 always stops the app
  full_bundle live "$TEST_VERSION" ""
  thin_bundle stopped-all "$TEST_VERSION" ""
  thin_bundle stopped-connector "$TEST_VERSION" "connector"
  thin_bundle badroles "$TEST_VERSION" "no_such_role"
  thin_bundle broken 1.8.1-broken ""
  thin_bundle silent 1.8.1-silent ""
  thin_bundle next 1.8.1-next ""
  thin_bundle nextlive 1.8.1-live ""
  thin_bundle livepart 1.8.1-livepart ""
  thin_bundle brokenstop 1.8.1-brokenstop ""
  thin_bundle badmig 1.8.1-badmig ""
  thin_bundle badmigundecl 1.8.1-badmigundecl ""
  thin_bundle badmigstop 1.8.1-badmigstop ""
  thin_bundle badmigsingle 1.8.1-badmigsingle ""
  thin_bundle badmigbelow 1.8.1-badmigbelow ""
  thin_bundle managed 1.8.1-managed "" roles
  rm -rf "$TREE" "${BUILD_DIR}"/tree-*
  say "bundles took $((SECONDS - t0)) s; build took $((SECONDS - STARTED)) s"
}

# ── reuse the images, or build them (steps 1-5) ──────────────────────────────
if images_current; then
  MIGRATION_TOP="$(env_value MIGRATION_TOP "${BUILD_DIR}/facts.env")"
  STOP_FROM="$(env_value STOP_FROM "${BUILD_DIR}/facts.env")"
  step "build: reusing the images in ${BUILD_DIR} (backend ${BACKEND_COMMIT:0:12}, licence valid for more than a day)"
  build_bundles
  exit 0
fi
if [ "${PP_TEST_SKIP_BUILD:-0}" = 1 ]; then
  fail "PP_TEST_SKIP_BUILD=1, but the images in ${BUILD_DIR} can't be reused: ${STALE}. Nothing was built. Run again without PP_TEST_SKIP_BUILD to rebuild them."
fi
[ ! -f "${BUILD_DIR}/done" ] || say "rebuilding the images: ${STALE}"
rm -f "${BUILD_DIR}/done"

# ── 1. secrets, backend source, migration facts ─────────────────────────────
step "build: backend source ${BACKEND_REF} from ${BACKEND_DIR}"
SRC="${BUILD_DIR}/src-dev"
backend_source "$BACKEND_REF" "$SRC"
MIGRATION_TOP="$(find "$SRC/database/migrations" -name '*.up.sql' -exec basename {} \; | sed -nE 's/^([0-9]+)_.*/\1/p' | sort -n | tail -n1)"
[ -n "$MIGRATION_TOP" ] || fail "no migrations found in ${BACKEND_REF}:database/migrations"
MIGRATION_TOP=$((10#$MIGRATION_TOP))
# The first stop migration the backend's manifest declares (49 since w1-data): an update from 1.7.0 stops the app
# for it, and a stopped --rollback migrates down to the version below it.
[ -f "$SRC/database/migrations/manifest.go" ] || fail "${BACKEND_REF} has no database/migrations/manifest.go: the harness needs a backend with the migration manifest (w2-subcommands)"
STOP_FROM="$(sed -n '/^var StopAppMigrations/,/^}/p' "$SRC/database/migrations/manifest.go" | grep -oE 'Version: *[0-9]+' \
  | grep -oE '[0-9]+$' | sort -n | head -n1 || true)"
[ -n "$STOP_FROM" ] || fail "no StopAppMigrations entry found in ${BACKEND_REF}:database/migrations/manifest.go"
EXTRA1=$((MIGRATION_TOP + 1))
EXTRA2=$((MIGRATION_TOP + 2))
say "highest migration ${MIGRATION_TOP}; the first stop migration of ${TEST_VERSION} is ${STOP_FROM}"

step "build: throwaway licence keypair and licence"
b docker build --target deps --label "pp-test.harness=1" -t pp-test-backend-deps:latest -f "$SRC/docker/Dockerfile" "$SRC"
go_run() {
  docker run --rm --label "pp-test.harness=1" -v "$SRC:/go/src/app" -w /go/src/app "$@"
}
# keygen prints the private key (bare base64) and the public key as "<kid>:<base64>", the form the backend's
# publicKeys ldflag takes. The 1.6.0 backend takes the bare base64 (its publicKeyB64); the same keypair signs one
# licence both read.
LICENSE_KID="pp-test"
keys="$(go_run pp-test-backend-deps:latest go run ./cmd/license keygen --kid "$LICENSE_KID" 2>>"$LOG")" || fail "license keygen failed" "$LOG"
LICENSE_PRIVATE_KEY="$(awk '/=== PRIVATE KEY/ { getline; print; exit }' <<<"$keys")"
LICENSE_PUBLIC_KEY="$(awk '/=== PUBLIC KEY/ { getline; print; exit }' <<<"$keys")"
unset keys
[ -n "$LICENSE_PRIVATE_KEY" ] && [[ "$LICENSE_PUBLIC_KEY" == "${LICENSE_KID}:"?* ]] || fail "couldn't read the keypair from license keygen"
LEGACY_LICENSE_PUBLIC_KEY="${LICENSE_PUBLIC_KEY#"${LICENSE_KID}:"}"
export LICENSE_PRIVATE_KEY
expires_epoch=$(($(date +%s) + 30 * 86400))
expires="$(date -u -d "@${expires_epoch}" +%F)"
# --usage production: doctor's licence check (PP-LIC-001) answers OK, not a non-production warning
licence_out="$(go_run -e LICENSE_PRIVATE_KEY pp-test-backend-deps:latest go run ./cmd/license issue --kid "$LICENSE_KID" \
  --usage production --slug pp-test --expires "$expires" 2>>"$LOG")" || fail "license issue failed" "$LOG"
unset LICENSE_PRIVATE_KEY
LICENSE_KEY="$(tail -n1 <<<"$licence_out")"
unset licence_out
[[ "$LICENSE_KEY" == *.*.* ]] || fail "license issue printed no JWT"
{
  echo "LICENSE_KEY=${LICENSE_KEY}"
  echo "S3_SECRET_KEY=$(openssl rand -hex 24)"
  echo "EXT_PG_PASSWORD=$(openssl rand -hex 24)"
} >"${BUILD_DIR}/secrets.env"
chmod 600 "${BUILD_DIR}/secrets.env"
unset LICENSE_KEY
{
  echo "MIGRATION_TOP=${MIGRATION_TOP}"
  echo "STOP_FROM=${STOP_FROM}"
  echo "BACKEND_REF=${BACKEND_REF}"
  echo "BACKEND_COMMIT=${BACKEND_COMMIT}"
  echo "LEGACY_COMMIT=${LEGACY_COMMIT}"
  echo "LICENSE_EXPIRES_EPOCH=${expires_epoch}"
} >"${BUILD_DIR}/facts.env"
say "licence issued (expires ${expires}); kept in ${BUILD_DIR}/secrets.env"

# ── 2.–4. backend images ─────────────────────────────────────────────────────
step "build: backend ${TEST_VERSION}"
backend_build "$SRC" "${BACKEND_REPO}:${TEST_VERSION}" "$TEST_VERSION" "$LICENSE_PUBLIC_KEY"

step "build: 1.7-era backend from ${BACKEND_LEGACY_REF}"
LEGACY_SRC="${BUILD_DIR}/src-legacy"
backend_source "$BACKEND_LEGACY_REF" "$LEGACY_SRC"
guard_tag "${BACKEND_REPO}:${LEGACY_BACKEND_TAG}"
backend_build "$LEGACY_SRC" "${BACKEND_REPO}:${LEGACY_BACKEND_TAG}-test" "$LEGACY_BACKEND_TAG" "$LEGACY_LICENSE_PUBLIC_KEY"
b docker tag "${BACKEND_REPO}:${LEGACY_BACKEND_TAG}-test" "${BACKEND_REPO}:${LEGACY_BACKEND_TAG}"

step "build: later test releases (each migration declaration is its own build)"
variants_started="$SECONDS"
variant_source() { # <name>: a copy of the dev source
  rm -rf "${BUILD_DIR}/src-$1"
  cp -a "$SRC" "${BUILD_DIR}/src-$1"
  printf '%s' "${BUILD_DIR}/src-$1"
}
# wrap_image <base image> <tag> <wrapper line>...: <base> with /app/player-pulse replaced by a sh script of the given
# lines, which calls the real binary (/app/player-pulse.real) for everything it doesn't fake
wrap_image() {
  local base="$1" tag="$2" dir="${BUILD_DIR}/wrap-${2##*:}"
  shift 2
  guard_tag "$tag"
  rm -rf "$dir"
  mkdir -p "$dir"
  printf '%s\n' "$@" >"${dir}/player-pulse"
  printf '%s\n' "FROM ${base}" "USER 0" "RUN mv /app/player-pulse /app/player-pulse.real" \
    "COPY player-pulse /app/player-pulse" "RUN chmod 755 /app/player-pulse" "USER 10001:10001" >"${dir}/Dockerfile"
  b docker build --label "$HARNESS_LABEL" -t "$tag" "$dir"
}
# broken_wrap <base image> <tag>: `player-pulse healthcheck` always fails; every other subcommand (migrate,
# doctor, verify, scram-verifier) is the real binary
broken_wrap() {
  # shellcheck disable=SC2016  # the lines are the wrapper's own sh code
  wrap_image "$1" "$2" '#!/bin/sh' \
    'if [ "$1" = healthcheck ]; then echo "pp-test: healthcheck always fails" >&2; exit 1; fi' \
    'exec /app/player-pulse.real "$@"'
}
# 1.8.1-broken: the same migrations as 1.8.0-test (the automatic rollback never migrates down, so an extra one
# would stay applied and turn the next, stopped, case live)
broken_wrap "${BACKEND_REPO}:${TEST_VERSION}" "${BACKEND_REPO}:1.8.1-broken"
# 1.8.1-silent: every container turns healthy, but worker only sleeps (no heartbeat), and its healthcheck passes:
# only player-pulse verify (PP-VER-001) sees it. The marker in worker's /tmp tells the healthcheck which role it is.
# shellcheck disable=SC2016  # the lines are the wrapper's own sh code
wrap_image "${BACKEND_REPO}:${TEST_VERSION}" "${BACKEND_REPO}:1.8.1-silent" '#!/bin/sh' \
  'case "$1" in' \
  '  worker) : > /tmp/pp-test-silent-worker; exec sleep 2147483647 ;;' \
  '  healthcheck) [ ! -e /tmp/pp-test-silent-worker ] || exit 0 ;;' \
  'esac' \
  'exec /app/player-pulse.real "$@"'
# a healthy next release with the same migrations: a live update that succeeds
guard_tag "${BACKEND_REPO}:1.8.1-next"
b docker tag "${BACKEND_REPO}:${TEST_VERSION}" "${BACKEND_REPO}:1.8.1-next"

# 1.8.1-live: one extra valid migration, single-transaction, no stop: a live update that migrates
s="$(variant_source live)"
add_valid_migration "$s" "$EXTRA1"
manifest_add "$s" SingleTx "$EXTRA1"
backend_build "$s" "${BACKEND_REPO}:1.8.1-live" "1.8.1-live" "$LICENSE_PUBLIC_KEY"

# 1.8.1-livepart: extra1 runs in the live part (below the stop migration), extra2 with the app stopped.
# extra1 sleeps 4 s, so the live part always lasts several polls of run_update_watched (migrate-failure asserts it)
s="$(variant_source livepart)"
add_valid_migration "$s" "$EXTRA1" 4
manifest_add "$s" SingleTx "$EXTRA1"
add_valid_migration "$s" "$EXTRA2"
manifest_add "$s" SingleTx "$EXTRA2"
manifest_add "$s" StopAppMigrations "$EXTRA2"
backend_build "$s" "${BACKEND_REPO}:1.8.1-livepart" "1.8.1-livepart" "$LICENSE_PUBLIC_KEY"

# stopped: one extra valid migration, declared single-transaction and stop-the-app
s="$(variant_source brokenstop)"
add_valid_migration "$s" "$EXTRA1"
manifest_add "$s" SingleTx "$EXTRA1"
manifest_add "$s" StopAppMigrations "$EXTRA1"
backend_build "$s" "pp-test-backend-brokenstop-base:latest" "1.8.1-brokenstop" "$LICENSE_PUBLIC_KEY"
broken_wrap "pp-test-backend-brokenstop-base:latest" "${BACKEND_REPO}:1.8.1-brokenstop"
# the same base, healthy: the managed-database update (dead-server) and the stopped --rollback (rollback)
guard_tag "${BACKEND_REPO}:1.8.1-managed"
b docker tag "pp-test-backend-brokenstop-base:latest" "${BACKEND_REPO}:1.8.1-managed"

# bad_variant <tag suffix> <declaration>...: extra1 with invalid SQL, declared in each list named
bad_variant() {
  local name="$1" s decl
  shift
  s="$(variant_source "$name")"
  add_bad_migration "$s" "$EXTRA1"
  for decl in "$@"; do
    manifest_add "$s" "$decl" "$EXTRA1"
  done
  backend_build "$s" "${BACKEND_REPO}:1.8.1-${name}" "1.8.1-${name}" "$LICENSE_PUBLIC_KEY"
}
bad_variant badmig SingleTx                              # live; migrate up marks it clean
bad_variant badmigundecl MultiStep                       # live; stays dirty
bad_variant badmigstop MultiStep StopAppMigrations       # stopped; stays dirty, the app stays stopped
bad_variant badmigsingle SingleTx StopAppMigrations      # stopped; marked clean, the old roles start again

# 1.8.1-badmigbelow: the bad file below the stop migration, so it fails in the live part
s="$(variant_source badmigbelow)"
add_bad_migration "$s" "$EXTRA1"
manifest_add "$s" SingleTx "$EXTRA1"
add_valid_migration "$s" "$EXTRA2"
manifest_add "$s" SingleTx "$EXTRA2"
manifest_add "$s" StopAppMigrations "$EXTRA2"
backend_build "$s" "${BACKEND_REPO}:1.8.1-badmigbelow" "1.8.1-badmigbelow" "$LICENSE_PUBLIC_KEY"
say "the later test releases took $((SECONDS - variants_started)) s"

# ── 5. frontends, third-party and test images ────────────────────────────────
step "build: frontends (public ${FRONTEND_SOURCE_IMAGE##*:} / ${SUPERADMIN_SOURCE_IMAGE##*:}, linux/amd64)"
b docker pull --platform linux/amd64 "$FRONTEND_SOURCE_IMAGE"
b docker pull --platform linux/amd64 "$SUPERADMIN_SOURCE_IMAGE"
for v in "${VARIANT_VERSIONS[@]}"; do
  label_tag "$FRONTEND_SOURCE_IMAGE" "${FRONTEND_REPO}:${v}"
  label_tag "$SUPERADMIN_SOURCE_IMAGE" "${SUPERADMIN_REPO}:${v}"
done

# the names a real install runs: label_tag refuses to replace a real image of that name on this Docker
step "build: third-party images from third-party.lock (upstream, by digest)"
while read -r name ref tag; do
  case "$name" in '' | '#'*) continue ;; esac
  b docker pull "$ref"
  label_tag "$ref" "${IMAGE_PREFIX}/third-party/${name}:${tag}"
  say "${IMAGE_PREFIX}/third-party/${name}:${tag}"
done <"${REPO_DIR}/third-party.lock"
for img in "${LEGACY_UPSTREAM_IMAGES[@]}" "$RUSTFS_IMAGE" "$CURL_IMAGE"; do
  b docker pull "$img"
done

rm -rf "${BUILD_DIR}"/src-*
touch "${BUILD_DIR}/done"

build_bundles
