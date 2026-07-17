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
- By default, no Pod/DaemonSet/Job is ever deployed on the cluster - SSH
  is the default collection path and never touches the scheduler at all.
- No package is ever installed and no file is ever written on any node,
  in either collection mode.
- Every remote command is a standard, low-overhead, read-only OS
  monitoring utility (`uptime`, `free`, `df`, `vmstat`, `mpstat`,
  `iostat`, `nfsiostat`, `journalctl -k`), sampled a handful of times
  over a couple of seconds.

#### `--debug-pod`: an SSH-free alternative

If SSH access to nodes isn't available or granted (a real scenario this
tool hit - see `DXO2-LESSONS-LEARNED.md`/`CHANGELOG.md`), `--debug-pod`
collects the same OS-level metrics via a temporary `busybox` Pod per node
instead - the same image and general approach (`kubectl debug node
--image=busybox`) the DX O2 installer's own NFS-checker tooling already
uses, so the image is often already cached on every node. This is the one
exception to "no Pod is ever deployed", so it's opt-in and deliberately
constrained:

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
- **Permissions checked upfront**: `--debug-pod` needs `create`/`exec`/
  `delete` on Pods (unlike the rest of this tool, which only ever needs
  `get`) - this is verified once via the standard, read-only `kubectl
  auth can-i` self-check before touching any node, so a missing
  permission is diagnosed clearly in one place instead of as N confusing
  per-node failures; the run falls back to SSH/kubectl-only metrics if
  the check fails.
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

### Cluster node map

Every run ends with a plain-ASCII, at-a-glance layout of the cluster, e.g.:

```
+--------------------------+ +--------------------------+ +--------------------------+
| nuc1 (control-plane)     | | nuc2 (control-plane)     | | kingdel1 (control-plane) |
| CPU   [#-----------]   8%| | CPU   [#-----------]   5%| | CPU   [#-----------]   9%|
| MEM   [##----------]  18%| | MEM   [#-----------]   8%| | MEM   [###---------]  24%|
| DISK  [##########--]  84%| | DISK  [##########--]  84%| | DISK  [#####-------]  45%|
| steal:0%    ssh:ok       | | steal:0%    ssh:ok       | | steal:0%    ssh:ok       |
+--------------------------+ +--------------------------+ +--------------------------+
```

Bars are `[####----]` used-vs-free against allocatable (CPU/Mem) or disk
capacity, coloured green/yellow/red using the same thresholds as the rest
of the report. Deliberately plain 7-bit ASCII (`+ - | #`), not Unicode
box/block characters, so column alignment can't be thrown off by locale or
font - and no colour codes reach `summary.md`, only `summary.txt`/console.

### How it works

1. Auto-discovers cluster nodes via `kubectl get nodes` - no IP address is
   ever hard-coded. You supply one entry-point host (the API
   server/VIP/bastion) as the first argument; it's used to sanity-check
   your kubeconfig and as an SSH jump-host fallback.
2. Auto-discovers the NFS backend(s) in use from `PersistentVolume`
   specs.
3. Pulls cluster-level utilization from `kubectl top` (metrics-server).
4. Optionally SSHes into every discovered node (and any dedicated NFS
   storage host) to collect OS-level detail that `kubectl` cannot see:
   load average, memory, disk usage, disk I/O (`iostat`), NFS I/O
   (`nfsiostat`), CPU steal time (`vmstat`), and recent kernel
   hung-task/OOM log lines. SSH is entirely optional (`--skip-ssh`) - the
   tool degrades gracefully to kubectl-only figures without it. Nodes
   that resolve to the machine the script is already running on (a
   colocated bastion/NFS host, for example) are collected directly, with
   no SSH hop at all. `--debug-pod` (see above) collects the same
   OS-level detail via a temporary Pod instead of SSH.
5. Renders an ASCII "cluster node map" - one fixed-width box per host with
   CPU/Mem/Disk usage bars, CPU steal% and SSH reachability, several per
   row - for a one-glance view of the whole cluster's layout and load.
6. Writes a Markdown summary (`summary.md` - renders cleanly everywhere,
   including plain-text viewers on Windows, unlike the colourized
   `summary.txt`/terminal output), a CSV (for trending across repeated
   runs as agents are added), and full raw per-host output.

### Requirements

- `kubectl`, configured against the target cluster, on the machine
  running this script.
