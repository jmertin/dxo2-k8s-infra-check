#!/usr/bin/env bash
#
# Name:         dxo2_infra_eval.sh
#
# Description:  Point-in-time, READ-ONLY infrastructure evaluation for a
#               DX Operational Observability (DX O2) on-prem Kubernetes
#               cluster running on a VMware/ESX cluster. It auto-discovers
#               the cluster nodes via kubectl, then collects CPU, memory,
#               disk usage, disk I/O and NFS I/O data so the operator can
#               judge whether the current hardware footprint has headroom
#               to absorb additional monitored agents over time.
#
# Usage:        ./dxo2_infra_eval.sh <api-server-or-bastion-fqdn-or-ip> [options]
#               ./dxo2_infra_eval.sh --help
#
# Safety:       This script is READ-ONLY by design and is safe to run
#               against a live production cluster:
#                 - No synthetic benchmark is ever run (no fio, dd, iperf,
#                   the DX O2 installer's dxi-fio-* NFS load test, etc.)
#                 - Every remote command is a standard, low-overhead OS
#                   monitoring utility (uptime, free, df, vmstat, mpstat,
#                   iostat, nfsiostat, journalctl -k), sampled a handful
#                   of times - nothing ever writes anything.
#                 - OS-level metrics are collected by DEFAULT via a
#                   short-lived, non-privileged busybox Pod per node
#                   (read-only host-root mount, no extra capabilities,
#                   ~10m CPU/16Mi memory request) - no node SSH access
#                   needed at all, just kubectl. Every created Pod is
#                   deleted immediately after use and also tracked for
#                   best-effort cleanup on exit (even on error/Ctrl-C).
#                   Pass --ssh to use SSH instead. If neither Pod-create
#                   permission nor SSH is available, per-node figures
#                   fall back further to node-description/pod-allocation
#                   data from kubectl alone (clearly labelled as such -
#                   see "metrics_source" in nodes.csv) rather than blank.
#                 - No package is ever installed on any node, in any mode.
#
# Requires:     bash 4+, kubectl (configured against the target cluster).
#               Optional: ssh (key-based access to nodes, for --ssh mode).
#               See the binary checks below for what to install where if
#               something is missing; this script never installs anything
#               on its own, on the local machine or on any node.
#
# Context:      See the accompanying README.md for the environment this was
#               built against. Running DX O2 on a VMware/ESX cluster instead
#               of bare metal can introduce hypervisor contention under
#               sustained load - this is why CPU steal time and kernel
#               hung-task/OOM log lines are collected explicitly, on top of
#               the usual CPU/Mem/Disk/NFS figures.
#
# References:
#   - DX O2 SaaS agents:  https://techdocs.broadcom.com/us/en/ca-enterprise-software/it-operations-management/dx-apm-agents/SaaS.html
#   - DX O2 on-prem 26.1: https://techdocs.broadcom.com/us/en/ca-enterprise-software/it-operations-management/dx-operational-observability-onprem/26-1.html
#   - Shell style guide:  https://learn.openwaterfoundation.org/owf-learn-linux-shell/best-practices/best-practices/
#
# Exit codes:   0 success, 1 usage/prerequisite error, 2 cluster unreachable
#
set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------------------
# Constants & defaults (overridable by config file, then by CLI options)
# ---------------------------------------------------------------------------
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly RUN_TS="$(date +%Y%m%d_%H%M%S)"

# Defaults to whoever is running this script, NOT root: root SSH is
# commonly locked down on hardened/production clusters, and it isn't
# actually needed for almost anything this tool collects (uptime, free,
# df, vmstat, mpstat, iostat, NFS mount stats all work as any regular
# user) - only the kernel hung-task/OOM check (journalctl -k / dmesg)
# needs elevated access (root, or systemd-journal/adm group membership),
# and even that degrades gracefully without it. Override with -u/
# --ssh-user if the account with cluster-wide key access differs from
# whoever is running this script (e.g. a dedicated ops/monitoring user).
SSH_USER="$(id -un 2>/dev/null || echo root)"
SSH_KEY=""
SSH_DOMAIN=""
SAMPLE_SECONDS=2
SAMPLE_COUNT=3
SKIP_SSH=0
KUBECONFIG_ARG=""
NODE_FILTER=""
OUTPUT_BASE_DIR="${SCRIPT_DIR}/dxo2_infra_eval_reports"
CONFIG_FILE="${SCRIPT_DIR}/dxo2_infra_eval.conf"

# Debug-pod (a short-lived busybox Pod per node) is the DEFAULT collection
# path for OS-level metrics: root SSH is commonly locked down, and this
# needs no node SSH access at all - just kubectl. Permissions are checked
# upfront (see check_debug_pod_permissions()) and it falls back to SSH,
# then further to kubectl/node-description-only data, automatically if
# unavailable. Pass --ssh to prefer SSH instead.
COLLECT_VIA_DEBUG_POD=1
DEBUG_POD_IMAGE="busybox"
DEBUG_POD_NAMESPACE="default"
DEBUG_POD_TIMEOUT_SECONDS=60

# Thresholds used only to colour the summary output - they never change
# what is collected or how invasive the collection is.
CPU_WARN_PCT=75
CPU_CRIT_PCT=90
MEM_WARN_PCT=80
MEM_CRIT_PCT=92
DISK_WARN_PCT=80
DISK_CRIT_PCT=90
STEAL_WARN_PCT=2
STEAL_CRIT_PCT=5
NFS_RTT_WARN_MS=10
NFS_RTT_CRIT_MS=50
NODE_MAP_CARDS_PER_ROW=3

# Reference baseline from the DX O2 26.1 sizing guide ("Small installation"
# profile). Override in the config file to match the profile actually
# deployed in your environment.
BASELINE_RECOMMENDED_CPU=51
BASELINE_RECOMMENDED_MEM_GB=291
BASELINE_RECOMMENDED_PODS=180

# ---------------------------------------------------------------------------
# Logging helpers
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\033[0;31m'; C_YEL=$'\033[0;33m'; C_GRN=$'\033[0;32m'; C_BLU=$'\033[0;34m'; C_RST=$'\033[0m'
else
  C_RED=""; C_YEL=""; C_GRN=""; C_BLU=""; C_RST=""
fi

ts() { date '+%Y-%m-%d %H:%M:%S'; }

# Space-joins array elements regardless of the global IFS=$'\n\t' set above
# (a bare "${arr[*]}" would join with a newline instead).
join_sp() { local IFS=' '; printf '%s' "$*"; }

# resolve_host_ip <host> - first IP for a hostname via getent, or empty.
# Wrapped in `timeout` on purpose: an unresolvable name can otherwise hang
# for the resolver's full retry/backoff window (well past any of this
# script's own SSH ConnectTimeout settings, since this is a completely
# separate lookup) - observed hanging for 60s+ on a real run. This is only
# ever used for a "does this hostname match" cross-check, so a resolution
# that doesn't finish quickly is nothing lost - always degrade to empty.
resolve_host_ip() {
  local host="$1"
  command -v getent >/dev/null 2>&1 || return 0
  if command -v timeout >/dev/null 2>&1; then
    timeout 3 getent hosts "$host" 2>/dev/null | awk '{print $1}' | head -n1 || true
  else
    getent hosts "$host" 2>/dev/null | awk '{print $1}' | head -n1 || true
  fi
  return 0
}

log_info() {
  printf '%s[INFO]%s %s - %s\n' "$C_BLU" "$C_RST" "$(ts)" "$*"
  [[ -n "${LOG_FILE:-}" ]] && printf '[INFO] %s - %s\n' "$(ts)" "$*" >>"$LOG_FILE"
  return 0
}
log_ok() {
  printf '%s[ OK ]%s %s - %s\n' "$C_GRN" "$C_RST" "$(ts)" "$*"
  [[ -n "${LOG_FILE:-}" ]] && printf '[ OK ] %s - %s\n' "$(ts)" "$*" >>"$LOG_FILE"
  return 0
}
log_warn() {
  printf '%s[WARN]%s %s - %s\n' "$C_YEL" "$C_RST" "$(ts)" "$*" >&2
  [[ -n "${LOG_FILE:-}" ]] && printf '[WARN] %s - %s\n' "$(ts)" "$*" >>"$LOG_FILE"
  return 0
}
log_err() {
  printf '%s[ERR ]%s %s - %s\n' "$C_RED" "$C_RST" "$(ts)" "$*" >&2
  [[ -n "${LOG_FILE:-}" ]] && printf '[ERR ] %s - %s\n' "$(ts)" "$*" >>"$LOG_FILE"
  return 0
}

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
print_usage() {
  cat <<EOF
Usage: ${SCRIPT_NAME} <api-server-or-bastion-fqdn-or-ip> [options]

Required:
  <api-server-or-bastion-fqdn-or-ip>
        Entry point of the DX O2 cluster: the Kubernetes API endpoint, the
        HA VIP, or the bastion host. No IP address is hard-coded anywhere
        in this script - you must supply the value for your environment.
        It is used to (a) sanity-check that your kubeconfig actually points
        at this cluster, and (b) as an SSH jump-host fallback if a node is
        not directly reachable from where you run this script.

Options:
  -k, --kubeconfig <path>   kubeconfig file to use (default: \$KUBECONFIG or ~/.kube/config)
  -n, --nodes <list>        Comma separated list of node names to limit the scan to
      --skip-ssh            Do not attempt any per-node OS-level collection at all
                            (SSH or debug-pod); kubectl/node-description metrics only

  --debug-pod is the DEFAULT collection method for OS-level metrics (a
  short-lived busybox Pod per node - see Safety below) - no SSH needed:
      --debug-pod           Explicit no-op (already the default) - kept for clarity
      --debug-pod-image <img>      Image to use (default: ${DEBUG_POD_IMAGE})
      --debug-pod-namespace <ns>   Namespace to create the probe Pod in (default: ${DEBUG_POD_NAMESPACE})

  --ssh switches to SSH instead of debug-pod for OS-level metrics:
      --ssh                  Use SSH instead of debug-pod for this run
  -u, --ssh-user <user>     SSH user for node-level metrics (default: ${SSH_USER})
  -i, --ssh-key <path>      SSH private key to use (default: ssh-agent / default identity)
  -d, --ssh-domain <domain> DNS domain to append to each node's Kubernetes name (e.g. "example.com"
                            tries "<node-name>.example.com" first) before falling back to the
                            node's InternalIP - useful when InternalIPs are not routable from
                            wherever this script runs but per-node DNS names are

  -o, --output-dir <path>   Directory to write reports to (default: ${OUTPUT_BASE_DIR})
  -c, --config <path>       Config file to source (default: ${CONFIG_FILE})
  -h, --help                Show this help and exit

Safety: this tool is READ-ONLY and never runs a synthetic benchmark or
installs software. The default debug-pod collection method is
non-privileged, read-only against the host, minimal-footprint (~10m
CPU/16Mi memory request), and self-cleaning (deleted immediately after
use, plus tracked for best-effort cleanup on exit). It only samples
standard OS monitoring commands for a few seconds per node to evaluate
current CPU / memory / disk / NFS I/O load. If neither debug-pod nor SSH
is usable, per-node figures fall back to node-description/pod-allocation
data from kubectl alone, clearly labelled as such.
EOF
}

# ---------------------------------------------------------------------------
# Prerequisite / binary checks
#
# This script deliberately never installs anything. If a REQUIRED binary is
# missing we stop and tell the admin exactly what to install. If an OPTIONAL
# binary is missing we skip the metric it feeds and say so in the report,
# without failing the whole run.
# ---------------------------------------------------------------------------
require_cmd() {
  local cmd="$1" hint="$2"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    log_err "Required command '${cmd}' was not found on this host (where ${SCRIPT_NAME} is running)."
    log_err "  -> Ask the administrator of this host to install it. Hint: ${hint}"
    return 1
  fi
  return 0
}

check_prerequisites() {
  local missing=0
  require_cmd kubectl "install the kubectl CLI matching your cluster version (see https://kubernetes.io/docs/tasks/tools/)" || missing=1

  # Only relevant to SSH mode - debug-pod (the default) needs no local ssh
  # binary at all, just kubectl. If debug-pod later falls back to SSH
  # (e.g. missing Pod-create RBAC) and ssh is ALSO missing here, that's
  # handled at the fallback point in main() instead.
  if [[ "$COLLECT_VIA_DEBUG_POD" -eq 0 && "$SKIP_SSH" -eq 0 ]]; then
    if ! command -v ssh >/dev/null 2>&1; then
      log_warn "'ssh' was not found on this host. Falling back to kubectl/node-description metrics only."
      log_warn "  -> Install the openssh-clients package on this host if SSH-based node-level OS metrics are desired."
      SKIP_SSH=1
    fi
  fi

  if ! command -v getent >/dev/null 2>&1; then
    log_warn "'getent' was not found; hostname-to-IP cross checks will be skipped (cosmetic only)."
  fi

  if [[ "$missing" -eq 1 ]]; then
    log_err "Missing mandatory prerequisites on the machine running this script. Aborting."
    exit 1
  fi
}

# Binaries probed *on each remote node* are optional and checked remotely,
# inside build_remote_probe() below - never assumed present, never installed.

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
if [[ $# -lt 1 ]]; then
  print_usage
  exit 1
fi

# Pre-scan for a custom --config/-c path so it can be sourced before the
# main parsing loop applies any explicit CLI overrides on top of it.
for ((i = 1; i <= $#; i++)); do
  arg="${!i}"
  if [[ "$arg" == "-c" || "$arg" == "--config" ]]; then
    next=$((i + 1))
    if [[ $next -le $# ]]; then
      CONFIG_FILE="${!next}"
    fi
  fi
done

if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  log_info "Loaded configuration overrides from ${CONFIG_FILE}"
else
  log_info "No config file found at ${CONFIG_FILE} - using built-in defaults (see --help)."
fi

ENTRY_HOST=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) print_usage; exit 0 ;;
    -k|--kubeconfig) KUBECONFIG_ARG="${2:-}"; shift 2 ;;
    -u|--ssh-user) SSH_USER="${2:-}"; shift 2 ;;
    -i|--ssh-key) SSH_KEY="${2:-}"; shift 2 ;;
    -d|--ssh-domain) SSH_DOMAIN="${2:-}"; shift 2 ;;
    -n|--nodes) NODE_FILTER="${2:-}"; shift 2 ;;
    --skip-ssh) SKIP_SSH=1; shift ;;
    --ssh) COLLECT_VIA_DEBUG_POD=0; shift ;;
    --debug-pod) COLLECT_VIA_DEBUG_POD=1; shift ;;
    --debug-pod-image) DEBUG_POD_IMAGE="${2:-}"; shift 2 ;;
    --debug-pod-namespace) DEBUG_POD_NAMESPACE="${2:-}"; shift 2 ;;
    -o|--output-dir) OUTPUT_BASE_DIR="${2:-}"; shift 2 ;;
    -c|--config) shift 2 ;; # already handled above
    -*)
      log_err "Unknown option: $1"
      print_usage
      exit 1
      ;;
    *)
      if [[ -z "$ENTRY_HOST" ]]; then
        ENTRY_HOST="$1"
        shift
      else
        log_err "Unexpected extra argument: $1"
        print_usage
        exit 1
      fi
      ;;
  esac
