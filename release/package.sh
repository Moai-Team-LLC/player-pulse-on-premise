#!/usr/bin/env bash
# Builds the release files of one bundle version from this working tree:
#   player-pulse-<version>.tar.gz          the bundle (top dir player-pulse-<version>/), with images.lock: one
#                                          "<image ref> <image ID>" line per image of every profile, which install.sh
#                                          and update.sh check the pulled or loaded images against. Every image is
#                                          therefore present locally or pulled (linux/amd64), also without --offline
#   SHA256SUMS                             one line, for the archive
# and with --offline also:
#   player-pulse-<version>-offline.tar     the archive + images.tar (docker save of every image of every profile)
#                                          + SHA256SUMS covering both
#   SHA256SUMS-offline                     one line, for the offline tar
#
# Used by .github/workflows/release.yml and by the bundle test harness (tests/). It never pushes or uploads anything.
#
# Usage: release/package.sh <version> [--offline] [--dry-run] [--out <dir>]
#   --offline   also build the offline bundle (images.tar); images already present locally are used as they are,
#               others are pulled (linux/amd64)
#   --dry-run   print the archive's file list and the image list, build nothing
#   --out       where the files go (default: dist/ in the repository root; a relative path is taken from the
#               current directory)
# Env: PP_PLUGIN_CACHE   a directory of Grafana plugin zips kept between runs (the test harness sets it): a zip
#                        whose sha256 matches the lock is taken from there instead of downloaded
set -euo pipefail

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
  echo "package.sh: $*" >&2
  exit 1
}

warn() {
  echo "package.sh: warning: $*" >&2
}

version=""
offline=0
dry_run=0
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    --offline) offline=1 ;;
    --dry-run) dry_run=1 ;;
    --out)
      [ $# -ge 2 ] || die "--out needs a directory. Nothing was built."
      out="$2"
      shift
      ;;
    --out=*) out="${1#--out=}" ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*) die "unknown option '$1'. Nothing was built. Run: release/package.sh --help" ;;
    *)
      [ -z "$version" ] || die "one version only (got '$version' and '$1'). Nothing was built."
      version="$1"
      ;;
  esac
  shift
done

[ -n "$version" ] || die "missing <version>. Nothing was built. Run: release/package.sh <version> [--offline] [--dry-run] [--out <dir>]"
if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  die "'$version' is not a version (X.Y.Z or X.Y.Z-<suffix>, e.g. 1.8.0 or 1.8.0-rc.1). Nothing was built."
fi

