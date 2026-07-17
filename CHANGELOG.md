# Changelog

2026-07-13 @ 12:10 - Initial version of `dxo2_infra_eval.sh`: read-only
infrastructure evaluation tool for the DX O2 on-prem cluster. Auto-discovers
nodes and NFS backends via kubectl (no hard-coded IPs), collects
CPU/memory/disk/disk-I/O/NFS-I/O metrics via `kubectl top` and optional SSH
to each node, with CPU steal-time and kernel hung-task/OOM detection called
out explicitly to catch VMware/ESX hypervisor-contention behavior. Added
supporting `dxo2_infra_eval.conf.example`, `README.md`, `QUICKSTART.md`, and
`.gitignore`.

2026-07-13 @ 12:46 - Fixed several bugs found by live-testing against a real
k3s cluster (IFS/read parsing crash, unguarded grep/getent under
set -e+pipefail, remote command flattened/mis-parsed by ssh, kubectl-top
sort not actually sorting, CPU steal-time column misdetection, comma-broken
CSV load-average field). Added `--ssh-domain`/`-d` to try
`<node-name>.<domain>` before a node's InternalIP.

2026-07-13 @ 13:05 - Removed references to the specific engagement/site
name and the local deployment notes used to set initial context; the
script and docs now describe the environment generically.

2026-07-13 @ 13:45 - Added a `summary.md` Markdown report alongside the
existing colourized `summary.txt`, since the latter embeds raw ANSI escape
codes that display as garbage in plain-text viewers (e.g. Notepad on
Windows). `summary.md` has no colour codes and renders the same content as
proper Markdown tables/code blocks.

2026-07-13 @ 16:30 - Added an ASCII "cluster node map": one fixed-width box
per host (built from the already-collected `nodes.csv` data) with CPU/Mem/
Disk usage bars, CPU steal% and SSH reachability, several per row, coloured
with the same warn/crit thresholds used elsewhere. Plain 7-bit ASCII on
purpose (no Unicode box-drawing) so it can't be misaligned by locale/font;
included in the console/`summary.txt` output with colour, and in
`summary.md` as a colour-stripped fenced code block. Refactored
`colourize_pct()` to share a new `colour_for()` helper with the map.

2026-07-13 @ 17:10 - Added `dxo2_services_check.sh`: a new, self-contained,
read-only companion script that checks whether the DX O2 (DXI) application
services already deployed in a namespace (default `dxi`, prompted for
interactively if omitted and not overridden) are actually healthy -
pod status/restarts/waiting-reasons, Deployment/StatefulSet/DaemonSet
rollout status, PVC status, and recent Warning events, with optional
read-only log fetch (`--logs-tail`) for unhealthy pods only. Consulted
Broadcom's "Cluster Management > Services" docs page, which documents a
UI-only health view (NASS, Metadata, TAS, States, Card, Tracestore,
CloudGW, ACC, Tenants, ...) with no published kubectl labels/selectors;
since that naming can't be verified and no real DX O2 cluster was
available to test against, health classification is based on universal
Kubernetes signals instead, with pod-to-"component" grouping via a
generic (not DX-O2-specific) naming heuristic clearly called out as such
in the report. Validated end-to-end against hand-built synthetic
`kubectl` mocks covering healthy/warning/critical pods, rollout states,
PVCs, warning events, an empty namespace, and a missing namespace - not
yet run against a real DX O2 deployment. Added supporting
`dxo2_services_check.conf.example`; updated `README.md`, `QUICKSTART.md`,
and `.gitignore`.

2026-07-15 @ 14:35 - Fixed bugs found from a real DX O2 cluster run
(session logs dropped in `dump/`):

- `dxo2_infra_eval.sh`: when run directly on the bastion/NFS host with
  that same hostname as the entry point, the SSH jump-hop fallback (`-J`
  through the entry point) was pointlessly jumping through itself, and on
  this cluster that path surfaced a stray interactive `password:` prompt
  despite `BatchMode=yes` (a known rough edge with ProxyJump's second-hop
  auth in some OpenSSH builds) - the script would sit there until each of
  the 9 nodes timed out instead of finishing. Added `is_entry_host_local()`
  to skip the jump fallback outright when the entry point is this same
  machine, and hardened `SSH_OPTS` with `PasswordAuthentication=no` and
  `KbdInteractiveAuthentication=no` as defense-in-depth so no SSH attempt
  from this script can ever block on interactive input, regardless of
  cause.
- `dxo2_infra_eval.sh`: "Currently used CPU/Mem" showed a misleading
  "0 cores (0.0%)" when metrics-server wasn't installed on the cluster
  (a real, valid state - not "measured and idle"). Now shows `NA` in that
  case, in both `summary.txt`/console and `summary.md`.
