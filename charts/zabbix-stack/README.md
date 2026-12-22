# zabbix-stack

Umbrella chart for Zabbix monitoring on Kubernetes: nodes, the cluster itself,
network gear, rack equipment, databases and services, configured entirely
through Helm values.

The chart contains no site data and no secrets. Defaults are neutral and the
device, database and service lists are empty. Credentials come from a Secret
you create (`existingSecret`), and addresses or URLs you don't want in plain
text can be passed in an encrypted values Secret (Flux `valuesFrom`).

## What it monitors

| Area | What | How |
| --- | --- | --- |
| Nodes | CPU, memory, disks, NICs, load, CPU temperature | zabbix-agent2 DaemonSet on every node (control plane included), active checks, autoregistration with a generated template |
| Kubernetes | Node conditions, pods, workloads, PVs, API server, kubelets, scheduler, controller manager | kube-state-metrics + `Kubernetes cluster state by HTTP` and `Kubernetes nodes by HTTP` |
| Flux, Longhorn (optional) | Flux objects not Ready; Longhorn volumes degraded or faulted, Longhorn nodes not Ready | script items on `k8s-cluster-state` reading the custom resources through the API (`configure.kubernetes.flux`, `.longhorn`) |
| Network | Interfaces, errors, utilisation, reachability | SNMP v2c hosts from `configure.network.devices` |
| Rack | UPS/PDU and similar | SNMP or ICMP hosts from `configure.rack.devices` |
| Databases | PostgreSQL connections, replication, locks, slow queries, sizes | probe agent with the agent 2 PostgreSQL plugin |
| Services | HTTP availability, TLS expiry | web scenarios; `Website certificate by Zabbix agent 2` |

## Components

| Component | Source |
| --- | --- |
| Zabbix server, frontend, PostgreSQL 16 | [zabbix-community/zabbix](https://github.com/zabbix-community/helm-zabbix) 7.1.0 (Zabbix 7.0 LTS) |
| Node agents (DaemonSet, host network) | same subchart, `runAsDaemonSet` |
| kube-state-metrics | prometheus-community 8.7.0 |
| Probe agent (Deployment + NetworkPolicy) | this chart |
| Configure Job | this chart, `files/configure.py` |
| Triage CronJob (optional) | this chart, `files/triage.py` |
| ServiceAccount token for the Kubernetes templates | this chart |

## Configure Job

Makes Zabbix match `configure.*` through the API. It is idempotent and reruns
whenever its config or script changes (the Job name is a hash of both). It:

- rotates the Admin password from `zabbix` to secret key `admin-password`;
- creates the host groups, the node template (`configure.nodes.templateName`:
  Linux active + container path filters + CPU temperature triggers) and the
  autoregistration action;
- with `configure.kubernetes.flux` / `.longhorn`, creates the templates
  `Flux by Kubernetes API` / `Longhorn by Kubernetes API`, links them to
  `k8s-cluster-state`, and the chart grants list access to their CRDs. They
  read the API rather than Prometheus metrics: Flux 2.x no longer exports a
  ready-condition metric, and each Longhorn manager reports only its own
  volumes. Flux needs >= 2.6 (v1 source APIs). Problem names list the objects, e.g.
  `Longhorn volumes degraded: netbird/netbird-data`;
- with `configure.kubernetes.pvcUsage`, creates `PVC usage by Kubernetes API` on
  `k8s-cluster-state`: a High problem when any mounted PVC is over 85% full for
  10 minutes, e.g. `PVCs over 85% full: monitoring/postgresql-data-zabbix-postgresql-0 88%`.
  It reads each kubelet's `stats/summary` through the API server;
- with `configure.kubernetes.oomKills`, creates `OOM kills by Kubernetes API` on
  `k8s-cluster-state`: a High problem when any container was OOM-killed in the
  last hour, e.g. `Containers OOM-killed in the last hour: db/postgres-5bc7/postgres at 2026-12-11T21:31:45Z`.
  It catches a single kill that restarts in seconds, which restart-count triggers miss;
- with `configure.kubernetes.cronJobs`, creates `CronJobs by Kubernetes API` on
  `k8s-cluster-state`: a High problem when a CronJob's most recent run failed
  and stayed failed for 30 minutes, e.g. `CronJobs whose last run failed: backup/db-dump (last success 2026-12-18T02:03:14Z)`,
  and an Average one when a CronJob has been suspended for a day. Job pods
  are out of pod discovery, so this is what notices a failing nightly job.
  Failure is read from the CronJob's Jobs, so a `*/5` job that keeps failing
  alerts even though a new run is usually active. It needs
  `failedJobsHistoryLimit` >= 1 (the default) and no Job TTL shorter than the
  30m hold;
- unlinks the Linux agent template from the built-in "Zabbix server" host;
- creates or updates the hosts in `configure.*`, tagged `managed-by=zabbix-stack`.
  Hosts removed from values are disabled, not deleted;
- with `configure.discord.enabled`, enables the built-in Discord media type,
  gives Admin a Discord media with the webhook URL from secret key
  `configure.discord.webhookKey`, sets `{$ZABBIX.URL}` to
  `configure.discord.zabbixUrl` and creates the action `zabbix-stack: Discord`
  for problems at or above `configure.discord.minSeverity` (High). Recoveries
  are sent too; triage messages and maintenance-suppressed problems are not;
- with `configure.housekeeping.history` (default `14d`), overrides every item's
  history period. Trends are left alone;
- by default sets `{$KUBE.POD.FILTER.LABELS}` (in `configure.kubernetes.extraMacros`)
  so `k8s-nodes` doesn't discover Job pods, which come and go every CronJob run.

The Job's ConfigMap holds the desired state (addresses, URLs) but never
secrets: those are read from the mounted `existingSecret` at run time.

## Triage CronJob

Off by default (`triage.enabled`). Every `triage.schedule` (5 minutes) it takes
the open problems at or above `triage.minSeverity` that have no `[triage]`
message yet, up to `triage.maxBatch`, and sends them in one request to an
OpenAI-compatible chat endpoint (`triage.llm.url`, `triage.llm.model`). Each
verdict becomes a problem message, visible in the problem's history:

```
[triage] PAGE: urgent: VPN is down, remote access is lost
[triage] TICKET (duplicate of 4711): nightly CronJob failed; the next run retries it
```

Each reason says why: the likely cause or impact and what makes it urgent or
safe. Give the model facts it can't infer in `triage.context` (which node is
deliberately full, what an outage of a service means); it is appended to the
instructions and sent to the LLM, so keep secrets out of it.

