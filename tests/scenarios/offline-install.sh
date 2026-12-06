#!/usr/bin/env bash
# offline-install: every image of the bundle is removed from this Docker first, then install.sh --offline=<bundle>
# loads them from images.tar. Docker's event log proves no pull was attempted during the install, and .env
# gets RELEASE_CHECK=off.
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
scenario_begin offline-install

new_project offline
start_s3
bundle="$(bundle_path live)"

step "remove the bundle's images from this Docker"
extract_bundle "$bundle" "$DIR"
mapfile -t images < <(cd "$DIR" && env -u REGISTRY docker compose -f docker-compose.on-premise.yml --env-file .env.example --profile '*' config --images | sort -u)
[ "${#images[@]}" -gt 0 ] || fail "the bundle's compose lists no images"
# only images the harness made (label pp-test.harness=1): a real image of the same name is never removed
for img in "${images[@]}"; do
  docker image inspect "$img" >/dev/null 2>&1 || continue
  [ "$(docker image inspect -f '{{index .Config.Labels "pp-test.harness"}}' "$img")" = 1 ] \
    || fail "${img} on this Docker wasn't made by the harness; offline-install removes only the harness's own images (run tests/in-dind.sh, or remove that image first)"
done
for img in "${images[@]}"; do
  docker image rm "$img" >/dev/null 2>&1 || true
  if docker image inspect "$img" >/dev/null 2>&1; then
    fail "${img} is still present (a container still uses it?)"
  fi
done
say "removed ${#images[@]} images"
rm -rf "$DIR"
mkdir -p "$DIR"

step "install.sh --offline"
since="$(date +%s)"
fresh_install live no
until_ts="$(date +%s)"

step "no pull, images loaded, RELEASE_CHECK=off"
pulls="$(docker events --since "$since" --until "$((until_ts + 1))" --filter type=image --filter event=pull --format '{{.Actor.ID}}' || true)"
check_eq "image pulls during the install (docker events)" "$pulls" ""
if grep -q 'Pulling' "$INSTALL_LOG"; then
  fail "install.sh printed a pull" "$INSTALL_LOG"
fi
say "ok  install.sh printed no pull"
for img in "${images[@]}"; do
  docker image inspect "$img" >/dev/null 2>&1 || fail "${img} wasn't loaded from the bundle"
done
say "ok  every image of the bundle is loaded"
check_eq "RELEASE_CHECK in .env" "$(env_value RELEASE_CHECK "${DIR}/.env")" "off"
check "all containers healthy" wait_healthy "$P" 300
assert_no_restarts "$P"
check "no extracted bundle left in the install directory" bash -c "! ls -d '${DIR}'/.offline.* >/dev/null 2>&1"

step "offline install with a REGISTRY mirror: the loaded images get the mirror's names (W15)"
pp_compose "$DIR" down -v >/dev/null 2>&1 || fail "docker compose down of the first install failed"
rm -rf "$DIR"
mkdir -p "$DIR"
mirror="pp-test.local/pp"
since="$(date +%s)"
fresh_install live no --registry="$mirror"
until_ts="$(date +%s)"
pulls="$(docker events --since "$since" --until "$((until_ts + 1))" --filter type=image --filter event=pull --format '{{.Actor.ID}}' || true)"
check_eq "image pulls during the install with a mirror (docker events)" "$pulls" ""
check_eq "REGISTRY in .env" "$(env_value REGISTRY "${DIR}/.env")" "$mirror"
check "all containers healthy" wait_healthy "$P" 300
check_eq "api runs the mirror's image name" "$(docker inspect -f '{{.Config.Image}}' "$(container_of "$P" api)")" "${mirror}/player-pulse-backend-on-premise:${TEST_VERSION}"
for img in "${images[@]}"; do
  docker image inspect "${mirror}/${img#"${IMAGE_PREFIX}"/}" >/dev/null 2>&1 || fail "${img} has no tag under ${mirror}"
done
say "ok  every loaded image has a tag under ${mirror}"
pp_compose "$DIR" down -v >/dev/null 2>&1 || true
for img in "${images[@]}"; do
  docker image rm "${mirror}/${img#"${IMAGE_PREFIX}"/}" >/dev/null 2>&1 || true
done

scenario_end
