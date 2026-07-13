# Changelog

2026-07-13 @ 12:10 - Initial version of `dxo2_infra_eval.sh`: read-only
infrastructure evaluation tool for the DX O2 on-prem cluster. Auto-discovers
nodes and NFS backends via kubectl (no hard-coded IPs), collects
CPU/memory/disk/disk-I/O/NFS-I/O metrics via `kubectl top` and optional SSH
to each node, with CPU steal-time and kernel hung-task/OOM detection called
out explicitly per the VMware/ESX behavior documented in
`DXO2-LESSONS-LEARNED.md`. Added supporting `dxo2_infra_eval.conf.example`,
`README.md`, `QUICKSTART.md`, and `.gitignore`.
