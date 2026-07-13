# Quickstart

1. Run this from a machine that already has a working `kubectl` pointed
   at your DX O2 cluster - the bastion host is typically the natural
   place, since that's usually where cluster administration is already
   done from.

2. (Optional) Copy the config template and adjust the SSH user if it's
   not `root`:

   ```sh
   cp dxo2_infra_eval.conf.example dxo2_infra_eval.conf
   ```

3. First run without SSH, to confirm kubectl-based discovery works safely:

   ```sh
   ./dxo2_infra_eval.sh <your-api-server-or-bastion-fqdn-or-ip> --skip-ssh
   ```

4. Once that looks right, run the full collection (adds SSH-based OS-level
   metrics per node):

   ```sh
   ./dxo2_infra_eval.sh <your-api-server-or-bastion-fqdn-or-ip> -u <ssh-user>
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

## Limiting the scan

```sh
./dxo2_infra_eval.sh <entry-host> --nodes node1,node2
```

## Troubleshooting

- `kubectl` errors immediately -> your kubeconfig isn't pointed at the
  cluster, or the API isn't reachable from this machine.
- A node shows `ssh_mode=none` in `nodes.csv` -> SSH key-based access
  isn't set up for `SSH_USER` on that node (or firewall/network is
  blocking it); kubectl-derived figures are still recorded.
- A metric column shows `NA` -> the tool that feeds it (e.g. `sysstat` for
  `iostat`/`mpstat`, `nfs-utils` for `nfsiostat`) isn't installed on that
  node. The script tells you which package to ask the node admin to add;
  it will never install it for you.
