#!/usr/bin/env bash
#
# Name:         dxo2_services_check.sh
#
# Description:  Point-in-time, READ-ONLY health check of the DX Operational
#               Observability (DX O2 / "DXI") application services running
#               inside a Kubernetes namespace (default: dxi). Companion to
#               dxo2_infra_eval.sh: that script asks "does the hardware have
#               headroom", this one asks "are the DX O2 services that are
#               already deployed actually healthy right now".
#
# Usage:        ./dxo2_services_check.sh <api-server-or-bastion-fqdn-or-ip> [options]
#               ./dxo2_services_check.sh --help
#
# Safety:       Almost entirely READ-ONLY, safe against a live production
#               cluster:
#                 - `kubectl get`/`kubectl describe`/`kubectl logs` are the
#                   only verbs used for everything except process-list
#                   collection below - no create/delete/patch/cordon/drain,
#                   nothing that changes cluster state.
#                 - `kubectl describe pod`, a `kubectl get
#                   <deployment|statefulset|daemonset> -o yaml` for the
#                   owning workload, and `kubectl logs` are only ever run
#                   for pods already flagged unhealthy (WARN or CRIT) -
#                   controlled by --logs-tail (default 1000 lines; 0
#                   disables this collection entirely).
#                 - The ONE non-pure-read exception: `kubectl exec` runs
#                   `ps auxww` (falling back to a POSIX /proc walk if `ps`
#                   isn't installed) inside each unhealthy pod's
#                   container(s), to list running processes and their
#                   memory usage - `ps`/`cat`-equivalent reads are
#                   non-mutating in effect, but `exec` needs its own
#                   RBAC ("pods/exec"), checked once upfront
#                   (check_exec_permission()); a missing grant just skips
#                   this one collection step. Disable entirely with
#                   --no-exec-processes (no exec attempted, no pods/exec
#                   permission needed at all).
#                 - Also collects a "communication map": Ingress rules
#                   (host/FQDN, TLS, LB address, backend Service:port)
#                   and Service resources (type, ClusterIP, external-IP/
#                   VIP, ports, selector, ready-vs-total Endpoints) - pure
#                   `kubectl get` against standard resources, no new RBAC
#                   beyond what this script already needs.
#                 - Also collects the deployed Helm chart(s) + configuration
#                   for this namespace (release metadata + user-supplied
#                   override values, via the optional `helm` CLI - skipped
#                   with a clear message if not installed). Values are
#                   pattern-redacted (any key that looks like a password/
#                   secret/token/credential) BEFORE being written to disk -
#                   best-effort, not a guarantee. Disable with
#                   --no-helm-values.
#                 - Also ESTIMATES the deployment size (Small/Medium/Large)
#                   from aggregate pod CPU/memory requests across the
#                   namespace - Broadcom's own docs don't expose sizing as
#                   a settable value anywhere, so this is inferred, not
#                   authoritative (see SIZE_SMALL/MEDIUM/LARGE_CPU/MEM_GB
#                   in the config file). Always run - it's arithmetic over
#                   data already collected above, nothing new to fetch.
#                 - --anonymize replaces every real component/workload/PVC/
#                   Ingress/Service/FQDN/VIP name or address with a
#                   "componentN" label throughout the report (console,
#                   run.log, summary.txt/md, pods.csv, per-pod logs), for
#                   output that will be shared with someone who
#                   shouldn't see real service naming. Off by default; the
#                   real-identity lookup table is written OUTSIDE the
#                   report directory.
#
# Context:      DX O2's own "Cluster Management > Services" UI page shows a
#               curated list of internal services (e.g. NASS, Metadata,
#               TAS, States, Card, Tracestore, CloudGW, ACC, Tenants) with
#               "Running OK / Warning / Failure" status, but Broadcom's own
#               documentation for that page does not publish the underlying
#               Kubernetes labels/selectors used to identify them (see the
#               References below - it's a UI-first page, not a kubectl
#               reference). Rather than guess at naming that can't be
#               verified, this script classifies health using universal,
#               always-reliable Kubernetes signals instead: pod phase,
#               ready-container ratios, restart counts, waiting-state
#               reasons (CrashLoopBackOff, ImagePullBackOff, ...), workload
#               rollout status, and PVC/Warning-event state. Pods are
#               grouped into "components" using a generic Deployment/
#               StatefulSet pod-name heuristic (see pod_component_name())
#               - NOT DX O2-specific knowledge - so treat that grouping as
#               a best-effort visual aid, not a guarantee it lines up with
#               the internal service names shown in the DX O2 UI. Always
#               cross-check anything concerning against that UI page or
#               `kubectl describe pod` before acting.
#
# Requires:     bash 4.3+ (namerefs), kubectl (configured against the
#               target cluster). No ssh, no jq. Optional: the `helm` CLI,
#               for Helm chart/values collection - skipped with a clear
#               message (not a failure) if not installed.
#
# References:
#   - DX O2 Cluster Management > Services: https://techdocs.broadcom.com/us/en/ca-enterprise-software/it-operations-management/dx-operational-observability-onprem/26-1/installation-and-upgrade/Administrating/cluster-management/services.html
#   - DX O2 on-prem 26.1: https://techdocs.broadcom.com/us/en/ca-enterprise-software/it-operations-management/dx-operational-observability-onprem/26-1.html
#
# Exit codes:   0 success, 1 usage/prerequisite error, 2 cluster/namespace unreachable
#
set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------------------
# Constants & defaults (overridable by config file, then by CLI options)
# ---------------------------------------------------------------------------
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly RUN_TS="$(date +%Y%m%d_%H%M%S)"
readonly DEFAULT_NAMESPACE="dxi"

NAMESPACE=""
KUBECONFIG_ARG=""
OUTPUT_BASE_DIR="${SCRIPT_DIR}/dxo2_services_check_reports"
CONFIG_FILE="${SCRIPT_DIR}/dxo2_services_check.conf"
LOGS_TAIL=1000
EVENTS_LIMIT=20
RESTART_WARN_COUNT=5

# For every unhealthy pod (when LOGS_TAIL > 0), also exec into each of its
# containers to list running processes (ps auxww, falling back to a POSIX
# /proc walk if ps isn't installed - see build_process_probe_script()).
# This is the ONE thing this script does that isn't a pure read - kubectl
# exec typically needs its own, separately-grantable RBAC (pods/exec),
# checked once upfront (see check_exec_permission()). Set to 0 (or pass
# --no-exec-processes) to keep this script's process to just get/describe/
# logs and skip process listing entirely.
COLLECT_PROCESS_LIST=1

# Collects the currently deployed Helm chart(s) + configuration for this
# namespace: release metadata (chart name/version/app-version/revision/
# status - "helm list"/"helm get metadata") and the user-supplied override
# values ("helm get values", NOT "-a/--all" - only the override layer, not
# the full computed defaults). Values are passed through a pattern-based
# redaction pass BEFORE being written to disk (see redact_helm_values())
# - any line whose key looks like a password/secret/token/credential is
# replaced with <REDACTED>. This is best-effort, not a guarantee: a secret
# stored under an unusual key name could slip through - review before
# sharing a report outside your team regardless. Needs the `helm` CLI on
# this host (optional - degrades gracefully, with a clear message, if
# missing). Set to 0 (or pass --no-helm-values) to skip this entirely.
COLLECT_HELM_INFO=1

# Deployment sizing (Small/Medium/Large) is NOT exposed anywhere as a
# Helm value or installer parameter in Broadcom's own documentation - it
# is only a planning/reference framework. This tool therefore ESTIMATES
# it by summing CPU/memory pod resource *requests* across the whole
# namespace and comparing against these thresholds (seeded from the
# DX O2 sizing guide - verify against the guide for your exact installed
# version, since Broadcom's published numbers have shifted between
# releases): https://techdocs.broadcom.com/us/en/ca-enterprise-software/it-operations-management/dx-operational-observability-onprem/26-1.html
# Medium and Large share the same recommended memory in Broadcom's own
# guide, so CPU is the primary signal; memory only distinguishes Small
# from Medium/Large.
SIZE_SMALL_CPU=51
SIZE_SMALL_MEM_GB=291
SIZE_MEDIUM_CPU=64
SIZE_MEDIUM_MEM_GB=512
SIZE_LARGE_CPU=128
SIZE_LARGE_MEM_GB=512

# Anonymization: replaces real component/workload/PVC/Ingress/Service
# names and FQDN/VIP addresses with a plain "${ANON_PREFIX}N" label
# everywhere in the report/log output - for runs whose output goes to a
# customer/support ticket that shouldn't show real service/product
# naming or network topology. Off by default. See --anonymize in --help.
ANONYMIZE_NAMES=0
ANON_PREFIX="component"
ANON_MAP_DIR="${SCRIPT_DIR}/dxo2_services_check_anon_maps"

