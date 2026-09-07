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

### NFS server has no key-based SSH set up? You'll be prompted

NFS servers commonly restrict SSH differently from cluster nodes - often
no automated/key-based access at all, since they can hold sensitive
data. If key-based SSH to the NFS server fails and you're running this
interactively, you'll simply be asked for a password:

```
[INFO] ... - Host nfs1.example.com: key-based SSH failed - NFS servers
commonly restrict automated access since they can hold sensitive data.
You may be prompted for a password now...
nfs1.example.com's password:
```

Enter it once - it's reused automatically for the actual data collection
right after. This never happens for a k8s node, and never happens on an
unattended/cron run (no terminal to prompt). Pass `--no-nfs-password` if
you'd rather it never even try and go straight to the fallback instead.

### Customer doesn't want real hostnames in the report? Use --anonymize

```sh
./dxo2_infra_eval.sh <entry-host> --anonymize
```

Every node/IP/NFS-server identifier becomes `node1`, `node2`, ... across
the console, `run.log`, `summary.txt`/`summary.md`, `nodes.csv`, and
`raw/<host>.log`. Look in `dxo2_infra_eval_node_maps/node_map_<timestamp>.
txt` (NOT inside `dxo2_infra_eval_reports/`) when you need to translate a
label back to the real host - e.g. someone asks about `node13` and you
need to know which physical machine that actually is. Keep that file to
yourself; it's the only thing that reverses the anonymization, and it's
already `.gitignore`'d and `chmod 600`'d for that reason.

### Troubleshooting

- `kubectl` errors immediately -> your kubeconfig isn't pointed at the
  cluster, or the API isn't reachable from this machine.
- A node shows `metrics_source=allocated` in `nodes.csv` -> neither the
  default debug-pod nor its automatic SSH fallback worked for that node,
  so CPU/Mem/Disk are showing what pods have *requested* from the node's
  own description (see "Per-node allocated pod resources" in the
  report), not measured OS usage - check the warnings above it for why
  (RBAC? debug-pod taint/PSP/image-pull issue? no SSH keys?).
- A dedicated NFS server (or any other non-k8s host) shows
  `metrics_source=unavailable`/`ssh_mode=unreachable` with no numbers at
  all -> debug-pod never applies there (it isn't a schedulable cluster
  node), so SSH is the *only* collection method for it, and both the
  key-based attempt AND the interactive password prompt (see above) -
  if one was even offered - failed too. Check the warning above it: no
  `ssh` binary on the machine running this script, wrong password, or
  it's genuinely unreachable from here. Fix the SSH path and re-run;
  there's no further fallback for a non-k8s host once SSH doesn't work.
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

4. If a pod looks unhealthy, you don't need a second run to see why - a
   `kubectl describe`, the owning Deployment/StatefulSet/DaemonSet's full
   YAML (its *configured* resource requests/limits, not just what the
   pod happened to get scheduled with), a running-process list (`ps
   auxww`, falling back to reading `/proc` directly if `ps` isn't
   installed in that image), and the last 1000 log lines for every
   WARN/CRIT pod are collected automatically (only touches
   already-unhealthy pods). Override the line count, turn it all off for
   a quick summary-only pass, or keep everything except the one step
   that needs `pods/exec` RBAC:

   ```sh
   ./dxo2_services_check.sh <your-api-server-or-bastion-fqdn-or-ip> -n dxi --logs-tail 200
   ./dxo2_services_check.sh <your-api-server-or-bastion-fqdn-or-ip> -n dxi --logs-tail 0
   ./dxo2_services_check.sh <your-api-server-or-bastion-fqdn-or-ip> -n dxi --no-exec-processes
   ./dxo2_services_check.sh <your-api-server-or-bastion-fqdn-or-ip> -n dxi --no-helm-values
   ```

