# Quickstart

## dxo2_infra_eval.sh - hardware/load evaluation

1. Run this from a machine that already has a working `kubectl` pointed
   at your DX O2 cluster - the bastion host is typically the natural
   place, since that's usually where cluster administration is already
   done from.

2. (Optional) Copy the config template if you want to override any
   defaults:

   ```sh
   cp dxo2_infra_eval.conf.example dxo2_infra_eval.conf
   ```

3. First run with `--skip-ssh`, to confirm kubectl-based discovery works
   safely before touching anything else (this also gets you the "Per-node
   allocated pod resources" table, which needs nothing but `kubectl`):

   ```sh
   ./dxo2_infra_eval.sh <your-api-server-or-bastion-fqdn-or-ip> --skip-ssh
   ```

4. Once that looks right, run the full collection. **This needs no SSH
   access at all by default** - it uses a temporary, non-privileged
   `busybox` Pod per node instead (see README.md for the full safety
   model: minimal footprint, read-only host mount, guaranteed cleanup).
   That needs `create`/`exec`/`delete` on Pods in the target namespace
   (default `default`; override with `--debug-pod-namespace`) - checked
   once upfront, with automatic fallback to SSH, then to kubectl/
   node-description-only data, if that permission isn't there:

   ```sh
   ./dxo2_infra_eval.sh <your-api-server-or-bastion-fqdn-or-ip>
   ```

   If you'd rather use SSH (pass `--ssh`), **root is not required there
   either** - it defaults to whoever runs the script, and almost
   everything collected works as any regular user (see README.md for the
   one exception: kernel hung-task/OOM detection, which just needs root
   or `systemd-journal`/`adm` group membership and degrades gracefully
   without it):

   ```sh
   ./dxo2_infra_eval.sh <your-api-server-or-bastion-fqdn-or-ip> --ssh
   # or, if a different account has the cluster-wide SSH key:
   ./dxo2_infra_eval.sh <your-api-server-or-bastion-fqdn-or-ip> --ssh -u <ssh-user>
   ```

5. Read the output:
   - Console output is a live colourized summary.
   - `dxo2_infra_eval_reports/<timestamp>/summary.md` - the same summary as
     clean Markdown (tables, no colour codes) - open this one if you're
     viewing it outside a terminal, e.g. on Windows, since a plain-text
     viewer there will otherwise show raw ANSI escape codes from
     `summary.txt`.
   - `dxo2_infra_eval_reports/<timestamp>/summary.txt` - same summary, as
     colourized plain text (matches what was printed to the console).
   - `dxo2_infra_eval_reports/<timestamp>/nodes.csv` - one row per host, for
     tracking over time as you onboard more agents.
   - `dxo2_infra_eval_reports/<timestamp>/raw/<host>.log` - full raw command
     output per host, for anything the summary parsing missed.

6. Re-run periodically (weekly, or after onboarding a batch of new
   agents) and diff `nodes.csv` across runs to see the trend.

### Limiting the scan

```sh
./dxo2_infra_eval.sh <entry-host> --nodes node1,node2
```

### The debug-pod image is failing to pull / your registry needs a different one

`--debug-pod-image` (or `DEBUG_POD_IMAGE` in the config file) lets you
point at any image containing a POSIX shell - useful for an air-gapped
cluster whose nodes can't reach Docker Hub:

```sh
./dxo2_infra_eval.sh <entry-host> --debug-pod-image myregistry.example.com/library/busybox:1.36
```

### Prefer SSH, or no Pod-create permission at all? Use --ssh

```sh
./dxo2_infra_eval.sh <entry-host> --ssh
```

If `--debug-pod`'s permission check fails, this happens automatically
for the rest of that run anyway - `--ssh` is only needed if you want to
skip straight to SSH without waiting for that check.

### Troubleshooting

- `kubectl` errors immediately -> your kubeconfig isn't pointed at the
  cluster, or the API isn't reachable from this machine.
- A node shows `metrics_source=allocated` in `nodes.csv` -> neither the
  default debug-pod nor SSH worked for that node, so CPU/Mem/Disk are
  showing what pods have *requested* from the node's own description
  (see "Per-node allocated pod resources" in the report), not measured
  OS usage - check the warnings above it for why (RBAC? no SSH keys?).
- A node shows `metrics_source=unavailable`/`ssh_mode=unreachable` with
  no numbers at all -> that host isn't a cluster member (e.g. a
  dedicated NFS server) and none of the three collection tiers apply;
  only `kubectl`-derived figures (if any) are shown.
