# Distribution

[Русская версия](distribution.ru.md)

Where the release files and images come from, how to pull them through your
own registry, how to install and update without internet, and how to check
that a release is ours.

## Release files

Every version is a GitHub release on
[Moai-Team-LLC/player-pulse-on-premise](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases),
tagged `v<version>`. Install and update from these files, never from a
branch of the repository.

| File                                                       | What it is                                                              |
| ---------------------------------------------------------- | ----------------------------------------------------------------------- |
| `player-pulse-<version>.tar.gz`                            | the bundle: scripts, compose file, configs and docs                     |
| `SHA256SUMS`                                               | the archive's checksum                                                  |
| `player-pulse-<version>-offline.tar`                       | the offline bundle: the archive, every image (`images.tar`) and their `SHA256SUMS` |
| `SHA256SUMS-offline`                                       | the offline bundle's checksum                                           |
| `<file>.sigstore.json`                                     | the cosign signature of each file above                                 |
| `sbom-<image>-<version>.spdx.json`                         | the SPDX software bill of materials of each of our images               |

`update.sh` checks the checksums of what it downloads before it uses
anything.

**Follow releases:** on GitHub, choose **Watch → Custom → Releases** on the
repository, and GitHub emails you about every new version.

## Images and registry mirrors

Our images are public on `ghcr.io/moai-team-llc`; no credentials are needed:

- `player-pulse-backend-on-premise` (every app service and `migrate`)
- `player-pulse-frontend-on-premise` (the CRM)
- `player-pulse-super-admin-on-premise` (the super admin panel)
- `third-party/<name>`: the open-source images the bundle runs (below)

The tag of each image is the bundle version, and a version always means the
same images.

**Your own registry mirror.** To pull through Harbor, Artifactory, Nexus, an
ECR pull-through cache or a similar mirror, mirror `ghcr.io/moai-team-llc/*`
there with the same repository names and tags, and set `REGISTRY` in `.env`
to its address, for example:

```
REGISTRY=registry.yourcompany.com/player-pulse
```

At install, pass `--registry=registry.yourcompany.com/player-pulse`. Empty or
unset means `ghcr.io/moai-team-llc`. `update.sh` pulls the next version's
images from the same place, so mirror a new version before updating.

With an **offline bundle** and a `REGISTRY` mirror, `images.tar` still holds
the images under their `ghcr.io/moai-team-llc/...` names. After loading it,
`install.sh --offline` and `update.sh --offline` tag every image once more
with the mirror's name (`docker tag`), so compose finds them and pulls
nothing. The mirror itself isn't contacted.

**Checking the images.** A tag can be moved after a release, so the archive
carries `images.lock`: one line per image, `<image> <image ID>`, written at
release time from the images the release was built with. After the pull or
the offline load, and before anything starts, `install.sh` and `update.sh`
compare every image with it. If an image is another one, or has no line, they
stop and name it; `update.sh` has not touched the running version by then.
The image ID is the same after a registry pull, an offline load and a mirror
copy, so a mirror passes as long as it holds the same images. `images.lock`
is covered by the archive's checksum and signature like every file in it.

### Third-party images

The bundle runs these open-source images: Postgres, Valkey, VictoriaMetrics,
VictoriaLogs, Grafana OSS, Fluent Bit, node_exporter and postgres_exporter.
Each is the upstream project's official image, redistributed unmodified:
copied by digest into `ghcr.io/moai-team-llc/third-party/<name>:<tag>`,
scanned with Trivy and signed with cosign. Their versions, licences and
source links are in `THIRD_PARTY.md` in the bundle; the exact digests are in
`third-party.lock`.

k6 is mirrored the same way and listed in both files, but it is not one of
these: only `capacity-check.sh` uses it, and it is not in the offline bundle.

## Offline installs and updates

"Offline" means the server can't reach GitHub, ghcr.io or Docker Hub. Your
own providers (database, S3, mail, telephony, SMS, WhatsApp, the game
platform) must still be reachable: the CRM talks to them.

Each release has one offline bundle, `player-pulse-<version>-offline.tar`: the
release archive, a `docker save` of every image of every profile
(`images.tar`), and a `SHA256SUMS` for both. Download it and
`SHA256SUMS-offline` on a machine with internet, check it, and copy both to
the server:

