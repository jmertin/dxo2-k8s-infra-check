# DX O2 Infrastructure Evaluation

`dxo2_infra_eval.sh` is a read-only Bash tool that collects a point-in-time
snapshot of CPU, memory, disk usage, disk I/O and NFS I/O across a running
DX Operational Observability (DX O2) on-prem Kubernetes cluster. It exists
to help answer one question: **does the current hardware (running on a
VMware/ESX cluster) have headroom to absorb additional monitored agents
over time, or is it already under pressure?**

It was written against a production DX O2 on-prem deployment running on a
VMware/ESX cluster, with NFS-backed persistent storage, and against the
official Broadcom documentation:

- DX O2 SaaS agents: https://techdocs.broadcom.com/us/en/ca-enterprise-software/it-operations-management/dx-apm-agents/SaaS.html
- DX O2 on-prem 26.1: https://techdocs.broadcom.com/us/en/ca-enterprise-software/it-operations-management/dx-operational-observability-onprem/26-1.html

## Why this exists

Running this platform on a VMware/ESX cluster instead of bare metal can
introduce hypervisor/CPU contention under sustained load. The script
therefore treats **CPU steal time** and **kernel hung-task /
NFS-not-responding / OOM-killer log lines** as first-class metrics, not an
afterthought, alongside the usual CPU/memory/disk/NFS utilization figures.

## Safety model - this is READ-ONLY

The cluster this was built for is in production. The script is designed
so it can never impact it:

- No synthetic benchmark is ever run (no `fio`, `dd`, `iperf`, and
  specifically **not** the DX O2 installer's own `dxi-fio-*` NFS load
  test tools).
- No Pod, DaemonSet or Job is ever deployed on the cluster (`kubectl debug
  node` is deliberately not used, to avoid adding any scheduling load).
- No package is ever installed and no file is ever written on any node.
- Every remote command is a standard, low-overhead, read-only OS
  monitoring utility (`uptime`, `free`, `df`, `vmstat`, `mpstat`,
  `iostat`, `nfsiostat`, `journalctl -k`), sampled a handful of times
  over a couple of seconds.

## Cluster node map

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

## How it works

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
   tool degrades gracefully to kubectl-only figures without it.
5. Renders an ASCII "cluster node map" - one fixed-width box per host with
   CPU/Mem/Disk usage bars, CPU steal% and SSH reachability, several per
   row - for a one-glance view of the whole cluster's layout and load.
6. Writes a Markdown summary (`summary.md` - renders cleanly everywhere,
   including plain-text viewers on Windows, unlike the colourized
   `summary.txt`/terminal output), a CSV (for trending across repeated
   runs as agents are added), and full raw per-host output.

## Requirements

- `kubectl`, configured against the target cluster, on the machine
  running this script.
- Optional: `ssh` with existing key-based access to the nodes, for the
  OS-level metrics. Missing/optional remote tools (`sysstat`,
  `nfs-utils`, etc.) are detected and reported per host - the script
  never installs anything, on the local machine or on any node.

## Usage

```sh
cp dxo2_infra_eval.conf.example dxo2_infra_eval.conf   # optional, adjust as needed
./dxo2_infra_eval.sh <api-server-or-bastion-fqdn-or-ip> [options]
./dxo2_infra_eval.sh --help
```

See `QUICKSTART.md` for a walk-through.

## Files

| File | Purpose |
| --- | --- |
| `dxo2_infra_eval.sh` | The evaluation script |
| `dxo2_infra_eval.conf.example` | Config template - copy to `dxo2_infra_eval.conf` (git-ignored) to override defaults |
| `dxo2_infra_eval_reports/<timestamp>/` | Generated output: `summary.md`, `summary.txt`, `nodes.csv`, `run.log`, `raw/<host>.log` |
| `QUICKSTART.md` | Minimal steps to run the tool |
| `CHANGELOG.md` | Dated history of changes |

## Limitations

This is a single point-in-time snapshot, not continuous monitoring. To
actually evaluate a trend as agents are added, run it repeatedly (e.g. on
a schedule the cluster operator sets up) and compare `nodes.csv` across
runs. Some figures (NFS RTT, iostat `%util`) are parsed best-effort from
tool output whose exact column layout varies by OS/package version -
always cross-check the full raw output under `raw/<host>.log` before
drawing conclusions.