- `dxo2_services_check.sh`: a Deployment/StatefulSet/DaemonSet
  deliberately scaled to 0/0 replicas (e.g. an unused Elasticsearch tier)
  was flagged WARN; 0/0 is now correctly treated as OK, distinct from a
  genuinely down `N/0` ready state which stays CRIT.

All three fixes verified against hand-built `kubectl` mocks reproducing
the exact observed scenario (self-hosted entry point, no metrics-server,
0/0 workloads) before committing. Real cluster run itself validated the
services-check component-name heuristic well: 137 pods / 125 components,
several matching the DX O2 UI service names directly (e.g.
`apmservices-nass-001`, `apmservices-tas-001`, `apmservices-tracestore-001`
≈ NASS, TAS, Tracestore).

2026-07-15 @ 16:05 - The user later provided the full report directory
from that same run (not just pasted console logs). Replaying the exact
node/entry-point topology through the fixes above (via hand-built
`kubectl`/`hostname` mocks) surfaced a second, more fundamental hang: the
NFS storage host in this architecture is colocated with the entry point
(`s-ddcb-mon-nfs01` is both), and `getent hosts <name>` on an unresolvable
name has no timeout at all in this script - observed hanging 60s+ (the
resolver's own retry/backoff window, unrelated to any SSH ConnectTimeout).
This affected all three `getent hosts` call sites, not just the NFS one.

- Added `resolve_host_ip()`, wrapping every `getent hosts` lookup in
  `timeout 3` (degrading to empty/no-op if `timeout` itself is missing) -
  replaces the three previous inline `getent | awk | head` call sites.
- Generalized the earlier `is_entry_host_local()` into `is_host_local()`
  and used it in `detect_ssh_mode()` to add a new `local` SSH mode: if the
  probed host itself (not just the entry point) resolves to this machine,
  skip SSH entirely (both direct and jump) and run the probe script
  directly via `bash -s` - no network hop, no hang risk, and it actually
  gathers real data instead of leaving that host `n/a`. `remote_exec()`/
  `remote_exec_script()` and the log line in `collect_host_metrics()`
  updated accordingly; the entry-point-is-local notice moved to a single
  upfront log line in `main()` rather than a side effect of the (now
  side-effect-free) `is_host_local()` query function.

Verified via a full replay of the real cluster's exact node topology
(9 nodes + colocated NFS host) through hand-built `kubectl`/`hostname`
mocks: previously hung for the full 60s test timeout, now completes in
~50s (bounded by 9 × 5s ConnectTimeout for the genuinely-unreachable
nodes) and correctly collects real local data - load average, memory,
disk usage, steal time - for the colocated host.

2026-07-17 @ 11:40 - The user then supplied the report directory from a
run with the above fixes applied. The colocated NFS/bastion host no
longer hung, and its raw log had real `free`/`df`/`vmstat` output - but
its node-map card still showed CPU and Mem as blank/`n/a`, same as the
genuinely-unreachable nodes. Root cause: the node map's CPU/Mem bars read
`kubectl_cpu_pct`/`kubectl_mem_pct` (from `kubectl top`), which is `NA`
cluster-wide since this cluster has no metrics-server - even for the one
host with full OS-level data sitting unused in the same CSV row. There
was also no OS-level CPU utilization figure at all (only steal%, never
overall busy%).

- Added an `os_cpu_used_pct` column (100 - vmstat's `id`/idle%, located
  by header position the same way `steal_pct` already is, so it isn't
  thrown off by procps-ng version differences) - new `nodes.csv` column
  between `load_avg` and `os_mem_used_pct`.
- Switched the node map's CPU/Mem bars to read `os_cpu_used_pct`/
  `os_mem_used_pct` instead of the kubectl-top columns, matching how
  Disk/steal already work: OS-level data collected directly on/via each
  host, independent of metrics-server. `kubectl_cpu_pct`/`kubectl_mem_pct`
  remain in the CSV as separate reference columns.
- `render_node_card()`'s SSH-mode footer showed a yellow "ssh:n/a" for the
  new "local" mode even when full real data was collected; now shows a
  green "local" label.

Validated the new `os_cpu_used_pct` parsing against the actual `vmstat`
text captured in the user's dump (a slightly different column layout than
earlier synthetic tests - no `gu` column on this system) before committing,
and re-ran the full mixed local+unreachable-node scenario end to end to
confirm the CSV, node map, and `summary.md` (still ANSI-clean) all agree.

