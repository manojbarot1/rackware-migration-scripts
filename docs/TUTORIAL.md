# Tutorial: migrate a server step by step

This tutorial moves three example servers, `web01`, `app01` and `db01`, from VMware to IBM Cloud VPC. All commands run on the RackWare server (RMM) as root, in the folder of this repository, unless a step says otherwise.

**Words used here**

| Word | Meaning |
|---|---|
| Source | The server as it runs today, in RackWare called `<server>-src` |
| Target | The copy in IBM Cloud, in RackWare called `<server>-tgt` |
| First copy | Creates the target and copies everything |
| Repeat sync | Copies only what changed since the last sync |
| Wave | A RackWare list of servers that are synced together |
| Right Size | Making volumes smaller on the target than on the source |
| Passthrough | RackWare copies through an SSH tunnel over the RMM server, so source and target do not need to reach each other |

**Dry run:** `rmm-sync.sh` only prints its commands until you add `--run`. Do the dry run first.

## Step 1: Install

```bash
git clone https://github.com/manojbarot1/rackware-migration-scripts.git
```
```bash
cd rackware-migration-scripts
```
```bash
bash tests/run-tests.sh
```

The last line must be `all tests passed`. This test uses fake commands and touches no server.

## Step 2: Set your site settings

```bash
cp config.env.example config.env
```

Open `config.env` in an editor and set at least:

| Setting | Meaning |
|---|---|
| `SRC_USER` | Login on the source servers |
| `WAVE` | Name of the wave; it is created when you add the first server |
| `REGION` | IBM Cloud region of the targets |
| `CLOUDUSER` | Name of the cloud user in RackWare |
| `VPC_SSH_KEY` | Name of the VPC SSH key of the RMM server |
| `IMAGE_USER` | First login user of the image you use |

## Step 3: Measure the disks

List your servers:

```bash
cp examples/survey-targets.csv survey-targets.csv
```

Edit the file, then run the survey. It only reads:

```bash
bash scripts/disk-survey.sh survey-targets.csv
```

The results are in `~/disk-survey-<date>/`. Start with these two files:

| File | Use |
|---|---|
| `survey-plan.csv` | Per server: size today, target size, and the values for `provision_disks` and `right_size` |
| `survey-checks.csv` | Things to look at: empty disks, volumes that are not mounted |

The sizing rules are at the top of `disk-survey.sh`. After a change, calculate again without a new survey:

```bash
bash scripts/disk-survey.sh --report ~/disk-survey-<date>
```

**Let the owners of the applications and databases confirm the smaller sizes.** A disk in IBM Cloud can grow later, but not shrink.

## Step 4: Fill in the server list

```bash
cp examples/servers.csv servers.csv
```

One line per server. The important columns:

| Column | Example | Note |
|---|---|---|
| `vsi_profile` | `bx2-4x16` | CPU and memory of the target |
| `provision_disks` | `120GiB+500GiB` | Target disks, boot disk first |
| `right_size` | `"rootvg/datalv=100GiB,rootvg/varloglv=20GiB"` | Only volumes that get smaller; empty if none |
| `image` | `my-rhel-image` | Same major RHEL version as the source |

Save it as plain text with commas. Some Excel versions save semicolons instead.

## Step 5: Check login and sudo

```bash
bash scripts/rmm-sync.sh check web01 app01 db01
```

Each server must show `sudo umask: 0022 ok` and `sudo without password: ok`.

If not, check many servers at once from the survey list:

```bash
bash scripts/fix-sudo.sh W1
```

With approval, correct them. This writes `/etc/sudoers.d/zz-rackware-umask` on the **source servers**:

```bash
bash scripts/fix-sudo.sh --run W1
```

## Step 6: Prepare

Look at the commands first:

```bash
bash scripts/rmm-sync.sh prepare web01
```

Then run them. This adds the server to RackWare and stores the settings of its target; nothing is created in IBM Cloud yet:

