# DX O2 Infrastructure & Services Evaluation

Two read-only, self-contained Bash tools for a DX Operational Observability
(DX O2) on-prem Kubernetes deployment:

- **`dxo2_infra_eval.sh`** - does the underlying hardware have headroom?
- **`dxo2_services_check.sh`** - are the DX O2 services already deployed
  on it actually healthy right now?

They can be used independently or together, and share the same safety
model, CLI conventions, and dual `summary.txt`/`summary.md` report format.

## dxo2_infra_eval.sh

A read-only Bash tool that collects a point-in-time snapshot of CPU,
memory, disk usage, disk I/O and NFS I/O across a running DX O2 on-prem
Kubernetes cluster. It exists to help answer one question: **does the
current hardware (running on a VMware/ESX cluster) have headroom to
absorb additional monitored agents over time, or is it already under
pressure?**

It was written against a production DX O2 on-prem deployment running on a
VMware/ESX cluster, with NFS-backed persistent storage, and against the
official Broadcom documentation:

- DX O2 SaaS agents: https://techdocs.broadcom.com/us/en/ca-enterprise-software/it-operations-management/dx-apm-agents/SaaS.html
- DX O2 on-prem 26.1: https://techdocs.broadcom.com/us/en/ca-enterprise-software/it-operations-management/dx-operational-observability-onprem/26-1.html

### Why this exists

Running this platform on a VMware/ESX cluster instead of bare metal can
introduce hypervisor/CPU contention under sustained load. The script
therefore treats **CPU steal time** and **kernel hung-task /
NFS-not-responding / OOM-killer log lines** as first-class metrics, not an
afterthought, alongside the usual CPU/memory/disk/NFS utilization figures.

### Safety model - this is READ-ONLY

The cluster this was built for is in production. The script is designed
so it can never impact it:

- No synthetic benchmark is ever run (no `fio`, `dd`, `iperf`, and
  specifically **not** the DX O2 installer's own `dxi-fio-*` NFS load
  test tools).
- No package is ever installed and no file is ever written on any node,
  in any collection mode.
- Every remote command is a standard, low-overhead, read-only OS
  monitoring utility (`uptime`, `free`, `df`, `vmstat`, `mpstat`,
  `iostat`, `nfsiostat`, `journalctl -k`), sampled a handful of times
  over a couple of seconds.
- Three collection tiers, tried in order, each falling back to the next
  automatically if unavailable - see below for all three.

#### Tier 1 (default): `--debug-pod` - no SSH needed at all

OS-level metrics are collected **by default** via a temporary `busybox`
Pod per node - the same image and general approach (`kubectl debug node
--image=busybox`) the DX O2 installer's own NFS-checker tooling already
uses, so the image is often already cached on every node. Root SSH is
commonly locked down on production clusters, and this needs none at all -
just `kubectl`. It's deliberately constrained:

- **Non-privileged**: no extra Linux capabilities, `allowPrivilegeEscalation: false`.
- **Read-only against the host**: the host's `/` is mounted at `/host`
  with `readOnly: true` - the probe script only ever reads from it.
- **Minimal footprint**: requests 10m CPU / 16Mi memory (limits 200m/64Mi),
  a negligible addition even on a loaded production node.
- **Guaranteed cleanup**: each Pod is deleted immediately after use, and
  every created Pod is also tracked for a best-effort cleanup pass on
  exit - even on error or Ctrl-C - the same way the SSH ControlMaster
  socket directory already is. `activeDeadlineSeconds` on the Pod itself
  is a second safety net independent of this script's own cleanup.
- **Permissions checked upfront**: this needs `create`/`exec`/`delete` on
  Pods (unlike the rest of this tool, which only ever needs `get`) - this
  is verified once via the standard, read-only `kubectl auth can-i`
  self-check before touching any node, so a missing permission is
  diagnosed clearly in one place instead of as N confusing per-node
  failures; the run falls back to Tier 2 (SSH) automatically if the
  check fails. Even when the upfront check passes, an individual node
  can still fail its own debug-pod attempt (a taint, a PodSecurity
  policy, an air-gapped image pull) - that node falls back to Tier 2
  (SSH) on its own, without affecting any other node's collection.
- Only applies to actual cluster nodes - the dedicated NFS storage host
  (not a cluster member) always uses SSH/local collection regardless.