# Known DX O2 on-prem Helm chart/component names, for informational
# cross-reference only (observed during an actual installation - see
# README.md). This script does NOT require pods to match these names and
# never fails a check based on this list; it is printed as reference
# context so an admin can eyeball whether the grouping below looks sane.
readonly KNOWN_DXI_COMPONENTS="acc apm axa bpa la oi otel dp-datastores dp-jarvis dp-dxiservices axa-common apm-common oi-shared dx-base"

# ---------------------------------------------------------------------------
# Logging helpers (same conventions as dxo2_infra_eval.sh, duplicated on
# purpose so this script stays a single self-contained file)
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\033[0;31m'; C_YEL=$'\033[0;33m'; C_GRN=$'\033[0;32m'; C_BLU=$'\033[0;34m'; C_RST=$'\033[0m'
else
  C_RED=""; C_YEL=""; C_GRN=""; C_BLU=""; C_RST=""
fi

ts() { date '+%Y-%m-%d %H:%M:%S'; }

join_sp() { local IFS=' '; printf '%s' "$*"; }

# ---------------------------------------------------------------------------
# Anonymization (--anonymize): same design as dxo2_infra_eval.sh's - a
# single real-string -> "componentN" substitution map applied at every
# output boundary (log_*/report/md/write_csv_row/per-pod log writes)
# rather than at each individual call site that builds a message
# containing a real component/workload/PVC/Ingress/Service/FQDN/VIP
# name or address. Left empty (and redact() a plain passthrough) unless
# --anonymize is set, so this costs nothing on a normal run.
# ---------------------------------------------------------------------------
declare -A REDACT_MAP=()
declare -a REDACT_KEYS_SORTED=()
declare -A ANON_KIND=()
ANON_COUNTER=0
ANON_LAST=""

rebuild_redact_key_order() {
  REDACT_KEYS_SORTED=()
  local key
  while IFS= read -r key; do
    REDACT_KEYS_SORTED+=("$key")
  done < <(printf '%s\n' "${!REDACT_MAP[@]}" | awk '{print length, $0}' | sort -rn | cut -d' ' -f2-)
}

# anon_get_or_create <real-string> [kind] - looks up (or lazily creates)
# the anon id for one real name; result left in $ANON_LAST. No-op (never
# creates an id) unless --anonymize is set.
anon_get_or_create() {
  local key="$1" kind="${2:-}"
  [[ "$ANONYMIZE_NAMES" -eq 1 && -n "$key" ]] || { ANON_LAST=""; return 0; }
  if [[ -z "${REDACT_MAP[$key]:-}" ]]; then
    ANON_COUNTER=$((ANON_COUNTER + 1))
    REDACT_MAP["$key"]="${ANON_PREFIX}${ANON_COUNTER}"
    rebuild_redact_key_order
  fi
  ANON_LAST="${REDACT_MAP[$key]}"
  [[ -n "$kind" && -z "${ANON_KIND[$ANON_LAST]:-}" ]] && ANON_KIND["$ANON_LAST"]="$kind"
}

# redact <text> - substitutes every known real identifier in <text> with
# its anon id. Plain literal substring replacement (bash ${//}), longest
# key first so a shorter real string that's a substring of a longer one
# never gets replaced before the longer one has already been consumed -
# this also means a component name embedded inside a pod name (or an
# event message mentioning it) gets caught automatically, not just an
# exact-match field.
redact() {
  local text="$1"
  [[ "$ANONYMIZE_NAMES" -eq 1 && "${#REDACT_MAP[@]}" -gt 0 ]] || { printf '%s' "$text"; return 0; }
  local key
  for key in "${REDACT_KEYS_SORTED[@]}"; do
    text="${text//$key/${REDACT_MAP[$key]}}"
  done
  printf '%s' "$text"
}

# write_anon_map_file - writes the real-identity lookup table an operator
# needs to answer "what is component7, really?" - deliberately OUTSIDE
# REPORT_DIR (default: a sibling "dxo2_services_check_anon_maps/"
# directory next to dxo2_services_check_reports/, not nested inside it)
# so the report directory stays safe to hand to whoever shouldn't see
# real component/workload/PVC/Ingress/Service/FQDN/VIP identifiers.
write_anon_map_file() {
  [[ "$ANONYMIZE_NAMES" -eq 1 && "${#REDACT_MAP[@]}" -gt 0 ]] || return 0
  mkdir -p "$ANON_MAP_DIR"
  local map_file="${ANON_MAP_DIR}/anon_map_${RUN_TS}.txt"

  local -A by_anon=()
  local key anon
  for key in "${!REDACT_MAP[@]}"; do
    anon="${REDACT_MAP[$key]}"
    if [[ -n "${by_anon[$anon]:-}" ]]; then
      by_anon["$anon"]="${by_anon[$anon]}, ${key}"
    else
      by_anon["$anon"]="$key"
    fi
  done

  {
    printf '# DX O2 Services Health Check - anonymization mapping\n'
    printf '# Run: %s\n' "$RUN_TS"
    printf '# Report directory: %s\n' "$REPORT_DIR"
    printf '#\n'
    printf '# KEEP THIS FILE PRIVATE. It re-identifies every "%sN" label used\n' "$ANON_PREFIX"
    printf '# throughout the accompanying report. Do not share it alongside the\n'
    printf '# report directory, and never commit it to version control.\n'
    printf '#\n'
    printf '%-14s %-10s %s\n' "anon_id" "kind" "real_identifiers"
    for anon in $(printf '%s\n' "${!by_anon[@]}" | sort -V); do
      printf '%-14s %-10s %s\n' "$anon" "${ANON_KIND[$anon]:-unknown}" "${by_anon[$anon]}"
    done
  } >"$map_file"
  chmod 600 "$map_file" 2>/dev/null || true
  log_ok "Anonymization enabled: component/workload/PVC/Ingress/Service/FQDN/VIP identifiers in this report are now '${ANON_PREFIX}N' labels. Real identities saved to ${map_file} - kept OUTSIDE the report directory; never share or commit that file."
}

log_info() {
  local msg; msg="$(redact "$*")"
  printf '%s[INFO]%s %s - %s\n' "$C_BLU" "$C_RST" "$(ts)" "$msg"
  [[ -n "${LOG_FILE:-}" ]] && printf '[INFO] %s - %s\n' "$(ts)" "$msg" >>"$LOG_FILE"
  return 0
}
log_ok() {
  local msg; msg="$(redact "$*")"
  printf '%s[ OK ]%s %s - %s\n' "$C_GRN" "$C_RST" "$(ts)" "$msg"
  [[ -n "${LOG_FILE:-}" ]] && printf '[ OK ] %s - %s\n' "$(ts)" "$msg" >>"$LOG_FILE"
  return 0
}
log_warn() {
  local msg; msg="$(redact "$*")"
  printf '%s[WARN]%s %s - %s\n' "$C_YEL" "$C_RST" "$(ts)" "$msg" >&2
  [[ -n "${LOG_FILE:-}" ]] && printf '[WARN] %s - %s\n' "$(ts)" "$msg" >>"$LOG_FILE"
  return 0
}
log_err() {
  local msg; msg="$(redact "$*")"
  printf '%s[ERR ]%s %s - %s\n' "$C_RED" "$C_RST" "$(ts)" "$msg" >&2
  [[ -n "${LOG_FILE:-}" ]] && printf '[ERR ] %s - %s\n' "$(ts)" "$msg" >>"$LOG_FILE"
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
        Entry point of the DX O2 cluster (API endpoint, VIP, or bastion).
        No IP address is hard-coded anywhere in this script. Used only to
        sanity-check that your kubeconfig points at this cluster.

Options:
  -n, --namespace <ns>     Namespace DX O2 is deployed in (default: ${DEFAULT_NAMESPACE}).
                            If omitted and this is running in a terminal, you
                            will be prompted with that default.
  -k, --kubeconfig <path>  kubeconfig file to use (default: \$KUBECONFIG or ~/.kube/config)
  -o, --output-dir <path>  Directory to write reports to (default: ${OUTPUT_BASE_DIR})
  -c, --config <path>      Config file to source (default: ${CONFIG_FILE})
  -l, --logs-tail <N>      For every unhealthy (WARN or CRIT) pod found, collect a
                            'kubectl describe pod', the owning Deployment/
                            StatefulSet/DaemonSet's full YAML (its CONFIGURED
                            resource requests/limits, not just what the pod was
                            scheduled with), a running-process list (see
                            --no-exec-processes below), and the last N log
                            lines, into <output-dir>/<timestamp>/<pod>/ -
                            describe.txt, workload.yaml, processes.txt, and
                            logs.txt. Default: ${LOGS_TAIL}. 0 disables this
                            collection entirely.

  The process list needs 'kubectl exec' - the ONE thing this script does
  that isn't a pure read - to run 'ps auxww' inside each unhealthy pod's
  container(s), falling back to a POSIX /proc walk if 'ps' isn't
  installed there (common in minimal/distroless images). Requires its
  own RBAC ("pods/exec"), checked once upfront; a missing grant only
  skips process-list collection; describe/workload/logs still happen:
      --no-exec-processes    Skip process-list collection entirely (no
                            exec attempted, no pods/exec permission needed)

  Also collects the currently deployed Helm chart(s) + configuration for
  this namespace (release metadata + user-supplied override values, via
  the 'helm' CLI - optional, skipped with a clear message if not
  installed) into <output-dir>/<timestamp>/helm/<release>/{metadata.txt,
  values.yaml}. Values are pattern-redacted (any key that looks like a
  password/secret/token/credential) BEFORE being written - best-effort,
  not a guarantee; review before sharing outside your team regardless:
      --no-helm-values       Skip Helm chart/values collection entirely

  Estimates the deployment size (Small/Medium/Large) from aggregate pod
  CPU/memory *requests* across the namespace, compared against
  SIZE_SMALL/MEDIUM/LARGE_CPU/MEM_GB in the config file - Broadcom's own
  docs don't expose sizing as a settable value anywhere, so this is a
  best-effort estimate, not an authoritative answer, and is always run
  (no flag to disable - it's just arithmetic over data already collected
  above).

  --anonymize replaces every real component/workload/PVC/Ingress/Service
  name and FQDN/VIP address with a plain "${ANON_PREFIX}N" label
  everywhere in the report/log output - for runs whose output will be
  shared with someone who shouldn't see real service/product naming or
  network topology. A lookup table re-identifying every label is written
  OUTSIDE the report directory so it's never accidentally shared
  alongside it:
      --anonymize            Enable anonymized component/workload/PVC/etc. labels
      --anon-prefix <text>   Label prefix (default: ${ANON_PREFIX}) -> "${ANON_PREFIX}1", "${ANON_PREFIX}2", ...
      --anon-map-dir <path>  Where to write the real-identity lookup table
                            (default: ${ANON_MAP_DIR})

  -h, --help                Show this help and exit

Safety: Almost entirely READ-ONLY. 'kubectl get', 'kubectl describe', and
'kubectl logs' are the only verbs used for everything except process-list
collection ('kubectl exec', running only 'ps'/read-only /proc commands - see
--no-exec-processes above); both are only ever used for unhealthy pods, per
--logs-tail. Nothing is ever created, deleted, or patched.
EOF
}

# ---------------------------------------------------------------------------
# Prerequisite checks - kubectl only. This script never installs anything.
# ---------------------------------------------------------------------------
check_prerequisites() {
  if ! command -v kubectl >/dev/null 2>&1; then
    log_err "Required command 'kubectl' was not found on this host."
    log_err "  -> Ask the administrator of this host to install it (see https://kubernetes.io/docs/tasks/tools/)."
    exit 1
  fi
}

# check_exec_permission - "pods/exec" needs its own RBAC grant, separate
# from the pure "get"/"describe"/"logs" this script otherwise relies on
# exclusively. Checked once via the standard, read-only "kubectl auth
# can-i" self-check (same pattern dxo2_infra_eval.sh uses for its own
# debug-pod exec) so a missing permission is diagnosed once, clearly,
# instead of once per unhealthy pod.
check_exec_permission() {
  kube auth can-i create pods/exec -n "$NAMESPACE" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
if [[ $# -lt 1 ]]; then
  print_usage
  exit 1
fi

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
    -n|--namespace) NAMESPACE="${2:-}"; shift 2 ;;
    -k|--kubeconfig) KUBECONFIG_ARG="${2:-}"; shift 2 ;;
    -o|--output-dir) OUTPUT_BASE_DIR="${2:-}"; shift 2 ;;
    -l|--logs-tail) LOGS_TAIL="${2:-1000}"; shift 2 ;;
    --no-exec-processes) COLLECT_PROCESS_LIST=0; shift ;;
    --no-helm-values) COLLECT_HELM_INFO=0; shift ;;
    --anonymize) ANONYMIZE_NAMES=1; shift ;;
    --anon-prefix) ANON_PREFIX="${2:-}"; shift 2 ;;
    --anon-map-dir) ANON_MAP_DIR="${2:-}"; shift 2 ;;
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

