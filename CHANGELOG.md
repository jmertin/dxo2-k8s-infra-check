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
