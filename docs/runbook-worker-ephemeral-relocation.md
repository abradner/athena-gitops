# Runbook: Move a Worker's EPHEMERAL Volume onto its NVMe

For an **existing** worker whose EPHEMERAL volume (`/var`: containerd,
kubelet, pod logs, emptyDir, local-path PVs) still lives on the SD card.
New workers don't need this: they get the placement at install from the
`VolumeConfig` at the end of
[`bootstrap/talos/worker.template.yaml`](../bootstrap/talos/worker.template.yaml).

## Why this exists

The SD card should hold only BOOT/STATE/META, which are rarely written.
Every other write belongs on the NVMe, and that's the reason the workers
have one. Talos decides EPHEMERAL's placement **only when the volume is
created**. Applying the `VolumeConfig` to a running node records the intent
but moves nothing. Moving it means wiping EPHEMERAL so that Talos creates
it again, this time on the disk the selector matches.

How the workers ended up on the SD card is in AGENTS.md Gotchas #4.

## Before you start

- **One node at a time.** Don't start the next one until the previous one
  is `Ready`, uncordoned, and verified.
- **Never in the same window as a Talos upgrade.** Keep the two changes
  separate so a failure has one cause.
- **Capacity:** the other workers must be able to absorb a drained node's
  pods.
- **Data on the node is destroyed.** Everything in EPHEMERAL goes, including
  local-path PVs pinned to this node. List them first and make sure every
  one is disposable (a buffer or cache) or backed up:

  ```bash
  kubectl get pv -o custom-columns='PV:.metadata.name,NAMESPACE:.spec.claimRef.namespace,CLAIM:.spec.claimRef.name,NODE:.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]' | grep <node-name>
  ```

  hostPath data goes too, and that list doesn't show it: the log shipper's
  disk buffer and any pod logs it has not sent yet are lost.

- **Room on the NVMe, for images as well as pods.** See "Will it fit?" below.
- **Someone who can reach the node.** The procedure reboots it several times.
  A node that doesn't come back needs its power cut, and possibly a new SD
  card, by hand.
- **The patch, not a rendered `worker.yaml`.** An earlier version of this
  runbook applied the whole rendered template. That needs the cluster secrets
  and carries every other difference between the template and the node. Save
  this as `ephemeral-nvme.patch.yaml` instead. It holds no secrets, and both
  parts are copied from `worker.template.yaml`, which stays the source:

  ```yaml
  machine:
      kubelet:
          extraConfig:
              imageGCHighThresholdPercent: 75
              imageGCLowThresholdPercent: 55
  ---
  apiVersion: v1alpha1
  kind: VolumeConfig
  name: EPHEMERAL
  provisioning:
      diskSelector:
          match: disk.transport == "nvme"
      minSize: 10GiB
      grow: true
  ```

  The kubelet part belongs to the move: image GC at the kubelet's default
  (85 %) starts at the same point as the `imagefs.available<15%` eviction
  threshold, so on a small disk pods are evicted instead of images.

## Will it fit?

containerd keeps images **unpacked**, and Talos discards the compressed
layers, so the registry's size is the wrong number. Measured arm64 images
unpack to 2.6 to 4.2 times their compressed size. On a 14.4 GB NVMe:

| used | what happens |
| --- | --- |
| 10.7 GB (75 %) | image GC starts deleting unused images |
| 12.2 GB (85 %) | the kubelet starts evicting pods |

GC can't delete an image that is in use, and `/var` also held 1.5 to 2.4 GB
besides images on the workers measured. So the images in use on one node,
including both versions of anything being upgraded, should stay under about
8.3 GB unpacked, and must stay under about 9.8 GB. Count what a neighbour's
drain adds, too. An image of several GB unpacked belongs on the workers with the larger
NVMe (`athena.asn.casa/scratch=nvme`): give it a node affinity for that label
before moving the small workers, not after.

## Pre-flight (read-only)

```bash
talosctl -n <worker-ip> get volumestatus EPHEMERAL      # expect LOCATION /dev/mmcblk0p*
talosctl -n <worker-ip> get discoveredvolumes | grep nvme
talosctl -n <worker-ip> read /proc/diskstats | awk '$3=="mmcblk0"{print "sectors written:", $10}'
```

