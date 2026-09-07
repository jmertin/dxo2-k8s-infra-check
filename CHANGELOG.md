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

2026-07-17 - Fixed `--debug-pod` disk usage (`disk_used_pct`) always
showing `NA`, reported after real-cluster testing.
- Root cause: the shared disk-usage parser had `NR==1 { next }`, which
  blindly discards the first line of the `###DF###` section on the
  assumption it's always a real `df` header row. True for the SSH path
  (`df -hT` always prints one), but not for `--debug-pod`: if `df -h
  /host` fails or produces no rows in that busybox container, the
  section contains only the always-emitted "(host root filesystem
  only...)" annotation line, which `NR==1` discarded before any `%`
  token could ever be scanned - so disk usage silently showed `NA` even
  in cases where it should not have. Removed the positional skip
  entirely: the header's own `Use%` field never matches the parser's
  numeric-only `NN%` regex, so no header-skip was actually needed to
  begin with.
- Also hardened `build_debug_pod_probe()`'s DF section: falls back from
  `df -h /host` to plain `df /host` if the `-h` output has no `%` token
  at all (covers busybox builds where `-h` isn't supported), and now
  only prints the "(host root filesystem only...)" annotation when `df`
  actually produced usable output - a genuine failure prints a clear
  `MISSING: ... is /host actually mounted?` diagnostic (with the
  underlying df error) instead of a silent, misleading `NA`.
- Broadened the percentage regex to also match decimal `Use%` values
  (`42.5%`), not just whole-number ones.

Verified under `dash` end-to-end (probe snippet -> `parse_section` ->
awk parser) against three simulated busybox behaviours: normal
`df -h` success, `-h` unsupported (fallback to plain `df`), and a
`/host` mount failure - correct `disk_used_pct` in the first two cases,
honest `NA` (with a diagnostic in the raw log) in the third.

2026-07-20 - Added automatic per-host SSH fallback for OS-level metrics,
reported after the NFS server came back with no data collected at all.
- Root cause: `collect_host_metrics()` only tried SSH for a k8s node
  when debug-pod wasn't attempted in the first place (`--ssh`/
  `COLLECT_VIA_DEBUG_POD=0`). If debug-pod *was* attempted and failed for
  an individual node (a taint, a PodSecurity policy, an air-gapped image
  pull - none of which the one-time upfront RBAC check catches), that
  node dropped straight to Tier 3 (node-description/allocation) with no
  SSH attempt at all. For the dedicated NFS server specifically - which
  isn't a schedulable cluster node, so debug-pod never even applies -
  SSH was always the only method tried, but `check_prerequisites()` only
  checked for the `ssh` binary's presence when `--ssh` was passed
  (`COLLECT_VIA_DEBUG_POD -eq 0`); with debug-pod as the default, a
  missing `ssh` binary on the machine running this script went
  completely unflagged, so every SSH attempt for that host failed
  silently, with no data and no explanation.
- Fixed both: `collect_host_metrics()` now falls back to SSH (as the
  current user, never assumed root - same as always) whenever debug-pod
  either wasn't attempted or failed for that specific host, before
  dropping any further to Tier 3/unavailable. `check_prerequisites()`
  now checks for the `ssh` binary whenever `SKIP_SSH` isn't set,
  regardless of which method is the default for the run, since SSH is
  now always a live fallback path, not just an opt-in alternative.
- Updated `--help`, `README.md`, and `QUICKSTART.md` to describe SSH as
  the automatic per-host second tier (and the only tier for non-k8s
  hosts like the NFS server) rather than something only used under
  `--ssh`.

Verified by sourcing the script as a library (stripping the trailing
`main "$@"` call) and driving `collect_host_metrics()` directly against
hand-built fake `ssh`/`fetch_debug_pod_probe` functions across four
cases: debug-pod success (confirms SSH is never even attempted), debug-
pod failure with SSH success (confirms the new fallback fires and
produces measured data), debug-pod failure with SSH also unreachable
(confirms correct cascade to Tier 3 allocation data), and a non-k8s host
with no `k8s_node` at all (confirms the pre-existing NFS-server SSH path
is unchanged).