2026-07-17 @ 12:20 - Added `--debug-pod`: an SSH-free alternative for
per-node OS-level metrics, prompted by `dump/DXO2_data_collection.md`
which documents `kubectl debug node --image=busybox` (the same image the
DX O2 installer's own NFS-checker tooling already uses) as a way to reach
node-level data without SSH. Off by default - SSH remains the default
collection path since it never touches the cluster scheduler at all.

- Creates one short-lived, non-privileged Pod per node (`allowPrivilegeEscalation: false`, all capabilities dropped, host `/` mounted
  read-only at `/host`, 10m CPU/16Mi memory request), execs the probe
  script into it over stdin (the same "pipe to `sh -s`" approach already
  used for SSH, for the same remote-argument-flattening reasons), then
  deletes it immediately. Every created Pod is also tracked in
  `CREATED_DEBUG_PODS` for a best-effort cleanup pass on exit (folded
  into the existing combined `cleanup_on_exit` trap alongside the SSH
  ControlMaster socket dir), and `activeDeadlineSeconds` on the Pod
  itself is an independent second safety net.
- Added `check_debug_pod_permissions()`: unlike the rest of this
  read-only tool, `--debug-pod` needs create/exec/delete on Pods -
  checked once upfront via `kubectl auth can-i` so a missing permission
  is diagnosed in one place, with automatic fallback to SSH/kubectl-only
  metrics, rather than N confusing per-node failures.
- New `build_debug_pod_probe()`: a plain-POSIX-sh probe (busybox's `ash`
  doesn't support all bashisms) reusing the exact same `###MARKER###`
  format as the SSH probe wherever the underlying data is genuinely
  compatible (`###UPTIME###`, `###FREE###`, `###HUNGTASK###`/`###OOM###`
  via `dmesg` - busybox has no `journalctl`), so the existing
  `parse_section()`-based parsing needed no changes for those. CPU/steal
  is the one case that isn't reused as-is: busybox has neither `vmstat`
  nor `mpstat`/`sysstat`, so it's computed directly from two `/proc/stat`
  samples and reported under its own honest `###CPUSTAT### idle=NN
  steal=NN` marker instead of faking a `vmstat`-shaped table just to fit
  the existing parser - `collect_host_metrics()` branches on
  `ssh_mode=="debug-pod"` to read it.
- Made the disk-usage parser scan every field for a bare `NN%` token
  instead of assuming a fixed column index - busybox's `df -h` (no `-T`
  support) and the SSH path's `df -hT` put the `Use%` column in
  different positions, and this one parser now handles both without a
  mode-specific branch. Improves the existing SSH path too, not just the
  new one.
- `render_node_card()` shows a green "debug-pod" label in the SSH-mode
  footer, matching the "local" label treatment.
- Only applies to actual cluster nodes, passed through a new 7th
  `collect_host_metrics()` parameter - the dedicated NFS storage host
  (not a cluster member) always uses SSH/local regardless of
  `--debug-pod`.

Verified end to end with hand-built `kubectl` mocks covering all three
outcomes: full success (mocked pod lifecycle actually execs the real
probe script under `dash` for a genuine POSIX-compatibility test,
confirmed correct CPU/Mem/load-average values, and exactly one pod
create+delete), the Pod never reaching `Running` (graceful fallback to
kubectl-only, pod still deleted), and RBAC denied (clean one-time
diagnostic, automatic fallback, no per-node spam). The probe script
itself was also run standalone under `dash` (a strict POSIX shell,
closer to busybox's `ash` than bash) against this machine's real
`/proc` to confirm portability before wiring it into the mocks. Added
`COLLECT_VIA_DEBUG_POD`/`DEBUG_POD_IMAGE`/`DEBUG_POD_NAMESPACE`/
`DEBUG_POD_TIMEOUT_SECONDS` to `dxo2_infra_eval.conf.example`; updated
`README.md` and `QUICKSTART.md` with the full safety model and
troubleshooting guidance.

2026-07-17 @ 12:35 - The user asked whether root SSH access is actually
required, correctly suspecting it usually isn't and often isn't even
available on hardened clusters. Checked every command the SSH probe
runs: `uptime`, `free`, `df`, `vmstat`, `mpstat`, `iostat`, NFS mount
stats all work as any regular user - only `journalctl -k`/`dmesg` (the
kernel hung-task/OOM check) need root or `systemd-journal`/`adm` group
membership, and that already degraded gracefully.

- `SSH_USER` now defaults to `$(id -un)` (whoever runs the script)
  instead of a hard-coded `"root"`. `-u`/`--ssh-user` still overrides it
  for a dedicated ops/monitoring account.
- Refactored the hung-task/OOM check in both `build_remote_probe()`
  (SSH) and `build_debug_pod_probe()` (busybox, where dropping all
  capabilities has the same practical effect on `dmesg`) to fetch the
  kernel log once and distinguish "checked, found nothing" from
  "couldn't read it" (permission denied, or journalctl's common
  non-fatal "not seeing messages from other users"/"no journal files"
  hints) - the latter now surfaces as `NA` in `nodes.csv` and a one-time
  `log_warn` explaining why, rather than a bare `0` that could be
  misread as "confirmed healthy."
- Guarded the `hung_n -gt 0`/`oom_n -gt 0` checks with a numeric regex
  first, since `[[ "NA" -gt 0 ]]` would otherwise print a bash "integer
  expression expected" error to stderr.

Verified via a full integration run (through `collect_host_metrics()`'s
real "local" collection path, using a fake `journalctl` that emits the
common "No journal files were found." non-root hint) confirming
`hung_task_events`/`oom_events` correctly show `NA` with a clear warning,
and confirmed `id -un` (not root) is now genuinely what gets used by
default. Also re-verified the busybox probe's equivalent path standalone
under `dash` with a fake permission-denied `dmesg`. Updated
`dxo2_infra_eval.conf.example`, `README.md` and `QUICKSTART.md` to state
plainly that root is not required and explain the one real exception.

2026-07-17 @ 13:05 - Made `--debug-pod` the default collection method,
added a third node-description/pod-allocation fallback tier, and fixed
two latent unit-conversion bugs surfaced while building it.

- `COLLECT_VIA_DEBUG_POD` now defaults to `1`; added `--ssh` to opt back
  into SSH for a run. `check_prerequisites()`'s "ssh not found" early-out
  only fires for `--ssh` mode now - debug-pod needs no local ssh binary
  at all. The RBAC-fallback point in `main()` also now checks for a
  missing `ssh` binary and skips straight to Tier 3 (see below) instead
  of attempting per-node SSH connections that would only ever fail with
  "command not found".
- `DEBUG_POD_IMAGE` (already configurable, just not obviously so) is now
  documented prominently in `dxo2_infra_eval.conf.example` with a
  concrete private-registry example, since air-gapped clusters can't
  necessarily pull plain `busybox` from Docker Hub.
- Added a third collection tier: when neither debug-pod nor SSH works for
  a node, CPU/Mem/Storage now fall back to the node's own Kubernetes
  description via `kubectl` alone - allocatable capacity, and the sum of
  what pods scheduled there currently *request* - instead of blank `NA`.
  Added `collect_pod_resource_totals()` (one `kubectl get pods
  --all-namespaces` call, grouping container resource requests by
  `spec.nodeName`) and extended `discover_nodes()` to also capture
  ephemeral-storage capacity/allocatable, plus by-name lookup maps for
  convenient access from the fallback code.
- Added a "Per-node allocated pod resources" report section (always
  populated, independent of the other tiers) showing this same data
  per node with pod counts.
- New `metrics_source` column in `nodes.csv` (`measured`/`allocated`/
  `unavailable`) and a new `alloc` node-map/`ssh_mode` label, so a
  Tier 3 value is never mistaken for a real OS measurement - the
  console/`summary.txt`/`summary.md` output spells out "(allocated by
  pods, NOT measured)" too. Renamed `os_cpu_used_pct`/`os_mem_used_pct`/
  `disk_max_used_pct` to `cpu_used_pct`/`mem_used_pct`/`disk_used_pct`
  since the values are no longer exclusively OS-sourced.
- Fixed `to_millicores()`: `${v%%.*}`-style integer truncation silently
  rounded decimal core requests like `"0.5"` down to `0` millicores.
  Node capacity/allocatable never uses decimal notation so this never
  showed up before, but pod resource *requests* commonly do.
- Fixed `to_mib()`: it only understood `Ki`/`Mi`/`Gi` suffixes (always
  true for node capacity/allocatable) and would pass anything else
  through unconverted, which crashes bash arithmetic once summed. Pod
  requests can legitimately use decimal-SI units (`M`/`G`) or plain
  bytes, both now handled (and made to degrade to `0` rather than
  crash on anything still unrecognised).
- Made the disk-usage percentage fallback also cover ephemeral-storage
  requests, since the user asked for CPU, Memory, **and** Storage to get
  the node-description treatment, not just the first two.

Verified: both unit-conversion fixes against a battery of realistic
pod-request formats; the full three-tier fallback chain end to end
(RBAC-denied + `--skip-ssh` forcing Tier 3, with hand-calculated
expected percentages matching exactly); a successful debug-pod run with
metrics-server also available, confirming the new `nodes.csv` schema and
node map together; and `--debug-pod-image` threading through correctly
from both the CLI flag and the config file into the actual created Pod
manifest.
