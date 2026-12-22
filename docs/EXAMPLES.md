# Sample runs and examples

What the scripts print, step by step, so you know what to expect. The three example servers are the same as in the [tutorial](TUTORIAL.md):

| Server | Role | Special |
|---|---|---|
| `web01` | Web server | A data volume that gets smaller |
| `app01` | Application server | One disk |
| `db01` | MySQL server | Its volume group is full, so it is in `LIVE` |

Names, addresses, dates and job numbers are made up. The layout of the output is real, and so is the order of magnitude of the times. Long outputs are shortened (`...`).

**Contents**

1. [Measure the disks](#1-measure-the-disks)
2. [Check and correct sudo](#2-check-and-correct-sudo)
3. [Prepare and first copy](#3-prepare-and-first-copy)
4. [Follow a copy](#4-follow-a-copy)
5. [Compare source and target](#5-compare-source-and-target)
6. [Add servers to the wave](#6-add-servers-to-the-wave)
7. [Start the wave](#7-start-the-wave)
8. [Nightly sync](#8-nightly-sync)
9. [When something goes wrong](#9-when-something-goes-wrong)
10. [Handy commands](#10-handy-commands)

## 1. Measure the disks

```console
# bash scripts/disk-survey.sh survey-targets.csv
Disk survey of 3 servers, 10 at a time, into /root/disk-survey-20270111-090012
web01: ok
app01: ok
db01: ok
Disk survey: 3 servers collected, 0 not collected
...
Wave    Servers   Allocated GB      Used GB      Target GB    Saving GB   Saving
W1            3           1100          311            750          350      32%
Total         3           1100          311            750          350      32%
```

The proposal per server, in `survey-plan.csv`:

| server | today_gb | used_gb | target_gb | provision_disks | right_size |
|---|---|---|---|---|---|
| app01 | 100 | 13 | 100 | `100GiB` | `rootvg/varloglv=20GiB` |
| db01 | 700 | 218 | 450 | `100GiB+350GiB` | `rootvg/varloglv=20GiB,mysqlvg/datalv=310GiB` |
| web01 | 300 | 80 | 200 | `100GiB+100GiB` | `rootvg/varloglv=20GiB,datavg/datalv=90GiB` |

Copy the last two columns to `servers.csv`. The result is in [examples/servers.csv](../examples/servers.csv).

## 2. Check and correct sudo

`db01` is not ready: RackWare could not read the files it needs.

```console
# bash scripts/fix-sudo.sh W1
W1  app01                          READY umask=0022
W1  db01                           BLOCKED umask=0077
W1  web01                          READY umask=0022
--- totals
   1 BLOCKED umask=0077
   2 READY umask=0022
```

Correct only that server:

```console
# bash scripts/fix-sudo.sh --run db01
W1  db01                           BLOCKED umask=0077 -> READY umask=0022
--- totals
   1 READY umask=0022
```

## 3. Prepare and first copy

Check first:

```console
# bash scripts/rmm-sync.sh check web01

=== web01
   source 192.0.2.11  sudo umask: 0022 ok
   sudo without password: ok
   in RackWare: source= target= wave item=
   plan: cx2-4x8 my-rhel-image disks 100GiB,100GiB right size rootvg/varloglv=20GiB,datavg/datalv=90GiB

done, no problems  Mon Jan 11 09:20:14 UTC 2027
```

The dry run of `prepare` shows every command:

```console
# bash scripts/rmm-sync.sh prepare web01
DRY RUN: nothing is changed. Add --run to do it.

=== web01
   + rw host discover 192.0.2.11 --friendlyname web01-src --os linux --user migration --type source ... --target-friendlyname web01-tgt
   + rw host config-ap web01-src --datacenter us-south --zone us-south-1 --vpc-name my-vpc ... --provision-disks 100GiB,100GiB
   + rw host modify-syncprofile web01-src --profile-name default --passthrough yes --xfer-compress no ...
   + rw host create-syncprofile web01-src --profile-name migration-sync --sync-type direct
   + rw host modify-syncprofile web01-src --profile-name migration-sync --passthrough yes --xfer-compress no ...

done, no problems  Mon Jan 11 09:21:02 UTC 2027
```

After `prepare --run web01`, start the copy:

```console
# bash scripts/rmm-sync.sh copy --run web01

=== web01
   + rw -a host sync web01-src --autoprovision --profile-name migration-sync --right-size rootvg/varloglv=20GiB,datavg/datalv=90GiB --passthrough --allow-direct-fscopy --snapalloc 5%
   started Mon Jan 11 09:25:40 UTC 2027  /var/log/rackware/by-jobid/0000000000002a11.log

done, no problems  Mon Jan 11 09:25:45 UTC 2027
```

## 4. Follow a copy

`status` a few minutes after the start. The target is being created, so there is no tunnel yet:

```console
# bash scripts/rmm-sync.sh status web01

=== web01
   first copy: RUNNING  volumes=0 tunnel=none ssh_fail=0  Jan 11 09:25:40 -> Jan 11 09:28:11
```

Copying. There is a tunnel, and 6 volumes are done:

```console
   first copy: RUNNING  volumes=6 tunnel=-R 23:192.0.2.11:22 ssh_fail=0  Jan 11 09:25:40 -> Jan 11 09:52:37
```

Done:

```console
   first copy: ENDED OK  volumes=16 tunnel=-R 23:192.0.2.11:22 ssh_fail=0  Jan 11 09:25:40 -> Jan 11 10:43:02
```

## 5. Compare source and target

```console
# bash scripts/compare-source-target.sh web01

=================== web01
source 192.0.2.11   target 198.51.100.11   (collecting, 1-2 minutes)

--- CHECK: 3
config file         /etc/rw_iscsi_config_backup.tgz              no                         yes                        only on target
listening port      tcp 8080                                     java                       -                          not listening on target
running service     myapp.service                                yes                        no                         only on source

--- EXPECTED: 41
config file         /etc/fstab                                                                                         changed for IBM Cloud
logical volume      datavg/datalv                                200.0 GB                   90.0 GB                    Right Size
running service     vmtoolsd.service                             yes                        no                         VMware only
system              IP address                                   192.0.2.11/24              198.51.100.11/24           staging address until cutover
...
--- OK: 96   full list: /root/compare/web01-20270111-105012.csv

=================== SUMMARY (/root/compare/summary-20270111-105012.csv)
server                 source_ip       target_ip           ok  expected  check  verdict
web01                  192.0.2.11      198.51.100.11       96        41      3  REVIEW
```

**How to read this:** `REVIEW` is not an error. It means there are `CHECK` lines to explain.

| Line | Explanation |
|---|---|
| `rw_iscsi_config_backup.tgz` | A backup file from RackWare: normal |
| `myapp.service` and port 8080 | The application does not run on the target. Ask its owner: is it started by hand, or does it need a database that staging cannot reach? |

## 6. Add servers to the wave

The first server creates the wave, the next ones are added to it. No sync starts:

```console
# bash scripts/rmm-sync.sh wave --run web01 app01 db01

=== web01
   + rw wave add migration-w1 --host web01-src --passthrough
   + rw wave edit-item migration-w1 --seq 0 --target-id 198.51.100.11 --snapalloc 5% --xfer-compress no --allow-direct-fscopy yes
     Item 0 edited in wave migration-w1
   wave item 0: passthrough=True profile=- target=198.51.100.11 live_copy=True
   READY for repeat

=== app01
   + rw wave add-host migration-w1 --host app01-src
     The following 1 hosts were added to wave migration-w1:
       app01-src
   + rw wave edit-item migration-w1 --seq 1 --target-id 198.51.100.12 --snapalloc 5% --xfer-compress no --allow-direct-fscopy yes
     Item 1 edited in wave migration-w1
   wave item 1: passthrough=True profile=- target=198.51.100.12 live_copy=True
   READY for repeat

=== db01
   ...
   wave item 2: passthrough=True profile=- target=198.51.100.13 live_copy=True
   READY for repeat

done, no problems  Mon Jan 11 13:04:41 UTC 2027
```

Show the wave:

```console
# bash scripts/wave-check.sh
web01-src (Linux) 0
app01-src (Linux) 1
db01-src (Linux) 2
web01-src                    passthrough=True    profile=- target=198.51.100.11 snapalloc=5 live_copy=True compress=False right_size=-
app01-src                    passthrough=True    profile=- target=198.51.100.12 snapalloc=5 live_copy=True compress=False right_size=-
db01-src                     passthrough=True    profile=- target=198.51.100.13 snapalloc=5 live_copy=True compress=False right_size=-
```

## 7. Start the wave

With `LIVE='^db'` in `config.env`. `web01` and `app01` start in the wave, `db01` directly:

```console
# bash scripts/rmm-sync.sh repeat --run web01 app01 db01

=== web01
   wave item 0: passthrough=True profile=- target=198.51.100.11 live_copy=True

=== app01
   wave item 1: passthrough=True profile=- target=198.51.100.12 live_copy=True

=== db01
   full volume groups: synced directly, not through the wave

=== start in wave migration-w1: items 0 1
   + rw wave start migration-w1 --parallel 3 --seq 0 1
     Wave migration-w1 started with serial processing

=== db01
   + rw -a host sync db01-src --target db01-tgt --passthrough --allow-direct-fscopy --snapalloc 5%
   direct: started Mon Jan 11 13:11:12 UTC 2027 /var/log/rackware/by-jobid/0000000000002b13.log

done, no problems  Mon Jan 11 13:11:17 UTC 2027
```

RackWare can print "serial processing" although it runs three at a time.

Half an hour later:

```console
# bash scripts/rmm-sync.sh status web01 app01 db01

=== web01
   first copy: ENDED OK  volumes=16 tunnel=-R 23:192.0.2.11:22 ssh_fail=0  Jan 11 09:25:40 -> Jan 11 10:43:02
   wave: ENDED OK  volumes=16 tunnel=-R 23:192.0.2.11:22 ssh_fail=0  Jan 11 13:10:12 -> Jan 11 13:23:03

=== app01
   first copy: ENDED OK  volumes=16 tunnel=-R 23:192.0.2.12:22 ssh_fail=0  Jan 11 10:50:03 -> Jan 11 11:10:20
   wave: ENDED OK  volumes=16 tunnel=-R 23:192.0.2.12:22 ssh_fail=0  Jan 11 13:10:12 -> Jan 11 13:16:31

=== db01
   first copy: ENDED OK  volumes=21 tunnel=-R 23:192.0.2.13:22 ssh_fail=0  Jan 11 10:51:15 -> Jan 11 12:34:38
   direct: ENDED OK  volumes=21 tunnel=-R 23:192.0.2.13:22 ssh_fail=0  Jan 11 13:11:12 -> Jan 11 13:32:27
```

The repeat syncs are much shorter: 13 minutes instead of 77 for `web01`, and 21 minutes instead of 1 h 43 min for `db01`.

## 8. Nightly sync

A good night has one `ENDED OK` line per server:

```console
# tail -3 nightly/summary.log
2027-01-12 01:09:40 web01 wave: ENDED OK  volumes=16 tunnel=-R 23:192.0.2.11:22 ssh_fail=0  Jan 12 00:30:16 -> Jan 12 00:43:07
2027-01-12 01:09:40 app01 wave: ENDED OK  volumes=16 tunnel=-R 23:192.0.2.12:22 ssh_fail=0  Jan 12 00:30:16 -> Jan 12 00:36:35
2027-01-12 01:09:40 db01 direct: ENDED OK  volumes=21 tunnel=-R 23:192.0.2.13:22 ssh_fail=0  Jan 12 00:46:02 -> Jan 12 01:06:51
```

A server that was skipped shows its **old** result with a remark:

```console
2027-01-13 01:02:11 app01 (not started tonight) wave: ENDED OK  volumes=16 ... Jan 12 00:30:16 -> Jan 12 00:36:35
```

The reason is in the log of that night:

```bash
grep -E "SKIP|NOT READY" "$(ls -t nightly/nightly-*.log | head -1)"
```

## 9. When something goes wrong

### A database server fails after one minute

`db01` was not in `LIVE`, so it was started through the wave:

```console
# bash scripts/rmm-sync.sh status db01

=== db01
   first copy: ENDED OK  volumes=21 tunnel=-R 23:192.0.2.13:22 ssh_fail=0  Jan 11 10:51:15 -> Jan 11 12:34:38
   wave: FAILED  volumes=0 tunnel=none ssh_fail=0 errors=SYNC_ERROR_INSUFFICIENT_ORIGIN_FREE_EXTENTS  Jan 12 00:43:47 -> Jan 12 00:44:54
```

The RackWare output says which volume groups are full:

```text
Some LVM VGs on the origin have insufficient free extents for snapshots.

VG Name               Add'l. Reqd.  For LV Snapshots
--------------------  ------------  ------------------------
mysqlvg               30.75 GB      datalv
```

`volumes=0` and `tunnel=none` mean that nothing was copied and the target is unchanged. **Solution:** set this in `config.env`

```bash
: "${LIVE:=^db}"
```

and start it again:

```bash
bash scripts/rmm-sync.sh repeat --run db01
```

### Too many syncs at the same time

```console
=== app01
   SKIP: 3 syncs are running (MAX=3). Run this again when one has ended.

done, READ THE SKIP / FAILED LINES ABOVE  Mon Jan 11 14:40:30 UTC 2027
```

Nothing is wrong. Run the command for `app01` again later.

### The server is still busy

```console
=== web01
   SKIP: a sync is still running (/var/log/rackware/by-jobid/0000000000002a11.log)
```

Wait for `ENDED OK`.

More errors are in [troubleshooting](TROUBLESHOOTING.md).

## 10. Handy commands

Start every server in the list that is ready:

```bash
bash scripts/rmm-sync.sh repeat --run $(grep -v '^#' servers.csv | tail -n +2 | cut -d, -f1)
```

Only the web servers:

```bash
bash scripts/rmm-sync.sh repeat --run $(grep '^web' servers.csv | cut -d, -f1)
```

Five syncs at a time, only for this command:

```bash
MAX=5 bash scripts/rmm-sync.sh repeat --run web01 app01
```

A second group of servers with its own list and wave:

```bash
CSV=/root/servers-w2.csv WAVE=migration-w2 bash scripts/rmm-sync.sh repeat web10 web11
```

Show more lines per group in the comparison (standard 12):

```bash
SHOW=100 bash scripts/compare-source-target.sh web01
```

Which servers failed or were skipped in the nightly runs?

```bash
grep -v "ENDED OK" nightly/summary.log; grep "not started" nightly/summary.log
```

Pause and continue the nightly sync:

```bash
touch nightly/PAUSE
```
```bash
rm nightly/PAUSE
```