done

if [[ -z "$ENTRY_HOST" ]]; then
  log_err "Missing required argument: <api-server-or-bastion-fqdn-or-ip>"
  print_usage
  exit 1
fi

# ---------------------------------------------------------------------------
# Report / output locations
# ---------------------------------------------------------------------------
REPORT_DIR="${OUTPUT_BASE_DIR}/${RUN_TS}"
RAW_DIR="${REPORT_DIR}/raw"
mkdir -p "$RAW_DIR"
LOG_FILE="${REPORT_DIR}/run.log"
SUMMARY_FILE="${REPORT_DIR}/summary.txt"
MD_FILE="${REPORT_DIR}/summary.md"
CSV_FILE="${REPORT_DIR}/nodes.csv"
: >"$LOG_FILE"
: >"$SUMMARY_FILE"
: >"$MD_FILE"
printf 'node,role,cpu_cap_cores,mem_cap_gb,kubectl_cpu_pct,kubectl_mem_pct,load_avg,cpu_used_pct,mem_used_pct,disk_used_pct,iostat_max_util_pct,cpu_steal_pct,nfs_avg_rtt_ms,hung_task_events,oom_events,metrics_source,ssh_mode\n' >"$CSV_FILE"

report() {
  printf '%s\n' "$*" | tee -a "$SUMMARY_FILE"
}

# Appends a line to the Markdown report. Deliberately never receives ANSI
# colour codes (unlike report()/summary.txt) - summary.md is meant to
# render correctly in plain-text viewers (e.g. Notepad on Windows, which
# shows raw ANSI escapes as garbage) as well as any Markdown renderer.
md() {
  printf '%s\n' "$*" >>"$MD_FILE"
}

# Converts a CSV file (first line = header) into a GitHub-flavoured
# Markdown table.
csv_to_md_table() {
  awk -F',' '
    NR==1 {
      printf "|"; for (i=1;i<=NF;i++) printf " %s |", $i; print "";
      printf "|"; for (i=1;i<=NF;i++) printf " --- |"; print "";
      next
    }
    { printf "|"; for (i=1;i<=NF;i++) printf " %s |", $i; print "" }
  ' "$1"
}

# ---------------------------------------------------------------------------
# kubectl wrapper
# ---------------------------------------------------------------------------
kube() {
  if [[ -n "$KUBECONFIG_ARG" ]]; then
    kubectl --kubeconfig "$KUBECONFIG_ARG" "$@"
  else
    kubectl "$@"
  fi
}

verify_cluster_reachable() {
  log_info "Verifying kubectl connectivity to the cluster..."
  if ! kube get nodes >/dev/null 2>&1; then
    log_err "Unable to reach the Kubernetes API using the current kubeconfig."
    log_err "  -> Check network connectivity to ${ENTRY_HOST} and that kubectl/--kubeconfig points at the right cluster."
    exit 2
  fi
  log_ok "Kubernetes API is reachable."

  if command -v getent >/dev/null 2>&1; then
    local api_server ip1 ip2
    api_server="$(kube config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)"
    api_server="${api_server#https://}"; api_server="${api_server#http://}"; api_server="${api_server%%:*}"
    if [[ -n "$api_server" ]]; then
      ip1="$(resolve_host_ip "$api_server")"
      ip2="$(resolve_host_ip "$ENTRY_HOST")"
      if [[ -n "$ip1" && -n "$ip2" && "$ip1" != "$ip2" ]]; then
        log_warn "kubeconfig API server (${api_server} -> ${ip1}) resolves differently than the supplied entry point (${ENTRY_HOST} -> ${ip2})."
        log_warn "  -> Continuing anyway, but double-check you targeted the intended cluster."
      fi
    fi
  fi
}

# ---------------------------------------------------------------------------
# Node discovery (kubectl only - no static IPs)
# ---------------------------------------------------------------------------
declare -a NODE_NAMES=()
declare -a NODE_IPS=()
declare -a NODE_ROLES=()
declare -a NODE_CPU_CAP=()
declare -a NODE_MEM_CAP=()
declare -a NODE_CPU_ALLOC=()
declare -a NODE_MEM_ALLOC=()
declare -a NODE_EPHEMERAL_CAP=()
declare -a NODE_EPHEMERAL_ALLOC=()
# Same allocatable/capacity data, also keyed by node name for convenient
# lookup from code that only has the name (e.g. the pod-resource-request
# fallback in collect_host_metrics()), without needing to track array
# indices in parallel.
declare -A NODE_CPU_ALLOC_BY_NAME=()
declare -A NODE_MEM_ALLOC_BY_NAME=()
declare -A NODE_EPHEMERAL_ALLOC_BY_NAME=()

discover_nodes() {
  log_info "Auto-discovering cluster nodes via kubectl..."
  local name ip cpu_cap mem_cap cpu_alloc mem_alloc eph_cap eph_alloc role

  while IFS='|' read -r name ip cpu_cap mem_cap cpu_alloc mem_alloc eph_cap eph_alloc; do
    [[ -z "$name" ]] && continue
    if [[ -n "$NODE_FILTER" ]] && [[ ",${NODE_FILTER}," != *",${name},"* ]]; then
      continue
    fi

    role="worker"
    if kube get node "$name" -o jsonpath='{.metadata.labels}' 2>/dev/null | grep -q 'node-role.kubernetes.io/control-plane'; then
      role="control-plane"
    fi

    NODE_NAMES+=("$name")
    NODE_IPS+=("$ip")
    NODE_ROLES+=("$role")
    NODE_CPU_CAP+=("$cpu_cap")
    NODE_MEM_CAP+=("$mem_cap")
    NODE_CPU_ALLOC+=("$cpu_alloc")
    NODE_MEM_ALLOC+=("$mem_alloc")
    NODE_EPHEMERAL_CAP+=("$eph_cap")
    NODE_EPHEMERAL_ALLOC+=("$eph_alloc")
    NODE_CPU_ALLOC_BY_NAME["$name"]="$cpu_alloc"
    NODE_MEM_ALLOC_BY_NAME["$name"]="$mem_alloc"
    NODE_EPHEMERAL_ALLOC_BY_NAME["$name"]="$eph_alloc"
  done < <(kube get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.addresses[?(@.type=="InternalIP")].address}{"|"}{.status.capacity.cpu}{"|"}{.status.capacity.memory}{"|"}{.status.allocatable.cpu}{"|"}{.status.allocatable.memory}{"|"}{.status.capacity.ephemeral-storage}{"|"}{.status.allocatable.ephemeral-storage}{"\n"}{end}')

  if [[ "${#NODE_NAMES[@]}" -eq 0 ]]; then
    log_err "No nodes discovered via kubectl (check --nodes filter if used). Aborting."
    exit 2
  fi
  log_ok "Discovered ${#NODE_NAMES[@]} node(s): $(join_sp "${NODE_NAMES[@]}")"
}

# ---------------------------------------------------------------------------
# NFS backend discovery (from PersistentVolumes - no static IPs)
# ---------------------------------------------------------------------------
declare -a NFS_TARGETS=()

discover_nfs_targets() {
  log_info "Auto-discovering NFS backends referenced by PersistentVolumes..."
  while IFS= read -r line; do
    [[ -n "$line" ]] && NFS_TARGETS+=("$line")
  done < <(kube get pv -o jsonpath='{range .items[*]}{.spec.nfs.server}{" "}{.spec.nfs.path}{"\n"}{end}' 2>/dev/null | awk 'NF' | sort -u)

  if [[ "${#NFS_TARGETS[@]}" -eq 0 ]]; then
    log_warn "No NFS-backed PersistentVolumes found via kubectl. NFS I/O will only be reported from mounts already present on each probed host."
  else
    log_ok "NFS backend(s) in use: $(join_sp "${NFS_TARGETS[@]}")"
  fi
}