# A relative --out is taken from the caller's directory, not the repository root.
case "$out" in
  '' | /*) ;;
  *) out="$PWD/$out" ;;
esac

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

compose_file="docker-compose.on-premise.yml"
plugins_lock="monitoring/plugins.lock"
top="player-pulse-${version}"
archive="${top}.tar.gz"
offline_tar="${top}-offline.tar"

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$@"
  else
    shasum -a 256 "$@"
  fi
}

# release.env names the version this tree is; a real build of another version would ship mislabelled files.
manifest_version="$(sed -n 's/^BUNDLE_VERSION=//p' release.env | tr -d '"')"
if [ "$manifest_version" != "$version" ]; then
  if [ "$dry_run" -eq 1 ]; then
    warn "release.env says BUNDLE_VERSION=${manifest_version}, not ${version}; a real build would stop here."
  else
    die "release.env says BUNDLE_VERSION=${manifest_version}, not ${version}. Nothing was built. Set BUNDLE_VERSION=${version} in release.env (and the versions in install.sh and update.sh), then run this again."
  fi
fi

# The archive holds the tracked files, minus what only CI and the developers use.
excluded() {
  case "$1" in
    .github/* | tests/* | .idea/* | release/* | proxy/test/* | monitoring/tools/* | docs/check.sh) return 0 ;;
  esac
  return 1
}

command -v git >/dev/null 2>&1 || die "git is needed to list the files. Nothing was built."
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$repo_root is not a git working tree. Nothing was built."
files=()
while IFS= read -r -d '' f; do
  excluded "$f" && continue
  files+=("$f")
done < <(git ls-files -z)
[ "${#files[@]}" -gt 0 ] || die "git ls-files listed nothing. Nothing was built."

# Grafana plugins: "<id> <version> <zip URL> <sha256>" per line, downloaded and unpacked into
# monitoring/grafana/plugins/<id>/ inside the archive.
plugin_lines=()
if [ -f "$plugins_lock" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '' | '#'*) continue ;; esac
    read -r p_id p_version p_url p_sum p_extra <<<"$line"
    if [ -z "$p_sum" ] || [ -n "${p_extra:-}" ] || ! [[ "$p_sum" =~ ^[0-9a-f]{64}$ ]] || ! [[ "$p_id" =~ ^[A-Za-z0-9._-]+$ ]]; then
      die "$plugins_lock: '$line' is not '<id> <version> <zip URL> <sha256>'. Nothing was built."
    fi
    plugin_lines+=("$p_id $p_version $p_url $p_sum")
  done <"$plugins_lock"
elif [ "$dry_run" -eq 1 ]; then
  warn "$plugins_lock is missing; a real build would stop here."
else
  die "$plugins_lock is missing, so the Grafana plugins can't be added. Nothing was built."
fi

# Every image of every profile, under the names the client's compose pulls by default. REGISTRY from the caller's
# shell would rename them (compose prefers the shell over --env-file), so it is dropped here.
images=()
while IFS= read -r img; do
  [ -n "$img" ] && images+=("$img")
done < <(env -u REGISTRY docker compose -f "$compose_file" --env-file .env.example --profile '*' config --images | sort -u)
[ "${#images[@]}" -gt 0 ] || die "docker compose listed no images for $compose_file. Nothing was built."

if [ "$dry_run" -eq 1 ]; then
  echo "Archive ${archive} (top dir ${top}/):"
  for f in "${files[@]}"; do
    echo "  ${f}"
  done
  for p in ${plugin_lines[@]+"${plugin_lines[@]}"}; do
    read -r p_id p_version p_url _ <<<"$p"
    echo "  monitoring/grafana/plugins/${p_id}/  (${p_id} ${p_version}, from ${p_url})"
  done
  echo
  echo "Images (images.lock in the archive, images.tar in the offline bundle ${offline_tar}):"
  for img in "${images[@]}"; do
    echo "  ${img}"
  done
  echo
  echo "Dry run: nothing was built."
  exit 0
fi

command -v curl >/dev/null 2>&1 || die "curl is needed to download the Grafana plugins. Nothing was built."
command -v unzip >/dev/null 2>&1 || die "unzip is needed to unpack the Grafana plugins. Nothing was built."

out="${out:-dist}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
stage="$work/$top"
mkdir -p "$stage"

# Every image must be on this Docker: a local one is used as it is, any other is pulled. Its image ID (the config
# digest: the same after a registry pull, a docker load and a REGISTRY mirror retag, unlike a RepoDigest) goes into
# images.lock, which install.sh and update.sh check the client's images against.
lock_lines=()
for img in "${images[@]}"; do
  local_img=0
  if docker image inspect "$img" >/dev/null 2>&1; then
    local_img=1
    platform="$(docker image inspect -f '{{.Os}}/{{.Architecture}}' "$img")"
    [ "$platform" = "linux/amd64" ] || warn "using local $img built for $platform, not linux/amd64"
    echo "Using local $img"
  else
    echo "Pulling $img"
    docker pull --platform linux/amd64 "$img" >/dev/null || die "pulling $img failed. Nothing was built. Log in to the registry or build the image, then run this again."
  fi
  # A third-party image must be the one third-party.lock pins (by its index digest).
  case "$img" in
    */third-party/*)
      ref="${img##*/third-party/}"
      locked="$(awk -v n="${ref%%:*}" -v t="${ref#*:}" '$1 == n && $3 == t { sub(/.*@/, "", $2); print $2 }' third-party.lock)"
      if [ -z "$locked" ]; then
        die "$img has no line in third-party.lock. Nothing was built. Add the image to third-party.lock (lint checks both agree), then run this again."
      fi
      repo_digests="$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$img")"
      if ! grep -q "@${locked}\$" <<<"$repo_digests"; then
        if [ "$local_img" -eq 1 ]; then
          warn "local $img doesn't carry the digest ${locked} from third-party.lock; using it as it is"
        else
          die "the registry served $img with a digest other than ${locked} (third-party.lock). Nothing was built. Find out why the tag moved before releasing."
        fi
      fi
      ;;
  esac
  image_id="$(docker image inspect -f '{{.Id}}' "$img")"
  [[ "$image_id" =~ ^sha256:[0-9a-f]{64}$ ]] || die "$img has the image ID '${image_id}', not a sha256 digest. Nothing was built."
  lock_lines+=("$img $image_id")