if [[ -z "$NAMESPACE" ]]; then
  if [[ -t 0 && -t 1 ]]; then
    read -r -p "Namespace DX O2 is deployed in [${DEFAULT_NAMESPACE}]: " NAMESPACE || true
  fi
  NAMESPACE="${NAMESPACE:-$DEFAULT_NAMESPACE}"
fi

# ---------------------------------------------------------------------------
# Report / output locations
# ---------------------------------------------------------------------------
REPORT_DIR="${OUTPUT_BASE_DIR}/${RUN_TS}"
mkdir -p "$REPORT_DIR"
LOG_FILE="${REPORT_DIR}/run.log"
SUMMARY_FILE="${REPORT_DIR}/summary.txt"
MD_FILE="${REPORT_DIR}/summary.md"
PODS_CSV="${REPORT_DIR}/pods.csv"
: >"$LOG_FILE"
: >"$SUMMARY_FILE"
: >"$MD_FILE"
printf 'pod,component,ready,total,status,restarts,verdict,reason\n' >"$PODS_CSV"

report() {
  printf '%s\n' "$(redact "$*")" | tee -a "$SUMMARY_FILE"
}
md() {
  printf '%s\n' "$(redact "$*")" >>"$MD_FILE"
}
# _raw variants deliberately skip redact() - for static, non-customer
# reference content (e.g. KNOWN_DXI_COMPONENTS) that must never be
# mangled just because a customer's real component name happens to
# collide with a substring of it (e.g. a real "oi-shared" component
# getting the SAME anon id assigned, then the static reference list's
# own "oi-shared" token also silently rewritten to that id).
report_raw() {
  printf '%s\n' "$*" | tee -a "$SUMMARY_FILE"
}
md_raw() {
  printf '%s\n' "$*" >>"$MD_FILE"
}
write_csv_row() {
  printf '%s\n' "$(redact "$*")" >>"$PODS_CSV"
}
strip_ansi() {
  sed -E 's/\x1b\[[0-9;]*m//g'
}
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
      ip1="$(getent hosts "$api_server" 2>/dev/null | awk '{print $1}' | head -n1 || true)"
      ip2="$(getent hosts "$ENTRY_HOST" 2>/dev/null | awk '{print $1}' | head -n1 || true)"
      if [[ -n "$ip1" && -n "$ip2" && "$ip1" != "$ip2" ]]; then
        log_warn "kubeconfig API server (${api_server} -> ${ip1}) resolves differently than the supplied entry point (${ENTRY_HOST} -> ${ip2})."
        log_warn "  -> Continuing anyway, but double-check you targeted the intended cluster."
      fi
    fi
  fi
}

verify_namespace() {
  log_info "Checking namespace '${NAMESPACE}' exists..."
  if ! kube get namespace "$NAMESPACE" >/dev/null 2>&1; then
    log_err "Namespace '${NAMESPACE}' was not found on this cluster."
    log_err "  -> Available namespaces: $(kube get ns -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' ',')"
    exit 2
  fi
  log_ok "Namespace '${NAMESPACE}' found."
}