- A metric column shows `NA` -> the tool that feeds it (e.g. `sysstat` for
  `iostat`/`mpstat`, `nfs-utils` for `nfsiostat`) isn't installed on that
  node. The script tells you which package to ask the node admin to add;
  it will never install it for you. (`--debug-pod` mode reports `NA` for
  `iostat_max_util_pct`/`nfs_avg_rtt_ms` the same way, since busybox has
  neither `sysstat` nor `nfsiostat` - not a missing-package situation
  there, just a tooling limit of that image.)
- `--debug-pod` reports "did not become Ready" for a node -> check
  `kubectl describe pod <name> -n <namespace>` (the exact command is
  printed in the warning) - common causes are a PodSecurity policy, an
  image pull restriction in an air-gapped registry, or a taint this
  tool's broad toleration doesn't actually satisfy. The run falls back
  to `--ssh` automatically either way.

## dxo2_services_check.sh - DX O2 service health check

1. Same starting point: run from a machine with `kubectl` already pointed
   at your DX O2 cluster.

2. (Optional) Copy the config template if you want different defaults
   than the namespace prompt:

   ```sh
   cp dxo2_services_check.conf.example dxo2_services_check.conf
   ```

3. Run it - if you omit `-n`, you'll be prompted for the namespace with
   `dxi` as the default:

   ```sh
   ./dxo2_services_check.sh <your-api-server-or-bastion-fqdn-or-ip>
   ```

   Or specify it directly (e.g. for cron/non-interactive use):

   ```sh
   ./dxo2_services_check.sh <your-api-server-or-bastion-fqdn-or-ip> -n dxi
   ```

4. If something looks unhealthy and you want a peek at why, re-run with
   log fetching enabled (still read-only, only touches already-unhealthy
   pods):

   ```sh
   ./dxo2_services_check.sh <your-api-server-or-bastion-fqdn-or-ip> -n dxi --logs-tail 50
   ```

5. Read the output - same layout as `dxo2_infra_eval.sh`:
   - `dxo2_services_check_reports/<timestamp>/summary.md` - clean Markdown,
     safe to view outside a terminal (e.g. Windows).
   - `dxo2_services_check_reports/<timestamp>/summary.txt` - colourized
     plain text, matches the console output.
   - `dxo2_services_check_reports/<timestamp>/pods.csv` - one row per pod,
     for trending across runs.
   - `dxo2_services_check_reports/<timestamp>/<pod>.log` - only created per
     CRIT pod when `--logs-tail` was used.

6. Exit code doubles as a quick health signal for scripting: `0` = every
   pod healthy, `3` = at least one WARN/CRIT pod found, `2` = couldn't
   reach the cluster/namespace, `1` = usage/prerequisite error.

### Troubleshooting

- Namespace not found -> the error message lists the namespaces that
  actually exist on the cluster; double check the `-n` value.
- A component grouping looks wrong (e.g. two unrelated services grouped
  together, or one service split into two groups) -> this is a generic
  Deployment/StatefulSet pod-naming heuristic, not DX O2-specific (see
  README.md) - it's a readability aid, not a source of truth. Check
  `pods.csv` or `kubectl get pods -n <ns>` directly if in doubt.
- This tool has not yet been validated against a real DX O2 deployment
  (only against synthetic test fixtures) - if a check looks wrong for
  your cluster, that's expected on a first run; treat it as feedback to
  refine, not as ground truth on its own.