# ---------------------------------------------------------------------------
# kubectl top (metrics-server) - cluster-level live utilization
# ---------------------------------------------------------------------------
CLUSTER_TOP_NODES=""
CLUSTER_TOP_PODS=""
METRICS_AVAILABLE=0
declare -A KTOP_CPU_PCT=()
declare -A KTOP_MEM_PCT=()

collect_cluster_top() {
  log_info "Collecting live cluster utilization via 'kubectl top' (requires metrics-server)..."
  if kube top nodes >/dev/null 2>&1; then
    METRICS_AVAILABLE=1
    CLUSTER_TOP_NODES="$(kube top nodes --no-headers 2>/dev/null || true)"
    # No -t here on purpose: kubectl's column-aligned output uses runs of
    # spaces, and sort's default field-splitting (unlike -t' ') collapses
    # those runs so -k4 actually lands on the MEMORY(bytes) column.
    CLUSTER_TOP_PODS="$(kube top pods -A --no-headers 2>/dev/null | sort -k4 -h -r | head -n 15 || true)"
    local name cpu_cores cpu_pct mem_bytes mem_pct
    while IFS=' ' read -r name cpu_cores cpu_pct mem_bytes mem_pct; do
      [[ -z "$name" ]] && continue
      KTOP_CPU_PCT["$name"]="${cpu_pct%\%}"
      KTOP_MEM_PCT["$name"]="${mem_pct%\%}"
    done <<<"$CLUSTER_TOP_NODES"
    log_ok "kubectl top data collected."
  else
    log_warn "metrics-server is not available (kubectl top failed). Skipping kubectl-top based figures."
    log_warn "  -> This is informational only; it does not block node-level OS metrics collection."
  fi
}

# ---------------------------------------------------------------------------
# Per-node allocated (requested) pod resources - a single, cheap,
# always-available "kubectl get pods" call, independent of metrics-server,
# SSH, or debug-pod access. This is what Kubernetes has actually committed
# to each node (the sum of container resource *requests* for pods
# scheduled there), not measured OS-level usage - used both for its own
# "Per-node allocated pod resources" report section, and as the fallback
# data source for the CPU/Mem/Disk cards when no OS-level probe succeeds
# (see collect_host_metrics()).
# ---------------------------------------------------------------------------
declare -A NODE_ALLOC_REQ_CPU_M=()
declare -A NODE_ALLOC_REQ_MEM_MI=()
declare -A NODE_ALLOC_REQ_EPHEMERAL_MI=()
declare -A NODE_ALLOC_POD_COUNT=()

collect_pod_resource_totals() {
  log_info "Collecting per-node allocated (requested) pod resources via kubectl..."
  local nodeName containers_blob part cpu mem eph
  while IFS='|' read -r nodeName containers_blob; do
    [[ -z "$nodeName" ]] && continue
    : "${NODE_ALLOC_REQ_CPU_M[$nodeName]:=0}"
    : "${NODE_ALLOC_REQ_MEM_MI[$nodeName]:=0}"
    : "${NODE_ALLOC_REQ_EPHEMERAL_MI[$nodeName]:=0}"
    NODE_ALLOC_POD_COUNT["$nodeName"]=$(( ${NODE_ALLOC_POD_COUNT[$nodeName]:-0} + 1 ))

    local -a parts
    IFS=';' read -ra parts <<<"$containers_blob"
    for part in "${parts[@]}"; do
      [[ -z "$part" ]] && continue
      IFS=',' read -r cpu mem eph <<<"$part"
      NODE_ALLOC_REQ_CPU_M["$nodeName"]=$(( NODE_ALLOC_REQ_CPU_M[$nodeName] + $(to_millicores "$cpu") ))
      NODE_ALLOC_REQ_MEM_MI["$nodeName"]=$(( NODE_ALLOC_REQ_MEM_MI[$nodeName] + $(to_mib "$mem") ))
      NODE_ALLOC_REQ_EPHEMERAL_MI["$nodeName"]=$(( NODE_ALLOC_REQ_EPHEMERAL_MI[$nodeName] + $(to_mib "$eph") ))
    done
  done < <(kube get pods --all-namespaces -o jsonpath='{range .items[*]}{.spec.nodeName}{"|"}{range .spec.containers[*]}{.resources.requests.cpu}{","}{.resources.requests.memory}{","}{.resources.requests.ephemeral-storage}{";"}{end}{"\n"}{end}' 2>/dev/null || true)

  log_ok "Collected allocated-resource totals for ${#NODE_ALLOC_POD_COUNT[@]} node(s) with scheduled pods."
}

# ---------------------------------------------------------------------------
# Unit conversion helpers (Kubernetes quantity strings -> plain numbers)
# ---------------------------------------------------------------------------
to_millicores() {
  local v="$1"
  [[ -z "$v" ]] && { printf '0'; return; }
  if [[ "$v" == *m ]]; then
    printf '%s' "${v%m}"
  else
    # Plain core count, possibly fractional (e.g. "0.5", "1.5") - node
    # capacity/allocatable is always a whole number or "m"-suffixed, but
    # pod resource *requests* commonly use decimal core notation, which
    # ${v%%.*}-style integer truncation would silently round down to 0.
    awk -v x="$v" 'BEGIN{printf "%d", x*1000}'
  fi
}

to_mib() {
  local v="$1"
  [[ -z "$v" ]] && { printf '0'; return; }
  case "$v" in
    *Ki) printf '%s' "$(( ${v%Ki} / 1024 ))" ;;
    *Mi) printf '%s' "${v%Mi}" ;;
    *Gi) printf '%s' "$(( ${v%Gi} * 1024 ))" ;;
    *Ti) printf '%s' "$(( ${v%Ti} * 1024 * 1024 ))" ;;
    # Node capacity/allocatable is always Ki-suffixed, but pod resource
    # *requests* may legitimately use decimal-SI units or plain bytes.
    *K)  awk -v x="${v%K}" 'BEGIN{printf "%d", x*1000/1048576}' ;;
    *M)  awk -v x="${v%M}" 'BEGIN{printf "%d", x*1000000/1048576}' ;;
    *G)  awk -v x="${v%G}" 'BEGIN{printf "%d", x*1000000000/1048576}' ;;
    *T)  awk -v x="${v%T}" 'BEGIN{printf "%d", x*1000000000000/1048576}' ;;
    *[0-9]) awk -v x="$v" 'BEGIN{printf "%d", x/1048576}' ;; # plain bytes
    *) printf '0' ;; # unrecognised format - degrade to 0, never crash arithmetic
  esac
}

# ---------------------------------------------------------------------------
# SSH plumbing
#
# Connections are multiplexed via ControlMaster/ControlPersist so that the
# many small probes issued below re-use a single TCP/SSH session per host
# instead of opening a new one every time - this keeps the observation
# overhead on the target hosts as low as possible.
# ---------------------------------------------------------------------------
SSH_CONTROL_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dxo2_infra_eval_ssh.XXXXXX")"
cleanup_ssh_control() { rm -rf "$SSH_CONTROL_DIR" 2>/dev/null || true; }

# Combined EXIT trap - also removes any debug Pods still tracked in
# CREATED_DEBUG_PODS (see the debug-pod section below), even on error/
# Ctrl-C. cleanup_debug_pods() is defined later in the file but that's
# fine: this trap only actually runs at process exit, by which point the
# whole script (including that definition) has already been sourced.
cleanup_on_exit() {
  cleanup_ssh_control
  cleanup_debug_pods
}
trap cleanup_on_exit EXIT

SSH_OPTS=(
  -o BatchMode=yes
  # Belt-and-suspenders on top of BatchMode: explicitly forbid the two
  # interactive auth methods so a misbehaving ProxyJump second hop (seen in
  # some OpenSSH builds - the outer BatchMode setting doesn't always reach
  # the final leg of a jumped connection) can never fall through to a live
  # "password:" prompt. This script must never hang waiting on a human.
  -o PasswordAuthentication=no
  -o KbdInteractiveAuthentication=no
  -o ConnectTimeout=5
  -o StrictHostKeyChecking=accept-new
  -o LogLevel=ERROR
  -o ControlMaster=auto
  -o "ControlPath=${SSH_CONTROL_DIR}/%r@%h:%p"
  -o ControlPersist=120
)

# Keyed by a logical host key (node name), not by IP - the resolved
# NODE_SSH_HOST value is whichever candidate (FQDN, InternalIP) actually
# worked, since a node's Kubernetes InternalIP is frequently not routable
# from wherever this script is run (e.g. a bastion/jump box outside the
# cluster's private LAN) even though a DNS name for the same host is.
declare -A NODE_SSH_MODE=() # direct-fqdn | direct-ip | jump | local | none
declare -A NODE_SSH_HOST=() # the actual host string that worked

_ssh_direct() {
  local host="$1"; shift
  local -a cmd=(ssh "${SSH_OPTS[@]}")
  [[ -n "$SSH_KEY" ]] && cmd+=(-i "$SSH_KEY")
  cmd+=("${SSH_USER}@${host}")
  "${cmd[@]}" "$@"
}

_ssh_jump() {
  local host="$1"; shift
  local -a cmd=(ssh "${SSH_OPTS[@]}" -J "${SSH_USER}@${ENTRY_HOST}")
  [[ -n "$SSH_KEY" ]] && cmd+=(-i "$SSH_KEY")
  cmd+=("${SSH_USER}@${host}")
  "${cmd[@]}" "$@"
}

# Detects (once per distinct host, memoised) whether the supplied host
# string is this same machine - e.g. this script is commonly run directly
# on the bastion/NFS host, and that same host is often ALSO the NFS server
# itself (colocated), not just the supplied entry point. SSHing to
# yourself - even just the "direct" attempt, before ever reaching the jump
# fallback - has no bound on how long DNS resolution of your own hostname
# might take if it's slow/unresponsive, which can hang well past
# ConnectTimeout. Detecting this up front lets probing skip SSH entirely
# for such a host (see remote_exec_script()'s "local" mode) instead of
# hoping a timeout saves it.
declare -A HOST_IS_LOCAL_CACHE=()
is_host_local() {
  local host="$1"
  if [[ -z "${HOST_IS_LOCAL_CACHE[$host]:-}" ]]; then
    local n result=0
    for n in "$(hostname -f 2>/dev/null || true)" "$(hostname -s 2>/dev/null || true)" "$(hostname 2>/dev/null || true)"; do
      if [[ -n "$n" && "$n" == "$host" ]]; then
        result=1
        break
      fi
    done
    HOST_IS_LOCAL_CACHE["$host"]="$result"
  fi
  [[ "${HOST_IS_LOCAL_CACHE[$host]}" == "1" ]]
}

