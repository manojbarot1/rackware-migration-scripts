# Troubleshooting

Start with the status, then read the job log. Its name is in the output of the start command:

```bash
bash scripts/rmm-sync.sh status <server>
```
```bash
grep -a -E "SYNC_ERROR|INSUFFICIENT|failed" /var/log/rackware/by-jobid/<job>.log | tail
```

## Errors

| Message | Cause | What to do |
|---|---|---|
| `Cannot execute sync/host-examine` | The sudo umask on the source is 0077, so RackWare's files cannot be executed | `fix-sudo.sh --run <server>`, then `prepare --run` again |
| `sudo asks for a password` | A sudo rule that is read later cancels `NOPASSWD` | `fix-sudo.sh --run <server>` |
| `INSUFFICIENT_TARGET_SPACE` | The target disks are too small, or the first copy was started as a wave (a wave ignores Right Size) | Check `provision_disks`, then `CLEAN_TARGET=yes bash scripts/rmm-sync.sh copy --run <server>` |
| `INSUFFICIENT_ORIGIN_FREE_EXTENTS` | No room for a snapshot in a volume group of the source | Add the server to `LIVE` in `config.env`, then `repeat --run` again |
| `SSH connection to ... from ... failed` | No tunnel: passthrough is missing | Delete the target and copy again. In a wave: take the server out and run `wave --run` again |
| `SYNC_ERROR_DETERMINE_BOOTED_OS` | RackWare cannot log in to the new target, often because the image has another first login user | Check `IMAGE_USER`. Delete the target, check in IBM Cloud that it is gone, then `NEW_TARGET=yes bash scripts/rmm-sync.sh copy --run <server>` |
| `SYNC_ERROR_PREPARE` with exit code 127 | RackWare could not read `/etc/fstab` on the source | Correct sudo, delete the target, copy again |
| `SKIP: 3 syncs are running` | The limit `MAX` is reached | Run the command again when one has ended |

## When can a target be used again?

- The sync failed **before** the copy started (`volumes=0`, no tunnel): the target is unchanged. Correct the cause and try again.
- The sync failed **after** the RackWare microkernel was loaded: do not use the target again. The script refuses it. Delete the target and make a new first copy.

Deleting is permanent. Check that the name ends in `-tgt`:

```bash
rw host delete <server>-tgt --clouduser <clouduser> --delete-vm
```

## What we saw with RackWare 7.7.6.5

These explain why the scripts work the way they do. Test them again with your version; the scripts in `scripts/diagnostics` help with the second point.

1. **A wave ignores Right Size.** So the first copy is always a direct `rw host sync`.
2. **`wave edit-item --sync-profile` can remove passthrough**, and the copy then has no tunnel. So the scripts put no named sync profile on a wave item.
3. **`rw host sync` does not use the options of the sync profile.** Passthrough, live copy and snapshot size must be on the command line.
4. **A wave ignores `--allow-direct-fscopy` and `--snapalloc` on its items.** So servers with full volume groups are synced directly.
5. **Compression made copies slower** on a fast network: about 17 MB/s with it, 38 MB/s without. The scripts leave it off.

## Live copy and databases

With `--allow-direct-fscopy`, RackWare copies a volume without a snapshot if there is no room for one. Files that change during the copy can then be inconsistent. That is fine for a rehearsal of the migration, but a database on such a copy may not start or may miss data. Always make the final sync with the database stopped.