2026-07-20 - Added `--anonymize`: replaces real node/IP/NFS-server
identifiers with plain `node1`, `node2`, ... labels across the report,
for customers who don't want real hostnames in shared output.
- Analyzed where real identifiers appear across the tool's output: k8s
  node names/InternalIPs/SSH_DOMAIN-based FQDNs (discovered via kubectl),
  NFS server hostnames and their resolved IPs (discovered via PV specs
  and `getent`), and - subtly - real hostnames embedded *inside* another
  host's own raw command output (e.g. an NFS mount source line naming a
  different real server than the one that log belongs to). All of these
  needed covering, not just the obvious `nodes.csv` "node" column.
- Implementation: a single real-string -> anon-id map (`REDACT_MAP`),
  built as each host is discovered (`discover_nodes()`,
  `discover_nfs_targets()`, and the NFS collection loop's resolved-IP
  lookup), applied via one `redact()` function wired into every output
  boundary - `report()`, `md()`, `log_info/ok/warn/err`,
  `write_csv_row()`, and the two `raw/<host>.log` write sites (both
  filename and content) - rather than touched into the dozens of
  individual call sites that build messages containing a real name/IP.
  Substitution is longest-key-first literal substring replacement (no
  regex-escaping needed for dots in IPs/FQDNs), so a real identifier gets
  redacted everywhere it appears, including inside another host's raw
  log content. Zero overhead and zero behaviour change unless
  `--anonymize` is passed.
- The person running the tool still needs to answer "what is `node13`,
  really?" when asked - so a lookup table (`write_anon_map_file()`) is
  written to a NEW directory, `dxo2_infra_eval_node_maps/`, deliberately
  a sibling of `dxo2_infra_eval_reports/` rather than nested inside a
  timestamped report directory, so the report itself stays safe to hand
  off while the file that reverses the anonymization never travels with
  it. `chmod 600`'d, and added to `.gitignore`. Overridable via
  `--anon-map-dir`; label prefix overridable via `--anon-prefix`
  (config: `ANONYMIZE_HOSTNAMES`, `ANON_MAP_DIR`, `ANON_PREFIX`).
- Deliberately out of scope: the entry-point host supplied on the CLI
  (operator-known input, not something this tool introduces) and the SSH
  username - only identifiers this tool itself discovers are anonymized.
- Updated `--help`, `README.md`, `QUICKSTART.md`,
  `dxo2_infra_eval.conf.example`, and `.gitignore`.

Verified by sourcing the script as a library (as in the SSH-fallback
fix above) with a faked `kube()` and `fetch_debug_pod_probe()`: node and
NFS discovery both produced correctly anonymized console/log output and
a correctly grouped, version-sorted, `chmod 600` mapping file; a full
`collect_host_metrics()` run confirmed the CSV row, the raw log
filename, AND - the case most worth stress-testing - a fabricated NFS
mount line inside one node's raw log referencing a SECOND real node's
hostname, which was correctly relabelled too; a control run with
`--anonymize` unset (default) confirmed zero behaviour change.

2026-07-20 - When a `--debug-pod` step fails, the run.log warning and the
host's raw log now show the exact command that was attempted (and what
kubectl/the pod said back), not just "it failed".
- `create_debug_pod()` now builds the Pod manifest into a variable first
  (instead of piping a heredoc straight into `kubectl create -f -` with
  output thrown away) and captures kubectl's combined stdout/stderr,
  so a failure can be explained instead of just noted.
- `fetch_debug_pod_probe()`'s three failure points (create, wait-for-
  Ready timeout, exec) each now log the specific command attempted to
  run.log, and also emit a fuller diagnostic - command, full manifest
  sent, and kubectl/pod output - to stdout on failure. That diagnostic
  ends up prepended to the host's `raw/<host>.log` (ahead of whatever
  the SSH fallback or Tier 3 description ultimately produces), so it
  survives even when a later tier succeeds and would otherwise have
  silently overwritten the only record of what the debug-pod attempt
  actually ran into.