- Optional: `ssh` with existing key-based access to the nodes, for the
  OS-level metrics. **Root is not required** - it defaults to whoever
  runs the script, and almost everything collected (`uptime`, `free`,
  `df`, `vmstat`, `mpstat`, `iostat`, NFS mount stats) works as any
  regular user; only the kernel hung-task/OOM check needs root or
  `systemd-journal`/`adm` group membership, and degrades to `NA` (never
  a misleading `0`) without it. Missing/optional remote tools (`sysstat`,
  `nfs-utils`, etc.) are detected and reported per host - the script
  never installs anything, on the local machine or on any node.
- Optional: for `--debug-pod`, permission to create/exec/delete Pods in
  the target namespace (checked upfront - see above) instead of SSH.

### Usage

```sh
cp dxo2_infra_eval.conf.example dxo2_infra_eval.conf   # optional, adjust as needed
./dxo2_infra_eval.sh <api-server-or-bastion-fqdn-or-ip> [options]
./dxo2_infra_eval.sh <api-server-or-bastion-fqdn-or-ip> --debug-pod   # SSH-free alternative
./dxo2_infra_eval.sh --help
```

See `QUICKSTART.md` for a walk-through.

### Limitations

This is a single point-in-time snapshot, not continuous monitoring. To
actually evaluate a trend as agents are added, run it repeatedly (e.g. on
a schedule the cluster operator sets up) and compare `nodes.csv` across
runs. Some figures (NFS RTT, iostat `%util`) are parsed best-effort from
tool output whose exact column layout varies by OS/package version -
always cross-check the full raw output under `raw/<host>.log` before
drawing conclusions.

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

### Safety model - this is READ-ONLY

- Only `kubectl get` is ever issued for data collection - no
  create/patch/delete/exec, nothing that changes cluster state.
- `kubectl logs` is only used if you explicitly pass `--logs-tail <N>`,
  and only against pods already classified unhealthy - still read-only,
  just opt-in.

### How it works

1. Verifies kubectl connectivity (same entry-point sanity-check as
   `dxo2_infra_eval.sh`) and that the namespace exists.
2. Collects every pod's phase/ready-ratio/restarts and classifies it
   OK/WARN/CRIT, grouped by the component-name heuristic above.
3. Collects Deployment/StatefulSet/DaemonSet rollout status (ready vs.
   desired replicas) and PersistentVolumeClaim status (Bound/Pending/...).
4. Collects recent namespace Warning events.
5. If `--logs-tail <N>` was given, fetches the last N lines (current and,
   if available, previous-instance) of logs for every CRIT pod.
6. Writes the same dual `summary.txt`/`summary.md` report format as
   `dxo2_infra_eval.sh`, plus a `pods.csv` for trending, and exits 3 if
   any unhealthy pod was found (0 if all healthy, 2 if the cluster or
   namespace couldn't be reached).

### Requirements

- `kubectl`, configured against the target cluster, on the machine
  running this script. Nothing else - no `ssh`, no `jq`.

### Usage

```sh
cp dxo2_services_check.conf.example dxo2_services_check.conf   # optional, adjust as needed
./dxo2_services_check.sh <api-server-or-bastion-fqdn-or-ip> [options]
./dxo2_services_check.sh <api-server-or-bastion-fqdn-or-ip> -n dxi --logs-tail 50
./dxo2_services_check.sh --help
```

See `QUICKSTART.md` for a walk-through.

## Files

| File | Purpose |
| --- | --- |
| `dxo2_infra_eval.sh` | Hardware/load evaluation script |
| `dxo2_infra_eval.conf.example` | Config template - copy to `dxo2_infra_eval.conf` (git-ignored) to override defaults |
| `dxo2_infra_eval_reports/<timestamp>/` | Generated output: `summary.md`, `summary.txt`, `nodes.csv`, `run.log`, `raw/<host>.log` |
| `dxo2_services_check.sh` | DX O2 service health check script |
| `dxo2_services_check.conf.example` | Config template - copy to `dxo2_services_check.conf` (git-ignored) to override defaults |
| `dxo2_services_check_reports/<timestamp>/` | Generated output: `summary.md`, `summary.txt`, `pods.csv`, `run.log`, `<pod>.log` (only if `--logs-tail` used) |
| `QUICKSTART.md` | Minimal steps to run both tools |
| `CHANGELOG.md` | Dated history of changes |