# ---------------------------------------------------------------------------
# Best-effort "which component does this pod belong to" heuristic.
#
# This is a GENERIC Kubernetes naming heuristic (strip the ReplicaSet/pod
# template hash suffix that Deployments add, or the ordinal suffix that
# StatefulSets/DaemonSets add) - it has no DX O2-specific knowledge and is
# only meant to make the report easier to scan. See the header comment.
# ---------------------------------------------------------------------------
pod_component_name() {
  local name="$1"
  if [[ "$name" =~ ^(.+)-[a-z0-9]{6,10}-[a-z0-9]{5}$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  elif [[ "$name" =~ ^(.+)-[0-9]+$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    printf '%s' "$name"
  fi
}

# classify_pod <ready> <total> <status> <restarts> - echoes "VERDICT|reason"
classify_pod() {
  local ready="$1" total="$2" status="$3" restarts="$4"

  if [[ "$status" =~ ^(CrashLoopBackOff|Error|ImagePullBackOff|ErrImagePull|InvalidImageName|CreateContainerConfigError|OOMKilled|Failed|RunContainerError)$ ]]; then
    printf 'CRIT|status=%s' "$status"
    return
  fi
  if [[ "$status" == "Running" && "$ready" -lt "$total" ]]; then
    printf 'WARN|only %s/%s containers ready' "$ready" "$total"
    return
  fi
  if [[ "$status" =~ ^(Pending|ContainerCreating|Terminating|Unknown|PodInitializing)$ || "$status" == Init:* ]]; then
    printf 'WARN|status=%s' "$status"
    return
  fi
  if [[ "$status" == "Running" && "$restarts" =~ ^[0-9]+$ && "$restarts" -ge "$RESTART_WARN_COUNT" ]]; then
    printf 'WARN|%s restarts so far (currently running)' "$restarts"
    return
  fi
  if [[ "$status" =~ ^(Running|Completed|Succeeded)$ ]]; then
    printf 'OK|'
    return
  fi
  # Anything not explicitly recognised is surfaced rather than silently
  # assumed healthy.
  printf 'WARN|unrecognised status=%s' "$status"
}

# ---------------------------------------------------------------------------
# Collectors
# ---------------------------------------------------------------------------
declare -A COMP_OK=()
declare -A COMP_WARN=()
declare -A COMP_CRIT=()
declare -a COMPONENTS=()
declare -a UNHEALTHY_PODS=()   # "name|component|ready|total|status|restarts|verdict|reason"
declare -A WORKLOAD_YAML_CACHE=()   # component -> already-fetched workload YAML (or a not-found note)
TOTAL_PODS=0

register_component() {
  local comp="$1"
  if [[ -z "${COMP_OK[$comp]:-}${COMP_WARN[$comp]:-}${COMP_CRIT[$comp]:-}" ]]; then
    COMPONENTS+=("$comp")
    COMP_OK[$comp]=0; COMP_WARN[$comp]=0; COMP_CRIT[$comp]=0
    anon_get_or_create "$comp" "component"
  fi
}

collect_pods() {
  log_info "Collecting pod status in namespace '${NAMESPACE}'..."
  local name readytotal status restarts _age ready total comp verdict reason

  while IFS=' ' read -r name readytotal status restarts _age; do
    [[ -z "$name" ]] && continue
    TOTAL_PODS=$((TOTAL_PODS + 1))
    ready="${readytotal%/*}"
    total="${readytotal#*/}"
    comp="$(pod_component_name "$name")"
    register_component "$comp"

    IFS='|' read -r verdict reason <<<"$(classify_pod "$ready" "$total" "$status" "$restarts")"

    case "$verdict" in
      OK)   COMP_OK[$comp]=$(( COMP_OK[$comp] + 1 )) ;;
      WARN) COMP_WARN[$comp]=$(( COMP_WARN[$comp] + 1 )); UNHEALTHY_PODS+=("${name}|${comp}|${ready}|${total}|${status}|${restarts}|${verdict}|${reason}") ;;
      CRIT) COMP_CRIT[$comp]=$(( COMP_CRIT[$comp] + 1 )); UNHEALTHY_PODS+=("${name}|${comp}|${ready}|${total}|${status}|${restarts}|${verdict}|${reason}") ;;
    esac

    write_csv_row "${name},${comp},${ready},${total},${status},${restarts},${verdict},${reason}"
  done < <(kube get pods -n "$NAMESPACE" --no-headers 2>/dev/null | awk '{print $1, $2, $3, $4, $5}')

  if [[ "$TOTAL_PODS" -eq 0 ]]; then
    log_warn "No pods found in namespace '${NAMESPACE}'. Either DX O2 isn't deployed there, or it hasn't finished scheduling yet."
  else
    log_ok "Collected ${TOTAL_PODS} pod(s) across ${#COMPONENTS[@]} component group(s)."
  fi
}

WORKLOADS_TABLE=""
collect_workloads() {
  log_info "Collecting Deployment/StatefulSet/DaemonSet rollout status..."
  local kind name readyc desiredc line rows=""

  for kind in deployment statefulset daemonset; do
    while IFS=' ' read -r name col2 col3 col4 _rest; do
      [[ -z "$name" ]] && continue
      # Reuses the same anon id if this workload's name was already
      # registered as a pod component (the common case - a workload name
      # and the component name derived from its pods' names are usually
      # identical) rather than minting a duplicate.
      anon_get_or_create "$name" "workload"
      case "$kind" in
        deployment)
          readyc="${col2%/*}"; desiredc="${col2#*/}"
          ;;
        statefulset)
          readyc="${col2%/*}"; desiredc="${col2#*/}"
          ;;
        daemonset)
          # DESIRED CURRENT READY UP-TO-DATE AVAILABLE ...
          desiredc="$col2"; readyc="$col4"
          ;;
      esac
      local verdict
      if [[ "$readyc" == "$desiredc" ]]; then
        # Includes 0/0: a workload deliberately scaled to zero replicas
        # (e.g. an unused ES tier) is satisfied, not unhealthy.
        verdict="OK"
      elif [[ "$readyc" == "0" && "$desiredc" != "0" ]]; then
        verdict="CRIT"
      else
        verdict="WARN"
      fi
      rows+="${kind},${name},${readyc}/${desiredc},${verdict}"$'\n'
    done < <(kube get "$kind" -n "$NAMESPACE" --no-headers 2>/dev/null | awk '{print $1, $2, $3, $4, $5}')
  done

  WORKLOADS_TABLE="$rows"
  local n
  n="$(printf '%s' "$rows" | grep -c . || true)"
  log_ok "Collected ${n} workload(s) (Deployments/StatefulSets/DaemonSets)."
}

PVC_TABLE=""
collect_pvcs() {
  log_info "Collecting PersistentVolumeClaim status..."
  local rows=""
  while IFS=' ' read -r name status _rest; do
    [[ -z "$name" ]] && continue
    anon_get_or_create "$name" "pvc"
    local verdict
    case "$status" in
      Bound) verdict="OK" ;;
      Pending) verdict="WARN" ;;
      *) verdict="CRIT" ;;
    esac
    rows+="${name},${status},${verdict}"$'\n'
  done < <(kube get pvc -n "$NAMESPACE" --no-headers 2>/dev/null | awk '{print $1, $2}')
  PVC_TABLE="$rows"
  local n
  n="$(printf '%s' "$rows" | grep -c . || true)"
  log_ok "Collected ${n} PersistentVolumeClaim(s)."
}

# ---------------------------------------------------------------------------
# Communication map: how traffic actually reaches these services, and what
# each Service currently routes to. Pure "kubectl get" against standard,
# universal resources (Ingress, Service, Endpoints) - no new RBAC beyond
# what the rest of this script already needs, and no DX O2-specific
# assumptions about naming (same "generic Kubernetes signals" philosophy as
# the health classification above).
# ---------------------------------------------------------------------------
INGRESS_TABLE=""
collect_ingresses() {
  log_info "Collecting Ingress resources (external entry points)..."
  local names name raw hosts lbaddr tlshosts backends rows=""
  names="$(kube get ingress -n "$NAMESPACE" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)"
  if [[ -z "$names" ]]; then
    log_ok "No Ingress resources found in namespace '${NAMESPACE}'."
    return
  fi
  local -a name_arr
  IFS=' ' read -ra name_arr <<<"$names"
  for name in "${name_arr[@]}"; do
    anon_get_or_create "$name" "ingress"
    # One combined jsonpath call per ingress (host(s), LB address, TLS
    # hosts, path backends), "|"-separated - keeps this to one kubectl
    # round-trip per resource instead of four. Multi-value fields (a
    # multi-host Ingress) are joined with ";" rather than "," - the
    # resulting row is itself comma-separated (same convention as
    # WORKLOADS_TABLE/PVC_TABLE), so a "," inside one field would shift
    # every field after it when the row is parsed back with IFS=','.
    raw="$(kube get ingress "$name" -n "$NAMESPACE" -o jsonpath='{range .spec.rules[*]}{.host}{";"}{end}{"|"}{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}{"|"}{range .spec.tls[*]}{range .hosts[*]}{@}{";"}{end}{end}{"|"}{range .spec.rules[*].http.paths[*]}{.backend.service.name}:{.backend.service.port.number}{" "}{end}' 2>/dev/null)"
    IFS='|' read -r hosts lbaddr tlshosts backends <<<"$raw"
    hosts="${hosts%;}"; [[ -z "$hosts" ]] && hosts="(default backend - no host rule)"
    tlshosts="${tlshosts%;}"
    [[ -z "$lbaddr" ]] && lbaddr="NA"
    [[ -z "$backends" ]] && backends="NA"
    # Register every FQDN/VIP discovered so --anonymize catches them
    # wherever they're mentioned (this table, raw resource dumps, etc.).
    local h
    local -a host_arr
    IFS=';' read -ra host_arr <<<"$hosts"
    for h in "${host_arr[@]}"; do
      [[ -n "$h" ]] && anon_get_or_create "$h" "ingress-host"
    done
    [[ "$lbaddr" != "NA" ]] && anon_get_or_create "$lbaddr" "external-ip"
    rows+="${name},${hosts},$([[ -n "$tlshosts" ]] && echo yes || echo no),${lbaddr},${backends% }"$'\n'
  done
  INGRESS_TABLE="$rows"
  local n
  n="$(printf '%s' "$rows" | grep -c . || true)"
  log_ok "Collected ${n} Ingress resource(s)."
}