# detect_ssh_mode <cache_key> <ip> [preferred_fqdn]
#
# If the target itself is this machine, skip SSH entirely (mode "local").
# Otherwise tries, in order: a preferred FQDN (e.g. "<node-name>.<ssh-
# domain>") direct, the node's InternalIP direct, then (unless the entry
# point is this same machine - jumping through yourself is pointless, and
# has triggered a stray interactive password prompt on the jumped leg on
# at least one real cluster) the InternalIP via an SSH jump through
# ENTRY_HOST. The winning host/mode is cached under <cache_key> so later
# calls for the same host reuse it instead of re-probing.
detect_ssh_mode() {
  local key="$1" ip="$2" preferred="${3:-}"
  if [[ -n "${NODE_SSH_MODE[$key]:-}" ]]; then
    return 0
  fi
  if is_host_local "$ip" || { [[ -n "$preferred" ]] && is_host_local "$preferred"; }; then
    NODE_SSH_MODE["$key"]="local"; NODE_SSH_HOST["$key"]=""
    return 0
  fi
  if [[ -n "$preferred" ]] && _ssh_direct "$preferred" true >/dev/null 2>&1; then
    NODE_SSH_MODE["$key"]="direct-fqdn"; NODE_SSH_HOST["$key"]="$preferred"
  elif _ssh_direct "$ip" true >/dev/null 2>&1; then
    NODE_SSH_MODE["$key"]="direct-ip"; NODE_SSH_HOST["$key"]="$ip"
  elif ! is_host_local "$ENTRY_HOST" && _ssh_jump "$ip" true >/dev/null 2>&1; then
    NODE_SSH_MODE["$key"]="jump"; NODE_SSH_HOST["$key"]="$ip"
  else
    NODE_SSH_MODE["$key"]="none"; NODE_SSH_HOST["$key"]=""
  fi
}

remote_exec() {
  local key="$1"; shift
  case "${NODE_SSH_MODE[$key]:-}" in
    local)                 "$@" ;;
    direct-fqdn|direct-ip) _ssh_direct "${NODE_SSH_HOST[$key]}" "$@" ;;
    jump)                  _ssh_jump "${NODE_SSH_HOST[$key]}" "$@" ;;
    *) return 1 ;;
  esac
}

# remote_exec_script <cache_key> <script_text>
#
# Runs a (potentially large, multi-line) script on the target via
# "bash -s", feeding it over the SSH session's stdin. This deliberately
# avoids passing the script as a "bash -c <script>" command-line argument:
# ssh flattens multiple trailing arguments into a single string and hands
# that to the remote shell to re-parse, which would re-tokenize on every
# space/newline/quote already inside our script and silently truncate the
# actual command to whatever comes before the first newline. Piping via
# stdin to "bash -s" sidesteps that entirely - the remote command line is
# just two plain words, and the script travels as opaque stdin data.
remote_exec_script() {
  local key="$1" script="$2"
  case "${NODE_SSH_MODE[$key]:-}" in
    local)                 printf '%s' "$script" | bash -s ;;
    direct-fqdn|direct-ip) printf '%s' "$script" | _ssh_direct "${NODE_SSH_HOST[$key]}" bash -s ;;
    jump)                  printf '%s' "$script" | _ssh_jump "${NODE_SSH_HOST[$key]}" bash -s ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# --debug-pod plumbing: an SSH-free alternative for OS-level metrics on
# actual Kubernetes nodes (NOT applicable to non-member hosts like a
# dedicated NFS server - those still use SSH/local). Creates one minimal,
# non-privileged busybox Pod per node, execs the probe script into it the
# same way remote_exec_script() pipes a script over SSH stdin, then deletes
# the Pod immediately. Every created Pod is also tracked in
# CREATED_DEBUG_PODS for a best-effort cleanup pass on exit (see
# cleanup_on_exit above) in case something goes wrong before the normal
# per-pod delete runs.
# ---------------------------------------------------------------------------
declare -a CREATED_DEBUG_PODS=()

cleanup_debug_pods() {
  local p
  for p in "${CREATED_DEBUG_PODS[@]:-}"; do
    [[ -z "$p" ]] && continue
    kube delete pod "$p" -n "$DEBUG_POD_NAMESPACE" --ignore-not-found --wait=false --grace-period=0 >/dev/null 2>&1 || true
  done
}

# Kubernetes object names: lowercase alphanumeric + '-' only, no leading/
# trailing '-'. Node names are already valid, so this is just a safety net.
sanitize_pod_name() {
  printf '%s' "$1" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9-]/-/g; s/^-*//; s/-*$//'
}

# create_debug_pod <node> <pod_name> - minimal, non-privileged, read-only
# probe Pod pinned to <node>. Tracked in CREATED_DEBUG_PODS before the
# create call even completes, so a partial/failed create still gets a
# best-effort delete attempt (harmless no-op via --ignore-not-found if it
# never actually got created).
create_debug_pod() {
  local node="$1" pod_name="$2"
  CREATED_DEBUG_PODS+=("$pod_name")
  cat <<EOF | kube create -f - >/dev/null 2>&1
apiVersion: v1
kind: Pod
metadata:
  name: ${pod_name}
  namespace: ${DEBUG_POD_NAMESPACE}
  labels:
    app: dxo2-infra-eval-probe
spec:
  nodeName: ${node}
  restartPolicy: Never
  hostPID: true
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 0
  activeDeadlineSeconds: ${DEBUG_POD_TIMEOUT_SECONDS}
  tolerations:
    - operator: Exists
  containers:
    - name: probe
      image: ${DEBUG_POD_IMAGE}
      command: ["sleep", "${DEBUG_POD_TIMEOUT_SECONDS}"]
      resources:
        requests:
          cpu: "10m"
          memory: "16Mi"
        limits:
          cpu: "200m"
          memory: "64Mi"
      securityContext:
        allowPrivilegeEscalation: false
        privileged: false
        capabilities:
          drop: ["ALL"]
      volumeMounts:
        - name: hostroot
          mountPath: /host
          readOnly: true
  volumes:
    - name: hostroot
      hostPath:
        path: /
EOF
}

# wait_debug_pod_ready <pod_name> <timeout_seconds>
wait_debug_pod_ready() {
  local pod_name="$1" timeout="$2" waited=0 phase
  while (( waited < timeout )); do
    phase="$(kube get pod "$pod_name" -n "$DEBUG_POD_NAMESPACE" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "$phase" == "Running" ]] && return 0
    [[ "$phase" == "Failed" ]] && return 1
    sleep 1
    waited=$((waited + 1))
  done
  return 1
}

delete_debug_pod() {
  local pod_name="$1" i
  kube delete pod "$pod_name" -n "$DEBUG_POD_NAMESPACE" --ignore-not-found --wait=false --grace-period=0 >/dev/null 2>&1 || true
  local -a remaining=()
  for i in "${!CREATED_DEBUG_PODS[@]}"; do
    [[ "${CREATED_DEBUG_PODS[$i]}" != "$pod_name" ]] && remaining+=("${CREATED_DEBUG_PODS[$i]}")
  done
  CREATED_DEBUG_PODS=("${remaining[@]:-}")
}

# check_debug_pod_permissions - unlike the rest of this tool (pure "get"),
# --debug-pod needs create/exec/delete on pods in DEBUG_POD_NAMESPACE.
# Checked once upfront via the standard, read-only "kubectl auth can-i"
# self-check so a missing permission is diagnosed clearly in one place,
# rather than as N confusing per-node "failed to create" warnings.
check_debug_pod_permissions() {
  local ns="$DEBUG_POD_NAMESPACE" ok=1
  if ! kube auth can-i create pods -n "$ns" >/dev/null 2>&1; then
    log_err "  -> Missing RBAC: cannot create pods in namespace '${ns}'."
    ok=0
  fi
  if ! kube auth can-i create pods/exec -n "$ns" >/dev/null 2>&1; then
    log_err "  -> Missing RBAC: cannot exec into pods in namespace '${ns}'."
    ok=0
  fi
  if ! kube auth can-i delete pods -n "$ns" >/dev/null 2>&1; then
    log_err "  -> Missing RBAC: cannot delete pods in namespace '${ns}' - any probe pod created would be left behind."
    ok=0
  fi
  [[ "$ok" -eq 1 ]]
}

# fetch_debug_pod_probe <node> - creates the probe Pod, execs the probe
# script into it (stdin, same "bash -s"-style approach as SSH), captures
# output, deletes the Pod, and returns the raw probe text. Prints nothing
# and returns 1 if the Pod never became Ready in time.
fetch_debug_pod_probe() {
  local node="$1" pod_name raw
  pod_name="dxo2-probe-$(sanitize_pod_name "$node")-${RUN_TS}"
  [[ ${#pod_name} -gt 250 ]] && pod_name="${pod_name:0:250}"

  if ! create_debug_pod "$node" "$pod_name"; then
    log_warn "Failed to create debug pod on node '${node}' (RBAC? PodSecurity policy? image pull?)."
    delete_debug_pod "$pod_name"
    return 1
  fi

  if ! wait_debug_pod_ready "$pod_name" "$DEBUG_POD_TIMEOUT_SECONDS"; then
    log_warn "Debug pod on node '${node}' did not become Ready within ${DEBUG_POD_TIMEOUT_SECONDS}s - skipping (see 'kubectl describe pod ${pod_name} -n ${DEBUG_POD_NAMESPACE}' if it's still around)."
    delete_debug_pod "$pod_name"
    return 1
  fi

  if ! raw="$(printf '%s' "$(build_debug_pod_probe)" | kube exec -i "$pod_name" -n "$DEBUG_POD_NAMESPACE" -- sh -s 2>&1)"; then
    log_warn "Host ${node}: debug-pod exec failed - raw output (if any) captured for review."
  fi
  delete_debug_pod "$pod_name"
  printf '%s' "$raw"
}

# ---------------------------------------------------------------------------
# Remote probe: a single SSH round-trip per host running only standard,
# read-only OS utilities. Every tool is checked with `command -v` first; a
# missing OPTIONAL tool is reported as such (never installed by this script).
# ---------------------------------------------------------------------------
build_remote_probe() {
  local script
  script="$(cat <<'REMOTE_SCRIPT'
set -o pipefail
echo "###HOST### $(hostname -f 2>/dev/null || hostname)"
echo "###UPTIME### $(uptime 2>/dev/null)"
echo "###NPROC### $(nproc 2>/dev/null)"

echo "###FREE###"
if command -v free >/dev/null 2>&1; then
  free -m
else
  echo "MISSING: 'free' (procps/procps-ng package) - memory metrics unavailable on this host"
fi

echo "###DF###"
if command -v df >/dev/null 2>&1; then
  df -hT -x tmpfs -x devtmpfs -x squashfs 2>/dev/null || df -h
else
  echo "MISSING: 'df' (coreutils) - disk usage metrics unavailable on this host"
fi

echo "###VMSTAT###"
if command -v vmstat >/dev/null 2>&1; then
  vmstat __SAMPLE_SECONDS__ __SAMPLE_COUNT__
else
  echo "MISSING: 'vmstat' (procps/procps-ng package) - load/CPU-steal metrics unavailable on this host"
fi

echo "###MPSTAT###"
if command -v mpstat >/dev/null 2>&1; then
  mpstat __SAMPLE_SECONDS__ __SAMPLE_COUNT__
else
  echo "MISSING: 'mpstat' (sysstat package) - ask the node admin to install sysstat for per-CPU detail"
fi

echo "###IOSTAT###"
if command -v iostat >/dev/null 2>&1; then
  iostat -xz __SAMPLE_SECONDS__ __SAMPLE_COUNT__
else
  echo "MISSING: 'iostat' (sysstat package) - ask the node admin to install sysstat for disk I/O metrics"
fi

echo "###NFSMOUNTS###"
if command -v mount >/dev/null 2>&1; then
  mount -t nfs,nfs4 2>/dev/null
else
  echo "MISSING: 'mount' - NFS mount listing unavailable on this host"
fi

echo "###NFSIOSTAT###"
if command -v nfsiostat >/dev/null 2>&1; then
  nfsiostat __SAMPLE_SECONDS__ __SAMPLE_COUNT__
else
  echo "MISSING: 'nfsiostat' (nfs-utils package) - ask the node admin to install nfs-utils for NFS I/O metrics"
fi

echo "###NFSSTAT_SERVER###"
if command -v nfsstat >/dev/null 2>&1; then
  nfsstat -s 2>/dev/null || echo "'nfsstat -s' returned no data (host is likely not an NFS server)"
else
  echo "MISSING: 'nfsstat' (nfs-utils package)"
fi

# Fetched once and reused for both the hung-task and OOM checks below, so
# a permission problem is only diagnosed (and only costs one extra
# command) once, not twice. Distinguishing "couldn't read it" from
# "read it, found nothing" matters: without root or systemd-journal/adm
# group membership, journalctl/dmesg commonly emit a warning rather than
# failing outright (e.g. "not seeing messages from other users"), which
# would otherwise silently look identical to a genuinely quiet system.
KLOG=""; KLOG_STATE="ok"
if command -v journalctl >/dev/null 2>&1; then
  KLOG="$(journalctl -k --since "-2 hour" 2>&1)"
  if printf '%s' "$KLOG" | grep -qiE 'permission denied|access denied|not permitted|not seeing messages|no journal files'; then
    KLOG_STATE="denied"
  fi
elif command -v dmesg >/dev/null 2>&1; then
  KLOG="$(dmesg 2>&1)"
  if printf '%s' "$KLOG" | grep -qiE 'permission denied|access denied|not permitted'; then
    KLOG_STATE="denied"
  fi
else
  KLOG_STATE="missing"
fi

echo "###HUNGTASK###"
case "$KLOG_STATE" in
  missing) echo "MISSING: 'journalctl' and 'dmesg' - kernel stall detection unavailable on this host" ;;
  denied)  echo "MISSING: kernel log present but not readable by this user (needs root or systemd-journal/adm group membership) - kernel stall detection unavailable" ;;
  *)       printf '%s\n' "$KLOG" | grep -Ei 'hung_task|blocked for more than|nfs: server .* not responding' | tail -n 10 ;;
esac

echo "###OOM###"
case "$KLOG_STATE" in
  missing) echo "MISSING: 'journalctl' and 'dmesg' - OOM detection unavailable on this host" ;;
  denied)  echo "MISSING: kernel log present but not readable by this user (needs root or systemd-journal/adm group membership) - OOM detection unavailable" ;;
  *)       printf '%s\n' "$KLOG" | grep -i 'oom-kill' | tail -n 10 ;;