- Found and fixed a related bug while wiring this up: a failed `kubectl
  exec` never actually made `fetch_debug_pod_probe()` return failure -
  it logged a warning but fell through to print whatever exec's stdout/
  stderr was (a kubectl error message) as if it were real probe data,
  so the caller treated it as a successful "measured" collection instead
  of falling back to SSH. Added the missing `return 1`.
- Design note: the failure diagnostic is returned via stdout, not a
  global variable - every caller invokes `fetch_debug_pod_probe()` as
  `raw="$(fetch_debug_pod_probe ...)"`, which runs in a subshell, so a
  plain global assigned inside it can never be read back by the caller.
  An earlier version of this fix used a global and silently produced an
  empty diagnostic every time until caught by the test below.

Verified by sourcing the script as a library, faking `kube()`'s
`create`/`get pod`/`exec`/`delete` responses, and driving all four
outcomes: create-failure (RBAC-style `Forbidden` error), Ready-timeout
(stuck in `Pending`), exec-failure (now correctly returns 1 and cascades
to SSH/Tier 3 instead of being treated as success), and a clean success
(confirming no failure block leaks into a good run). Also confirmed
`--anonymize` correctly redacts the node name/IP embedded throughout
the new diagnostic text (pod name, manifest, command line).

2026-07-20 - Fixed `--debug-pod` create always failing on a real
cluster, reported right after the command-logging change above finally
made the error visible: "metadata.name: Invalid value ...: a lowercase
RFC 1123 subdomain must consist of lowercase alphanumeric characters,
'-' or '.' ...".
- Root cause: `fetch_debug_pod_probe()` built the probe Pod's name as
  `dxo2-probe-$(sanitize_pod_name "$node")-${RUN_TS}` - `sanitize_pod_name()`
  was only ever applied to `$node`, while `$RUN_TS` (`date +%Y%m%d_%H%M%S`)
  contains an underscore, which Kubernetes object names don't allow. Every
  debug-pod create was therefore rejected by the API server - on every
  cluster, regardless of RBAC/PodSecurity/image - and always had been.
  Nobody noticed because `kubectl create`'s error output used to be piped
  to `/dev/null` (see the create_debug_pod() rework two entries above) -
  the run just silently fell back to SSH/Tier 3 every time, which looked
  enough like "it worked" that the underlying pod creation never actually
  succeeding went unnoticed until the new command-logging surfaced the
  real kubectl error.
- Fixed by sanitizing the WHOLE constructed name (`dxo2-probe-${node}-
  ${RUN_TS}`) through `sanitize_pod_name()` instead of just the node
  portion, so the RUN_TS underscore (or anything else non-RFC1123) gets
  turned into `-` regardless of format. Also strip a trailing `-` after
  the 250-character truncation, since truncation could otherwise land on
  a dash and produce the same class of invalid name.

Verified by simulating kubectl's own metadata.name regex validation in a
mock `kube create`, confirming the old pod-name construction was
rejected and the fixed one passes; then a full `collect_host_metrics()`
run through mocked create/wait/exec/delete confirmed a real end-to-end
successful debug-pod collection (`ssh_mode=debug-pod`, real disk/mem
figures) in both normal and `--anonymize` mode. (Along the way, ruled
out an apparent exec failure as a test-mock artifact - the mock wasn't
draining stdin before responding, triggering a real SIGPIPE/141 under
`pipefail` in the test harness only, not in the product code.)

2026-07-20 - Added an interactive password-prompt fallback for dedicated
NFS storage hosts, since key-based SSH to an NFS server is commonly
unavailable by design (unlike cluster nodes) - these hosts can hold
sensitive data and are routinely locked down/administered differently.
- `detect_ssh_mode()` now takes a `role` argument. When all three
  key-based attempts (preferred FQDN, IP, jump) fail AND `role` is
  `nfs-storage`, it retries the same three attempts once more using a
  new `SSH_OPTS_INTERACTIVE` option set (`_ssh_direct_interactive`/
  `_ssh_jump_interactive`) - identical to the normal `SSH_OPTS` except
  it drops `BatchMode=yes`/`PasswordAuthentication=no`/
  `KbdInteractiveAuthentication=no`, so ssh's own "Password:" prompt can
  reach the terminal instead of being rejected outright.