SERVICES_TABLE=""
collect_services() {
  log_info "Collecting Service resources (internal/external routing)..."
  local names name raw type clusterip lbaddr externalip selector ports rows=""
  local epraw ready notready
  names="$(kube get svc -n "$NAMESPACE" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)"
  if [[ -z "$names" ]]; then
    log_ok "No Service resources found in namespace '${NAMESPACE}'."
    return
  fi
  local -a name_arr
  IFS=' ' read -ra name_arr <<<"$names"
  for name in "${name_arr[@]}"; do
    anon_get_or_create "$name" "service"
    raw="$(kube get svc "$name" -n "$NAMESPACE" -o jsonpath='{.spec.type}{"|"}{.spec.clusterIP}{"|"}{.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}{"|"}{.spec.externalIPs[0]}{"|"}{.spec.selector}{"|"}{range .spec.ports[*]}{.port}{":"}{.targetPort}{"/"}{.protocol}{" "}{end}' 2>/dev/null)"
    IFS='|' read -r type clusterip lbaddr externalip selector ports <<<"$raw"
    [[ -z "$type" ]] && type="NA"
    [[ -z "$clusterip" ]] && clusterip="NA"
    local external="${lbaddr:-${externalip:-NA}}"
    selector="${selector#map[}"; selector="${selector%]}"
    [[ -z "$selector" ]] && selector="(none)"
    [[ -z "$ports" ]] && ports="NA"

    # A Service's own health/liveness isn't classified OK/WARN/CRIT here
    # (that would duplicate the per-pod verdicts above) - the ready/total
    # endpoint count is the honest signal: 0 ready backends means this
    # Service currently can't route traffic anywhere, whatever its own
    # object status says.
    epraw="$(kube get endpoints "$name" -n "$NAMESPACE" -o jsonpath='{range .subsets[*]}{range .addresses[*]}R{end}{range .notReadyAddresses[*]}N{end}{end}' 2>/dev/null)"
    ready="$(printf '%s' "$epraw" | tr -cd 'R' | wc -c)"
    notready="$(printf '%s' "$epraw" | tr -cd 'N' | wc -c)"

    [[ "$external" != "NA" ]] && anon_get_or_create "$external" "external-ip"
    rows+="${name},${type},${clusterip},${external},${ports% },${selector},${ready},$((ready + notready))"$'\n'
  done
  SERVICES_TABLE="$rows"
  local n
  n="$(printf '%s' "$rows" | grep -c . || true)"
  log_ok "Collected ${n} Service resource(s)."
}

# ---------------------------------------------------------------------------
# Deployment sizing (Small/Medium/Large) - see the SIZE_* config comments
# above for why this is an ESTIMATE (Broadcom's docs don't expose sizing
# as a settable value anywhere) rather than an authoritative read.
# to_millicores()/to_mib() are the same conversions dxo2_infra_eval.sh
# uses, duplicated here on purpose (same reason as the logging helpers
# above - this script stays a single self-contained file).
# ---------------------------------------------------------------------------
to_millicores() {
  local v="$1"
  [[ -z "$v" ]] && { printf '0'; return; }
  if [[ "$v" == *m ]]; then
    printf '%s' "${v%m}"
  else
    awk -v x="$v" 'BEGIN{printf "%d", x*1000}'
  fi
}

to_mib() {
  local v="$1"
  [[ -z "$v" ]] && { printf '0'; return; }
  # All branches go through awk, not bash arithmetic - "1.5Gi" is valid
  # Kubernetes quantity syntax, and $(( )) can't handle a decimal operand
  # (this was a latent bug in the Ki/Mi/Gi/Ti branches specifically,
  # since those used to be bash arithmetic while K/M/G/T already used awk).
  case "$v" in
    *Ki) awk -v x="${v%Ki}" 'BEGIN{printf "%d", x/1024}' ;;
    *Mi) awk -v x="${v%Mi}" 'BEGIN{printf "%d", x}' ;;
    *Gi) awk -v x="${v%Gi}" 'BEGIN{printf "%d", x*1024}' ;;
    *Ti) awk -v x="${v%Ti}" 'BEGIN{printf "%d", x*1024*1024}' ;;
    *K)  awk -v x="${v%K}" 'BEGIN{printf "%d", x*1000/1048576}' ;;
    *M)  awk -v x="${v%M}" 'BEGIN{printf "%d", x*1000000/1048576}' ;;
    *G)  awk -v x="${v%G}" 'BEGIN{printf "%d", x*1000000000/1048576}' ;;
    *T)  awk -v x="${v%T}" 'BEGIN{printf "%d", x*1000000000000/1048576}' ;;
    *[0-9]) awk -v x="$v" 'BEGIN{printf "%d", x/1048576}' ;;
    *) printf '0' ;;
  esac
}

TOTAL_REQ_CPU_M=0
TOTAL_REQ_MEM_MI=0
DETECTED_SIZE=""
collect_deployment_size() {
  log_info "Estimating deployment size from aggregate pod CPU/memory requests..."
  local cpu mem
  while IFS=',' read -r cpu mem; do
    [[ -z "$cpu" && -z "$mem" ]] && continue
    TOTAL_REQ_CPU_M=$(( TOTAL_REQ_CPU_M + $(to_millicores "$cpu") ))
    TOTAL_REQ_MEM_MI=$(( TOTAL_REQ_MEM_MI + $(to_mib "$mem") ))
  done < <(kube get pods -n "$NAMESPACE" -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.cpu}{","}{.resources.requests.memory}{"\n"}{end}{end}' 2>/dev/null)

  local total_cpu_cores total_mem_gb
  total_cpu_cores="$(awk -v m="$TOTAL_REQ_CPU_M" 'BEGIN{printf "%.1f", m/1000}')"
  total_mem_gb="$(awk -v m="$TOTAL_REQ_MEM_MI" 'BEGIN{printf "%.1f", m/1024}')"

  # CPU is the primary signal on purpose: Broadcom's own sizing guide has
  # Medium and Large sharing the same recommended memory, so memory alone
  # can't tell those two apart - only distinguishes Small from Medium+.
  if awk -v c="$total_cpu_cores" -v t="$SIZE_LARGE_CPU" 'BEGIN{exit !(c>=t)}'; then
    DETECTED_SIZE="Large"
  elif awk -v c="$total_cpu_cores" -v t="$SIZE_MEDIUM_CPU" 'BEGIN{exit !(c>=t)}'; then
    DETECTED_SIZE="Medium"
  elif awk -v c="$total_cpu_cores" -v t="$SIZE_SMALL_CPU" 'BEGIN{exit !(c>=t)}'; then
    DETECTED_SIZE="Small"
  else
    DETECTED_SIZE="below Small"
  fi
  log_ok "Estimated deployment size: ${DETECTED_SIZE} (${total_cpu_cores} CPU cores / ${total_mem_gb} GiB requested)."
}

# redact_helm_values <text> - strips the VALUE (never the key or YAML
# structure) of any line whose key looks like a credential, before a
# Helm values dump is ever written to disk. Best-effort, pattern-based:
# a secret under an unusual key name could still slip through - this is
# a safety net, not a guarantee, and the report says so explicitly.
redact_helm_values() {
  local text="$1"
  printf '%s\n' "$text" | sed -E 's/^([[:space:]]*[A-Za-z0-9_.-]*(password|passwd|pwd|secret|token|credential|api[_-]?key|access[_-]?key|private[_-]?key|auth|cert)[A-Za-z0-9_.-]*[[:space:]]*:)[[:space:]]*(.*)$/\1 <REDACTED>/I'
}

