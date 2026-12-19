# Sample data for staging

[Русская версия](sample-data.ru.md)

A staging install needs data to be useful: lists to scroll, reports to
check, an update to rehearse on a database of a real size. Copying
production there copies players' personal data. Instead, `player-pulse
sample-data` generates made-up players, transactions and conversations. The
commands run in the install directory (the folder with `.env`).

## What it makes

- A tenant called **Sample Casino**, with one project and a demo team. It
  doesn't count toward the tenants your licence allows.
- Made-up players and leads with their transactions, bonuses and
  conversations over the months of history you pick. No real person's data.

It runs only on an install with a **non-production licence** (the CRM shows
"Non-production licence" at the top). Removing the sample tenant works with
any licence.

## Sizes

| Size | Players   | Months of history |
| ---- | --------: | ----------------: |
| `S`  |    10,000 |                12 |
| `M`  |   100,000 |                24 |
| `L`  | 1,000,000 |                24 |

The sizes may change in a later version. Before it starts, the command
prints its plan: the numbers and an estimate of the database disk it needs.

## Before you start

1. **Pick a domain** for the tenant, a host that reaches the CRM, for
   example `sample.crm.yourcompany.com`. Add a DNS record for it, then add it
   to the reverse proxy's tenant domains (keep every `--tenant-domain=` you
   already use) and install the config as in section 6 of the
   [setup guide](setup-guide.md#6-setting-up-your-reverse-proxy):

   ```bash
   ./proxy/render-nginx.sh --tenant-domain=sample.crm.yourcompany.com
   ```

2. **Bundled database: measure the free disk** of the database volume, so the
   command can refuse a size that doesn't fit. Find the project name (the
   `NAME` column) first:

   ```bash
   docker compose -f docker-compose.on-premise.yml ls
   df -B1 --output=avail "$(docker volume inspect -f '{{.Mountpoint}}' <project>_postgres_data)"
   ```

   The number under `Avail` is the value for `--disk-free`. On an external
   database, leave `--disk-free` out (the command then says it didn't check
   the disk): check the free storage in your provider's console against the
   estimate.

## Generate

```bash
docker compose -f docker-compose.on-premise.yml run --rm tools ./player-pulse sample-data --size S --domain sample.crm.yourcompany.com --disk-free 52613349376
```

It prints the plan and asks before it starts (`--yes` skips the question).
Then it creates the tenant and the demo team, prints the demo team's logins
and passwords **once** (save them), and returns. The data is generated in
the background by the `worker` service, batch by batch: the CRM keeps
serving meanwhile. A large size takes hours.

Then create the tenant's Admin in the super admin panel (tenant **Sample
Casino**), as for any tenant (section 9 of the
[setup guide](setup-guide.md#9-creating-tenants-and-users)).

## Watch, stop, resume, remove

```bash
docker compose -f docker-compose.on-premise.yml run --rm tools ./player-pulse sample-data --status
docker compose -f docker-compose.on-premise.yml run --rm tools ./player-pulse sample-data --stop
docker compose -f docker-compose.on-premise.yml run --rm tools ./player-pulse sample-data --resume
docker compose -f docker-compose.on-premise.yml run --rm tools ./player-pulse sample-data --remove
```

- `--status` shows the running or the last run: how far it got.
- `--stop` stops it after the current batch; `--resume` goes on from there.
- `--remove` deletes the Sample Casino tenant and everything in it, in
  background batches. Then remove its domain from the proxy config.

Only one sample tenant exists at a time: remove it before you generate
another size.

With the data in place you can test whether the server is big enough for your
team: [Capacity check](capacity-check.md).

## Staging without real data

A staging install should never contact a real player. Use the generated data
above, and for the integrations either:

- your providers' **sandbox** accounts (test credentials that send nothing),
  or
- the built-in **simulators**: in the project's integration settings, add an
  email, SMS or telephony integration of the type `simulator-email`,
  `simulator-sms` or `simulator-telephony`. A send goes through its usual
  states (queued, sent, delivered, or failed by a fixed rule) without any
  provider: nothing leaves the server. They are available only with a
  non-production licence.