- Gated on two conditions so this can never turn into an unattended run
  hanging on a prompt nobody can answer: `role == "nfs-storage"` (never
  a k8s node - those are expected to be automatable) and `[[ -t 0 ]]`
  (a real controlling terminal on stdin - never a cron/CI run). A new
  `NFS_SSH_PASSWORD_PROMPT` config var (default `1`) / `--no-nfs-password`
  flag disables it explicitly for anyone who'd rather it never try.
- The interactive attempt reuses the SAME `ControlPath` as the normal
  `SSH_OPTS` (`ControlMaster=auto`/`ControlPersist=120`, already used
  throughout this tool) - once the password-authenticated connection is
  established, the actual data-collecting call right after (which still
  uses plain `SSH_OPTS`/`BatchMode=yes`) transparently rides that same
  multiplexed session rather than re-authenticating, so the password is
  only ever asked for once per NFS host per run, not once per SSH call.
- Updated `--help`, `README.md`, `QUICKSTART.md`, and
  `dxo2_infra_eval.conf.example`.

Verified by sourcing the script as a library with a fake `ssh` that
rejects anything carrying `BatchMode=yes` but succeeds otherwise
(simulating a server with key-based auth disabled but password auth
available), run under `script` to allocate a real pty so `[[ -t 0 ]]`
is genuinely true: confirmed the prompt fires and succeeds for
`role=nfs-storage`, is skipped entirely (no hang) with no tty attached,
is skipped entirely for a k8s node role even when attended, is skipped
when `NFS_SSH_PASSWORD_PROMPT=0`, falls through cleanly to `none` when
password auth also fails, and that `--anonymize` redacts the host
identifier in the prompt's own log line. The ControlMaster-reuse claim
for the follow-up data-collecting call itself is standard, well-
documented OpenSSH behavior (same `ControlPath` on both option sets) but
couldn't be exercised end-to-end here, since faking real SSH multiplexing
would require an actual sshd - worth confirming on a real NFS server
with password-only access during the next live test.

2026-07-20 - Added `--anonymize` to `dxo2_services_check.sh`, porting the
same design already shipped in `dxo2_infra_eval.sh` to this script's own
identifiers (component/workload/PVC names instead of node names/IPs).
- Same `redact()`/`REDACT_MAP`/`rebuild_redact_key_order()` machinery,
  wired into `report()`/`md()`/`log_info/ok/warn/err()` and a new
  `write_csv_row()` (replacing a direct `printf >>"$PODS_CSV"`).
  Registration happens in `register_component()` (pods),
  `collect_workloads()`, and `collect_pvcs()` - a workload whose name
  matches an already-registered component (the common case) reuses that
  id instead of minting a duplicate. Per-pod logs fetched via
  `--logs-tail` are anonymized in both filename and content, same
  pattern as `dxo2_infra_eval.sh`'s raw per-host logs.