- busybox lacks `vmstat`/`mpstat`/`iostat`/`sysstat` entirely, so CPU
  and steal-time are computed directly from two `/proc/stat` samples
  instead (the same numbers, just without those CLI tools) - honestly
  labelled as such in the raw per-host log rather than faked to look
  like `vmstat` output. Disk usage covers the host's root filesystem
  only (`df /host`); other separately-mounted host filesystems aren't
  visible this way, since the probe Pod doesn't share the host's mount
  namespace.
- The image is configurable (`DEBUG_POD_IMAGE` in the config file, or
  `--debug-pod-image`) for air-gapped clusters that can't pull from
  Docker Hub - point it at your internal registry's busybox mirror.

Pass `--ssh` to use Tier 2 instead of the default.

#### Tier 2: SSH

The original collection method - still fully supported, just no longer
the default. **Root is not required**: it defaults to whoever runs the
script, and almost everything collected (`uptime`, `free`, `df`,
`vmstat`, `mpstat`, `iostat`, NFS mount stats) works as any regular user;
only the kernel hung-task/OOM check needs root or `systemd-journal`/`adm`
group membership, and degrades to `NA` (never a misleading `0`) without
it. Nodes that resolve to the machine the script is already running on
(a colocated bastion/NFS host, for example) are collected directly, with
no SSH hop at all.

