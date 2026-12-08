#!/usr/bin/env bash
# offline-install: every image of the bundle is removed from this Docker first, then install.sh --offline=<bundle>
# loads them from images.tar. Docker's event log proves no pull was attempted during the install, and .env
# gets RELEASE_CHECK=off. images.lock (from release/package.sh, in the archive) is checked after the load: an image
# it doesn't name, or has no line for, is refused before anything starts (W18).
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

step "player-pulse doctor before the migrations, verify after the start; doctor safe to paste; docs codes"
assert_install_doctor_verify "$INSTALL_LOG"
assert_doctor_after_install "$DIR"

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

step "images.lock is checked after the load: a swapped image and a missing line are refused, nothing starts (W18)"
frontend_ref="${FRONTEND_REPO}:${TEST_VERSION}"
extract_bundle "$bundle" "$DIR"
[ -f "${DIR}/images.lock" ] || fail "the archive has no images.lock"
for img in "${images[@]}"; do
  [ "$(awk -v r="$img" '$1 == r { n++ } END { print n + 0 }' "${DIR}/images.lock")" = 1 ] || fail "images.lock has no single line for ${img}"
done
say "ok  images.lock has one line for each of the ${#images[@]} images"
# the lock names another image ID for the frontend, as if the registry served a different image under the tag
awk -v r="$frontend_ref" -v id="$(printf 'sha256:%064d' 0)" '$1 == r { $2 = id } { print }' "${DIR}/images.lock" >"${DIR}/images.lock.new"
mv "${DIR}/images.lock.new" "${DIR}/images.lock"
install_flags no
swap_log="${PP_TEST_WORK}/${P}.swap.log"
if run_logged "$swap_log" "${DIR}/install.sh" "${INSTALL_FLAGS[@]}" --database=bundled --offline="$bundle"; then
  fail "install.sh accepted an image that images.lock doesn't name" "$swap_log"
fi
check "the message names the image" grep -q "Image ${frontend_ref}: its ID" "$swap_log"
check "the message names images.lock" grep -q 'images.lock' "$swap_log"
check_eq "containers created by the refused install" "$(docker ps -aq --filter "label=com.docker.compose.project=${P}" | wc -l | tr -d ' ')" "0"
# a lock without a line for an image is refused too
extract_bundle "$bundle" "$DIR"
grep -v "^${frontend_ref} " "${DIR}/images.lock" >"${DIR}/images.lock.new"
mv "${DIR}/images.lock.new" "${DIR}/images.lock"
install_flags no
if run_logged "$swap_log" "${DIR}/install.sh" "${INSTALL_FLAGS[@]}" --database=bundled --offline="$bundle"; then
  fail "install.sh accepted an image that images.lock has no line for" "$swap_log"
fi
check "the message names the image with no line" grep -q "Image ${frontend_ref}: images.lock has no line" "$swap_log"
check_eq "containers created by the refused install" "$(docker ps -aq --filter "label=com.docker.compose.project=${P}" | wc -l | tr -d ' ')" "0"

scenario_end
