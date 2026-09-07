# CLAUDE.md

Project instructions for Claude Code when working in this repository.

## Project Overview

Two independent, self-contained, **read-only** Bash tools for evaluating a
DX Operational Observability (DX O2) on-prem Kubernetes deployment running
on a VMware/ESX cluster:

- **`dxo2_infra_eval.sh`** — does the underlying hardware (CPU/Mem/Disk/
  Disk-I/O/NFS-I/O) have headroom to absorb more monitored agents?
- **`dxo2_services_check.sh`** — are the DX O2 application services already
  deployed in the cluster (default namespace `dxi`) actually healthy right
  now?

They share the same safety model, CLI conventions (entry-host positional
arg, `-k/--kubeconfig`, `-c/--config`, `-h/--help`), and dual
`summary.txt`/`summary.md` report output format. Built against real DX O2
on-prem 26.1 documentation and a live production-style deployment; neither
tool has been validated against a real DX O2 *services* deployment (see
`dxo2_services_check.sh`'s own honest limitation note in its header and in
README.md).

## Tech Stack

- **Language:** Bash 4.3+ (uses associative arrays and namerefs — no bash
  3.x compatibility). `set -euo pipefail`, `IFS=$'\n\t'`.
- **Remote data collection:** POSIX `sh` (busybox-compatible) for the
  `--debug-pod` probe script; standard OS utilities over SSH for the
  `--ssh`/NFS-host path (`uptime`, `free`, `df`, `vmstat`, `mpstat`,
  `iostat`, `nfsiostat`, `journalctl -k`/`dmesg`).
- **External dependencies:** `kubectl` (required), `ssh` (recommended —
  see below), `awk`/`sed`/`getent`/`timeout` (assumed present on the
  machine *running* the script; never assumed present on remote
  nodes/pods — always probed with `command -v` first, never installed).
- **No other languages, package managers, or build steps.** Nothing to
  `npm install`/`pip install`. There is no test framework — validation is
  done by sourcing the script as a library against hand-built mocks (see
  Testing below).

## Architecture & Conventions (`dxo2_infra_eval.sh`)

### Three-tier OS-metrics collection, cascading per host

1. **Tier 1 — `--debug-pod`** (default): short-lived, non-privileged
   busybox Pod per k8s node (`create_debug_pod()` /
   `fetch_debug_pod_probe()`). Only applies to actual cluster nodes.
2. **Tier 2 — SSH** (`remote_exec_script()` / `detect_ssh_mode()`):
   automatic fallback whenever Tier 1 fails or wasn't attempted (also the
   *only* method for non-k8s hosts like a dedicated NFS server, since
   debug-pod can't reach a host that isn't a schedulable node). Key-based
   only, `SSH_USER` defaults to whoever runs the script (never root).
   **Exception:** a host with `role == "nfs-storage"` gets one more
   attempt with interactive (password-capable) SSH options if key-based
   auth fails and a real controlling terminal is attached (`[[ -t 0 ]]`)
   — NFS servers commonly restrict automated access. Gated by
   `NFS_SSH_PASSWORD_PROMPT`/`--no-nfs-password`; never applies to k8s
   nodes; never prompts unattended.
3. **Tier 3 — node-description/pod-allocation fallback**: if neither
   Tier 1 nor 2 works for a k8s node, CPU/Mem/Disk figures fall back to
   what `kubectl` already knows (allocatable capacity + summed pod
   *requests* on that node) — clearly labelled `metrics_source=allocated`,
   never presented as measured usage. Doesn't apply to non-k8s hosts
   (e.g. NFS servers), which show `metrics_source=unavailable` instead.

Every tier transition is logged (`log_warn`) with the *specific command
attempted* and what the remote side said — never just "it failed". A
debug-pod failure's diagnostic is threaded through to the host's raw log
(prepended) so it survives even if a later tier succeeds and would
otherwise overwrite the only record of what went wrong.

### Central output functions — all output flows through these

- `report()` — console + `summary.txt` (colourized).
- `md()` — `summary.md` (plain, no ANSI — must render in Notepad etc).
- `log_info/log_ok/log_warn/log_err()` — console + `run.log`.
- `write_csv_row()` — `nodes.csv`.

**Any new user-facing output must go through one of these**, not a bare
`echo`/`printf` — they're the single choke point for both the
`--anonymize` redaction pass and consistent formatting.

### Anonymization (`--anonymize`) — same design in both scripts

A single `redact()` function does longest-key-first literal substring
replacement (no regex) against a `REDACT_MAP` (real string → an anon
label) built as each identifier is discovered. Wired into every output
boundary above plus any per-host/per-pod log's filename and content.
Real-identity lookup table is written **outside** the report tree
(sibling directory to the reports dir, `chmod 600`, git-ignored) so a
shared report directory never carries the means to reverse the
anonymization.

