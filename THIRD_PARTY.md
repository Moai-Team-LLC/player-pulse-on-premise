# Third-party images

The bundle runs these open-source images next to Player Pulse. Each one is the upstream project's official image,
**redistributed unmodified**: copied by digest from Docker Hub into `ghcr.io/moai-team-llc/third-party/<name>:<tag>`,
scanned with Trivy and signed with cosign. The exact source digests are in `third-party.lock` in the bundle's
repository. The offline bundle carries the same images in `images.tar`, except `k6`.

| Name | Version | Licence | Upstream source | Image |
|---|---|---|---|---|
| `postgres` | 18.7 (`18.7-alpine`) | PostgreSQL License | [postgres/postgres @ REL_18_7](https://github.com/postgres/postgres/tree/REL_18_7), image: [docker-library/postgres](https://github.com/docker-library/postgres) | redistributed unmodified |
| `valkey` | 9.2.2 (`9.2.2-alpine`) | BSD-3-Clause | [valkey-io/valkey @ 9.2.2](https://github.com/valkey-io/valkey/tree/9.2.2) | redistributed unmodified |
| `victoria-metrics` | v1.157.0 | Apache-2.0 | [VictoriaMetrics/VictoriaMetrics @ v1.157.0](https://github.com/VictoriaMetrics/VictoriaMetrics/tree/v1.157.0) | redistributed unmodified |
| `victoria-logs` | v1.55.0 | Apache-2.0 | [VictoriaMetrics/VictoriaLogs @ v1.55.0](https://github.com/VictoriaMetrics/VictoriaLogs/tree/v1.55.0) | redistributed unmodified |
| `grafana` | 13.2.7 (Grafana OSS) | AGPLv3 (AGPL-3.0) | [grafana/grafana @ v13.2.7](https://github.com/grafana/grafana/tree/v13.2.7) — the complete source of the version we ship | redistributed unmodified |
| `fluent-bit` | 5.2.1 | Apache-2.0 | [fluent/fluent-bit @ v5.2.1](https://github.com/fluent/fluent-bit/tree/v5.2.1) | redistributed unmodified |
| `node-exporter` | v1.13.1 | Apache-2.0 | [prometheus/node_exporter @ v1.13.1](https://github.com/prometheus/node_exporter/tree/v1.13.1) | redistributed unmodified |
| `postgres-exporter` | v0.21.1 | Apache-2.0 | [prometheus-community/postgres_exporter @ v0.21.1](https://github.com/prometheus-community/postgres_exporter/tree/v0.21.1) | redistributed unmodified |
| `k6` | 2.4.0 | AGPLv3 (AGPL-3.0) | [grafana/k6 @ v2.4.0](https://github.com/grafana/k6/tree/v2.4.0) — the complete source of the version we ship | redistributed unmodified |

`k6` is not part of the running CRM: the capacity check starts it on a staging server as a separate program, in its
own container, and it only runs the scripts in `load/`.

Each image also contains the packages of its upstream base image (for example Alpine, BusyBox or distroless), under
their own licences, as published by the upstream project.

The Grafana plugin listed in `monitoring/plugins.lock` is downloaded by checksum into the release archive, also
unmodified, under its own licence.