HELM_TABLE=""
collect_helm_info() {
  [[ "$COLLECT_HELM_INFO" -eq 1 ]] || return
  if ! command -v helm >/dev/null 2>&1; then
    log_warn "'helm' was not found on this host - skipping Helm chart/values collection. Install the Helm CLI matching your cluster's Helm version if this is wanted (see https://helm.sh/docs/intro/install/), or pass --no-helm-values to silence this."
    return
  fi
  log_info "Collecting deployed Helm chart(s) + configuration in namespace '${NAMESPACE}' (values redacted before writing)..."
  local releases rel meta chart version appver revision status values rows="" helm_dir
  releases="$(helm list -n "$NAMESPACE" --short 2>/dev/null)"
  if [[ -z "$releases" ]]; then
    log_ok "No Helm releases found in namespace '${NAMESPACE}'."
    return
  fi
  local -a rel_arr
  mapfile -t rel_arr <<<"$releases"
  for rel in "${rel_arr[@]}"; do
    [[ -z "$rel" ]] && continue
    anon_get_or_create "$rel" "helm-release"
    meta="$(helm get metadata "$rel" -n "$NAMESPACE" 2>/dev/null)"
    chart="$(printf '%s\n' "$meta" | grep '^chart:' | awk '{print $2}')"
    version="$(printf '%s\n' "$meta" | grep '^version:' | awk '{print $2}')"
    appver="$(printf '%s\n' "$meta" | grep '^appVersion:' | awk '{print $2}')"
    revision="$(printf '%s\n' "$meta" | grep '^revision:' | awk '{print $2}')"
    status="$(printf '%s\n' "$meta" | grep '^status:' | awk '{print $2}')"
    [[ -n "$chart" ]] && anon_get_or_create "$chart" "helm-chart"

    helm_dir="${REPORT_DIR}/helm/$(redact "$rel")"
    mkdir -p "$helm_dir"
    printf '%s\n' "$(redact "${meta:-(helm get metadata failed for release \"$rel\")}")" >"${helm_dir}/metadata.txt"

    # "helm get values" WITHOUT -a/--all on purpose - only the
    # user-supplied override layer, not the full computed defaults
    # (which would be far larger and mostly chart-boilerplate, not
    # "configuration" in any meaningful sense).
    values="$(helm get values "$rel" -n "$NAMESPACE" 2>/dev/null || printf '(helm get values failed for release "%s")\n' "$rel")"
    values="$(redact_helm_values "$values")"
    local values_content
    values_content="$(printf '# Redacted (best-effort, pattern-based) - any key that looks like a\n# password/secret/token/credential had its value replaced below.\n# This is a safety net, not a guarantee: review before sharing this\n# file outside your team regardless.\n#\n%s' "$values")"
    printf '%s\n' "$(redact "$values_content")" >"${helm_dir}/values.yaml"

    rows+="${rel},${chart:-NA},${version:-NA},${appver:-NA},${revision:-NA},${status:-NA}"$'\n'
  done
  HELM_TABLE="$rows"
  local n
  n="$(printf '%s' "$rows" | grep -c . || true)"
  log_ok "Collected ${n} Helm release(s)."
}

EVENTS_TEXT=""
collect_events() {
  log_info "Collecting recent Warning events..."
  EVENTS_TEXT="$(kube get events -n "$NAMESPACE" --field-selector type=Warning \
    -o custom-columns='LASTSEEN:.lastTimestamp,REASON:.reason,KIND:.involvedObject.kind,NAME:.involvedObject.name,MESSAGE:.message' \
    --no-headers 2>/dev/null | tail -n "$EVENTS_LIMIT" || true)"
  if [[ -z "$EVENTS_TEXT" ]]; then
    log_ok "No Warning events found."
  else
    local n
    n="$(printf '%s\n' "$EVENTS_TEXT" | grep -c . || true)"
    log_warn "Found ${n} recent Warning event(s) (showing at most ${EVENTS_LIMIT})."
  fi
}

# fetch_workload_yaml_for_component <component> - returns the full
# 'kubectl get -o yaml' of whichever Deployment/StatefulSet/DaemonSet is
# named <component> (the same generic name pod_component_name() derives
# - see collect_workloads()), so an unhealthy pod's directory captures
# the CONFIGURED resource requests/limits alongside its describe/logs
# output, not just what the pod happened to be scheduled with. Cached
# per component so N unhealthy pods sharing one workload (e.g. a
# CrashLooping Deployment with 3 replicas) only fetch it once.
fetch_workload_yaml_for_component() {
  local comp="$1" kind yaml
  if [[ -n "${WORKLOAD_YAML_CACHE[$comp]:-}" ]]; then
    printf '%s' "${WORKLOAD_YAML_CACHE[$comp]}"
    return
  fi
  yaml=""
  for kind in deployment statefulset daemonset; do
    yaml="$(kube get "$kind" "$comp" -n "$NAMESPACE" -o yaml 2>/dev/null)"
    [[ -n "$yaml" ]] && break
  done
  [[ -z "$yaml" ]] && yaml="$(printf '# No Deployment/StatefulSet/DaemonSet named "%s" found in namespace "%s".\n' "$comp" "$NAMESPACE")"
  WORKLOAD_YAML_CACHE["$comp"]="$yaml"
  printf '%s' "$yaml"
}

# build_process_probe_script - a plain POSIX-sh script (delivered over
# "kubectl exec -i ... -- sh -s", same stdin-pipe approach
# dxo2_infra_eval.sh uses for its debug-pod/SSH probes) that lists running
# processes inside whatever container it's exec'd into. Tries "ps" first,
# most-detailed invocation to least (auxww -> -ef -> bare ps, since not
# every image's ps binary - if one exists at all - supports the same
# flags: busybox ps, for example, accepts few or none). Only if NO ps
# invocation works at all does it fall back to walking /proc directly -
# real per-process %CPU needs either ps's own accounting or two
# time-spaced samples, neither of which this fallback attempts, so it
# reports memory (VmRSS) and process metadata only, honestly labelled as
# such rather than a fragile/misleading CPU estimate.
build_process_probe_script() {
  cat <<'PROBE_SCRIPT'
if command -v ps >/dev/null 2>&1; then
  if PSOUT="$(ps auxww 2>/dev/null)" && [ -n "$PSOUT" ]; then
    echo "### ps auxww ###"
    printf '%s\n' "$PSOUT"
  elif PSOUT="$(ps -ef 2>/dev/null)" && [ -n "$PSOUT" ]; then
    echo "### ps -ef ###"
    printf '%s\n' "$PSOUT"
  elif PSOUT="$(ps 2>/dev/null)" && [ -n "$PSOUT" ]; then
    echo "### ps (this image's ps doesn't support auxww or -ef) ###"
    printf '%s\n' "$PSOUT"
  else
    echo "### 'ps' is installed but every invocation failed or returned nothing - falling back to /proc ###"
    FALLBACK=1
  fi
else
  echo "### 'ps' not installed in this container - falling back to /proc ###"
  FALLBACK=1
fi

if [ "$FALLBACK" = "1" ]; then
  if [ -d /proc ]; then
    echo "### /proc process list (no ps available - %CPU/%MEM not shown; that needs ps's own accounting or two time-spaced samples, neither attempted here) ###"
    printf '%-8s %-8s %-6s %-10s %-8s %s\n' "PID" "PPID" "STATE" "VMRSS_KB" "THREADS" "CMD"
    for p in /proc/[0-9]*; do
      [ -r "$p/status" ] || continue
      pid=$(basename "$p")
      name=$(grep '^Name:' "$p/status" 2>/dev/null | awk '{print $2}')
      ppid=$(grep '^PPid:' "$p/status" 2>/dev/null | awk '{print $2}')
      state=$(grep '^State:' "$p/status" 2>/dev/null | awk '{print $2}')
      vmrss=$(grep '^VmRSS:' "$p/status" 2>/dev/null | awk '{print $2}')
      threads=$(grep '^Threads:' "$p/status" 2>/dev/null | awk '{print $2}')
      cmd=""
      [ -r "$p/cmdline" ] && cmd=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)
      [ -z "$cmd" ] && cmd="[${name:-?}]"
      printf '%-8s %-8s %-6s %-10s %-8s %s\n' "$pid" "${ppid:-NA}" "${state:-NA}" "${vmrss:-NA}" "${threads:-NA}" "$cmd"
    done
  else
    echo "MISSING: /proc is not mounted/visible in this container - cannot list processes without 'ps' either"
  fi
fi
PROBE_SCRIPT
}

# fetch_pod_process_list <pod> - execs build_process_probe_script() into
# every container of <pod> in turn (a pod's containers each have their
# own process namespace unless shareProcessNamespace is set, so each one
# is probed separately - same "--all-containers" spirit as the log
# fetch above). A per-container exec failure (very common for a CRIT pod
# whose container isn't currently Running between CrashLoopBackOff
# restarts) is reported inline rather than treated as fatal.
fetch_pod_process_list() {
  local pod="$1" containers container script output result=""
  containers="$(kube get pod "$pod" -n "$NAMESPACE" -o jsonpath='{.spec.containers[*].name}' 2>/dev/null)"
  if [[ -z "$containers" ]]; then
    printf '(could not determine container names for pod "%s" - it may no longer exist)\n' "$pod"
    return
  fi
  script="$(build_process_probe_script)"
  # jsonpath returns container names space-separated, but this script's
  # global IFS=$'\n\t' (set at the top, deliberately excluding space) means
  # a plain "for c in $containers" would never split them - explicit
  # space-scoped read into an array instead.
  local -a container_arr
  IFS=' ' read -ra container_arr <<<"$containers"
  for container in "${container_arr[@]}"; do
    if output="$(printf '%s' "$script" | kube exec -i "$pod" -n "$NAMESPACE" -c "$container" -- sh -s 2>&1)"; then
      :
    else
      output="$(printf '%s\n(kubectl exec failed for container "%s" - it may not currently be Running, e.g. between CrashLoopBackOff restarts, or it has no shell to exec into)\n' "$output" "$container")"
    fi
    # Trailing newlines appended OUTSIDE the command substitution on
    # purpose - $(...) always strips trailing newlines from its own
    # output, so putting them inside the printf format here would be
    # silently discarded, running every container's output together
    # with no separation.
    result+="$(printf '=== container: %s ===\n%s' "$container" "$output")"$'\n\n'
  done
  printf '%s' "$result"
}

