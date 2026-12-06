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
#   4. the failure-injection backends: 1.8.1-broken / -brokenstop (healthcheck always fails, one extra valid
#      migration), 1.8.1-badmig / -badmigstop (an extra migration with invalid SQL), 1.8.1-badmigbelow (an
#      invalid migration below a valid one), and the healthy 1.8.1-managed (the extra valid migration of
#      -brokenstop, working healthcheck) for the managed-database update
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
: >"$LOG"
STARTED="$SECONDS"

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
    for v in "$TEST_VERSION" 1.8.1-broken 1.8.1-next 1.8.1-brokenstop 1.8.1-badmig 1.8.1-badmigstop 1.8.1-badmigsingle 1.8.1-badmigundecl 1.8.1-badmigbelow 1.8.1-managed "$LEGACY_BACKEND_TAG"; do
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

# ── 6. test bundles (every run) ──────────────────────────────────────────────
# tree_for <label> <version> <MIGRATE_STOP_APP> <MIGRATE_STOP_ROLES> [<MIGRATE_SINGLE_TX>]: a copy of $TREE that is bundle
# <version> (without the 5th argument, MIGRATE_SINGLE_TX stays as the repo declares it)
tree_for() {
  local t="${BUILD_DIR}/tree-$1" v="$2"
  rm -rf "$t"
  cp -a "$TREE" "$t"
  sed -i -E "s/^BUNDLE_VERSION=\"[^\"]*\"$/BUNDLE_VERSION=\"${v}\"/" "$t/install.sh"
  sed -i -E "s/^SCRIPT_BUNDLE_VERSION=\"[^\"]*\"$/SCRIPT_BUNDLE_VERSION=\"${v}\"/" "$t/update.sh"
  sed -i -E -e "s/^BUNDLE_VERSION=.*/BUNDLE_VERSION=${v}/" -e "s/^MIGRATE_STOP_APP=.*/MIGRATE_STOP_APP=\"$3\"/" \
    -e "s/^MIGRATE_STOP_ROLES=.*/MIGRATE_STOP_ROLES=\"$4\"/" "$t/release.env"
  [ $# -lt 5 ] || sed -i -E "s/^MIGRATE_SINGLE_TX=.*/MIGRATE_SINGLE_TX=\"$5\"/" "$t/release.env"
  sed -i -E "s#(/player-pulse-[a-z-]+-on-premise):[0-9][^[:space:]\"]*#\1:${v}#" "$t/docker-compose.on-premise.yml"
  grep -qx "BUNDLE_VERSION=\"${v}\"" "$t/install.sh" || fail "install.sh has no BUNDLE_VERSION line to set"
  grep -qx "SCRIPT_BUNDLE_VERSION=\"${v}\"" "$t/update.sh" || fail "update.sh has no SCRIPT_BUNDLE_VERSION line to set"
  [ "$(grep -c "/player-pulse-[a-z-]*-on-premise:${v}\$" "$t/docker-compose.on-premise.yml")" -ge 3 ] \
    || fail "docker-compose.on-premise.yml: the product images didn't take the tag ${v}"
  printf '%s' "$t"
}

# full_bundle <label> <version> <stop app> <stop roles>: release/package.sh --offline (every image)
full_bundle() {
  local t
  t="$(tree_for "$1" "$2" "$3" "$4")"
  rm -rf "${BUNDLE_DIR:?}/$1"
  b bash "$t/release/package.sh" "$2" --offline --out "${BUNDLE_DIR}/$1"
  say "bundle $1: ${BUNDLE_DIR}/$1/player-pulse-$2-offline.tar"
}

# thin_bundle <label> <version> <stop app> <stop roles> [<single tx> [roles]]: the archive from release/package.sh,
# and an images.tar with only this version's product images (the others are already on this Docker). A sixth
# argument "roles" appends a comment to postgres/roles.sql, so an update to this bundle sees changed roles.
thin_bundle() {
  local t out stage v="$2"
  t="$(tree_for "${@:1:5}")"
  if [ "${6:-}" = roles ]; then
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
# re-run always tests the current install.sh, update.sh and compose file. Needs MIGRATION_TOP and STOP_FROM.
build_bundles() {
  local extra1=$((MIGRATION_TOP + 1)) extra2=$((MIGRATION_TOP + 2))
  step "build: test bundles"
  # A checkout's file modes (0644 / 0755), as on the release runner: the archive carries them, and update.sh
  # copies files from it with their modes (postgres must read postgres/pg_hba.conf).
  umask 022
  TREE="${BUILD_DIR}/tree"
  rm -rf "$TREE" "${BUNDLE_DIR:?}"/*
  mkdir -p "$TREE"
  (cd "$REPO_DIR" && git ls-files -z | tar --null -T - -cf -) | tar -xp -C "$TREE"
  (cd "$TREE" && git init -q && git add -A)

  full_bundle live "$TEST_VERSION" "" ""
  thin_bundle stopped-all "$TEST_VERSION" "$STOP_FROM" ""
  thin_bundle stopped-connector "$TEST_VERSION" "$STOP_FROM" "connector"
  thin_bundle badroles "$TEST_VERSION" "$STOP_FROM" "no_such_role"
  thin_bundle broken 1.8.1-broken "" ""
  thin_bundle next 1.8.1-next "" ""
  thin_bundle brokenstop 1.8.1-brokenstop "$extra1" ""
  # the bad file is numbered extra1; MIGRATE_SINGLE_TX (5th argument) says whether the release declares it
  # single-transaction, which is what lets update.sh mark the database clean after it fails
  thin_bundle badmig 1.8.1-badmig "" "" "$extra1"
  thin_bundle badmigstop 1.8.1-badmigstop "$extra1" "" ""
  thin_bundle badmigsingle 1.8.1-badmigsingle "$extra1" "" "$extra1"
  thin_bundle badmigundecl 1.8.1-badmigundecl "" "" ""
  thin_bundle badmigbelow 1.8.1-badmigbelow "$extra2" "" "$extra1"
  thin_bundle managed 1.8.1-managed "$extra1" "" "" roles
  rm -rf "$TREE" "${BUILD_DIR}"/tree-*
  say "build took $((SECONDS - STARTED)) s"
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
# Once w1-data's 49 is on the backend ref, the shipped stop migration is used, so its real down step runs.
if find "$SRC/database/migrations" -name '49_*.up.sql' | grep -q .; then
  STOP_FROM=49
else
  STOP_FROM="$MIGRATION_TOP"
fi
EXTRA1=$((MIGRATION_TOP + 1))
EXTRA2=$((MIGRATION_TOP + 2))
say "highest migration ${MIGRATION_TOP}; stopped variants stop for ${STOP_FROM}"

step "build: throwaway licence keypair and licence"
b docker build --target deps --label "pp-test.harness=1" -t pp-test-backend-deps:latest -f "$SRC/docker/Dockerfile" "$SRC"
go_run() {
  docker run --rm --label "pp-test.harness=1" -v "$SRC:/go/src/app" -w /go/src/app "$@"
}
keys="$(go_run pp-test-backend-deps:latest go run ./cmd/license keygen 2>>"$LOG")" || fail "license keygen failed" "$LOG"
LICENSE_PRIVATE_KEY="$(awk '/PRIVATE KEY/ { getline; print; exit }' <<<"$keys")"
LICENSE_PUBLIC_KEY="$(awk '/=== PUBLIC KEY/ { getline; print; exit }' <<<"$keys")"
unset keys
[ -n "$LICENSE_PRIVATE_KEY" ] && [ -n "$LICENSE_PUBLIC_KEY" ] || fail "couldn't read the keypair from license keygen"
export LICENSE_PRIVATE_KEY
expires_epoch=$(($(date +%s) + 30 * 86400))
expires="$(date -u -d "@${expires_epoch}" +%F)"
licence_out="$(go_run -e LICENSE_PRIVATE_KEY pp-test-backend-deps:latest go run ./cmd/license issue --slug pp-test --expires "$expires" 2>>"$LOG")" \
  || fail "license issue failed" "$LOG"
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
backend_build "$LEGACY_SRC" "${BACKEND_REPO}:${LEGACY_BACKEND_TAG}-test" "$LEGACY_BACKEND_TAG" "$LICENSE_PUBLIC_KEY"
b docker tag "${BACKEND_REPO}:${LEGACY_BACKEND_TAG}-test" "${BACKEND_REPO}:${LEGACY_BACKEND_TAG}"

step "build: failure-injection backends"
variant_source() { # <name>: a copy of the dev source
  rm -rf "${BUILD_DIR}/src-$1"
  cp -a "$SRC" "${BUILD_DIR}/src-$1"
  printf '%s' "${BUILD_DIR}/src-$1"
}
# broken_wrap <base image> <tag>: `player-pulse healthcheck` always fails; every other subcommand (migrate,
# scram-verifier) is the real binary
broken_wrap() {
  guard_tag "$2"
  mkdir -p "${BUILD_DIR}/broken-wrap"
  cat >"${BUILD_DIR}/broken-wrap/Dockerfile" <<EOF
FROM $1
USER 0
RUN mv /app/player-pulse /app/player-pulse.real \\
 && printf '#!/bin/sh\\n[ "\$1" = healthcheck ] && { echo "pp-test: healthcheck always fails" >&2; exit 1; }\\nexec /app/player-pulse.real "\$@"\\n' > /app/player-pulse \\
 && chmod 755 /app/player-pulse
USER 10001:10001
EOF
  b docker build --label "pp-test.harness=1" -t "$2" "${BUILD_DIR}/broken-wrap"
}
# live: the same migrations as 1.8.0-test (the automatic rollback never migrates down, so an extra one would
# stay applied and turn the next, stopped, case live)
broken_wrap "${BACKEND_REPO}:${TEST_VERSION}" "${BACKEND_REPO}:1.8.1-broken"
# a healthy next release with the same migrations: a live update that succeeds (managed-database update)
guard_tag "${BACKEND_REPO}:1.8.1-next"
b docker tag "${BACKEND_REPO}:${TEST_VERSION}" "${BACKEND_REPO}:1.8.1-next"
# stopped: one extra valid migration, the one its release declares
s="$(variant_source brokenstop)"
add_migration "$s" "$EXTRA1" "CREATE TABLE pp_test_marker_${EXTRA1} (id int);" "DROP TABLE IF EXISTS pp_test_marker_${EXTRA1};"
backend_build "$s" "pp-test-backend-brokenstop-base:latest" "1.8.1-brokenstop" "$LICENSE_PUBLIC_KEY"
broken_wrap "pp-test-backend-brokenstop-base:latest" "${BACKEND_REPO}:1.8.1-brokenstop"
# the same base, healthy: the managed-database update (dead-server) declares its one extra migration as the stop one
guard_tag "${BACKEND_REPO}:1.8.1-managed"
b docker tag "pp-test-backend-brokenstop-base:latest" "${BACKEND_REPO}:1.8.1-managed"

s="$(variant_source badmig)"
add_migration "$s" "$EXTRA1" "SELECT no_such_column FROM pp_test_no_such_table;" "SELECT 1;"
backend_build "$s" "${BACKEND_REPO}:1.8.1-badmig" "1.8.1-badmig" "$LICENSE_PUBLIC_KEY"
guard_tag "${BACKEND_REPO}:1.8.1-badmigstop"
b docker tag "${BACKEND_REPO}:1.8.1-badmig" "${BACKEND_REPO}:1.8.1-badmigstop"
guard_tag "${BACKEND_REPO}:1.8.1-badmigsingle"
b docker tag "${BACKEND_REPO}:1.8.1-badmig" "${BACKEND_REPO}:1.8.1-badmigsingle"
guard_tag "${BACKEND_REPO}:1.8.1-badmigundecl"
b docker tag "${BACKEND_REPO}:1.8.1-badmig" "${BACKEND_REPO}:1.8.1-badmigundecl"

s="$(variant_source badmigbelow)"
add_migration "$s" "$EXTRA1" "SELECT no_such_column FROM pp_test_no_such_table;" "SELECT 1;"
add_migration "$s" "$EXTRA2" "CREATE TABLE pp_test_marker_${EXTRA2} (id int);" "DROP TABLE IF EXISTS pp_test_marker_${EXTRA2};"
backend_build "$s" "${BACKEND_REPO}:1.8.1-badmigbelow" "1.8.1-badmigbelow" "$LICENSE_PUBLIC_KEY"

# ── 5. frontends, third-party and test images ────────────────────────────────
VARIANT_VERSIONS=("$TEST_VERSION" 1.8.1-broken 1.8.1-next 1.8.1-brokenstop 1.8.1-badmig 1.8.1-badmigstop 1.8.1-badmigsingle 1.8.1-badmigundecl 1.8.1-badmigbelow 1.8.1-managed)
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