```bash
sha256sum -c SHA256SUMS-offline
```

- **Install:** `./install.sh --offline=<file>` ("Offline install" in section 4
  of the [setup guide](setup-guide.md#offline-install)). It also writes
  `RELEASE_CHECK_URL=` (empty) into `.env`.
- **Update:** `./update.sh <version> --offline <file>` ("Offline updates" in
  section 10 of the [setup guide](setup-guide.md#offline-updates)).

Both check every checksum in the bundle, and that it's the bundle of the
version asked for, before they change anything. They load the images
instead of pulling them.

`./update.sh --check` asks GitHub for the latest release, so it needs
internet: offline, watch the releases from another machine.

**The release check in the CRM.** `RELEASE_CHECK_URL` in `.env` is where the
CRM looks for new releases (`https://docs.playerpulse.tech/releases.json` by
default). `worker` sends one plain GET there a day; the request carries
nothing about your install. Empty (`RELEASE_CHECK_URL=`) turns the check
off: an offline install writes it so, and an update with `--offline` adds it
empty (so does an update of an install that had `RELEASE_CHECK=off`). To change it, edit `.env` and run
`docker compose -f docker-compose.on-premise.yml up -d worker`.

## Verifying a release

The checksums prove a file isn't damaged. A **signature** proves it was
published by our publishing workflow, from the images and files that passed
our tests. We sign with [cosign](https://docs.sigstore.dev/) keyless:
there's no key to download; the signature names the GitHub workflow that made
it. Install cosign on any machine (it doesn't need to be the server).

The release files and our three images carry one identity, our publishing
workflow:
`https://github.com/Moai-Team-LLC/player-pulse-installer/.github/workflows/publish.yml@refs/heads/dev`.
Releases up to 1.7.0 were signed by the workflows of that time and keep
their old identity; ask us for their verify commands.

### Release files

For each file, with its `.sigstore.json` next to it, for example the archive:

```bash
cosign verify-blob --bundle player-pulse-1.8.0.tar.gz.sigstore.json \
  --certificate-identity 'https://github.com/Moai-Team-LLC/player-pulse-installer/.github/workflows/publish.yml@refs/heads/dev' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  player-pulse-1.8.0.tar.gz
```

It prints `Verified OK`. The same command checks `SHA256SUMS`,
`player-pulse-<version>-offline.tar` and `SHA256SUMS-offline`, each with its
own `.sigstore.json`.

### Our images

The backend image:

```bash
cosign verify ghcr.io/moai-team-llc/player-pulse-backend-on-premise:<version> \
  --certificate-identity 'https://github.com/Moai-Team-LLC/player-pulse-installer/.github/workflows/publish.yml@refs/heads/dev' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

The same command checks `player-pulse-frontend-on-premise` and
`player-pulse-super-admin-on-premise`.

### Mirrored third-party images

```bash
cosign verify ghcr.io/moai-team-llc/third-party/valkey:9.2.2-alpine \
  --certificate-identity 'https://github.com/Moai-Team-LLC/player-pulse-installer/.github/workflows/mirror-images.yml@refs/heads/dev' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Replace the image with any `third-party/<name>:<tag>` from the compose file.

### Software bill of materials

Each release carries an SPDX file per image of ours,
`sbom-<image>-<version>.spdx.json`: every package inside the image, for your
own vulnerability or licence scanning.

## For maintainers: the update window

`release.env` says which installs update straight to a version
(`UPGRADE_FROM_MIN`), and may name the services to stop for a stop migration
(`MIGRATE_STOP_ROLES`, an override; empty means the image's own list). Which
migrations need the app stopped, and which may run in one transaction, is no
longer in `release.env`: the backend image declares them in its migration
manifest, and `update.sh` reads them with `player-pulse migrate status`.

An install on `UPGRADE_FROM_MIN` runs every migration of the releases in
between in one update, so the backend's manifest keeps every stop migration
for as long as an update can cross it, until `UPGRADE_FROM_MIN` is raised
past it. That rule lives with the backend's manifest; the bundle's `lint.yml`
no longer compares manifests between releases.