**Dedicated NFS storage hosts get one extra chance key-based-only nodes
don't**: NFS servers are routinely locked down differently from cluster
nodes - no automated/key-based SSH access at all, since they can hold
sensitive data - so a key-based failure there doesn't mean "give up",
it means "ask a human". If key-based SSH to an NFS host fails, and this
run is attended (a real terminal on stdin), you'll be prompted for a
password once per NFS server; if it succeeds, the multiplexed SSH
connection (`ControlMaster`/`ControlPersist`, already used throughout
this tool) is transparently reused for the actual data collection right
after, so the password is only ever entered once. Never applies to a
k8s node, and never prompts on an unattended/cron run (`--no-nfs-password`
disables it explicitly if you'd rather it never even try).

#### Tier 3: node-description / pod-allocation fallback

If neither Tier 1 nor Tier 2 works for a node, CPU/Memory/Storage figures
fall back to what the node's own Kubernetes description already offers,
for free, via `kubectl` alone: allocatable capacity, and the sum of what
pods scheduled on that node currently **request** (see "Per-node
allocated pod resources" below). This is **not measured OS usage** - it's
what Kubernetes has committed to the node, which can differ from actual
usage - and it's always clearly labelled as such (`metrics_source` column
in `nodes.csv`, an `(allocated by pods, NOT measured)` note in the
console/`summary.txt`/`summary.md` output, and a distinct `alloc` label
on the node-map card) rather than silently shown as if it were measured,
or left as an unhelpful blank.

### Cluster node map

Every run ends with a plain-ASCII, at-a-glance layout of the cluster, e.g.:

```
+--------------------------+ +--------------------------+ +--------------------------+
| nuc1 (control-plane)     | | nuc2 (control-plane)     | | kingdel1 (control-plane) |
| CPU   [#-----------]   8%| | CPU   [#-----------]   5%| | CPU   [#-----------]   9%|
| MEM   [##----------]  18%| | MEM   [#-----------]   8%| | MEM   [###---------]  24%|
| DISK  [##########--]  84%| | DISK  [##########--]  84%| | DISK  [#####-------]  45%|
| steal:0%    debug-pod    | | steal:0%    debug-pod    | | steal:0%    debug-pod    |
+--------------------------+ +--------------------------+ +--------------------------+
```

Bars are `[####----]` used-vs-free against allocatable (CPU/Mem) or disk
capacity, coloured green/yellow/red using the same thresholds as the rest
of the report. Deliberately plain 7-bit ASCII (`+ - | #`), not Unicode
box/block characters, so column alignment can't be thrown off by locale or
font - and no colour codes reach `summary.md`, only `summary.txt`/console.
The footer label (`debug-pod`/`ssh:ok`/`local`/`alloc`/`ssh:n/a`) always
shows which of the three tiers actually produced that card's numbers.

### How it works

1. Auto-discovers cluster nodes via `kubectl get nodes` - no IP address is
   ever hard-coded. You supply one entry-point host (the API
   server/VIP/bastion) as the first argument; it's used to sanity-check
   your kubeconfig and as an SSH jump-host fallback (Tier 2 only).
2. Auto-discovers the NFS backend(s) in use from `PersistentVolume`
   specs.
3. Pulls cluster-level utilization from `kubectl top` (metrics-server).
4. Collects the sum of pod resource **requests** per node (a single
   `kubectl get pods --all-namespaces` call) - always available,
   regardless of the other tiers; see "Per-node allocated pod resources"
   in the report.
5. Collects OS-level detail per node (and any dedicated NFS storage
   host) that `kubectl` alone can't see - load average, memory, disk
   usage, disk I/O, NFS I/O, CPU steal time, recent kernel hung-task/OOM
   log lines - via Tier 1 (debug-pod, default), falling back to Tier 2
   (SSH, `--ssh`), falling back to Tier 3 (the node-description/
   allocation data from step 4) if neither works. `--skip-ssh` disables
   Tiers 1 and 2 entirely, going straight to kubectl/Tier 3 data.
6. Renders an ASCII "cluster node map" - one fixed-width box per host with
   CPU/Mem/Disk usage bars, CPU steal% and which tier produced the data,
   several per row - for a one-glance view of the whole cluster's layout
   and load.
7. Writes a Markdown summary (`summary.md` - renders cleanly everywhere,
   including plain-text viewers on Windows, unlike the colourized
   `summary.txt`/terminal output), a CSV (for trending across repeated
   runs as agents are added), and full raw per-host output.

### Requirements

- `kubectl`, configured against the target cluster, on the machine
  running this script.
- Permission to create/exec/delete Pods in the target namespace, for the
  default Tier 1 (`--debug-pod`) collection (checked upfront - see
  above). Falls back automatically to Tier 2/3 if missing.
- Recommended: `ssh` with existing key-based access to the nodes, for
  Tier 2. This isn't only for `--ssh` - it's the automatic fallback
  whenever Tier 1 fails for a given node, and the only method ever used
  for non-k8s hosts like a dedicated NFS server (debug-pod can't reach
  those - they aren't schedulable cluster nodes). Without it, such hosts
  drop straight to Tier 3 (k8s nodes) or show no OS-level data at all
  (non-k8s hosts). **Root is not required** - it defaults to whoever runs the
  script, and almost everything collected (`uptime`, `free`, `df`,
  `vmstat`, `mpstat`, `iostat`, NFS mount stats) works as any regular
  user; only the kernel hung-task/OOM check needs root or
  `systemd-journal`/`adm` group membership, and degrades to `NA` (never
  a misleading `0`) without it. Missing/optional remote tools (`sysstat`,
  `nfs-utils`, etc.) are detected and reported per host - the script
  never installs anything, on the local machine or on any node.

### Usage

```sh
cp dxo2_infra_eval.conf.example dxo2_infra_eval.conf   # optional, adjust as needed
./dxo2_infra_eval.sh <api-server-or-bastion-fqdn-or-ip>            # debug-pod, no SSH needed (default)
./dxo2_infra_eval.sh <api-server-or-bastion-fqdn-or-ip> --ssh      # use SSH instead
./dxo2_infra_eval.sh <api-server-or-bastion-fqdn-or-ip> --anonymize # hide real node/IP identifiers
./dxo2_infra_eval.sh --help
```

See `QUICKSTART.md` for a walk-through.

### Anonymization (`--anonymize`)

Some customers don't want real node hostnames (or IPs) appearing in a
report that gets shared outside their own team. `--anonymize` replaces
every real identifier this tool would otherwise show - each k8s node's
name/FQDN/InternalIP, and each NFS server's hostname/IP - with a plain
`node1`, `node2`, ... label, consistently, everywhere: console output,
`run.log`, `summary.txt`/`summary.md`, `nodes.csv`, and `raw/<host>.log`
(both the filename AND the content - a node's own raw log can legitimately
reference another host, e.g. an NFS mount source, and that gets relabelled
too). Nothing about what is collected or how changes - only how it's
displayed and written.

The person running the tool still needs to be able to answer "what is
`node13`, really?" when asked - so a lookup table mapping every label back
to its real name/IP is written to `dxo2_infra_eval_node_maps/node_map_
<timestamp>.txt`, a directory kept **outside** `dxo2_infra_eval_reports/`
on purpose, `chmod 600`'d, and already covered by `.gitignore` - so the
report directory itself stays safe to hand off, while the one file that
reverses the anonymization never travels with it. Override the location
with `--anon-map-dir <path>` (or `ANON_MAP_DIR` in the config file), and
the label prefix with `--anon-prefix <text>` (default `node`).

Out of scope, deliberately: the entry-point host you supply on the CLI
(you already know it - it isn't something this tool introduces), and the
SSH username. Only host identifiers this tool itself discovers are
anonymized.

### Limitations

This is a single point-in-time snapshot, not continuous monitoring. To
actually evaluate a trend as agents are added, run it repeatedly (e.g. on
a schedule the cluster operator sets up) and compare `nodes.csv` across
runs. Some figures (NFS RTT, iostat `%util`) are parsed best-effort from
tool output whose exact column layout varies by OS/package version -
always cross-check the full raw output under `raw/<host>.log` before
drawing conclusions. Always check the `metrics_source` column in
`nodes.csv` (`measured`/`allocated`/`unavailable`) before comparing
CPU/Mem/Disk figures across nodes or runs - a Tier 3 (`allocated`) row is
what pods have *requested*, not what the host is actually using, and
mixing the two without checking the source will give a distorted picture.

## dxo2_services_check.sh

A read-only Bash tool that checks whether the DX O2 application services
already deployed inside a Kubernetes namespace (default `dxi`) are
actually healthy right now: pod status, Deployment/StatefulSet/DaemonSet
rollout status, PersistentVolumeClaim status, and recent Warning events.

### Why this exists, and its honest limitation

DX O2's own **Cluster Management > Services** UI page shows a curated list
of internal services (e.g. NASS, Metadata, TAS, States, Card, Tracestore,
CloudGW, ACC, Tenants) with a "Running OK / Warning / Failure" status -
see [the Broadcom docs page](https://techdocs.broadcom.com/us/en/ca-enterprise-software/it-operations-management/dx-operational-observability-onprem/26-1/installation-and-upgrade/Administrating/cluster-management/services.html).
That page is UI-first: it does not publish the underlying Kubernetes
labels, selectors, or pod-naming conventions those services map to.

Rather than guess at DX-O2-specific naming that can't be verified from the
docs (and that this tool has **not** been tested against a real DX O2
deployment - see below), health is classified using universal, always
reliable Kubernetes signals instead: pod phase, ready-container ratios,
restart counts, and waiting-state reasons like `CrashLoopBackOff` or
`ImagePullBackOff`. Pods are grouped into "components" using a generic
Deployment/StatefulSet pod-name heuristic (strip the ReplicaSet hash or
StatefulSet ordinal suffix) - this is **not** DX O2-specific knowledge,
just a readability aid, and is called out as such in the report itself.
A reference list of the actual DX O2 on-prem Helm chart/component names
observed during a real installation (`acc`, `apm`, `axa`, `bpa`, `la`,
`oi`, `otel`, `dp-datastores`, `dp-jarvis`, `dp-dxiservices`, ...) is
printed for context, but never used to pass/fail anything.

**This script was built and validated against synthetic `kubectl` output
(mock fixtures covering healthy/warning/critical pods, rollout states,
PVCs, and events), not a real DX O2 cluster** - there was no DX O2 host
available to test against. Run it against your actual `dxi` namespace and
treat the first run as a validation pass; if the component grouping looks
off or a check seems wrong for your deployment, that's expected until
confirmed against a real cluster.

### Safety model - almost entirely READ-ONLY

- `kubectl get`/`kubectl describe`/`kubectl logs` are the only verbs used
  for everything except process-list collection below - no
  create/patch/delete/cordon/drain, nothing that changes cluster state.
- `kubectl describe`, a `kubectl get <workload> -o yaml`, and
  `kubectl logs` are only ever run against pods already classified
  unhealthy (WARN or CRIT) - controlled by `--logs-tail <N>` (default
  1000 lines; `0` disables this collection entirely).
- **The one exception**: process-list collection uses `kubectl exec` to
  run `ps auxww` (falling back to a POSIX `/proc` walk if `ps` isn't
  installed) inside each unhealthy pod's container(s). The command
  itself is non-mutating, but `exec` needs its own RBAC grant
  (`pods/exec`) separate from `get`/`describe`/`logs`, checked once
  upfront - a missing grant just skips this one step, everything else
  still runs. Disable it entirely, with no RBAC needed at all, via
  `--no-exec-processes`.

### How it works

1. Verifies kubectl connectivity (same entry-point sanity-check as
   `dxo2_infra_eval.sh`) and that the namespace exists.
2. Collects every pod's phase/ready-ratio/restarts and classifies it
   OK/WARN/CRIT, grouped by the component-name heuristic above.
3. Collects Deployment/StatefulSet/DaemonSet rollout status (ready vs.
   desired replicas) and PersistentVolumeClaim status (Bound/Pending/...).
4. Collects a communication map: Ingress rules (host/FQDN, TLS, LB
   address, backend Service:port) and Service resources (type,
   ClusterIP, external-IP/VIP, ports, selector, ready-vs-total
   Endpoints) - see "Communication map" below.
5. Collects recent namespace Warning events.
6. Unless `--logs-tail 0` was given, collects a `kubectl describe pod`,
   the owning Deployment/StatefulSet/DaemonSet's full YAML, a
   running-process list (unless `--no-exec-processes`), and the last N
   log lines (current and, if available, previous-instance) for every
   unhealthy (WARN or CRIT) pod, each written to its own `<pod-name>/`
   directory under the report directory (`describe.txt`, `workload.yaml`,
   `processes.txt`, `logs.txt`) - see "Per-pod diagnostics" below.
7. Writes the same dual `summary.txt`/`summary.md` report format as
   `dxo2_infra_eval.sh`, plus a `pods.csv` for trending, and exits 3 if
   any unhealthy pod was found (0 if all healthy, 2 if the cluster or
   namespace couldn't be reached).

### Communication map

A `## Communication map` section shows how traffic reaches these
services and what each Service currently routes to, built entirely from
standard `kubectl get` calls (`Ingress`, `Service`, `Endpoints`) - no new
RBAC beyond what the rest of this script already needs, and no
DX-O2-specific naming assumptions (same "generic Kubernetes signals"
philosophy as the health classification).

- **Ingress** table: ingress name, host(s)/FQDN, whether TLS is
  configured, the Ingress's own load-balancer address (from
  `.status.loadBalancer.ingress`), and the backend `service:port` each
  path routes to.
- **Services** table: name, type (`ClusterIP`/`NodePort`/
  `LoadBalancer`/`ExternalName`), `ClusterIP`, external-IP/VIP (from
  `.status.loadBalancer.ingress` or `.spec.externalIPs`), ports,
  selector, and a live **ready-vs-total Endpoints** count. A Service
  backed by zero ready endpoints is flagged (red in the console/
  `summary.txt`) regardless of what the Service object's own status
  says - that's the honest signal for "this Service currently can't
  route traffic anywhere."

This deliberately does not attempt to show actual service-to-service
traffic flows (that needs a service mesh or packet-level observation,
not static `kubectl get` output) - it shows what's *configured* to be
reachable and how, which is what `kubectl get` can honestly answer.

### Helm chart(s) + configuration (`--no-helm-values` to disable)

For every Helm release found in the target namespace (via the optional
`helm` CLI - skipped with a clear message, not a failure, if not
installed), a `<release>/` directory is created under
`helm/` in the report directory containing:

- `metadata.txt` — release metadata: chart name, chart version, app
  version, revision, and status (`helm get metadata`).
- `values.yaml` — the **user-supplied override values only**
  (`helm get values`, deliberately *without* `-a`/`--all` - the full
  computed defaults would be far larger and mostly chart boilerplate,
  not "configuration" in any meaningful sense).

**"No passwords" is enforced by pattern, not by certainty**: before
`values.yaml` is ever written to disk, every line whose key looks like a
password/secret/token/credential/API key/cert has its value replaced
with `<REDACTED>` (case-insensitive key matching - see
`redact_helm_values()`). This is a genuine safety net, but it is
best-effort: a secret stored under an unusual or unexpected key name
could still slip through. **Review `values.yaml` before sharing a
report outside your team regardless** - the file itself says this too,
in a comment header.

Both the `helm/<release>/` directory name and file contents are
anonymized under `--anonymize`, same as everything else - a release
whose name matches an already-registered component reuses the same
anon id.

### Deployment sizing (estimated, always run)

Broadcom's own documentation does not expose Small/Medium/Large sizing
as a Helm value, installer parameter, or anything else readable from a
running cluster - it's a planning/reference framework only (see the
[DX O2 sizing guide](https://techdocs.broadcom.com/us/en/ca-enterprise-software/it-operations-management/dx-operational-observability-onprem/26-1.html)).
This tool therefore **estimates** the deployment size by summing pod
CPU/memory *requests* across the whole target namespace and comparing
the total against `SIZE_SMALL/MEDIUM/LARGE_CPU/MEM_GB` in the config
file (seeded from the sizing guide - verify against the guide for your
exact installed version, since Broadcom's published numbers have
shifted between releases). CPU is the primary signal: Broadcom's own
guide has Medium and Large sharing the same recommended memory, so
memory alone can only distinguish Small from Medium/Large, not those
two from each other.

The report also suggests the matching `BASELINE_RECOMMENDED_CPU`/
`BASELINE_RECOMMENDED_MEM_GB` values to copy into
`dxo2_infra_eval.conf`, so that tool's headroom comparison uses the
baseline that actually matches what's installed here, instead of always
assuming "Small" (`dxo2_infra_eval.sh`'s own default). This is
deliberately a suggestion, not an automatic cross-script write - both
tools stay independent and read-only, with no side effects on each
other's files.

### Per-pod diagnostics (`--logs-tail`, on by default)

For every pod classified WARN or CRIT, a `<pod-name>/` directory is
created directly under the report directory containing:

- `describe.txt` — the full `kubectl describe pod` output (events,
  container statuses, resource requests/limits *as actually scheduled*,
  volume mounts, etc.).
- `workload.yaml` — the full YAML of whichever Deployment/StatefulSet/
  DaemonSet owns the pod (matched by the same component-name heuristic
  used for grouping) - this is the *configured* resource requests/limits
  and everything else in the pod template, independent of what any one
  replica happened to get scheduled with. Fetched once per component and
  reused across every unhealthy pod sharing it (e.g. three CrashLooping
  replicas of the same Deployment don't trigger three fetches).
- `processes.txt` — running processes and their memory usage inside each
  of the pod's containers, one `=== container: <name> === ` section per
  container. Tries `ps auxww` first (most detail: %CPU, %MEM, RSS, VSZ,
  STAT, TIME, COMMAND), falling back to `ps -ef` then bare `ps` for
  images whose `ps` binary supports fewer flags (e.g. busybox), and
  finally to a plain `/proc` walk (PID, PPID, state, `VmRSS`, thread
  count, `cmdline`) for images with no `ps` at all - common in
  minimal/distroless containers. The `/proc` fallback deliberately does
  **not** report %CPU: that needs either `ps`'s own accounting or two
  time-spaced samples, and a hand-rolled estimate from a single sample
  would be more misleading than just saying so. A container that isn't
  currently `Running` (very common for a CRIT/CrashLoopBackOff pod
  between restarts) fails the `exec` cleanly and says so inline, rather
  than blocking the rest of the collection.
- `logs.txt` — the last `--logs-tail` lines (default 1000) of that pod's
  logs, both the current container instance and, if one exists, the
  previous instance (covers a pod that just restarted).

On by default (`LOGS_TAIL=1000`) since this is exactly the detail needed
to diagnose *why* a pod is unhealthy without a second manual `kubectl`
round-trip. Pass `--logs-tail 0` to disable the whole bundle (e.g. for a
very large number of unhealthy pods where you just want the summary
first), or just `--no-exec-processes` to keep `describe.txt`/
`workload.yaml`/`logs.txt` but skip the one step that needs `pods/exec`
RBAC.
Both the directory name and file contents are anonymized under
`--anonymize`, same as everything else in the report.

### Requirements

- `kubectl`, configured against the target cluster, on the machine
  running this script. Nothing else - no `ssh`, no `jq`.
- Recommended: `create`/`pods/exec` RBAC in the target namespace, for
  process-list collection (see "Per-pod diagnostics" below). Not
  required - a missing grant is detected once upfront and just skips
  that one collection step; everything else (`get`/`describe`/`logs`)
  is unaffected. `--no-exec-processes` skips it without even checking.
- Optional: the `helm` CLI, for Helm chart/values collection - skipped
  with a clear message, not a failure, if not installed.

### Usage

```sh
cp dxo2_services_check.conf.example dxo2_services_check.conf   # optional, adjust as needed
./dxo2_services_check.sh <api-server-or-bastion-fqdn-or-ip> [options]
./dxo2_services_check.sh <api-server-or-bastion-fqdn-or-ip> -n dxi --logs-tail 200  # override the default 1000 lines
./dxo2_services_check.sh <api-server-or-bastion-fqdn-or-ip> --logs-tail 0           # skip per-pod describe/workload/processes/logs collection
./dxo2_services_check.sh <api-server-or-bastion-fqdn-or-ip> --no-exec-processes     # keep describe/workload/logs, skip only the exec-based process list
./dxo2_services_check.sh <api-server-or-bastion-fqdn-or-ip> --no-helm-values        # skip Helm chart/values collection entirely
./dxo2_services_check.sh <api-server-or-bastion-fqdn-or-ip> --anonymize
./dxo2_services_check.sh --help
```

See `QUICKSTART.md` for a walk-through.

### Anonymization (`--anonymize`)

Same feature and design as `dxo2_infra_eval.sh`'s (see above), applied to
this script's own identifiers: every real component name (derived from
pod/Deployment/StatefulSet/DaemonSet naming), every real
PersistentVolumeClaim name, every real Ingress/Service name and
FQDN/VIP address (from the communication map), and every real Helm
release/chart name becomes a plain `component1`, `component2`, ... label
- consistently, everywhere: console output, `run.log`,
`summary.txt`/`summary.md`, `pods.csv`, any per-pod diagnostics fetched
via `--logs-tail` (`describe.txt`, `workload.yaml`, `processes.txt`,
`logs.txt`), and the `helm/<release>/` directory (name and content). A
workload, Service, or Helm release whose name matches an
already-registered component (the common case) reuses the same label
rather than getting a second one - deliberate: a Service, the Deployment
behind it, and the Helm release that installed it are the same real
identity, and should read as such even anonymized.

The generic `KNOWN_DXI_COMPONENTS` reference list (well-known public DX
O2 chart names, not customer data) is deliberately **never** redacted,
even if a customer's real component name happens to collide with one of
those names (e.g. a real `oi-shared` component) - it's static product
taxonomy, not something discovered from this cluster.

The real-identity lookup table is written to
`dxo2_services_check_anon_maps/anon_map_<timestamp>.txt` (a sibling of,
not nested inside, `dxo2_services_check_reports/`), `chmod 600`'d, and
git-ignored - same safety properties as `dxo2_infra_eval.sh`'s node map.
Override with `--anon-map-dir <path>` / `--anon-prefix <text>`.

Deliberately out of scope: a Service's `ClusterIP` - it's an
internal-only address allocated from the cluster's own Service CIDR
(commonly `10.96.0.0/12` by default), not something that reveals real
network topology the way an external VIP or FQDN does.

## Files

| File | Purpose |
| --- | --- |
| `dxo2_infra_eval.sh` | Hardware/load evaluation script |
| `dxo2_infra_eval.conf.example` | Config template - copy to `dxo2_infra_eval.conf` (git-ignored) to override defaults |
| `dxo2_infra_eval_reports/<timestamp>/` | Generated output: `summary.md`, `summary.txt`, `nodes.csv`, `run.log`, `raw/<host>.log` |
| `dxo2_infra_eval_node_maps/` | `--anonymize` real-identity lookup tables (git-ignored, kept outside the report directory on purpose) |
| `dxo2_services_check.sh` | DX O2 service health check script |
| `dxo2_services_check.conf.example` | Config template - copy to `dxo2_services_check.conf` (git-ignored) to override defaults |
| `dxo2_services_check_reports/<timestamp>/` | Generated output: `summary.md`, `summary.txt`, `pods.csv`, `run.log`, `<pod-name>/{describe.txt,workload.yaml,processes.txt,logs.txt}` per unhealthy pod (unless `--logs-tail 0`), `helm/<release>/{metadata.txt,values.yaml}` per Helm release (unless `--no-helm-values`) |
| `dxo2_services_check_anon_maps/` | `--anonymize` real-identity lookup tables (git-ignored, kept outside the report directory on purpose) |
| `QUICKSTART.md` | Minimal steps to run both tools |
| `CHANGELOG.md` | Dated history of changes |
