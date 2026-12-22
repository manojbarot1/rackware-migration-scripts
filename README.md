# RackWare migration scripts

Bash scripts that run a server migration with **RackWare RMM** to **IBM Cloud VPC** from the command line: from measuring the disks, through the first copy, to nightly delta syncs and a check of every target against its source.

Written for Linux servers (RHEL) that move from VMware to IBM Cloud VPC, and used with RackWare 7.7.6.5.

**New here?** Follow the [step-by-step tutorial](docs/TUTORIAL.md). **What does the output look like?** See the [sample runs and examples](docs/EXAMPLES.md). **Something failed?** See [troubleshooting](docs/TROUBLESHOOTING.md).

## How it works

```mermaid
flowchart LR
  A["1. Survey<br/>disk-survey.sh"] --> B["2. Check login and sudo<br/>fix-sudo.sh, rmm-sync.sh check"]
  B --> C["3. Prepare and first copy<br/>rmm-sync.sh prepare, copy"]
  C --> D["4. Compare<br/>compare-source-target.sh"]
  D --> E["5. Add to the wave, start it<br/>rmm-sync.sh wave, repeat"]
  E --> F["6. Delta sync every night<br/>nightly-sync.sh"]
  F --> G["7. Final sync<br/>at cutover"]
```

The source keeps running during all of this, up to the final sync.

## The scripts

| Script | What it does | Changes something? |
|---|---|---|
| [`rmm-sync.sh`](scripts/rmm-sync.sh) | Main script: `check`, `fix-umask`, `prepare`, `copy`, `wave`, `repeat`, `status` for one or many servers | Only with `--run` |
| [`nightly-sync.sh`](scripts/nightly-sync.sh) | Syncs every server of the wave, waits, writes one result line per server, then compares | **Yes, always** (made for cron) |
| [`compare-source-target.sh`](scripts/compare-source-target.sh) | Compares source and target: disks, file systems, packages, services, ports, configuration files | No |
| [`check-targets.sh`](scripts/check-targets.sh) | Quick look at the targets only: boot, disks, mounts, failed services | No |
| [`disk-survey.sh`](scripts/disk-survey.sh) | Measures the disks of all sources and proposes target disks and smaller volumes | No |
| [`fix-sudo.sh`](scripts/fix-sudo.sh) | Checks the sudo settings RackWare needs, for many servers at once | Only with `--run` or `--undo` |
| [`wave-check.sh`](scripts/wave-check.sh) | Shows the settings stored on each server in a wave | No |
| [`rmm-add-server.sh`](scripts/rmm-add-server.sh) | First version of `prepare`, kept for reference | Only with `--run` |
| [`diagnostics/`](scripts/diagnostics) | Two tests of how RackWare handles wave settings; useful after an upgrade | Temporary waves; never starts a sync |

## Quick start

On the RackWare server (RMM), as root:

```bash
git clone https://github.com/manojbarot1/rackware-migration-scripts.git
cd rackware-migration-scripts
cp config.env.example config.env
cp examples/servers.csv servers.csv
```

Edit `config.env` (site settings) and `servers.csv` (one line per server). Then, for one server:

```bash
bash scripts/rmm-sync.sh check web01
bash scripts/rmm-sync.sh prepare --run web01
bash scripts/rmm-sync.sh copy --run web01
bash scripts/rmm-sync.sh status web01
bash scripts/compare-source-target.sh web01
bash scripts/rmm-sync.sh wave --run web01
bash scripts/rmm-sync.sh repeat --run web01
```

Leave out `--run` to see the commands without running them. `wave` adds a server to the wave, and `repeat` starts the wave for the servers you name; see [steps 9 and 10](docs/TUTORIAL.md#step-9-add-the-servers-to-the-wave) of the tutorial.

## Try it without RackWare

The tests use a fake `rw` command and a fake `ssh`. They touch no server and take about 15 seconds, on Linux or macOS:

```bash
bash tests/run-tests.sh
```

## Requirements

- RackWare RMM with a license and a working IBM Cloud user (`rw` command in `/opt/rackware/bin`)
- Bash, Python 3, `flock` and `timeout` on the RMM server
- SSH with a key from the RMM server to every source, to an account with sudo without a password
- An IBM Cloud VPC with a staging subnet, a security group and an SSH key for the RMM server

## Before you use it

- **Every sync overwrites the target** and restarts it. Anything changed on the target is lost.
- `copy` **orders servers and disks** in IBM Cloud, which cost money.
- `fix-sudo.sh --run` gives the migration account full root rights on the source. Get approval first, and remove it with `--undo` after the migration.
- A copy of a **running database** may not be usable. Only a sync with the database stopped is.
- Test with one unimportant server first. The scripts come without any warranty.
- Never publish `config.env`, `servers.csv`, logs or survey results. The `.gitignore` leaves them out.

These scripts are not an official RackWare or IBM product.