Also check what the node needs to rejoin. The wipe deletes the kubelet's
certificates, so it bootstraps again with the join token in its config, and
its new serving certificate needs the approver:

```bash
kubectl -n kube-system get pods | grep kubelet-csr-approver   # Running
```

The join token must still be valid. If it was rotated since this node last
joined, fix the node's config first.

Record the sector count and the time. Take it again after 15 minutes. That
gives the SD's write rate *before* the move, the baseline the final check
compares against. The original workers' Optanes still carry two stale xfs
partitions (about 9.0 + 5.4 GB) from the old `machine.disks` layout. Record
their device names from the `discoveredvolumes` output, and confirm they are
exactly those two: xfs, no label, the expected sizes, and nothing else on the
NVMe. The wipe below uses the names you recorded; don't assume numbering.
Record the drive's serial as well (`get disks`), and read it again right
before each wipe: a board or carrier swap can bring a different drive.
If the NVMe holds anything else, stop. Find out what it is, and get its
owner's word that it can go. Then see "A drive that held another system"
in step 3.
Check that none of it is mounted or used as swap either. The first command
must show `/var` on `mmcblk0` and nothing on `nvme`; no output at all means
the read failed:

```bash
talosctl -n <worker-ip> read /proc/mounts | grep -E 'mmcblk|nvme'
talosctl -n <worker-ip> read /proc/swaps                # header line only
```

## Procedure

The order matters. Until step 4 nothing has moved and the node's own data
is intact (step 3 destroys only what is on the NVMe). Clearing the NVMe comes before the wipe because Talos has no fallback:
with no free space on the NVMe, the node would boot without a `/var`.

1. **Drain.** Each pulled image is unpacked onto the receiving node's disk,
   and a worker still on SD can stall for minutes on a large one. If the
   workers already on NVMe have room for the drained pods, cordon the other
   SD workers for the length of the drain, so nothing lands on them, and
   uncordon them straight after. Move single-replica Deployments first: a
   drain stops their only pod before the new one is up.

   ```bash
   kubectl cordon <node-name>
   kubectl -n <ns> rollout restart deploy/<name>     # each 1-replica RollingUpdate Deployment here
   kubectl -n <ns> rollout status deploy/<name> --timeout=20m
   kubectl drain <node-name> --ignore-daemonsets --delete-emptydir-data --timeout=20m
   kubectl get pods -A -o wide | grep <node-name>    # DaemonSet and finished Job pods only
   ```

   A `Recreate` Deployment has a gap whatever you do. **If the drain fails or
   times out, stop here:** lift the temporary cordons, keep this node cordoned,
   and find the pod that blocked it. Don't go on with pods still on the node.