esac

echo "###END###"
REMOTE_SCRIPT
)"
  script="${script//__SAMPLE_SECONDS__/${SAMPLE_SECONDS}}"
  script="${script//__SAMPLE_COUNT__/${SAMPLE_COUNT}}"
  printf '%s' "$script"
}

# ---------------------------------------------------------------------------
# busybox/POSIX-sh probe for --debug-pod mode. Deliberately plain POSIX
# shell (no bashisms - busybox's ash does not support all of them) and
# reads only /proc, /sys and (read-only) /host - never writes anything.
#
# Most of the marker sections intentionally match build_remote_probe()'s
# exact format (###UPTIME### text containing "load average: a, b, c",
# ###FREE### with "Mem:" as field 1, total as field 2, available as the
# last field) so the SAME downstream parse_section()-based parsing works
# unchanged for both collection modes. CPU/steal is the one exception -
# busybox has neither vmstat nor mpstat, so it's computed here directly
# from two /proc/stat samples and reported under its own honest
# "###CPUSTAT###" marker instead of faking a vmstat-shaped table.
#
# /proc/stat, /proc/meminfo and /proc/loadavg reflect the HOST kernel's
# global counters regardless of hostPID (they are not PID-namespaced);
# hostPID is set on the Pod anyway to match kubectl-debug-node's own
# convention and leave room for future per-process probes. "df /host"
# resolves to the real underlying host filesystem (bind mounts don't
# create a new filesystem) but only covers the host's root filesystem -
# other separately-mounted host filesystems are not visible this way,
# since the container does not share the host's mount namespace.
# ---------------------------------------------------------------------------
build_debug_pod_probe() {
  local script
  script="$(cat <<'DEBUG_POD_SCRIPT'
echo "###HOST### $(cat /proc/sys/kernel/hostname 2>/dev/null || hostname 2>/dev/null || echo unknown)"

if [ -r /proc/loadavg ]; then
  echo "###UPTIME### load average: $(awk '{print $1", "$2", "$3}' /proc/loadavg)"
else
  echo "###UPTIME### MISSING: /proc/loadavg unreadable"
fi

echo "###NPROC### $(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo unknown)"

echo "###FREE###"
if [ -r /proc/meminfo ]; then
  awk '
    /^MemTotal:/     {t=$2}
    /^MemAvailable:/ {a=$2}
    END { printf "Mem: %d %d %d\n", t, t-a, a }
  ' /proc/meminfo
else
  echo "MISSING: /proc/meminfo unreadable"
fi

echo "###DF###"
if command -v df >/dev/null 2>&1; then
  df -h /host 2>/dev/null
  echo "(host root filesystem only via this collection method - other host mounts are not visible)"
else
  echo "MISSING: 'df' not available in this image"
fi

echo "###CPUSTAT###"
if [ -r /proc/stat ]; then
  set -- $(awk '/^cpu /{print $2,$3,$4,$5,$6,$7,$8,$9}' /proc/stat)
  u1=$1; n1=$2; s1=$3; i1=$4; w1=$5; ir1=$6; so1=$7; st1=$8
  sleep __SAMPLE_SECONDS__
  set -- $(awk '/^cpu /{print $2,$3,$4,$5,$6,$7,$8,$9}' /proc/stat)
  u2=$1; n2=$2; s2=$3; i2=$4; w2=$5; ir2=$6; so2=$7; st2=$8
  total1=$((u1+n1+s1+i1+w1+ir1+so1+st1))
  total2=$((u2+n2+s2+i2+w2+ir2+so2+st2))
  dtotal=$((total2-total1))
  if [ "$dtotal" -gt 0 ]; then
    idle_pct=$(( (i2-i1)*100/dtotal ))
    steal_pct=$(( (st2-st1)*100/dtotal ))
  else
    idle_pct=100; steal_pct=0
  fi
  echo "idle=${idle_pct} steal=${steal_pct}"
else
  echo "MISSING: /proc/stat unreadable"
fi

echo "###MPSTAT_MISSING###"
echo "###IOSTAT_MISSING###"

echo "###NFSMOUNTS###"
grep -E ' nfs4? ' /proc/mounts 2>/dev/null
true

echo "###NFSIOSTAT_MISSING###"
echo "###NFSSTAT_MISSING###"

# Fetched once and reused for both checks below (see the equivalent
# comment in build_remote_probe()) - all capabilities are dropped on this
# Pod for safety, so dmesg commonly exists (busybox bundles it) but is
# denied at the syscall level; that's a real "couldn't check", distinct
# from a genuinely quiet system, and worth saying so rather than a bare 0.
KLOG=""; KLOG_STATE="ok"
if command -v dmesg >/dev/null 2>&1; then
  KLOG="$(dmesg 2>&1)"
  if printf '%s' "$KLOG" | grep -qiE 'permission denied|access denied|not permitted'; then
    KLOG_STATE="denied"
  fi
else
  KLOG_STATE="missing"
fi

echo "###HUNGTASK###"
case "$KLOG_STATE" in
  missing) echo "MISSING: 'dmesg' not available in this image" ;;
  denied)  echo "MISSING: dmesg present but denied (this Pod drops all capabilities, including CAP_SYSLOG) - kernel stall detection unavailable" ;;
  *)       printf '%s\n' "$KLOG" | grep -Ei 'hung_task|blocked for more than|nfs: server .* not responding' | tail -n 10 ;;
esac

echo "###OOM###"
case "$KLOG_STATE" in
  missing) echo "MISSING: 'dmesg' not available in this image" ;;
  denied)  echo "MISSING: dmesg present but denied (this Pod drops all capabilities, including CAP_SYSLOG) - OOM detection unavailable" ;;
  *)       printf '%s\n' "$KLOG" | grep -i 'oom-kill' | tail -n 10 ;;
esac

echo "###END###"
DEBUG_POD_SCRIPT
)"
  script="${script//__SAMPLE_SECONDS__/${SAMPLE_SECONDS}}"
  printf '%s' "$script"
}

# Extracts the lines belonging to a "###MARKER###" section from raw probe output.
parse_section() {
  local raw="$1" marker="$2"
  awk -v m="###${marker}###" '
    $0 ~ "^" m "([[:space:]]|$)" { grab=1; sub("^" m "[[:space:]]*", ""); if (length($0)) print; next }
    /^###[A-Z_]+###/ { grab=0 }
    grab { print }
  ' <<<"$raw"
}

# ---------------------------------------------------------------------------
# Threshold colouring for the console summary table
# ---------------------------------------------------------------------------

