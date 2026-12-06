#!/usr/bin/env bash
# Runs tests/run.sh inside a throwaway privileged docker:dind container, for a developer machine (macOS or any
# non-Linux host). Its Docker daemon is the container's own: the host's containers, images and the dev stack
# are never touched, and removing the container removes everything the run made.
# Usage: tests/in-dind.sh <scenario>... | all        (the same arguments as tests/run.sh)
# Env:
#   BACKEND_DIR          the player-pulse checkout (default ../player-pulse), mounted read-only
#   BACKEND_REF, BACKEND_LEGACY_REF   passed to the build (tests/build-images.sh)
#   PP_TEST_DIND_VOLUME  a named volume for the inner Docker's data and the build, kept between runs so a
#                        re-run reuses the images while they are current (the bundles are always rebuilt);
#                        default: a throwaway volume removed with the container
#   PP_TEST_SKIP_BUILD   1 = never rebuild the images (see tests/run.sh)
# Bash 3.2 compatible (macOS /bin/bash).
set -euo pipefail

DIND_IMAGE="docker:29.8.2-dind"
TOOLS="bash git curl jq openssl tar coreutils findutils grep sed gawk unzip iproute2"

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${HARNESS_DIR}/.." && pwd)"
BACKEND_DIR="${BACKEND_DIR:-${REPO_DIR}/../player-pulse}"
[ -d "$BACKEND_DIR" ] || { echo "BACKEND_DIR=${BACKEND_DIR} doesn't exist: set it to a player-pulse checkout" >&2; exit 1; }
BACKEND_DIR="$(cd "$BACKEND_DIR" && pwd)"
[ $# -gt 0 ] || { echo "Usage: tests/in-dind.sh <scenario>... | all" >&2; exit 1; }

# Both repositories are mounted at their own paths, read-only; a git worktree also needs its common .git dir.
mounts=()
add_repo_mounts() {
  local dir="$1" common
  mounts+=(-v "${dir}:${dir}:ro")
  common="$(cd "$dir" && git rev-parse --path-format=absolute --git-common-dir)"
  case "$common" in
    "$dir"/*) ;;
    *) mounts+=(-v "${common}:${common}:ro") ;;
  esac
}
add_repo_mounts "$REPO_DIR"
add_repo_mounts "$BACKEND_DIR"

name="pp-test-dind-$$"
data_mount=()
work=/pp-test-work
if [ -n "${PP_TEST_DIND_VOLUME:-}" ]; then
  data_mount=(-v "${PP_TEST_DIND_VOLUME}:/var/lib/docker")
  work=/var/lib/docker/pp-test-work
fi

# shellcheck disable=SC2329  # called by the trap
cleanup() {
  docker rm -f -v "$name" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

echo "Starting ${DIND_IMAGE} (${name})..."
# The inner daemon listens on its unix socket only (the harness talks to it through `docker exec`). Without
# an explicit command, the image's entrypoint would also open tcp://0.0.0.0:2375 without TLS: root on this
# Docker's VM for any container on the default bridge.
docker run -d --privileged --name "$name" --label pp-test.dind=1 -e DOCKER_TLS_CERTDIR= \
  ${data_mount[@]+"${data_mount[@]}"} "${mounts[@]}" "$DIND_IMAGE" dockerd --host=unix:///var/run/docker.sock >/dev/null

ready=false
for _ in $(seq 1 60); do
  if docker exec "$name" docker info >/dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 1
done
[ "$ready" = true ] || { echo "The inner Docker daemon didn't start:" >&2; docker logs --tail 30 "$name" >&2; exit 1; }
if docker exec "$name" netstat -ltn | grep -qE ':(2375|2376)[[:space:]]'; then
  echo "The inner Docker daemon listens on TCP; stopping (nothing ran)." >&2
  exit 1
fi

echo "Installing the test tools in the container..."
# shellcheck disable=SC2086
docker exec "$name" apk add --no-cache $TOOLS >/dev/null
docker exec "$name" git config --global --add safe.directory '*'

env_args=(-e "BACKEND_DIR=${BACKEND_DIR}")
[ -z "${BACKEND_REF:-}" ] || env_args+=(-e "BACKEND_REF=${BACKEND_REF}")
[ -z "${BACKEND_LEGACY_REF:-}" ] || env_args+=(-e "BACKEND_LEGACY_REF=${BACKEND_LEGACY_REF}")
[ -z "${PP_TEST_SKIP_BUILD:-}" ] || env_args+=(-e "PP_TEST_SKIP_BUILD=${PP_TEST_SKIP_BUILD}")
if [ -n "${PP_TEST_DIND_VOLUME:-}" ]; then
  env_args+=(-e "PP_TEST_WORK=${work}")
fi
tty_args=()
[ -t 1 ] && tty_args=(-t)

set +e
docker exec ${tty_args[@]+"${tty_args[@]}"} "${env_args[@]}" -w "$REPO_DIR" "$name" bash tests/run.sh "$@"
rc=$?
set -e
exit "$rc"