- **`dxo2_infra_eval.sh`**: anonymizes node names/FQDNs/IPs and NFS
  server names/IPs → `nodeN` (default prefix). Map dir:
  `dxo2_infra_eval_node_maps/`.
- **`dxo2_services_check.sh`**: anonymizes component names (derived from
  pod/Deployment/StatefulSet/DaemonSet naming) and PVC names →
  `componentN` (default prefix) via the identical `redact()`/
  `REDACT_MAP` machinery, registered in `register_component()`,
  `collect_workloads()`, and `collect_pvcs()`. Map dir:
  `dxo2_services_check_anon_maps/`.
  - **Exception — `report_raw()`/`md_raw()`**: the static
    `KNOWN_DXI_COMPONENTS` reference list is well-known public DX O2
    product taxonomy, not customer data, and must never be redacted even
    if a real component name collides with a substring of it (this
    actually happened in testing — a real `oi-shared` component silently
    mangled the reference list's own `oi-shared` token). Any future
    static/non-discovered reference content must go through these `_raw`
    variants, not `report()`/`md()`.
- When porting this pattern to a new script, keep internal bookkeeping
  (associative array keys, function parameters) on **real** names always
  — only the output-boundary functions redact. Anonymizing at the source
  breaks lookups keyed by the real identifier.

### CSV schema (`nodes.csv`)

```
node,role,cpu_cap_cores,mem_cap_gb,kubectl_cpu_pct,kubectl_mem_pct,load_avg,
cpu_used_pct,mem_used_pct,disk_used_pct,iostat_max_util_pct,cpu_steal_pct,
nfs_avg_rtt_ms,hung_task_events,oom_events,metrics_source,ssh_mode
```

- `metrics_source`: `measured` | `allocated` | `unavailable`.
- `ssh_mode`: `debug-pod` | `direct-fqdn` | `direct-ip` | `jump` | `local` |
  `alloc` | `unreachable`.

### `###MARKER###` probe protocol

Both `build_remote_probe()` (SSH, bash) and `build_debug_pod_probe()`
(busybox, POSIX `sh`) emit the same `###SECTION###` markers; `parse_section()`
extracts a named section from the combined raw output. When adding a new
collected metric, emit it under a new/existing marker in **both** probe
builders (or an explicit `###X_MISSING###` if the collection method can't
get it) — parsing code must never assume a marker is present.

## Hard Safety Rules (non-negotiable for this project)

- **Never** run a synthetic benchmark (`fio`, `dd`, `iperf`, the DX O2
  installer's own `dxi-fio-*` tools) against a target cluster/node.
- **Never** install a package or write a file on any remote node/pod, in
  any collection mode. Missing optional tools are reported with an
  install hint for the *node admin* to act on — the script never acts on
  it itself.
- **Never** let an unattended/cron run block on human input. The one
  deliberate exception (NFS password prompt) is triple-gated: NFS-role
  only, real TTY only, explicitly disableable.
- SSH is always key-based only for k8s nodes (`BatchMode=yes`,
  `PasswordAuthentication=no`, `KbdInteractiveAuthentication=no` in
  `SSH_OPTS`) — do not weaken this for anything other than the scoped NFS
  exception (`SSH_OPTS_INTERACTIVE`).
- `kubectl` usage is `get`/`top`/`auth can-i`/`describe` only, **except**
  `--debug-pod`'s `create`/`exec`/`delete` on its own short-lived Pod
  (RBAC-checked upfront, tracked for best-effort cleanup on exit/error/
  Ctrl-C via the `CREATED_DEBUG_PODS` array + EXIT trap).
- `dxo2_services_check.sh` issues `kubectl get`/`kubectl describe`/
  `kubectl logs` only — never create/patch/delete — **except** one
  deliberate, narrowly-scoped exec: `kubectl exec` runs `ps auxww`
  (falling back to a POSIX `/proc` walk if `ps` isn't installed) inside
  each unhealthy pod's container(s), gated on its own RBAC check
  (`check_exec_permission()`, `pods/exec`, checked once upfront — a
  missing grant just skips process-list collection, never the rest) and
  on `COLLECT_PROCESS_LIST`/`--no-exec-processes` for an explicit,
  no-RBAC-needed-at-all opt-out. `describe`/`logs`/exec, and a
  `get <deployment|statefulset|daemonset> -o yaml` for the owning
  workload, only ever run against pods already classified WARN/CRIT
  (`fetch_unhealthy_pod_diagnostics()`, gated by `--logs-tail`, default
  1000 lines, `0` disables the whole bundle) — output goes to a
  `<pod-name>/` directory (`describe.txt`, `workload.yaml`,
  `processes.txt`, `logs.txt`) under the report directory, anonymized
  like everything else under `--anonymize`. The workload YAML is cached
  per component (`WORKLOAD_YAML_CACHE`) so N unhealthy pods sharing one
  Deployment/StatefulSet only fetch it once. **Container-name splitting
  gotcha**: `kubectl get pod -o jsonpath='{.spec.containers[*].name}'`
  returns a space-separated list, but this script's global
  `IFS=$'\n\t'` (no space) means a plain `for c in $containers` silently
  fails to split it — use `IFS=' ' read -ra arr <<<"$containers"`
  instead (see `fetch_pod_process_list()`). Also watch for command
  substitution stripping trailing newlines when building up multi-part
  text like `processes.txt`'s per-container sections — append separator
  newlines *outside* the `$(...)`, not inside the `printf` format fed to
  it, or they silently vanish.
- **Communication map** (`collect_ingresses()`/`collect_services()`):
  pure `kubectl get` against `Ingress`/`Service`/`Endpoints` — no new
  RBAC beyond what this script already needs. One combined,
  `|`-separated `jsonpath` query per resource (not one call per field)
  keeps this to ~1-2 kubectl round-trips per Ingress/Service rather than
  four or five. **CSV-row gotcha**: `INGRESS_TABLE`/`SERVICES_TABLE` rows
  are comma-separated (same convention as `WORKLOADS_TABLE`/`PVC_TABLE`),
  so any *field* that can itself contain multiple values (a multi-host
  Ingress) must be internally joined with something other than `,` — use
  `;` and expand it back to `, ` only at display time — or it silently
  shifts every later field when the row is parsed back with `IFS=','`.
  A Service backed by zero ready `Endpoints` is flagged even though the
  Service object's own status never says so — computed by counting `R`/
  `N` markers emitted per `subsets[*].addresses`/`notReadyAddresses`
  entry, not by trusting a status field that doesn't exist for this.
  Anonymizes Ingress/Service names and FQDN/VIP addresses the same way
  as everything else; a Service's `ClusterIP` is deliberately left
  unredacted (internal-only address from the cluster's own Service CIDR,
  not real network topology).
- **Helm chart + configuration** (`collect_helm_info()`): uses the
  optional `helm` CLI (`helm list --short`/`helm get metadata`/`helm get
  values`, all read-only) — skipped with a clear message, never a
  failure, if `helm` isn't installed. `helm get values` is called
  *without* `-a`/`--all` on purpose — only the user-supplied override
  layer, not the full computed defaults. **Security-critical**: before
  `values.yaml` is ever written, `redact_helm_values()` replaces the
  value of any line whose key matches a password/secret/token/
  credential/API-key/cert pattern (case-insensitive) with `<REDACTED>`
  — this is best-effort pattern matching, not a certified secret
  scanner, and the file itself says so in a comment header. Gated by
  `COLLECT_HELM_INFO`/`--no-helm-values`; needs no RBAC beyond ordinary
  `get` (helm's own commands are all reads, not a new verb).
- **Deployment sizing** (`collect_deployment_size()`): Broadcom's own
  docs do **not** expose Small/Medium/Large as a Helm value or
  installer parameter anywhere (confirmed via the DX O2 26.1/24.2
  "Sizing the Deployment" docs) — it is only a planning/reference
  framework. This tool therefore *estimates* it from aggregate pod
  CPU/memory requests across the namespace against
  `SIZE_SMALL/MEDIUM/LARGE_CPU/MEM_GB`, always labelled as an estimate,
  never presented as an authoritative read. CPU is the primary signal
  since Medium and Large share the same recommended memory in
  Broadcom's guide. Suggests (never auto-writes) the matching
  `BASELINE_RECOMMENDED_CPU`/`BASELINE_RECOMMENDED_MEM_GB` values for
  `dxo2_infra_eval.conf` — cross-script suggestions only, no file writes
  outside this script's own report directory, keeping both tools
  independent and read-only.
- **`to_mib()` decimal-Ki/Mi/Gi/Ti bug** (fixed in both scripts): the
  `Ki`/`Mi`/`Gi`/`Ti` branches used to use bash arithmetic (`$(( ))`),
  which can't handle a decimal operand — but `"1.5Gi"` is valid
  Kubernetes quantity syntax (pod resource *requests* especially can
  legitimately use one, unlike node capacity/allocatable which is
  always a whole-number `Ki`). All branches now go through `awk`
  instead, matching the `K`/`M`/`G`/`T` (decimal-SI) branches, which
  already had to use `awk` for the same reason and should have been the
  giveaway. If porting `to_mib()`/`to_millicores()` anywhere new, don't
  reintroduce bash arithmetic for a value that might carry a decimal.

## Testing Methodology

**This sandbox has no access to any real DX O2/Kubernetes/VMware
infrastructure.** Do not attempt to validate this project by probing the
local machine for cluster tools, testing kubectl connectivity, or checking
for binaries like `sysstat`/`nfsiostat`/`jq` locally — it proves nothing
about the target environment. `bash -n script.sh` (syntax-only) is fine
since it doesn't depend on the target.

Validation approach actually used, in order of preference:

1. **`bash -n dxo2_infra_eval.sh`** — syntax check after every change.
2. **Library-sourcing harness** — copy the script minus its trailing
   `main "$@"` line (`head -n -1 script.sh > eval_lib.sh`), `source` it
   with a dummy positional arg, then call individual functions
   (`collect_host_metrics`, `detect_ssh_mode`, `fetch_debug_pod_probe`,
   `discover_nodes`, ...) directly against hand-built fake `kube()`/`ssh`
   shell functions or executable stub scripts on `$PATH`.
   - Prefer overriding the `kube()` wrapper function over faking a real
     `kubectl` binary — much less boilerplate.
   - **Use an external executable stub for `ssh`, not a bash function**,
     if the mock needs to call `exit` (e.g. to simulate reachability
     checks like `ssh ... true`) — a function calling `exit` kills the
     whole sourced shell, not just the mocked call.
   - **Drain stdin in exec-style mocks** (`cat >/dev/null` before
     responding) — a mock that responds without reading stdin causes a
     real `SIGPIPE`/141 on the writer under `pipefail`, which looks like
     a failure but is a test-harness artifact, not a real bug.
   - Use `script -qc '...' /dev/null` to allocate a real pty when testing
     any `[[ -t 0 ]]`-gated behavior (e.g. the NFS password prompt) —
     `-t 0` can't be faked any other way.
3. **`dash`** to validate the busybox/POSIX-sh probe script body in
   isolation (extract it from the heredoc, run under `dash` since
   busybox `ash` isn't available here either).
4. Before concluding a mock "reproduced a bug", double check whether the
   mock itself is the cause (SIGPIPE-from-not-draining-stdin and
   exit-inside-a-function have both previously produced false failures in
   this project's test history — see CHANGELOG.md 2026-07-20 entries).

There is a **known real k3s test cluster** (3-node HA, `nuc1`/`nuc2`/
`kingdel1`, all control-plane+etcd, FQDNs `<node>.solsys.org`, API VIP
`10.0.2.241:6443`, node InternalIPs `10.0.2.242-244` unroutable off-LAN,
NFS PVs pointing at `10.0.2.13`) that the user tests real runs against —
ask the user to run against it and report back rather than assuming
sandbox testing is sufficient for anything touching real SSH/kubectl
behavior (e.g. ControlMaster socket reuse, which can't be mocked).

## Workflow Conventions

- **Prefer new commits over amending**, except to fix your own immediate,
  unpushed mistake in the same turn.
- Commit messages: multi-paragraph body describing *what* and *why* per
  logical change, ending with a "Verified: ..." note summarizing how it
  was tested. Stage specific files by name, never `git add -A`.
- **`CHANGELOG.md` gets a dated entry for every behavioral change** —
  root cause (if fixing a bug), what changed, and a "Verified: ..."
  paragraph describing the exact test performed. This file is the
  project's memory of *why* something is the way it is; keep it up to
  date, don't skip it for "small" fixes.
- Update `README.md` + `QUICKSTART.md` + the relevant `*.conf.example` +
  the script's own `--help`/header comment together whenever a flag,
  default, or fallback-tier behavior changes — they've drifted out of
  sync with the code before and it's confusing when they contradict each
  other.
- Config files (`dxo2_infra_eval.conf`, `dxo2_services_check.conf`) and
  generated report/map directories are git-ignored — never commit real
  environment values or run output.

## File Map

| Path | Purpose |
| --- | --- |
| `dxo2_infra_eval.sh` | Hardware/load evaluation script |
| `dxo2_infra_eval.conf.example` | Config template (copy to `.conf`, git-ignored) |
| `dxo2_infra_eval_reports/<timestamp>/` | Generated output — shareable (real IDs redacted if `--anonymize`) |
| `dxo2_infra_eval_node_maps/` | `--anonymize` real-identity lookup tables — **never share/commit** |
| `dxo2_services_check.sh` | DX O2 service health check script |
| `dxo2_services_check.conf.example` | Config template for the above |
| `dxo2_services_check_reports/<timestamp>/` | Generated output |
| `dxo2_services_check_anon_maps/` | `--anonymize` real-identity lookup tables — **never share/commit** |
| `README.md` | Full safety model, tiers, requirements, limitations |
| `QUICKSTART.md` | Minimal steps + troubleshooting for both tools |
| `CHANGELOG.md` | Dated history — read before assuming "why" on anything non-obvious |