# Returns just the ANSI colour code (or "" if val isn't numeric / no tty) for
# a value against warn/crit thresholds - shared by colourize_pct() and the
# ASCII node map below so the two never disagree on what counts as "hot".
colour_for() {
  local val="$1" warn="$2" crit="$3"
  if [[ ! "$val" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    printf ''
    return
  fi
  if awk -v v="$val" -v c="$crit" 'BEGIN{exit !(v>=c)}'; then
    printf '%s' "$C_RED"
  elif awk -v v="$val" -v w="$warn" 'BEGIN{exit !(v>=w)}'; then
    printf '%s' "$C_YEL"
  else
    printf '%s' "$C_GRN"
  fi
}

colourize_pct() {
  local val="$1" warn="$2" crit="$3"
  if [[ ! "$val" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    printf 'NA'
    return
  fi
  printf '%s%s%%%s' "$(colour_for "$val" "$warn" "$crit")" "$val" "$C_RST"
}

write_csv_row() {
  printf '%s\n' "$*" >>"$CSV_FILE"
}

# Strips ANSI colour escapes - used when embedding otherwise-colourized
# text (like the node map) into summary.md, which must never contain them.
strip_ansi() {
  sed -E 's/\x1b\[[0-9;]*m//g'
}

# ---------------------------------------------------------------------------
# ASCII node map - a quick-glance layout of every node/storage host as a
# fixed-width box showing CPU/Mem/Disk usage bars, CPU steal% and SSH
# reachability. Built from nodes.csv (already fully populated by the time
# this runs) rather than threading extra state through collect_host_metrics.
# Plain 7-bit ASCII on purpose (+, -, |, #) so column alignment can never be
# thrown off by a non-UTF-8 locale or a font that renders box-drawing/block
# characters at an unexpected width.
# ---------------------------------------------------------------------------
NODE_MAP_CARD_INNER=26   # characters between the box's left/right "|"
NODE_MAP_BAR_WIDTH=12    # characters between the bar's "[" and "]"

pad_right() {
  local text="$1" width="$2"
  if (( ${#text} > width )); then
    printf '%s' "${text:0:$((width-1))}."
  else
    printf '%-*s' "$width" "$text"
  fi
}

pad_center() {
  local text="$1" width="$2" len left right
  len=${#text}
  if (( len >= width )); then
    printf '%s' "${text:0:$width}"
    return
  fi
  left=$(( (width - len) / 2 ))
  right=$(( width - len - left ))
  printf '%*s%s%*s' "$left" '' "$text" "$right" ''
}

# ascii_bar <pct-or-NA> <width> - "############----" style bar, or a
# centered "n/a" when the value isn't a plain number.
ascii_bar() {
  local pct="$1" width="$2" filled empty
  if [[ ! "$pct" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    pad_center 'n/a' "$width"
    return
  fi
  filled="$(awk -v p="$pct" -v w="$width" 'BEGIN{f=int((p*w/100)+0.5); if(f>w)f=w; if(f<0)f=0; print f}')"
  empty=$(( width - filled ))
  printf '%s%s' "$(printf '%*s' "$filled" '' | tr ' ' '#')" "$(printf '%*s' "$empty" '' | tr ' ' '-')"
}

# fmt_pct4 <pct-or-NA> - fixed 4-character right-justified field, e.g.
# "  9%", "100%", " n/a" - keeps every metric line exactly the same width.
fmt_pct4() {
  local v="$1"
  if [[ "$v" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    awk -v x="$v" 'BEGIN{printf "%3.0f%%", x}'
  else
    printf ' n/a'
  fi
}

# metric_line <label> <pct-or-NA> <warn> <crit> - one colourized, fixed
# width "LABEL [####----] NN%" line sized to fit NODE_MAP_CARD_INNER exactly.
metric_line() {
  local label="$1" val="$2" warn="$3" crit="$4" line
  line="$(printf ' %-5s [%s] %s' "$label" "$(ascii_bar "$val" "$NODE_MAP_BAR_WIDTH")" "$(fmt_pct4 "$val")")"
  printf '%s%s%s' "$(colour_for "$val" "$warn" "$crit")" "$line" "$C_RST"
}

# render_node_card <name> <role> <cpu%> <mem%> <disk%> <steal%> <ssh_mode>
#
# Prints one fixed-height (7 lines), fixed-width box for a single host.
render_node_card() {
  local name="$1" role="$2" cpu_pct="$3" mem_pct="$4" disk_pct="$5" steal_pct="$6" ssh_mode="$7"
  local w="$NODE_MAP_CARD_INNER" border title footer ssh_label ssh_colour steal_txt

  case "$ssh_mode" in
    direct-fqdn|direct-ip) ssh_label="ssh:ok"; ssh_colour="$C_GRN" ;;
    jump)                  ssh_label="ssh:jump"; ssh_colour="$C_GRN" ;;
    local)                 ssh_label="local"; ssh_colour="$C_GRN" ;;
    debug-pod)             ssh_label="debug-pod"; ssh_colour="$C_GRN" ;;
    alloc)                 ssh_label="alloc"; ssh_colour="$C_YEL" ;;
    *)                     ssh_label="ssh:n/a"; ssh_colour="$C_YEL" ;;
  esac
  steal_txt="steal:$(fmt_pct4 "$steal_pct" | sed 's/^ *//')"

  border="+$(printf '%*s' "$w" '' | tr ' ' '-')+"
  title="| $(pad_right "${name} (${role})" $((w-1)))|"
  footer="| $(colour_for "$steal_pct" "$STEAL_WARN_PCT" "$STEAL_CRIT_PCT")$(pad_right "$steal_txt" 12)${C_RST}${ssh_colour}$(pad_right "$ssh_label" $((w-13)))${C_RST}|"

  printf '%s\n' "$border"
  printf '%s\n' "$title"
  printf '|%s|\n' "$(metric_line 'CPU' "$cpu_pct" "$CPU_WARN_PCT" "$CPU_CRIT_PCT")"
  printf '|%s|\n' "$(metric_line 'MEM' "$mem_pct" "$MEM_WARN_PCT" "$MEM_CRIT_PCT")"
  printf '|%s|\n' "$(metric_line 'DISK' "$disk_pct" "$DISK_WARN_PCT" "$DISK_CRIT_PCT")"
  printf '%s\n' "$footer"
  printf '%s\n' "$border"
}

# render_ascii_node_map <csv_file> - reads nodes.csv and prints all host
# cards, N per row (NODE_MAP_CARDS_PER_ROW), side by side.
render_ascii_node_map() {
  local csv="$1" per_row="${NODE_MAP_CARDS_PER_ROW:-3}"
  local -a card_text=()
  local line name role cpu mem disk steal ssh_mode is_header=1

  # CPU/Mem bars deliberately read the cpu_used_pct/mem_used_pct columns,
  # not the kubectl-top ones - the latter need metrics-server, which
  # plenty of real clusters don't have installed, and would leave every
  # card's CPU/Mem blank even on hosts we have real (or allocation-
  # fallback) data for. Disk/steal come only from an actual OS-level probe.
  while IFS=',' read -r name role _cpu_cap _mem_cap _ktop_cpu _ktop_mem _load cpu mem disk _iostat steal _nfsrtt _hung _oom _metrics_source ssh_mode; do
    if [[ "$is_header" -eq 1 ]]; then is_header=0; continue; fi
    [[ -z "$name" ]] && continue
    card_text+=("$(render_node_card "$name" "$role" "$cpu" "$mem" "$disk" "$steal" "$ssh_mode")")
  done <"$csv"

  local total=${#card_text[@]}
  (( total == 0 )) && return

  local start
  for ((start=0; start<total; start+=per_row)); do
    local n_in_row=$(( total - start < per_row ? total - start : per_row ))
    local -a lines_k
    local k li
    for ((k=0; k<n_in_row; k++)); do
      mapfile -t "lines_$k" <<<"${card_text[$((start+k))]}"
    done
    for ((li=0; li<7; li++)); do
      local row=""
      for ((k=0; k<n_in_row; k++)); do
        local -n arrref="lines_$k"
        row+="${arrref[$li]} "
      done
      printf '%s\n' "${row% }"
    done
    printf '\n'
  done
}

# ---------------------------------------------------------------------------
# Per-host metrics collection (used for both k8s nodes and NFS storage hosts)
# ---------------------------------------------------------------------------
collect_host_metrics() {
  local name="$1" ip="$2" role="$3"
  local cpu_cap="${4:-NA}" mem_cap_gb="${5:-NA}" preferred="${6:-}" k8s_node="${7:-}"
  local ssh_mode="none" raw="" already_fetched=0

  if [[ "$COLLECT_VIA_DEBUG_POD" -eq 1 && -n "$k8s_node" ]]; then
    log_info "Host ${name}: collecting OS-level metrics via a short-lived busybox debug pod on node '${k8s_node}' (no SSH)..."
    if raw="$(fetch_debug_pod_probe "$k8s_node")"; then
      ssh_mode="debug-pod"
    else
      ssh_mode="none"
    fi
    already_fetched=1
  elif [[ "$SKIP_SSH" -eq 0 ]]; then
    detect_ssh_mode "$name" "$ip" "$preferred"
    ssh_mode="${NODE_SSH_MODE[$name]}"
  fi

  if [[ "$SKIP_SSH" -eq 1 && "$already_fetched" -eq 0 ]] || [[ "$ssh_mode" == "none" ]]; then
    # No OS-level probe worked (or none was attempted). Rather than blank
    # NA across the board, fall back to what the node's own description
    # already tells us via kubectl: allocatable capacity, and the sum of
    # what's currently *requested* by pods scheduled there (see
    # collect_pod_resource_totals()). This is NOT measured OS usage - it's
    # clearly flagged via the metrics_source column/label so it's never
    # mistaken for the real thing.
    local alloc_cpu_pct="NA" alloc_mem_pct="NA" alloc_disk_pct="NA" metrics_source="unavailable" fallback_ssh_mode="unreachable"
    if [[ -n "$k8s_node" && -n "${NODE_ALLOC_POD_COUNT[$k8s_node]:-}" ]]; then
      local node_alloc_cpu_m node_alloc_mem_mi node_alloc_eph_mi
      node_alloc_cpu_m="$(to_millicores "${NODE_CPU_ALLOC_BY_NAME[$k8s_node]:-0}")"
      node_alloc_mem_mi="$(to_mib "${NODE_MEM_ALLOC_BY_NAME[$k8s_node]:-0}")"
      node_alloc_eph_mi="$(to_mib "${NODE_EPHEMERAL_ALLOC_BY_NAME[$k8s_node]:-0}")"
      alloc_cpu_pct="$(awk -v a="${NODE_ALLOC_REQ_CPU_M[$k8s_node]:-0}" -v b="$node_alloc_cpu_m" 'BEGIN{ if (b>0) printf "%.0f", (a/b)*100; else print "NA" }')"
      alloc_mem_pct="$(awk -v a="${NODE_ALLOC_REQ_MEM_MI[$k8s_node]:-0}" -v b="$node_alloc_mem_mi" 'BEGIN{ if (b>0) printf "%.0f", (a/b)*100; else print "NA" }')"
      # Ephemeral-storage requests are commonly left unset by workloads
      # (unlike cpu/memory), so this is often NA even when cpu/mem aren't -
      # an honest reflection of what the node description actually offers.
      alloc_disk_pct="$(awk -v a="${NODE_ALLOC_REQ_EPHEMERAL_MI[$k8s_node]:-0}" -v b="$node_alloc_eph_mi" 'BEGIN{ if (b>0 && a>0) printf "%.0f", (a/b)*100; else print "NA" }')"
      metrics_source="allocated"
      fallback_ssh_mode="alloc"
      log_warn "Host ${name}: no OS-level access - showing pod-requested resources from the node description instead (NOT measured OS usage; see 'Per-node allocated pod resources' above)."
    else
      log_warn "Host ${name} (${ip}): no OS-level metrics available - recording kubectl-derived metrics only."
    fi
    printf 'No OS-level probe attempted or available for %s (%s)\n' "$name" "$ip" >"${RAW_DIR}/${name}.log"
    write_csv_row "${name},${role},${cpu_cap},${mem_cap_gb},${KTOP_CPU_PCT[$name]:-NA},${KTOP_MEM_PCT[$name]:-NA},NA,${alloc_cpu_pct},${alloc_mem_pct},${alloc_disk_pct},NA,NA,NA,NA,NA,${metrics_source},${fallback_ssh_mode}"
    if [[ "$metrics_source" == "allocated" ]]; then
      report "  ${name} (${role}): allocated (requested by pods, NOT measured) - cpu=$(colourize_pct "$alloc_cpu_pct" "$CPU_WARN_PCT" "$CPU_CRIT_PCT") mem=$(colourize_pct "$alloc_mem_pct" "$MEM_WARN_PCT" "$MEM_CRIT_PCT") disk=$(colourize_pct "$alloc_disk_pct" "$DISK_WARN_PCT" "$DISK_CRIT_PCT")"
    else
      report "  ${name} (${role}): no OS-level metrics - kubectl-only. cpu=${KTOP_CPU_PCT[$name]:-NA}% mem=${KTOP_MEM_PCT[$name]:-NA}%"
    fi
    return
  fi

  if [[ "$already_fetched" -eq 0 ]]; then
    if [[ "$ssh_mode" == "local" ]]; then
      log_info "Host ${name} (${ip}): this is the local machine - collecting OS-level metrics directly, no SSH needed..."
    else
      log_info "Host ${name} (${ip}): collecting OS-level metrics via SSH (${ssh_mode} -> ${NODE_SSH_HOST[$name]})..."
    fi
    if ! raw="$(remote_exec_script "$name" "$(build_remote_probe)" 2>&1)"; then
      log_warn "Host ${name} (${ip}): remote probe command failed - raw output (if any) saved for review."
    fi
  fi
  printf '%s\n' "$raw" >"${RAW_DIR}/${name}.log"

  local loadavg mem_total mem_avail mem_used_pct cpu_used_pct disk_max_pct steal_pct nfs_rtt hung_n oom_n iostat_max_util

  loadavg="$(parse_section "$raw" UPTIME | awk -F'load average:' '{print $2}' | sed 's/^ *//')"
  [[ -z "$loadavg" ]] && loadavg="NA"
  # "N.NN, N.NN, N.NN" contains literal commas - unsafe as-is inside a CSV
  # field (write_csv_row joins fields with commas and does not quote them).
  loadavg="${loadavg//, //}"

  mem_total="$(parse_section "$raw" FREE | awk '/^Mem:/{print $2}')"
  mem_avail="$(parse_section "$raw" FREE | awk '/^Mem:/{print $NF}')"
  if [[ -n "$mem_total" && -n "$mem_avail" && "$mem_total" =~ ^[0-9]+$ && "$mem_total" -gt 0 ]]; then
    mem_used_pct=$(( (mem_total - mem_avail) * 100 / mem_total ))
  else
    mem_used_pct="NA"
  fi

  # Scans every field for a bare "NN%" token rather than assuming a fixed
  # column index - `df -hT` (SSH path) and busybox's plain `df -h` (no -T
  # support, --debug-pod path) put the Use% column in different positions,
  # and this works for both without needing a mode-specific parser.
  disk_max_pct="$(parse_section "$raw" DF | awk '
    NR==1 { next }
    { for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+%$/) { v=$i; gsub("%","",v); if (v+0>m) m=v+0 } }
    END { if (m=="") print "NA"; else print m+0 }
  ')"
  [[ -z "$disk_max_pct" ]] && disk_max_pct="NA"

  if [[ "$ssh_mode" == "debug-pod" ]]; then
    # busybox has neither vmstat nor mpstat - build_debug_pod_probe()
    # computes idle%/steal% itself from two /proc/stat samples and reports
    # them under its own honest "###CPUSTAT### idle=NN steal=NN" marker.
    local cpustat idle_v steal_v
    cpustat="$(parse_section "$raw" CPUSTAT)"
    idle_v="$(printf '%s' "$cpustat" | grep -Eo 'idle=[0-9]+' | cut -d= -f2 || true)"
    steal_v="$(printf '%s' "$cpustat" | grep -Eo 'steal=[0-9]+' | cut -d= -f2 || true)"
    if [[ -n "$idle_v" ]]; then cpu_used_pct=$(( 100 - idle_v )); else cpu_used_pct="NA"; fi
    steal_pct="${steal_v:-NA}"
  else
    # Both of these locate their column by position in vmstat's own header
    # line rather than assuming a fixed index - newer procps-ng builds
    # append a "gu" (guest%) column after "st", which would otherwise make
    # a fixed $NF silently report guest time instead of steal time here.
    steal_pct="$(parse_section "$raw" VMSTAT | awk '
      /^[[:space:]]*r[[:space:]]+b[[:space:]]+swpd/ { for (i=1;i<=NF;i++) if ($i=="st") stcol=i; next }
      stcol && $1 ~ /^[0-9]+$/ { st=$(stcol) }
      END { if (st=="") print "NA"; else print st+0 }
    ')"
    [[ -z "$steal_pct" ]] && steal_pct="NA"

    # Overall CPU busy% (100 - idle%) from vmstat - this is what actually
    # drives the node map's CPU bar. kubectl-derived cpu% (KTOP_CPU_PCT,
    # still recorded separately below) requires metrics-server, which many
    # real clusters simply don't have installed; this OS-level figure
    # works regardless, the same way disk_max_pct/steal_pct already do.
    cpu_used_pct="$(parse_section "$raw" VMSTAT | awk '
      /^[[:space:]]*r[[:space:]]+b[[:space:]]+swpd/ { for (i=1;i<=NF;i++) if ($i=="id") idcol=i; next }
      idcol && $1 ~ /^[0-9]+$/ { id=$(idcol) }
      END { if (id=="") print "NA"; else printf "%d", 100-id }
    ')"
    [[ -z "$cpu_used_pct" ]] && cpu_used_pct="NA"
  fi

  iostat_max_util="$(parse_section "$raw" IOSTAT | awk '$1 ~ /^(sd|nvme|vd|xvd|dm-)/ {u=$NF; if (u+0>m) m=u+0} END{if (m=="") print "NA"; else print m+0}')"
  [[ -z "$iostat_max_util" ]] && iostat_max_util="NA"

  nfs_rtt="$(parse_section "$raw" NFSIOSTAT | grep -Eo '[0-9.]+$' | sort -n | tail -1 || true)"
  [[ -z "$nfs_rtt" ]] && nfs_rtt="NA"

  hung_n="$(parse_section "$raw" HUNGTASK | grep -vc '^MISSING:' || true)"
  oom_n="$(parse_section "$raw" OOM | grep -vc '^MISSING:' || true)"
  # "0" legitimately means either "checked, found nothing" or "couldn't
  # check at all" (missing tool, or - commonly for a non-root user without
  # systemd-journal/adm group membership - permission denied); the raw
  # probe distinguishes these with a "MISSING: ..." line, so surface that
  # here as NA rather than a possibly-reassuring "0".
  if parse_section "$raw" HUNGTASK | grep -q '^MISSING:'; then
    log_warn "Host ${name}: kernel hung-task/OOM detection unavailable - $(parse_section "$raw" HUNGTASK | grep '^MISSING:' | head -n1 | sed 's/^MISSING: //')"
    hung_n="NA"
    oom_n="NA"
  fi

  write_csv_row "${name},${role},${cpu_cap},${mem_cap_gb},${KTOP_CPU_PCT[$name]:-NA},${KTOP_MEM_PCT[$name]:-NA},${loadavg},${cpu_used_pct},${mem_used_pct},${disk_max_pct},${iostat_max_util},${steal_pct},${nfs_rtt},${hung_n},${oom_n},measured,${ssh_mode}"

  report "  ${name} (${role}) load_avg=${loadavg} cpu=$(colourize_pct "$cpu_used_pct" "$CPU_WARN_PCT" "$CPU_CRIT_PCT") mem=$(colourize_pct "$mem_used_pct" "$MEM_WARN_PCT" "$MEM_CRIT_PCT") disk_max=$(colourize_pct "$disk_max_pct" "$DISK_WARN_PCT" "$DISK_CRIT_PCT") io_util_max=$(colourize_pct "$iostat_max_util" 70 90) cpu_steal=$(colourize_pct "$steal_pct" "$STEAL_WARN_PCT" "$STEAL_CRIT_PCT") nfs_rtt=${nfs_rtt}ms hung_task_lines=${hung_n} oom_lines=${oom_n}"

  if [[ "$steal_pct" != "NA" ]] && awk -v v="$steal_pct" -v w="$STEAL_WARN_PCT" 'BEGIN{exit !(v>=w)}'; then
    log_warn "Host ${name}: CPU steal time is ${steal_pct}% - this is the classic sign of ESX/hypervisor contention under sustained load."
  fi
  if [[ "$hung_n" =~ ^[0-9]+$ ]] && [[ "$hung_n" -gt 0 ]]; then
    log_warn "Host ${name}: ${hung_n} kernel hung-task / NFS-not-responding log line(s) in the last 2 hours - see ${RAW_DIR}/${name}.log"
  fi
  if [[ "$oom_n" =~ ^[0-9]+$ ]] && [[ "$oom_n" -gt 0 ]]; then
    log_warn "Host ${name}: ${oom_n} OOM-killer event(s) in the last 2 hours - see ${RAW_DIR}/${name}.log"
  fi
}

# ---------------------------------------------------------------------------
# Cluster-wide aggregate totals
# ---------------------------------------------------------------------------
TOTAL_ALLOC_CPU_M=0
TOTAL_ALLOC_MEM_MI=0
TOTAL_USED_CPU_M=0
TOTAL_USED_MEM_MI=0

compute_cluster_totals() {
  local i
  for i in "${!NODE_NAMES[@]}"; do
    TOTAL_ALLOC_CPU_M=$(( TOTAL_ALLOC_CPU_M + $(to_millicores "${NODE_CPU_ALLOC[$i]}") ))
    TOTAL_ALLOC_MEM_MI=$(( TOTAL_ALLOC_MEM_MI + $(to_mib "${NODE_MEM_ALLOC[$i]}") ))
  done

  if [[ -n "$CLUSTER_TOP_NODES" ]]; then
    local _name cpu_cores _cpu_pct mem_bytes _mem_pct
    while IFS=' ' read -r _name cpu_cores _cpu_pct mem_bytes _mem_pct; do
      [[ -z "$_name" ]] && continue
      TOTAL_USED_CPU_M=$(( TOTAL_USED_CPU_M + $(to_millicores "$cpu_cores") ))
      TOTAL_USED_MEM_MI=$(( TOTAL_USED_MEM_MI + $(to_mib "$mem_bytes") ))
    done <<<"$CLUSTER_TOP_NODES"
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  report "======================================================================"
  report " DX O2 Infrastructure Evaluation - ${RUN_TS}"
  report " Entry point supplied      : ${ENTRY_HOST}"
  report " SSH node-level collection : $([[ $SKIP_SSH -eq 1 ]] && echo "disabled (--skip-ssh)" || echo "enabled (user: ${SSH_USER})")"
  report " Report directory          : ${REPORT_DIR}"
  report "======================================================================"

  md "# DX O2 Infrastructure Evaluation"
  md ""
  md "- **Run:** ${RUN_TS}"
  md "- **Entry point supplied:** ${ENTRY_HOST}"
  md "- **SSH node-level collection:** $([[ $SKIP_SSH -eq 1 ]] && echo "disabled (--skip-ssh)" || echo "enabled (user: ${SSH_USER})")"
  md "- **Report directory:** \`${REPORT_DIR}\`"

  check_prerequisites
  verify_cluster_reachable
  discover_nodes
  discover_nfs_targets
  collect_cluster_top
  collect_pod_resource_totals
  compute_cluster_totals

  report ""
  report "--- Cluster capacity vs. current usage -------------------------------"
  local cpu_used_pct mem_used_pct cpu_headroom mem_headroom
  local cpu_used_str mem_used_str cpu_used_str_plain mem_used_str_plain
  cpu_headroom=$(( TOTAL_ALLOC_CPU_M/1000 - BASELINE_RECOMMENDED_CPU ))
  mem_headroom=$(( TOTAL_ALLOC_MEM_MI/1024 - BASELINE_RECOMMENDED_MEM_GB ))
  if [[ "$METRICS_AVAILABLE" -eq 1 ]]; then
    cpu_used_pct="$(awk -v a="$TOTAL_USED_CPU_M" -v b="$TOTAL_ALLOC_CPU_M" 'BEGIN{ if (b>0) printf "%.1f", (a/b)*100; else print "NA" }')"
    mem_used_pct="$(awk -v a="$TOTAL_USED_MEM_MI" -v b="$TOTAL_ALLOC_MEM_MI" 'BEGIN{ if (b>0) printf "%.1f", (a/b)*100; else print "NA" }')"
    cpu_used_str="$(( TOTAL_USED_CPU_M / 1000 )) cores ($(colourize_pct "$cpu_used_pct" "$CPU_WARN_PCT" "$CPU_CRIT_PCT") of allocatable)"
    mem_used_str="$(( TOTAL_USED_MEM_MI / 1024 )) GiB ($(colourize_pct "$mem_used_pct" "$MEM_WARN_PCT" "$MEM_CRIT_PCT") of allocatable)"
    cpu_used_str_plain="$(( TOTAL_USED_CPU_M / 1000 )) cores (${cpu_used_pct}% of allocatable)"
    mem_used_str_plain="$(( TOTAL_USED_MEM_MI / 1024 )) GiB (${mem_used_pct}% of allocatable)"
  else
    # metrics-server isn't available - "0 cores (0.0%)" would misleadingly
    # read as "measured and idle" rather than "not measured at all".
    cpu_used_pct="NA"; mem_used_pct="NA"
    cpu_used_str="NA (metrics-server unavailable - see warning above)"
    mem_used_str="NA (metrics-server unavailable - see warning above)"
    cpu_used_str_plain="$cpu_used_str"
    mem_used_str_plain="$mem_used_str"
  fi
  report "  Allocatable CPU   : $(( TOTAL_ALLOC_CPU_M / 1000 )) cores  (recommended baseline: ${BASELINE_RECOMMENDED_CPU} cores)"
  report "  Allocatable Memory: $(( TOTAL_ALLOC_MEM_MI / 1024 )) GiB  (recommended baseline: ${BASELINE_RECOMMENDED_MEM_GB} GB)"
  report "  Currently used CPU: ${cpu_used_str}"
  report "  Currently used Mem: ${mem_used_str}"
  report "  Headroom above the DX O2 recommended baseline: ${cpu_headroom} CPU cores, ${mem_headroom} GB RAM."
  report "  (Adjust BASELINE_RECOMMENDED_* in the config file to match the sizing profile - small/medium/large - actually deployed; see the DX O2 26.1 sizing guide.)"

  md ""
  md "## Cluster capacity vs. current usage"
  md ""
  md "| Metric | Value |"
  md "| --- | --- |"
  md "| Allocatable CPU | $(( TOTAL_ALLOC_CPU_M / 1000 )) cores (recommended baseline: ${BASELINE_RECOMMENDED_CPU}) |"
  md "| Allocatable Memory | $(( TOTAL_ALLOC_MEM_MI / 1024 )) GiB (recommended baseline: ${BASELINE_RECOMMENDED_MEM_GB} GB) |"
  md "| Currently used CPU | ${cpu_used_str_plain} |"
  md "| Currently used Memory | ${mem_used_str_plain} |"
  md "| Headroom above recommended baseline | ${cpu_headroom} CPU cores, ${mem_headroom} GB RAM |"
  md ""
  md "_Adjust \`BASELINE_RECOMMENDED_*\` in the config file to match the sizing profile actually deployed; see the DX O2 26.1 sizing guide._"

  report ""
  report "--- Per-node allocated pod resources (kubectl, always available) ------"
  md ""
  md "## Per-node allocated pod resources"
  md ""
  md "_Sum of container resource **requests** for pods scheduled on each node -"
  md "always available via kubectl, independent of SSH/debug-pod access. This is"
  md "what Kubernetes has committed to the node, not necessarily what's actually"
  md "being used - see \"Per-node OS-level metrics\" below for measured usage"
  md "where available._"
  md ""
  md "| Node | Allocatable CPU | Requested CPU | CPU % | Allocatable Mem | Requested Mem | Mem % | Pods |"
  md "| --- | --- | --- | --- | --- | --- | --- | --- |"
  local i node alloc_cpu_m alloc_mem_mi req_cpu_m req_mem_mi pod_count alloc_cpu_pct alloc_mem_pct
  for i in "${!NODE_NAMES[@]}"; do
    node="${NODE_NAMES[$i]}"
    alloc_cpu_m="$(to_millicores "${NODE_CPU_ALLOC[$i]}")"
    alloc_mem_mi="$(to_mib "${NODE_MEM_ALLOC[$i]}")"
    req_cpu_m="${NODE_ALLOC_REQ_CPU_M[$node]:-0}"
    req_mem_mi="${NODE_ALLOC_REQ_MEM_MI[$node]:-0}"
    pod_count="${NODE_ALLOC_POD_COUNT[$node]:-0}"
    alloc_cpu_pct="$(awk -v a="$req_cpu_m" -v b="$alloc_cpu_m" 'BEGIN{ if (b>0) printf "%.0f", (a/b)*100; else print "NA" }')"
    alloc_mem_pct="$(awk -v a="$req_mem_mi" -v b="$alloc_mem_mi" 'BEGIN{ if (b>0) printf "%.0f", (a/b)*100; else print "NA" }')"
    report "  $(printf '%-20s' "$node") allocatable $(( alloc_cpu_m/1000 ))cpu/$(( alloc_mem_mi/1024 ))GiB - requested ${req_cpu_m}m ($(colourize_pct "$alloc_cpu_pct" "$CPU_WARN_PCT" "$CPU_CRIT_PCT")) / $(( req_mem_mi/1024 ))GiB ($(colourize_pct "$alloc_mem_pct" "$MEM_WARN_PCT" "$MEM_CRIT_PCT")) - ${pod_count} pods"
    md "| ${node} | $(( alloc_cpu_m / 1000 )) cores | ${req_cpu_m}m | ${alloc_cpu_pct}% | $(( alloc_mem_mi / 1024 )) GiB | ${req_mem_mi} MiB | ${alloc_mem_pct}% | ${pod_count} |"
  done

  if [[ -n "$CLUSTER_TOP_PODS" ]]; then
    report ""
    report "--- Top pods by CPU/memory (kubectl top pods -A) ----------------------"
    printf '%s\n' "$CLUSTER_TOP_PODS" | while read -r line; do report "  ${line}"; done

    md ""
    md "## Top pods by CPU/memory (\`kubectl top pods -A\`)"
    md ""
    md '```'
    printf '%s\n' "$CLUSTER_TOP_PODS" >>"$MD_FILE"
    md '```'
  fi

  report ""
  report "--- Per-node OS-level metrics ------------------------------------------"
  if [[ "$COLLECT_VIA_DEBUG_POD" -eq 1 ]]; then
    if ! check_debug_pod_permissions; then
      COLLECT_VIA_DEBUG_POD=0
      if [[ "$SKIP_SSH" -eq 0 ]] && command -v ssh >/dev/null 2>&1; then
        log_err "Disabling --debug-pod for this run due to missing permissions (see above); falling back to SSH for per-node metrics."
      else
        log_err "Disabling --debug-pod for this run due to missing permissions (see above); 'ssh' is also unavailable here, falling back to kubectl/node-description metrics only."
        SKIP_SSH=1
      fi
    else
      log_ok "Debug-pod RBAC check passed (create/exec/delete pods in namespace '${DEBUG_POD_NAMESPACE}')."
    fi
  fi
  if [[ "$SKIP_SSH" -eq 0 ]] && is_host_local "$ENTRY_HOST"; then
    log_info "Entry point '${ENTRY_HOST}' matches this machine's own hostname - the SSH jump-hop fallback (-J) will be skipped for every host below (jumping through yourself is pointless); only direct SSH will be attempted, and any host that IS this machine will be probed locally with no SSH at all."
  fi
  local i preferred_fqdn
  for i in "${!NODE_NAMES[@]}"; do
    preferred_fqdn=""
    [[ -n "$SSH_DOMAIN" ]] && preferred_fqdn="${NODE_NAMES[$i]}.${SSH_DOMAIN}"
    collect_host_metrics "${NODE_NAMES[$i]}" "${NODE_IPS[$i]}" "${NODE_ROLES[$i]}" \
      "${NODE_CPU_CAP[$i]}" "$(( $(to_mib "${NODE_MEM_CAP[$i]}") / 1024 ))" "$preferred_fqdn" "${NODE_NAMES[$i]}"
  done

  if [[ "${#NFS_TARGETS[@]}" -gt 0 ]]; then
    report ""
    report "--- Dedicated NFS storage host(s) ---------------------------------------"
    declare -A probed=()
    for i in "${!NODE_IPS[@]}"; do probed["${NODE_IPS[$i]}"]=1; done

    local target server resolved_ip
    for target in "${NFS_TARGETS[@]}"; do
      server="${target%% *}"
      resolved_ip="$server"
      if command -v getent >/dev/null 2>&1; then
        local looked_up
        looked_up="$(resolve_host_ip "$server")"
        [[ -n "$looked_up" ]] && resolved_ip="$looked_up"
      fi
      if [[ -n "${probed[$resolved_ip]:-}" ]]; then
        log_info "NFS server ${server} was already probed (either it's also a k8s node, or another export path on the same server was already checked) - skipping duplicate SSH."
        continue
      fi
      probed["$resolved_ip"]=1
      collect_host_metrics "nfs-${server}" "$server" "nfs-storage" "NA" "NA"
    done
  fi

  md ""
  md "## Per-host metrics (nodes + NFS storage)"
  md ""
  csv_to_md_table "$CSV_FILE" >>"$MD_FILE"

  report ""
  report "--- Cluster node map ----------------------------------------------------"
  local node_map_text
  node_map_text="$(render_ascii_node_map "$CSV_FILE")"
  report "$node_map_text"

  md ""
  md "## Cluster node map"
  md ""
  md '```'
  strip_ansi <<<"$node_map_text" >>"$MD_FILE"
  md '```'

  report ""
  report "--- Notes ---------------------------------------------------------------"
  report "  * This is a single point-in-time snapshot. Re-run periodically (e.g. via"
  report "    an operator-scheduled cron job) and compare nodes.csv over time to see"
  report "    the trend as more agents are onboarded - a single run cannot predict"
  report "    future headroom by itself."
  report "  * CPU steal time and kernel hung-task/OOM log lines are called out"
  report "    explicitly because a platform running on a VMware/ESX cluster can"
  report "    behave abnormally under sustained load (hypervisor contention)."
  report "    Non-zero steal time or repeated hung-task lines are early warning"
  report "    signs worth escalating to the VMware/infrastructure team."
  report "  * Full raw command output per host is kept under: ${RAW_DIR}"
  report "  * Structured per-node data for trending/spreadsheets: ${CSV_FILE}"
  report "  * Node map legend: [####----] = used/free vs. allocatable (CPU/Mem) or"
  report "    disk capacity (Disk). steal = hypervisor CPU steal time. Colour/n-a"
  report "    thresholds match the ones used elsewhere in this report."
  report "======================================================================"

  md ""
  md "## Notes"
  md ""
  md "- This is a single point-in-time snapshot. Re-run periodically (e.g. via an"
  md "  operator-scheduled cron job) and compare \`nodes.csv\` over time to see the"
  md "  trend as more agents are onboarded - a single run cannot predict future"
  md "  headroom by itself."
  md "- CPU steal time and kernel hung-task/OOM log lines are called out explicitly"
  md "  because a platform running on a VMware/ESX cluster can behave abnormally"
  md "  under sustained load (hypervisor contention). Non-zero steal time or"
  md "  repeated hung-task lines are early warning signs worth escalating to the"
  md "  VMware/infrastructure team."
  md "- Full raw command output per host is kept under \`${RAW_DIR}\`."
  md "- Structured per-node data for trending/spreadsheets: \`${CSV_FILE}\`."
  md "- Node map legend: \`[####----]\` = used/free vs. allocatable (CPU/Mem) or"
  md "  disk capacity (Disk). \`steal\` = hypervisor CPU steal time. Colour/n-a"
  md "  thresholds match the ones used elsewhere in this report."

  log_ok "Done. Summary: ${SUMMARY_FILE} (Markdown: ${MD_FILE})"
}

main "$@"