- New flags `--anonymize`/`--anon-prefix`/`--anon-map-dir` (config:
  `ANONYMIZE_NAMES`, `ANON_PREFIX` default `component`, `ANON_MAP_DIR`
  default a `dxo2_services_check_anon_maps/` directory sibling to
  `dxo2_services_check_reports/`, git-ignored, `chmod 600`'d - same
  safety properties as the infra script's node map).
- Found and fixed a real bug while testing: the static
  `KNOWN_DXI_COMPONENTS` reference list (well-known public DX O2 chart
  names, not customer data) was getting silently mangled whenever a
  customer's real component name happened to collide with a substring of
  it (e.g. a real `oi-shared` component causing the reference list's own
  `oi-shared` token to be rewritten to that component's anon id too),
  since it was being printed through the same `report()`/`md()` that
  now redact everything. Added `report_raw()`/`md_raw()` - deliberate,
  named exceptions that skip `redact()` - for this one static,
  non-customer reference list only.
- Updated the script's own header comment, `--help`, `README.md`,
  `QUICKSTART.md`, `dxo2_services_check.conf.example`, and `.gitignore`.

Verified with a mocked `kubectl` (pods/deployment/statefulset/pvc/logs)
covering: a component with real name colliding with the static reference
list (confirmed the fix - list stays unredacted, `pods.csv`/console
correctly show the anon label instead); PVC and workload names correctly
reusing an existing component's anon id where applicable; per-pod log
content anonymized (a fetched log line referencing a real PVC name by
substring, confirmed redacted); a full run with `--anonymize` unset
confirming zero regression (real names throughout, unchanged exit code).

2026-07-23 - `dxo2_services_check.sh` now collects a `kubectl describe`
and the last 1000 log lines for every unhealthy pod by default, each
into its own directory under the report directory.
- Renamed `fetch_crit_pod_logs()` to `fetch_unhealthy_pod_diagnostics()`
  and broadened it from CRIT-only to every pod in `UNHEALTHY_PODS`
  (WARN and CRIT) - "unhealthy" is the term already used for that bucket
  throughout the report, and a WARN pod (e.g. high restart count, not
  yet ready) is just as worth a `describe`/log look as a CRIT one.
- Added a `kubectl describe pod` call per unhealthy pod alongside the
  existing log fetch - previously only logs were collected, and only
  under an opt-in flag.
- Changed the output layout from a single flat `<pod>.log` file to a
  `<pod-name>/` directory per unhealthy pod, containing `describe.txt`
  and `logs.txt` separately - clearer than one file mixing two very
  different kinds of output, and room to add more artifacts later
  without another layout change.
- `--logs-tail`'s default changed from `0` (opt-in, CRIT-only, logs-only)
  to `1000` (on by default) - this is exactly the detail needed to
  diagnose *why* a pod is unhealthy without a second manual `kubectl`
  round-trip, and `0` still fully disables it for a summary-only pass.
  Both the directory name and file contents go through `redact()` the
  same as every other output, so `--anonymize` covers this too.
- Updated the script's header comment (`kubectl describe` added to the
  "only these verbs" safety list), `--help`, `README.md`, `QUICKSTART.md`,
  `dxo2_services_check.conf.example`, and `CLAUDE.md`.

Verified with a mocked `kubectl` (get/describe/logs) covering: a WARN pod
(high restart count, still Running) and a CRIT pod (CrashLoopBackOff)
both getting their own `describe.txt`/`logs.txt` directory with no flag
needed (confirming the new default-on behavior covers WARN, not just
CRIT); `--logs-tail 0` producing no per-pod directories at all; and
`--anonymize` correctly redacting both the per-pod directory name and
the `describe.txt`/`logs.txt` content (a real component name embedded in
a fake `describe` events line, redacted to its anon id).

2026-07-23 - Added `workload.yaml` to the per-unhealthy-pod diagnostics
in `dxo2_services_check.sh` - the full YAML of whichever Deployment/
StatefulSet/DaemonSet owns the pod, captured alongside `describe.txt`
and `logs.txt`, so the report shows the *configured* resource
requests/limits (the pod template), not just what one replica happened
to get scheduled with (which `describe.txt` alone already covered but
only from the scheduled-pod side).
- New `fetch_workload_yaml_for_component()`: tries `kubectl get
  <deployment|statefulset|daemonset> <component> -o yaml` in that order
  (same generic component-name heuristic used everywhere else in this
  script) and writes whichever one exists, or a clear "not found"
  message if none do. Cached per component
  (`WORKLOAD_YAML_CACHE`) so multiple unhealthy pods sharing one
  workload (e.g. 3 CrashLooping replicas of the same Deployment) only
  trigger one fetch, not one per pod.
- No new `kubectl` verb - `get -o yaml` is still just `get`, already
  covered by the existing safety model.
- Updated the script's header comment, `--help`, the report's
  "saved under" note, `README.md`, `QUICKSTART.md`, and `CLAUDE.md`.

Verified with a mocked `kubectl` covering: a Deployment-backed pod and a
StatefulSet-backed pod each getting the correct owning workload's YAML
(not the other's, and not the bare `--no-headers` listing output used
by the existing rollout-status collector - an actual bug caught in the
first mock draft, where the fake `kubectl`'s `deployment`/`statefulset`
cases didn't distinguish a "get <name> -o yaml" call from a "list
--no-headers" call and returned listing output for any unrecognized
name); two pods sharing the same Deployment reusing the cached YAML
instead of re-fetching; a component with no matching workload producing
the "not found" message; and `--anonymize` correctly redacting the real
component name inside `workload.yaml`'s content.

**Confirmed working**: the user validated this change (per-unhealthy-pod
`describe.txt`/`workload.yaml`/`logs.txt` collection, including
`--anonymize` behavior) against their own test system before this was
merged from `dev` into `master`.

2026-07-23 - Added `processes.txt` (running processes + memory usage) to
the per-unhealthy-pod diagnostics in `dxo2_services_check.sh`, requested
as "ps auxww from within the pod... not all pods will have ps working".
- This is the first (and only) departure from the project's "never
  exec" rule for this script - discussed with the user upfront given
  `kubectl exec` needs its own RBAC (`pods/exec`) that many clusters
  lock down more tightly than `get`/`describe`/`logs`. User explicitly
  chose exec-with-fallback over a `kubectl top`-only alternative, since
  `kubectl top` depends on metrics-server being installed, which "does
  not always exist".
- New `build_process_probe_script()`: a POSIX-sh script (same
  stdin-piped-to-`sh -s` delivery dxo2_infra_eval.sh already uses for
  its debug-pod/SSH probes) that tries `ps auxww` -> `ps -ef` -> bare
  `ps` (decreasing flag support - not every image's `ps`, if one exists
  at all, supports the same options; busybox's is minimal), and only if
  none of those work, falls back to walking `/proc/[pid]/status` for
  PID/PPID/state/VmRSS/thread-count/cmdline. Deliberately does NOT
  attempt a hand-rolled %CPU estimate in the `/proc` fallback (real
  %CPU needs `ps`'s own accounting or two time-spaced samples) -
  honestly labelled as unavailable rather than guessed.
- New `fetch_pod_process_list()`: execs the probe into every container
  of an unhealthy pod (each container has its own process namespace
  unless `shareProcessNamespace` is set), reporting a per-container exec
  failure inline (very common for a CRIT/CrashLoopBackOff pod between
  restarts - there's nothing Running to exec into) rather than aborting.
- New `check_exec_permission()` (`kubectl auth can-i create pods/exec`),
  checked once upfront, same pattern as `dxo2_infra_eval.sh`'s
  `check_debug_pod_permissions()` - a missing grant logs one warning and
  skips process-list collection for every unhealthy pod; describe/
  workload/logs collection is entirely unaffected.
- New `COLLECT_PROCESS_LIST` config var (default `1`) / `--no-exec-
  processes` flag to skip this step with no RBAC check attempted at all.
- Updated the script's header comment (now "almost entirely READ-ONLY",
  explicit about the one exec exception), `--help`, the report's "saved
  under" note, `README.md`, `QUICKSTART.md`,
  `dxo2_services_check.conf.example`, and `CLAUDE.md`.

Found and fixed two real bugs while wiring this up (see CLAUDE.md for
both, as reusable gotchas for this codebase):
- `kubectl get pod -o jsonpath='{.spec.containers[*].name}'` returns a
  space-separated list, but this script's global `IFS=$'\n\t'` (no
  space) meant `for c in $containers` never actually split it into
  separate containers - fixed with `IFS=' ' read -ra arr <<<"$containers"`.
- The per-container `processes.txt` sections were running together with
  no separator: `result+="$(printf '...\n\n')"` looked right but
  `$(...)` always strips trailing newlines from its own output, silently
  eating the separator - fixed by moving the blank-line separator
  outside the command substitution.

Verified: the POSIX probe script directly under `dash`, once with a real
`ps` on `PATH` (confirmed `ps auxww` output) and once with `ps` masked
out of `PATH` entirely (confirmed the `/proc` fallback produces sane
PID/PPID/state/VmRSS/thread/cmdline rows). Then the full bash-side
integration via a mocked `kubectl` covering: a two-container pod (one
container execs successfully, the other simulates "not Running" and
fails cleanly, both correctly separated in `processes.txt` after the
bug fix above); RBAC denied (one warning, `processes.txt` says skipped,
`describe.txt` still collected); `--no-exec-processes` (skipped, no
`auth can-i` call made at all); and `--anonymize` correctly redacting
the real component name embedded in a fake process's command line
inside `processes.txt`.

**Confirmed working**: the user validated this change (exec-based
`processes.txt` collection, including the `ps`/`/proc`-fallback
behavior and RBAC handling) against their own test system before this
was merged from `dev` into `master`.

2026-07-24 - Added a "Communication map" section to
`dxo2_services_check.sh`: Ingress rules (host/FQDN, TLS, LB address,
backend `service:port`) and Service resources (type, `ClusterIP`,
external-IP/VIP, ports, selector, ready-vs-total Endpoints), to help
understand how traffic actually reaches these services internally and
externally.
- New `collect_ingresses()`/`collect_services()`, always run (no new
  flag - pure `kubectl get` against `Ingress`/`Service`/`Endpoints`,
  requiring no RBAC beyond what this script already needs). One
  combined, `|`-separated `jsonpath` query per resource keeps this to
  roughly one or two kubectl round-trips per Ingress/Service instead of
  four or five separate calls.
- A Service backed by zero ready Endpoints is flagged (red in the
  console/`summary.txt`) regardless of what the Service object's own
  status reports - the honest signal for "this Service currently can't
  route traffic anywhere," computed from `Endpoints.subsets[*]`
  addresses/notReadyAddresses rather than trusting a status field that
  doesn't actually exist for this on a Service.
- Ingress/Service names and FQDN/VIP addresses feed into the same
  `--anonymize` machinery as everything else - a Service/workload
  sharing a real name reuses the same anon id. `ClusterIP` is
  deliberately left unredacted (an internal-only address from the
  cluster's own Service CIDR, not real network topology).
- Updated the script's header comment, `README.md` (new "Communication
  map" subsection plus updated Anonymization section), `QUICKSTART.md`,
  and `CLAUDE.md`.

Found and fixed a real bug before it ever ran against real data: an
Ingress with multiple hosts joins them with "," internally, but
`INGRESS_TABLE`'s own rows are ALSO comma-separated (same convention as
`WORKLOADS_TABLE`/`PVC_TABLE`) - a multi-host Ingress would have shifted
every field after it when the row was parsed back with `IFS=','`. Fixed
by joining multi-value fields with `;` internally and expanding back to
`, ` only at display time.

Verified with a mocked `kubectl` (ingress/svc/endpoints) covering: a
multi-host, TLS-enabled Ingress with a LoadBalancer backend (confirmed
correct host/TLS/LB/backend parsing after the comma-collision fix); two
Services (one `LoadBalancer` with 2/2 ready endpoints, one headless
`ClusterIP` with 0/1 ready endpoints, confirming the red-flag logic and
that a genuine mock-string bug of my own - one extra `|` in a test
fixture - was caught and wasn't mistaken for a product bug); the
empty-state path (no Ingress/Service resources - degrades to "None
found" like the existing PVC/workload sections, not a failure); and
`--anonymize` correctly redacting the Ingress name, both hostnames, the
external VIP, and the Service name sharing an id with its component,
while leaving `ClusterIP` alone as designed.

**Confirmed working**: the user validated this change (the
Communication map's Ingress/Service tables, ready-endpoint flagging, and
`--anonymize` behavior) against their own test system before this was
merged from `dev` into `master`.

2026-07-30 - Added Helm chart/configuration collection and an estimated
deployment-size (Small/Medium/Large) report to `dxo2_services_check.sh`.
- Before writing any code, researched Broadcom's own DX O2 docs (26.1
  "Configure the DX Operational Observability Installation" and the
  24.2 "Sizing the Deployment" guide, since the 26.1 URL 404'd) to check
  whether sizing is actually a settable Helm value or installer
  parameter anywhere - it is **not**; Small/Medium/Large are only a
  planning/reference framework (workload/CPU/memory/replica targets),
  never a value readable from a running cluster or Helm release. This
  ruled out the originally-assumed approach (read a "size" values key)
  before it was ever built.
- New `collect_helm_info()`: for every Helm release in the target
  namespace (via the optional `helm` CLI - skipped with a clear message,
  not a failure, if not installed), collects release metadata (`helm
  get metadata`: chart/version/appVersion/revision/status) and the
  user-supplied override values (`helm get values`, deliberately
  *without* `-a`/`--all`) into `<report-dir>/helm/<release>/
  {metadata.txt,values.yaml}`.
- **Security-critical**: `values.yaml` is passed through
  `redact_helm_values()` BEFORE ever touching disk - any line whose key
  matches a password/secret/token/credential/API-key/cert pattern
  (case-insensitive) has its value replaced with `<REDACTED>`. This is
  explicitly best-effort, not a certified secret scanner - the written
  file carries its own comment header saying so, and both `--help` and
  the docs say the same. Gated by `COLLECT_HELM_INFO`/`--no-helm-values`
  (default on).
- New `collect_deployment_size()`: sums pod CPU/memory *requests* across
  the whole namespace and buckets the total against
  `SIZE_SMALL/MEDIUM/LARGE_CPU/MEM_GB` (new config vars, seeded from the
  sizing guide) to *estimate* Small/Medium/Large - always labelled as an
  estimate, never presented as authoritative, since Broadcom's own docs
  don't expose a ground truth to check against. CPU is the primary
  signal since Medium and Large share the same recommended memory in
  Broadcom's guide. The report suggests (never auto-writes) the
  matching `BASELINE_RECOMMENDED_CPU`/`BASELINE_RECOMMENDED_MEM_GB`
  values to copy into `dxo2_infra_eval.conf`, keeping both tools
  independent and read-only rather than one writing the other's config.
- Helm release/chart names feed into the same `--anonymize` machinery
  as everything else, reusing an existing component's anon id when the
  release name matches (the common case).
- Found and fixed a real, pre-existing bug in `to_mib()` (present in
  both scripts, since `dxo2_services_check.sh`'s copy was duplicated
  from `dxo2_infra_eval.sh`'s): the `Ki`/`Mi`/`Gi`/`Ti` branches used
  bash arithmetic (`$(( ))`), which cannot handle a decimal operand -
  but `"1.5Gi"`-style decimal quantities are valid Kubernetes syntax,
  and a pod legitimately requesting e.g. `6.8Gi` of memory would crash
  the whole collection with a bash syntax error. The `K`/`M`/`G`/`T`
  (decimal-SI) branches right next to it already used `awk` for exactly
  this reason - the giveaway that the `Ki`/`Mi`/`Gi`/`Ti` branches
  should have too. Fixed in both scripts.
- Updated the script's header comment, `--help`, `README.md` (new "Helm
  chart(s) + configuration" and "Deployment sizing" subsections),
  `QUICKSTART.md`, `dxo2_services_check.conf.example`,
  `dxo2_infra_eval.conf.example` (cross-referencing the new sizing
  estimate), and `CLAUDE.md`.

Asked the user upfront (before writing any code) how much Helm
"configuration" to collect, given the real risk of a values dump
leaking a production secret, and how to determine deployment size given
Broadcom's docs don't expose it as a setting - both confirmed here
reflect the user's explicit choices (values-with-redaction over
metadata-only; resource-request-based estimation over another signal).

Verified with a mocked `kubectl`/`helm` covering: two Helm releases with
metadata and values (one with a `password`/`apiKey` correctly redacted
to `<REDACTED>` while an adjacent non-sensitive `username`/`host` stayed
untouched - the security-critical path); the `helm` CLI missing
entirely (clean degradation, one warning, "None found" in the report,
not a failure); each of the three size tiers plus "below Small"
(discovered and fixed the `to_mib()` decimal bug via this exact test,
using a `6.8Gi` memory request); `--no-helm-values`; and `--anonymize`
correctly redacting the Helm release/chart names (with the release
reusing its matching component's anon id) in both the report and the
written `metadata.txt`/`values.yaml` files.