It only adds messages: it never acknowledges, closes or changes severity, so
notification actions are unaffected. A problem without a usable verdict is
retried next run. Runs never overlap (`concurrencyPolicy: Forbid`).

With `triage.postPages` it also posts each PAGE verdict to the Discord webhook
in `configure.discord.webhookKey`, with host, problem and a link to it. This
reaches you for problems below the Discord action's severity, too. Mentions are
disabled, since problem names are not trusted. A failed post fails the Job;
the verdict stays on the problem and is not posted again.

It logs in as Admin (`admin-password`) and reads the LLM key from
`existingSecret` key `triage.llm.apiKeyKey` (`llm-api-key`). The LLM's own
NetworkPolicy must admit this namespace.

## Secret contract

`existingSecret` must contain `db-name`, `db-user`, `db-password`,
`admin-password`; `snmp-community` when SNMP devices are configured; and every
key named in `configure.databases.instances[].passwordKey`; `llm-api-key` when
`triage.enabled`; `discord-webhook-url` when `configure.discord.enabled`.

## Install with Flux

The Flux wiring goes in `Sifungurux/homelab`: `clusters/rack/sources/zabbix-stack.yaml`
(OCIRepository, cosign-verified), `clusters/rack/releases/zabbix-stack.yaml` (HelmRelease
reading site values from a Secret created with kubectl), listed in
`clusters/rack/kustomization.yaml`. See colibri there.

## Things to know

- **Release `zabbix`, namespace `monitoring`** are assumed by the agents'
  server address in `values.yaml` (subchart values cannot be templated). If you
  use other names, override `zabbix.zabbixAgent.ZBX_SERVER_HOST`.
- **Agent metadata** in `zabbix.zabbixAgent.extraEnv` (`ZBX_METADATA`) must
  equal `configure.nodes.metadata`.
- **Privileged namespace** is required for the agent DaemonSet (hostNetwork,
  read-only host mounts).
- **Passive agent port** on nodes accepts only 127.0.0.1 by default; add the
  node subnet to `zabbix.zabbixAgent.ZBX_PASSIVESERVERS` so the kubelet's TCP
  probe isn't rejected.
- **kubeadm controller manager and scheduler** listen on 127.0.0.1 by default,
  so their discovered hosts are unreachable unless `bind-address` is changed.
- **TimescaleDB** must be chosen before the first install (see `values.yaml`).
- **Discord** must be reachable from the Zabbix server pod (egress to
  discord.com:443) if your namespace restricts egress.
- **Persistence** uses the default StorageClass unless one is set.

## CI

Run `helm dependency update charts/zabbix-stack` before `helm lint` and
`helm package`. `ci/full-values.yaml` exercises every configure section with
example data.