```bash
bash scripts/rmm-sync.sh prepare --run web01
```

## Step 7: First copy

This **orders the target server and its disks** and starts the copy. The source keeps running.

```bash
bash scripts/rmm-sync.sh copy --run web01
```

Follow it:

```bash
bash scripts/rmm-sync.sh status web01
```

| You see | Meaning |
|---|---|
| `RUNNING ... tunnel=none` | Creating or examining the target. Wait. |
| `RUNNING ... tunnel=-R 23:...` | Copying |
| `ENDED OK` | Done |
| `FAILED ... errors=...` | See [troubleshooting](TROUBLESHOOTING.md) |

As a guide, small servers took 10 to 20 minutes and servers with 150 to 450 GB one to two hours. By default at most three copies run at once (`MAX`).

## Step 8: Compare source and target

```bash
bash scripts/compare-source-target.sh web01
```

| Group | Meaning |
|---|---|
| `OK` | The same on both sides |
| `EXPECTED` | Different on purpose: address, DNS, smaller volumes, VMware tools |
| `CHECK` | Look at it and explain it |

Lines under `CHECK` that are usually normal:
- machine IDs of antivirus agents
- `rw_iscsi_config_backup.tgz`: a backup file from RackWare
- on RHEL 7, `NetworkManager` replaced by `network.service`
- applications that cannot start because the staging network cannot reach their database

The full list is in `/root/compare/`. **The comparison does not look inside databases.**

## Step 9: Put the server in the wave

```bash
bash scripts/rmm-sync.sh wave --run web01
```

It must say `READY for repeat`.

**Do you have servers with full volume groups?** RackWare needs free space in each LVM volume group on the source for a snapshot. Database servers often have none. Check on the source:

```bash
sudo vgs -o vg_name,vg_size,vg_free
```

If `VFree` is about 0, add the server to `LIVE` in `config.env`, for example `'^db'`. It is then synced directly instead of through the wave, and full volumes are copied without a snapshot.

## Step 10: First repeat sync

```bash
bash scripts/rmm-sync.sh repeat --run web01
```
```bash
bash scripts/rmm-sync.sh status web01
```

The target restarts, and only the changes are copied. This also shows how long the final sync will take.

Now do steps 5 to 10 for the other servers. You can give several names in one command.

## Step 11: Sync every night

Test it once by hand. It syncs **every** server in the wave:

```bash
nohup bash scripts/nightly-sync.sh >/dev/null 2>&1 &
```

When it is done, look at the result. There is one line per server:

```bash
tail -20 nightly/summary.log
```

Then install the cron job. Check the folder and the time in the file first; the time is that of the RMM server:

```bash
cp cron/rackware-nightly-sync.cron /etc/cron.d/rackware-nightly-sync
```

| Do this | Command |
|---|---|
| Pause, for example while a team tests on the targets | `touch nightly/PAUSE` |
| Continue | `rm nightly/PAUSE` |
| Check in the morning | `tail -20 nightly/summary.log` |

## Step 12: Final sync at cutover

This is an outline. Write your own cutover plan with the application teams, and rehearse it.

1. Pause the nightly sync: `touch nightly/PAUSE`
2. Stop the applications on the source, then the databases.
3. Run the last sync: `bash scripts/rmm-sync.sh repeat --run web01 app01 db01`
4. Wait for `ENDED OK`: `bash scripts/rmm-sync.sh status web01 app01 db01`
5. Compare: `bash scripts/compare-source-target.sh web01 app01 db01`
6. Set the final addresses, DNS and load balancers. Keep the source disconnected, so that no address exists twice.
7. Start the databases, check the data, then start the applications.
8. After acceptance, remove the sudo file. The migrated servers have it too, because they are copies of the sources: `bash scripts/fix-sudo.sh --undo W1` (it uses the addresses in `survey-targets.csv`)
