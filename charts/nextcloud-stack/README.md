# nextcloud-stack

[Nextcloud](https://nextcloud.com) for a small private cloud: the
[official chart](https://github.com/nextcloud/helm) with our own PostgreSQL and
Redis next to it. The official chart's bundled databases are off; they run from
the `bitnamilegacy` archive images.

| Part | What | Volume |
| --- | --- | --- |
| Nextcloud + cron sidecar | official chart | app and config, 8Gi; files: a claim you provide |
| PostgreSQL 18 | StatefulSet | 10Gi, block storage only |
| Redis | cache, sessions, file locks | none |
| Database dump | CronJob, 00:30 UTC, keeps 7 | 5Gi |

NetworkPolicies let only Nextcloud and the dump job reach PostgreSQL, and only
Nextcloud reach Redis.

## Before installing

Assumes one release per namespace, named `nextcloud`.

1. A Secret `nextcloud-secrets` with `admin-username`, `admin-password`,
   `db-username`, `db-password` and `redis-password`. Passwords must be URL-safe,
   e.g. `openssl rand -hex 24`. `db-username` must not be `postgres`. See
   "Changing passwords" before editing the Secret later.
2. A PersistentVolumeClaim `nextcloud-files` for the users' files. The chart
   never creates or deletes it. On NFS, uid 33 must be able to own files there.
3. Values for your site; see [`ci/full-values.yaml`](ci/full-values.yaml).

Helm replaces lists as a whole. If you set one of these, repeat the chart's own
entries from [`values.yaml`](values.yaml):

- `nextcloud.nextcloud.extraEnv`: without `APACHE_DISABLE_REWRITE_IP`, clients
  can fake their address with an `X-Real-IP` header.
- `nextcloud.httpRoute.rules`: also removes that header, and gives large uploads
  time to finish.
- `nextcloud.nextcloud.extraInitContainers`: waits for the database.

## Backup

Back up three volumes, after the dump has run: the files, `nextcloud-nextcloud`
(`config.php` holds the instance secret) and `nextcloud-postgresql-dump`. Labels
for a backup tool go in `nextcloud.persistence.labels` and
`databaseDump.persistence.labels`. PostgreSQL's own volume is covered by the dump.

## Restore

With the files and the other two volumes back in place, and an empty or damaged
database, load the newest dump:

```bash
kubectl -n nextcloud delete job restore --ignore-not-found
kubectl -n nextcloud scale deploy/nextcloud --replicas=0
kubectl -n nextcloud create job restore --from=cronjob/nextcloud-postgresql-dump \
  --dry-run=client -o json \
  | jq '.spec.template.spec.containers[0].command = ["sh", "-c",
      "until pg_isready -q; do sleep 2; done; pg_restore --clean --if-exists --no-owner --single-transaction -d $PGDATABASE $(ls /dumps/nextcloud-*.dump | sort | tail -1)"]' \
  | kubectl -n nextcloud apply -f -
kubectl -n nextcloud wait job/restore --for=condition=complete --timeout=30m \
  && kubectl -n nextcloud scale deploy/nextcloud --replicas=1 \
  && kubectl -n nextcloud rollout status deploy/nextcloud
```

If it does not complete, read `kubectl -n nextcloud logs job/restore` and leave
Nextcloud scaled down. The restore is all or nothing, so it can be run again.

Then pick up files that are newer than the dump:

```bash
kubectl -n nextcloud exec deploy/nextcloud -c nextcloud -- \
  su -s /bin/sh www-data -c 'php occ files:scan --all'
```

## Changing passwords

- **Admin:** change it in Nextcloud. The Secret is only read on first install.
- **Database:** Nextcloud keeps using the password in `config.php`, but the
  nightly dump reads the Secret, so changing only the Secret stops the backups.
  Change all three together: `ALTER ROLE` in PostgreSQL, `dbpassword` with
  `occ config:system:set`, and the Secret.
- **Redis:** change the Secret, then restart Redis and Nextcloud.

## Upgrades

- **Nextcloud:** one major version at a time. Bump the dependency in
  `Chart.yaml` and the pinned image in `values.yaml` together.
- **PostgreSQL:** a new major version cannot read the old one's data. Dump,
  start it on an empty volume, restore.