2. **Patch the config.** Dry-run first and read the diff. It must add the two
   GC lines and the `VolumeConfig`, and change nothing else. The filter keeps
   the unchanged lines around a change, which can hold secrets, off the
   screen. `2>&1` matters: talosctl prints the diff to stderr.

   ```bash
   talosctl -n <worker-ip> patch mc --patch @ephemeral-nvme.patch.yaml --dry-run 2>&1 | grep -E '^[+-]|reboot|rror'
   talosctl -n <worker-ip> patch mc --patch @ephemeral-nvme.patch.yaml
   talosctl -n <worker-ip> get volumeconfigs EPHEMERAL -o yaml | grep nvme   # selector names nvme
   talosctl -n <worker-ip> get volumestatus EPHEMERAL                        # still on mmcblk0
   ```

   It applies without a reboot and EPHEMERAL stays where it is. Use a 1.14
   talosctl (AGENTS.md Gotcha #7).

3. **Clear the NVMe.** Skip this on a disk that has no partitions.
   Provisioning needs free space, and the stale partitions fill the disk.

   ```bash
   # the partition names you recorded and verified in pre-flight
   # (on the original workers: typically nvme0n1p1 and nvme0n1p2)
   # one at a time, the last one first; read the serial before each
   talosctl -n <worker-ip> get disks | grep nvme               # the serial you recorded
   talosctl -n <worker-ip> wipe disk <stale-partition> --drop-partition
   talosctl -n <worker-ip> get discoveredvolumes | grep nvme   # only nvme0n1 left
   ```

   Talos refuses a device that one of its volumes uses or that is mounted.
   The wipe also discards the partition's blocks: treat what was on it as
   lost, but don't rely on that as a secure erase.

   **A drive that held another system.** If the drive carries an LVM volume
   group, Talos activates it at boot, and then refuses to wipe the disk or
   that partition (`blockdevice ... is in use by ...`). Remove the group
   first, then the partitions as above. Don't look for a way around the
   refusal.

   ```bash
   talosctl -n <worker-ip> get lvmvolumegroupstatus -o yaml | grep -E ' (name|uuid|pvCount|lvCount):'
   talosctl -n <worker-ip> get lvmphysicalvolumestatus            # every one must be on this NVMe
   talosctl -n <worker-ip> wipe vg <group>                        # destroys every volume in the group
   talosctl -n <worker-ip> get discoveredvolumes | grep ' dm-'    # nothing left
   ```

   `wipe vg` takes a name, not a drive, and asks no questions: check the
   group's UUID as well as its name. Done once, on the first run: it took
   the volume and the group, and left the partitions for the next step.

4. **Wipe EPHEMERAL and reboot.** This is the step that destroys the data and
   can't be undone. Talos creates the volume again on the NVMe.

   Read these immediately before, and stop if any of them is not as it says
   or prints nothing:

   ```bash
   kubectl get node <node-name> -o wide                               # SchedulingDisabled, and <worker-ip>
   kubectl get pods -A --field-selector spec.nodeName=<node-name>     # DaemonSet and finished Job pods only
   talosctl -n <worker-ip> get volumeconfigs EPHEMERAL -o yaml | grep nvme   # the patch is live
   talosctl -n <worker-ip> get disks | grep nvme                      # the serial you recorded
   talosctl -n <worker-ip> get discoveredvolumes | grep nvme          # only nvme0n1
   ```

   Only then:

   ```bash
   talosctl -n <worker-ip> reset --system-labels-to-wipe EPHEMERAL --reboot
   ```

   What it does, read from the Talos v1.14.9 source and seen on the first run:
   the reset wipes the partition *and deletes it* from
   the SD's partition table (`VolumeWipeTarget.Wipe`). On the next boot Talos
   looks for EPHEMERAL by partition label only, on any disk
   (`labelVolumeMatch`). Finding none, it creates one on a disk the selector
   matches. So the SD partition is reused only if deleting it failed.

5. **Verify.** The config alone doesn't prove anything; check each of these.

   ```bash
   talosctl -n <worker-ip> get volumestatus EPHEMERAL      # LOCATION /dev/nvme0n1p*
   talosctl -n <worker-ip> get discoveredvolumes           # no EPHEMERAL on mmcblk0
   kubectl get node <node-name> -o jsonpath='{.status.capacity.ephemeral-storage}'
   ```

   - The node's ephemeral-storage matches the NVMe (about 13 GiB on an
     Optane), not the SD (about 28 GiB).
   - The node is `Ready`, and Cilium and the log shipper are running on it.
     They pull their images again first.
   - It is still cordoned. Run `kubectl cordon <node-name>` as soon as it
     answers, here and after each reboot below: a node can come back
     schedulable. If pods landed on it, drain it again.
   - `talosctl -n <worker-ip> get resolverspecs --namespace network-config`:
     the `configuration` row has no search domains (AGENTS.md Gotcha #7).

6. **Reboot it twice more while it is still empty.** The boot in step 4 was
   the first with the NVMe in use; a warm reboot *from* that state is a
   different case, and the one that matters the next time the node restarts.
   Better to find a node that hangs now than with pods on it. Time each one:
   a hang that the watchdog reset looks like a slow reboot afterwards.

   ```bash
   talosctl -n <worker-ip> read /proc/sys/kernel/random/boot_id      # must differ after each reboot
   talosctl -n <worker-ip> reboot                          # wait for Ready, then once more with --mode=powercycle
   talosctl -n <worker-ip> get volumestatus EPHEMERAL      # still nvme0n1p*
   kubectl get node <node-name>                            # still SchedulingDisabled; cordon again if not
   ```

7. **Uncordon.**

   ```bash
   kubectl uncordon <node-name>
   ```

   Then repeat the SD write-rate sample from the pre-flight. The rate should
   be close to zero. That is the result this runbook is for.

## If it goes wrong

- **Before step 4: undo the patch.** Apply the rollback patch below. The
  node's data is untouched.
- **The node comes back with EPHEMERAL still on the SD.** There are two
  causes, and step 4's checks tell which. If the patch is not live, it was lost
  before it reached the disk, and Talos made a new volume in the old place:
  apply it again. If it is live, the wipe failed. Talos treats that as fatal
  and reboots by itself after about 10 seconds, so it looks like success, and
  it found the old partition again by its label, empty or not. Either way,
  keep the node cordoned and drained, and repeat step 4 with its checks.
- **EPHEMERAL doesn't come up after step 4.** Run
  `talosctl -n <worker-ip> get volumestatus EPHEMERAL -o yaml`, which shows
  why. The usual causes are no free space on the NVMe (step 3 was skipped)
  or a dead or missing NVMe. The phase may read `failed`, with the reason in
  `errorMessage`. The selector deliberately has no fallback, so Talos keeps
  the boot waiting rather than going back to the SD. The Talos API still
  answers.
- **Back to the SD (rollback).** Remove the `VolumeConfig`:

  ```yaml
  # ephemeral-rollback.patch.yaml
  apiVersion: v1alpha1
  kind: VolumeConfig
  name: EPHEMERAL
  $patch: delete
  ```

  ```bash
  talosctl -n <worker-ip> patch mc --patch @ephemeral-rollback.patch.yaml
  ```

  Look at `get discoveredvolumes` first. If there is no EPHEMERAL partition
  anywhere, Talos should now create it on the SD, in the space the old
  partition left. If there is one on the NVMe, even one that never mounted,
  the patch alone does nothing: Talos finds it by its label and keeps it.
  Repeat step 4's reset as well, which deletes it. Check first that the node
  is cordoned and empty; the two NVMe checks don't apply here. The patch leaves the image GC settings in place;
  they do no harm on the SD. The patch was checked offline against a generated
  config; the rollback itself is *not yet exercised*.
- **The node doesn't answer at all.** Give it 15 minutes, then cut its power
  for a minute. If it still doesn't boot, use the last resort.
- **Last resort.** Flash an SD card with the same image the other workers
  run and apply the config in maintenance mode, as for a new worker
  (`bootstrap/README.md` §5). The node rejoins as a fresh node. Clear the
  whole NVMe first, from maintenance mode:
  `talosctl -n <worker-ip> wipe disk nvme0n1 --insecure`. An EPHEMERAL
  partition left there would be found by its label and reused.

## Record of runs

The first run tested `wipe vg`, `wipe disk --drop-partition` and the move between
disks. **Still untested:** warm reboots with the small (Optane) NVMe in use, because
the first worker has a larger drive, and both ways back in "If it goes wrong".
Write down what you actually observe below, and correct the steps above
wherever reality differed. Name the node in the private infrastructure repo,
not here.

| Date | Worker (1st, 2nd, …) | Result | Notes |
| --- | --- | --- | --- |
| 2027-01-02 | 1st | Moved, passed both test reboots, and back in service the same night | A 256 GB NVMe that held another system on LVM. `wipe vg`, then three partitions: under a minute. Step 4's reset took 2 minutes until the API answered, 70 seconds of it in Talos's `cleanup` phase; the node was Ready about a minute later. Test reboots took 65 and 95 seconds, and each time the filesystem came up with a clean mount. The cordon held through all three boots. Once it took pods, the SD's count of sectors written did not move in 4 minutes, while the NVMe took several GB of image pulls. No step needed changing |