fetch_unhealthy_pod_diagnostics() {
  [[ "$LOGS_TAIL" -le 0 ]] && return
  [[ "${#UNHEALTHY_PODS[@]}" -eq 0 ]] && return

  local collect_processes=0
  if [[ "$COLLECT_PROCESS_LIST" -eq 1 ]]; then
    if check_exec_permission; then
      collect_processes=1
    else
      log_warn "Missing RBAC: cannot exec into pods (create pods/exec) in namespace '${NAMESPACE}' - skipping process-list collection for every unhealthy pod (describe/workload/logs collection is unaffected). Pass --no-exec-processes to skip this check and go straight to describe/workload/logs next time."
    fi
  fi

  local entry name comp pod_dir describe_content workload_content logs_content process_content
  for entry in "${UNHEALTHY_PODS[@]}"; do
    IFS='|' read -r name comp _ready _total _status _restarts verdict _reason <<<"$entry"
    log_info "Collecting 'describe', workload YAML, process list, and the last ${LOGS_TAIL} log line(s) for unhealthy pod ${name} (verdict=${verdict})..."
    # Directory name (and all file content within it) redacted the same
    # way as every other output - describe/workload/process/log output is
    # arbitrary Kubernetes/application text and may reference other real
    # component/PVC names already known to REDACT_MAP, same best-effort
    # coverage as dxo2_infra_eval.sh's raw per-host logs.
    pod_dir="${REPORT_DIR}/$(redact "$name")"
    mkdir -p "$pod_dir"

    describe_content="$(kube describe pod "$name" -n "$NAMESPACE" 2>/dev/null || printf '(kubectl describe failed, or the pod no longer exists)\n')"
    printf '%s\n' "$(redact "$describe_content")" >"${pod_dir}/describe.txt"

    workload_content="$(fetch_workload_yaml_for_component "$comp")"
    printf '%s\n' "$(redact "$workload_content")" >"${pod_dir}/workload.yaml"

    if [[ "$collect_processes" -eq 1 ]]; then
      process_content="$(fetch_pod_process_list "$name")"
    else
      process_content="(process-list collection skipped - see run.log for why: missing RBAC, --no-exec-processes, or --logs-tail 0)"
    fi
    printf '%s\n' "$(redact "$process_content")" >"${pod_dir}/processes.txt"

    logs_content="$(
      printf '=== %s (previous container instance, if any) ===\n' "$name"
      kube logs -n "$NAMESPACE" "$name" --all-containers --tail="$LOGS_TAIL" --previous 2>/dev/null || printf '(no previous instance / not available)\n'
      printf '\n=== %s (current container instance) ===\n' "$name"
      kube logs -n "$NAMESPACE" "$name" --all-containers --tail="$LOGS_TAIL" 2>/dev/null || printf '(logs not available)\n'
    )"
    printf '%s\n' "$(redact "$logs_content")" >"${pod_dir}/logs.txt"
  done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  report "======================================================================"
  report " DX O2 Services Health Check - ${RUN_TS}"
  report " Entry point supplied : ${ENTRY_HOST}"
  report " Namespace            : ${NAMESPACE}"
  report " Report directory     : ${REPORT_DIR}"
  report " Anonymization        : $([[ $ANONYMIZE_NAMES -eq 1 ]] && echo "enabled - real identities in ${ANON_MAP_DIR}, NOT in this report" || echo "disabled (--anonymize to enable)")"
  report "======================================================================"

  md "# DX O2 Services Health Check"
  md ""
  md "- **Run:** ${RUN_TS}"
  md "- **Entry point supplied:** ${ENTRY_HOST}"
  md "- **Namespace:** \`${NAMESPACE}\`"
  md "- **Report directory:** \`${REPORT_DIR}\`"
  md "- **Anonymization:** $([[ $ANONYMIZE_NAMES -eq 1 ]] && echo "enabled - component/workload/PVC/Ingress/Service identifiers replaced with \\\`${ANON_PREFIX}N\\\` labels" || echo "disabled")"

  check_prerequisites
  verify_cluster_reachable
  verify_namespace
  collect_pods
  collect_workloads
  collect_pvcs
  collect_ingresses
  collect_services
  collect_deployment_size
  collect_helm_info
  collect_events
  write_anon_map_file
  fetch_unhealthy_pod_diagnostics

  report ""
  report "--- Components at a glance -----------------------------------------"
  md ""
  md "## Components at a glance"
  md ""
  md "| Component | OK | Warn | Crit |"
  md "| --- | --- | --- | --- |"

  local comp ok warn crit colour
  local sorted_components
  sorted_components="$(printf '%s\n' "${COMPONENTS[@]}" | sort)"
  while IFS= read -r comp; do
    [[ -z "$comp" ]] && continue
    ok="${COMP_OK[$comp]}"; warn="${COMP_WARN[$comp]}"; crit="${COMP_CRIT[$comp]}"
    if [[ "$crit" -gt 0 ]]; then colour="$C_RED"
    elif [[ "$warn" -gt 0 ]]; then colour="$C_YEL"
    else colour="$C_GRN"
    fi
    report "$(printf '  %s%-28s ok:%-3s warn:%-3s crit:%-3s%s' "$colour" "$comp" "$ok" "$warn" "$crit" "$C_RST")"
    md "| ${comp} | ${ok} | ${warn} | ${crit} |"
  done <<<"$sorted_components"

  report_raw ""
  report_raw "  Reference - known DX O2 on-prem chart/component names (for context"
  report_raw "  only, this list is NOT used to pass/fail anything above):"
  report_raw "    $(join_sp $KNOWN_DXI_COMPONENTS)"

  md_raw ""
  md_raw "_Reference - known DX O2 on-prem chart/component names (context only,_"
  md_raw "_not used to pass/fail anything above): ${KNOWN_DXI_COMPONENTS}._"

  report ""
  report "--- Unhealthy pods ---------------------------------------------------"
  md ""
  md "## Unhealthy pods"
  md ""
  if [[ "${#UNHEALTHY_PODS[@]}" -eq 0 ]]; then
    report "  All ${TOTAL_PODS} pod(s) across ${#COMPONENTS[@]} component group(s) look healthy."
    md "All ${TOTAL_PODS} pod(s) across ${#COMPONENTS[@]} component group(s) look healthy."
  else
    md "| Pod | Component | Ready | Status | Restarts | Verdict | Reason |"
    md "| --- | --- | --- | --- | --- | --- | --- |"
    local entry name comp ready total status restarts verdict reason colour
    for entry in "${UNHEALTHY_PODS[@]}"; do
      IFS='|' read -r name comp ready total status restarts verdict reason <<<"$entry"
      colour="$C_YEL"; [[ "$verdict" == "CRIT" ]] && colour="$C_RED"
      report "$(printf '  %s[%s]%s %-45s comp=%-20s ready=%s/%s status=%-20s restarts=%-4s %s' "$colour" "$verdict" "$C_RST" "$name" "$comp" "$ready" "$total" "$status" "$restarts" "$reason")"
      md "| ${name} | ${comp} | ${ready}/${total} | ${status} | ${restarts} | ${verdict} | ${reason} |"
    done
    if [[ "$LOGS_TAIL" -gt 0 ]]; then
      report "  ('describe', workload YAML, process list, and last ${LOGS_TAIL} log line(s) for each pod above saved under ${REPORT_DIR}/<pod>/{describe.txt,workload.yaml,processes.txt,logs.txt})"
      md "_\`describe\`, workload YAML, process list, and last ${LOGS_TAIL} log line(s) for each pod above saved under \`${REPORT_DIR}/<pod>/\` (\`describe.txt\`, \`workload.yaml\`, \`processes.txt\`, \`logs.txt\`)._"
    fi
  fi

  report ""
  report "--- Workload rollout status (Deployments/StatefulSets/DaemonSets) ---"
  md ""
  md "## Workload rollout status"
  md ""
  if [[ -z "$WORKLOADS_TABLE" ]]; then
    report "  No Deployments/StatefulSets/DaemonSets found in namespace '${NAMESPACE}'."
    md "No Deployments/StatefulSets/DaemonSets found in namespace \`${NAMESPACE}\`."
  else
    md "| Kind | Name | Ready | Verdict |"
    md "| --- | --- | --- | --- |"
    local kind name readydesired verdict colour
    while IFS=',' read -r kind name readydesired verdict; do
      [[ -z "$kind" ]] && continue
      colour="$C_GRN"; [[ "$verdict" == "WARN" ]] && colour="$C_YEL"; [[ "$verdict" == "CRIT" ]] && colour="$C_RED"
      report "$(printf '  %s%-12s %-40s ready=%-8s %s%s' "$colour" "$kind" "$name" "$readydesired" "$verdict" "$C_RST")"
      md "| ${kind} | ${name} | ${readydesired} | ${verdict} |"
    done <<<"$WORKLOADS_TABLE"
  fi

  report ""
  report "--- PersistentVolumeClaims -------------------------------------------"
  md ""
  md "## PersistentVolumeClaims"
  md ""
  if [[ -z "$PVC_TABLE" ]]; then
    report "  No PersistentVolumeClaims found in namespace '${NAMESPACE}'."
    md "No PersistentVolumeClaims found in namespace \`${NAMESPACE}\`."
  else
    md "| Name | Status | Verdict |"
    md "| --- | --- | --- |"
    local pname pstatus pverdict colour
    while IFS=',' read -r pname pstatus pverdict; do
      [[ -z "$pname" ]] && continue
      colour="$C_GRN"; [[ "$pverdict" == "WARN" ]] && colour="$C_YEL"; [[ "$pverdict" == "CRIT" ]] && colour="$C_RED"
      report "$(printf '  %s%-40s %-12s %s%s' "$colour" "$pname" "$pstatus" "$pverdict" "$C_RST")"
      md "| ${pname} | ${pstatus} | ${pverdict} |"
    done <<<"$PVC_TABLE"
  fi

  report ""
  report "--- Communication map (Ingress / Services / VIPs) --------------------"
  md ""
  md "## Communication map (Ingress / Services / VIPs)"
  md ""
  md "### Ingress (external entry points)"
  md ""
  report "  Ingress (external entry points):"
  if [[ -z "$INGRESS_TABLE" ]]; then
    report "    None found in namespace '${NAMESPACE}'."
    md "None found in namespace \`${NAMESPACE}\`."
  else
    md "| Ingress | Host(s) | TLS | LB address | Backend(s) (service:port) |"
    md "| --- | --- | --- | --- | --- |"
    local iname ihosts itls ilb ibackends
    while IFS=',' read -r iname ihosts itls ilb ibackends; do
      [[ -z "$iname" ]] && continue
      ihosts="${ihosts//;/, }"
      report "$(printf '    %-25s host=%-35s tls=%-4s lb=%-16s backend=%s' "$iname" "$ihosts" "$itls" "$ilb" "$ibackends")"
      md "| ${iname} | ${ihosts} | ${itls} | ${ilb} | ${ibackends} |"
    done <<<"$INGRESS_TABLE"
  fi

  md ""
  md "### Services (internal + external routing)"
  md ""
  report "  Services (internal + external routing):"
  if [[ -z "$SERVICES_TABLE" ]]; then
    report "    None found in namespace '${NAMESPACE}'."
    md "None found in namespace \`${NAMESPACE}\`."
  else
    md "| Service | Type | ClusterIP | External-IP/VIP | Ports | Selector | Ready endpoints |"
    md "| --- | --- | --- | --- | --- | --- | --- |"
    local sname stype sclusterip sexternal sports sselector sready stotal scolour
    while IFS=',' read -r sname stype sclusterip sexternal sports sselector sready stotal; do
      [[ -z "$sname" ]] && continue
      # A Service backed by zero ready endpoints can't route traffic
      # anywhere right now, regardless of the Service object's own
      # (always "healthy-looking") status - flagged red as a real signal,
      # not decoration. A Service with zero endpoints ever configured
      # (e.g. an ExternalName Service) is left uncoloured - "0 desired"
      # isn't the same problem as "0 out of N ready".
      scolour="$C_RST"
      [[ "$stotal" -gt 0 && "$sready" -eq 0 ]] && scolour="$C_RED"
      report "$(printf '    %s%-25s type=%-12s clusterIP=%-15s external=%-16s ports=%-20s selector=%-25s ready=%s/%s%s' "$scolour" "$sname" "$stype" "$sclusterip" "$sexternal" "$sports" "$sselector" "$sready" "$stotal" "$C_RST")"
      md "| ${sname} | ${stype} | ${sclusterip} | ${sexternal} | ${sports} | ${sselector} | ${sready}/${stotal} |"
    done <<<"$SERVICES_TABLE"
  fi

  report ""
  report "--- Deployment sizing (estimated) -------------------------------------"
  md ""
  md "## Deployment sizing (estimated)"
  md ""
  local total_cpu_display total_mem_display
  total_cpu_display="$(awk -v m="$TOTAL_REQ_CPU_M" 'BEGIN{printf "%.1f", m/1000}')"
  total_mem_display="$(awk -v m="$TOTAL_REQ_MEM_MI" 'BEGIN{printf "%.1f", m/1024}')"
  report "  Total pod resource requests in '${NAMESPACE}': ${total_cpu_display} CPU cores, ${total_mem_display} GiB memory."
  report "  Estimated size: ${DETECTED_SIZE} (Broadcom does not expose sizing as a setting anywhere -"
  report "  this is inferred from the above against SIZE_SMALL/MEDIUM/LARGE_CPU/MEM_GB in the config file)."
  md "- **Total pod resource requests in \`${NAMESPACE}\`:** ${total_cpu_display} CPU cores, ${total_mem_display} GiB memory."
  md "- **Estimated size:** ${DETECTED_SIZE} _(Broadcom does not expose sizing as a setting anywhere - this is inferred from the above; verify against the DX O2 sizing guide for your installed version)_."
  if [[ "$DETECTED_SIZE" != "below Small" ]]; then
    local rec_cpu rec_mem
    case "$DETECTED_SIZE" in
      Small)  rec_cpu="$SIZE_SMALL_CPU";  rec_mem="$SIZE_SMALL_MEM_GB" ;;
      Medium) rec_cpu="$SIZE_MEDIUM_CPU"; rec_mem="$SIZE_MEDIUM_MEM_GB" ;;
      Large)  rec_cpu="$SIZE_LARGE_CPU";  rec_mem="$SIZE_LARGE_MEM_GB" ;;
    esac
    report "  To match dxo2_infra_eval.sh's headroom comparison to this size, set in dxo2_infra_eval.conf:"
    report "    BASELINE_RECOMMENDED_CPU=${rec_cpu}"
    report "    BASELINE_RECOMMENDED_MEM_GB=${rec_mem}"
    md "- To match \`dxo2_infra_eval.sh\`'s headroom comparison to this size, set in \`dxo2_infra_eval.conf\`: \`BASELINE_RECOMMENDED_CPU=${rec_cpu}\`, \`BASELINE_RECOMMENDED_MEM_GB=${rec_mem}\`."
  fi

  report ""
  report "--- Helm chart(s) + configuration --------------------------------------"
  md ""
  md "## Helm chart(s) + configuration"
  md ""
  if [[ "$COLLECT_HELM_INFO" -ne 1 ]]; then
    report "  Skipped (--no-helm-values)."
    md "Skipped (\`--no-helm-values\`)."
  elif [[ -z "$HELM_TABLE" ]]; then
    report "  None found (no 'helm' CLI on this host, or no Helm releases in namespace '${NAMESPACE}')."
    md "None found (no \`helm\` CLI on this host, or no Helm releases in namespace \`${NAMESPACE}\`)."
  else
    md "| Release | Chart | Version | App version | Revision | Status |"
    md "| --- | --- | --- | --- | --- | --- |"
    local hrel hchart hversion happver hrevision hstatus
    while IFS=',' read -r hrel hchart hversion happver hrevision hstatus; do
      [[ -z "$hrel" ]] && continue
      report "$(printf '    %-25s chart=%-20s version=%-12s appVersion=%-10s rev=%-4s status=%s' "$hrel" "$hchart" "$hversion" "$happver" "$hrevision" "$hstatus")"
      md "| ${hrel} | ${hchart} | ${hversion} | ${happver} | ${hrevision} | ${hstatus} |"
    done <<<"$HELM_TABLE"
    report "  (Redacted values.yaml + metadata.txt per release saved under ${REPORT_DIR}/helm/<release>/ - pattern-based redaction, review before sharing.)"
    md "_Redacted \`values.yaml\` + \`metadata.txt\` per release saved under \`${REPORT_DIR}/helm/<release>/\` - pattern-based redaction, review before sharing._"
  fi

  report ""
  report "--- Recent Warning events --------------------------------------------"
  md ""
  md "## Recent Warning events"
  md ""
  if [[ -z "$EVENTS_TEXT" ]]; then
    report "  None."
    md "None."
  else
    printf '%s\n' "$EVENTS_TEXT" | while IFS= read -r line; do report "  ${line}"; done
    md '```'
    printf '%s\n' "$EVENTS_TEXT" >>"$MD_FILE"
    md '```'
  fi

  report ""
  report "--- Notes ---------------------------------------------------------------"
  report "  * This is a single point-in-time snapshot, not continuous monitoring."
  report "  * Component grouping is a generic Deployment/StatefulSet pod-naming"
  report "    heuristic, NOT DX O2-specific - cross-check anything surprising"
  report "    against the DX O2 'Cluster Management > Services' UI page or"
  report "    'kubectl describe pod' before acting."
  report "  * Full per-pod data for trending/spreadsheets: ${PODS_CSV}"
  report "======================================================================"

  md ""
  md "## Notes"
  md ""
  md "- This is a single point-in-time snapshot, not continuous monitoring."
  md "- Component grouping is a generic Deployment/StatefulSet pod-naming"
  md "  heuristic, NOT DX O2-specific - cross-check anything surprising against"
  md "  the DX O2 \"Cluster Management > Services\" UI page or"
  md "  \`kubectl describe pod\` before acting."
  md "- Full per-pod data for trending/spreadsheets: \`${PODS_CSV}\`."

  log_ok "Done. Summary: ${SUMMARY_FILE} (Markdown: ${MD_FILE})"

  if [[ "${#UNHEALTHY_PODS[@]}" -gt 0 ]]; then
    return 3
  fi
  return 0
}

rc=0
main || rc=$?
exit "$rc"