5. Read the output - same layout as `dxo2_infra_eval.sh`:
   - `dxo2_services_check_reports/<timestamp>/summary.md` - clean Markdown,
     safe to view outside a terminal (e.g. Windows). Includes:
     - A "Communication map" section (always collected, no flag needed):
       Ingress rules (host/FQDN, TLS, LB address, backend service:port)
       and Services (type, ClusterIP, external-IP/VIP, ports, selector,
       ready-vs-total Endpoints).
     - A "Deployment sizing (estimated)" section: total pod CPU/memory
       requests in the namespace, an estimated Small/Medium/Large size
       (Broadcom doesn't expose this as a setting anywhere, so it's
       inferred), and the matching `BASELINE_RECOMMENDED_*` values to
       copy into `dxo2_infra_eval.conf`.
     - A "Helm chart(s) + configuration" section (needs the `helm` CLI -
       skipped with a clear message if not installed): chart name,
       version, app version, revision, and status per release.
   - `dxo2_services_check_reports/<timestamp>/summary.txt` - colourized
     plain text, matches the console output.
   - `dxo2_services_check_reports/<timestamp>/pods.csv` - one row per pod,
     for trending across runs.
   - `dxo2_services_check_reports/<timestamp>/<pod-name>/describe.txt`,
     `.../<pod-name>/workload.yaml`, `.../<pod-name>/processes.txt`, and
     `.../<pod-name>/logs.txt` - one directory per unhealthy (WARN or
     CRIT) pod, unless `--logs-tail 0` was passed.
   - `dxo2_services_check_reports/<timestamp>/helm/<release>/metadata.txt`
     and `.../helm/<release>/values.yaml` - one directory per Helm
     release found, unless `--no-helm-values` was passed. **`values.yaml`
     has password/secret/token/credential-looking values redacted
     before it's ever written, but that's best-effort - review it
     yourself before sharing a report outside your team.**

6. Exit code doubles as a quick health signal for scripting: `0` = every
   pod healthy, `3` = at least one WARN/CRIT pod found, `2` = couldn't
   reach the cluster/namespace, `1` = usage/prerequisite error.

### Customer doesn't want real component/service names in the report? Use --anonymize

```sh
./dxo2_services_check.sh <entry-host> -n dxi --anonymize
```

Every real component, workload, and PVC name becomes `component1`,
`component2`, ... consistently across the console, `run.log`,
`summary.txt`/`summary.md`, `pods.csv`, and any per-pod log fetched via
`--logs-tail`. Look in
`dxo2_services_check_anon_maps/anon_map_<timestamp>.txt` (NOT inside
`dxo2_services_check_reports/`) to translate a label back to the real
name. Keep that file to yourself - it's already `.gitignore`'d and
`chmod 600`'d for that reason.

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
- A pod's `processes.txt` says "kubectl exec failed" for a container ->
  most commonly that container isn't currently `Running` (very normal
  for a CRIT/CrashLoopBackOff pod between restarts - there's nothing to
  exec into at that instant), it has no shell to run the probe script
  in, or `pods/exec` RBAC is missing (in which case you'd also see a
  one-time "Missing RBAC" warning at the start of the run, and every
  pod's `processes.txt` would say the collection was skipped, not that
  it failed per-container). Not a bug - `describe.txt`/`workload.yaml`/
  `logs.txt` are unaffected either way.
- The "Communication map" section shows no Ingress or Services at all ->
  either none exist in that namespace (common if DX O2's Ingress/Service
  objects live in a different namespace than the one you pointed `-n`
  at), or a `kubectl get ingress`/`kubectl get svc` RBAC grant is
  missing - this degrades to "None found" either way, same as an empty
  PVC/workload list, rather than failing the run.
- A Service in the communication map shows `ready=0/N` (highlighted red)
  -> that Service currently has zero ready backend Pods to route traffic
  to, regardless of what `kubectl get svc` alone would suggest - cross-
  check the "Unhealthy pods" section above for pods matching that
  Service's selector.
- The "Helm chart(s) + configuration" section says "None found" -> either
  the `helm` CLI isn't installed on the machine running this script (an
  upfront warning explains this), or there are genuinely no Helm
  releases in the namespace you pointed `-n` at.
- "Deployment sizing" says "below Small" -> the aggregate pod CPU/memory
  requests in this namespace don't reach even the Small threshold - this
  can be entirely normal for a partial/non-production install, or it may
  mean you pointed `-n` at a namespace that doesn't hold the full DX O2
  deployment. Not an error either way, just an honest "doesn't fit any
  known tier."
- Worried about secrets in `helm/<release>/values.yaml`? The redaction is
  pattern-based (any key that looks like password/secret/token/
  credential/API key), not a certified secret scanner - open the file
  and check it yourself before sending it anywhere, every time.