done
printf '%s\n' "${lock_lines[@]}" >"$stage/images.lock"

for f in "${files[@]}"; do
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then
    die "'$f' is tracked by git but missing from the working tree. Nothing was built. Restore it or commit its removal, then run this again."
  fi
  mkdir -p "$stage/$(dirname "$f")"
  cp -pP "$f" "$stage/$f"
done

for p in ${plugin_lines[@]+"${plugin_lines[@]}"}; do
  read -r p_id p_version p_url p_sum <<<"$p"
  zip="$work/plugin-${p_id}.zip"
  cached="${PP_PLUGIN_CACHE:+${PP_PLUGIN_CACHE}/${p_id}-${p_sum}.zip}"
  if [ -n "$cached" ] && [ -f "$cached" ] && [ "$(sha256 "$cached" | cut -d' ' -f1)" = "$p_sum" ]; then
    echo "Using cached Grafana plugin ${p_id} ${p_version}"
    cp "$cached" "$zip"
  else
    echo "Downloading Grafana plugin ${p_id} ${p_version}"
    # --max-time per attempt: a stalled connection fails and is retried instead of hanging the build
    curl -fsSL --connect-timeout 20 --max-time 300 --retry 3 --retry-delay 5 --retry-all-errors -o "$zip" "$p_url" \
      || die "downloading ${p_url} failed. Nothing was built. Check the URL in $plugins_lock and the network, then run this again."
  fi
  got="$(sha256 "$zip" | cut -d' ' -f1)"
  [ "$got" = "$p_sum" ] || die "${p_id}: the download's sha256 is ${got}, $plugins_lock says ${p_sum}. Nothing was built. Don't change the lock to match without checking where the file changed."
  if [ -n "$cached" ] && [ ! -f "$cached" ]; then
    mkdir -p "$PP_PLUGIN_CACHE"
    cp "$zip" "${cached}.tmp" && mv "${cached}.tmp" "$cached"
  fi
  unpacked="$work/plugin-${p_id}"
  mkdir -p "$unpacked"
  unzip -q "$zip" -d "$unpacked"
  # A plugin zip holds one top directory (usually the plugin id); its content becomes plugins/<id>/.
  entries=("$unpacked"/*)
  if [ "${#entries[@]}" -eq 1 ] && [ -d "${entries[0]}" ]; then
    src="${entries[0]}"
  else
    src="$unpacked"
  fi
  [ -f "$src/plugin.json" ] || [ -n "$(find "$src" -name plugin.json -print -quit)" ] || die "${p_id}: the zip holds no plugin.json. Nothing was built."
  mkdir -p "$stage/monitoring/grafana/plugins"
  rm -rf "${stage:?}/monitoring/grafana/plugins/${p_id}"
  mv "$src" "$stage/monitoring/grafana/plugins/${p_id}"
done

# Files in the archive belong to root (0:0): extracting as root must not hand them to the build machine's user.
if tar --version 2>/dev/null | grep -q 'GNU tar'; then
  tar_owner=(--owner=0 --group=0 --numeric-owner)
else
  tar_owner=(--uid 0 --gid 0 --numeric-owner)
fi
# COPYFILE_DISABLE keeps macOS's tar from adding ._ metadata files.
(cd "$work" && COPYFILE_DISABLE=1 tar "${tar_owner[@]}" -czf "$out/$archive" "$top")
(cd "$out" && sha256 "$archive" >SHA256SUMS)
echo "Built $out/$archive"

if [ "$offline" -eq 1 ]; then
  bundle="$work/offline"
  mkdir -p "$bundle"
  cp "$out/$archive" "$bundle/$archive"
  echo "Saving ${#images[@]} images into images.tar"
  docker save -o "$bundle/images.tar" "${images[@]}"
  (cd "$bundle" && sha256 "$archive" images.tar >SHA256SUMS)
  (cd "$bundle" && COPYFILE_DISABLE=1 tar "${tar_owner[@]}" -cf "$out/$offline_tar" "$archive" images.tar SHA256SUMS)
  (cd "$out" && sha256 "$offline_tar" >SHA256SUMS-offline)
  echo "Built $out/$offline_tar"
fi

echo "Release files in $out:"
(cd "$out" && ls -l "$archive" SHA256SUMS)
if [ "$offline" -eq 1 ]; then
  (cd "$out" && ls -l "$offline_tar" SHA256SUMS-offline)
fi
