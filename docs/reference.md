# Reference

How the setup works, what it changes in Amp's chart and why, and what was measured. The
[README](../README.md) covers what this is and how to set it up.

## What the overlay changes

The repo is a NixOS module. At build time, [`orbs.nix`](../orbs.nix) pulls Amp's chart (pinned
by hash), renders it with `helm template`, and changes the result with Nix functions; the module
hands it to K3s as the auto-deploying manifest `amp-orbs`, which K3s applies on every start and
change. Each patch names the resource, container, volume or argument it changes, and the build fails when
a new chart renamed or removed it. Helm's pre-install hook, the `substrate-bootstrap` Job, becomes a
plain Job named after a hash of the hook resources, so a new chart runs a new one.
[`provider.nix`](../provider.nix) patches the provider's own code at build time, and the provider
container mounts the result from the server's Nix store. The root-only
`amp-orbs-secrets.service` creates the Secrets from files, so none enters the Nix store. It changes:

- Postgres: a 5 GiB volume instead of 500 GiB; requests 250m CPU and 512 MiB instead of 2 CPU
  and 1 GiB; limits 2 CPU and 1 GiB instead of 16 CPU and 2 GiB.
- `ate-api-server` and `ate-idp-server`: 2 replicas become 1.
- Snapshots: go to an in-cluster [Versity S3 Gateway](https://github.com/versity/versitygw)
  instead of AWS. It stores each object as a plain file on the server's disk (see
  [Snapshot store](#snapshot-store)).
- atelet: the EKS image credential provider is removed, so the public images are pulled
  anonymously. Snapshot uploads run one at a time with more time each, and the local copy is
  kept for a day (see [Snapshot timing](#snapshot-timing)).
- Memory snapshots: the build patches two settings in the provider's code, so a pause
  saves process memory too and returns before the upload (see
  [Memory snapshots](#memory-snapshots)).
- Worker size: the same patch has each orb's worker pod request its memory plus 128 MiB instead
  of plus 1 GiB, with a limit 128 MiB higher (so it may swap), and request its whole CPU, its limit, instead of 1 CPU (see [Sizing](#sizing)).
- CPU under load: Substrate's containers that request no CPU get small requests (350m in total),
  the snapshot gateway requests 250m and atelet's objectstore plugin 100m, and the provider's
  probes get 10 s instead of 1 s, so busy orbs do not starve the control plane, stall snapshot
  uploads or get the provider restarted.
- Warm workers: one idle `small` worker, instead of one 16-CPU, 32 GiB worker, and no extra
  workers to fill a node's free room. On a 16-CPU server a spawn on it took
  about 10 s, and a cold one 22 s.
- earlyoom: the same patch starts earlyoom in every orb, so a runaway process is stopped
  before the orb runs out of memory (see [Running out of memory](#running-out-of-memory)).
- kubectl: the same wrapper also installs, in the background, the kubectl of the K3s package's
  Kubernetes version from `dl.k8s.io`, checked against its published SHA-256, so agents deploying
  apps find a matching kubectl in `/usr/local/bin`. It logs to `/var/log/kubectl-install.log` in
  the orb.

With K3s's own pods, the control plane requests about 1.6 CPU and 2.4 GiB of memory, and 5 GiB
of disk plus the snapshot store instead of 500 GiB.

## Performance

Measured on one Intel N150 mini PC with 16 GB RAM, with an earlier version that stored snapshots
on a UniFi UNAS 2 over gigabit NFSv3 instead of the server's disk. Two `small` orbs each held 1 GiB of memory and a 200 MB file and were paused and resumed
together:

| | |
| --- | --- |
| Pause (snapshot written to the node's disk) | 3 to 5 s |
| Upload to the NAS, in the background | about 95 s for both, one at a time |
| Resume from the node's local copy | about 4 s |
| Resume from the NAS | 34 to 40 s, both downloading at gigabit line rate |
| Snapshot size | 1.6 GB on the node, 1.4 GB compressed on the NAS |

Resume times run from the cluster receiving the job until the orb is ready. Amp takes another
2 to 15 s to send the job. Processes, memory and files were intact after every resume.

The UNAS exported its shared drive as NFSv3 only (4.2 was refused) and moved about 107 MB/s
writing and 117 MB/s reading. Uploads reach only 25 to 30 MB/s each: a node uploads one snapshot
at a time, and the gateway assembles each multipart upload by copying its parts into a new file,
which over NFSv3 reads them back across the network (about 20 s for a 1.1 GB memory image).

On a 4-vCPU, 16 GB Hetzner machine, the idle cluster used about 1.9 GB of RAM, a spawn on a warm
`small` worker took 11 s, and the first orb on a node took about 60 s, because it pulls the orb
image.

## Sizing

Each running orb reserves `memoryGi` plus 128 MiB on a node and requests its type's whole CPU,
which is also its limit. A node fits as many orbs as both allow, after 1 CPU the module reserves
for K3s and the host (`kubeReserved` and `systemReserved`, 500m each) and the control plane's
requests on the server: a 64 GiB machine with 12 cores fits about seven `medium` (8 GiB, 4 CPU)
orbs by memory but only two by CPU, and about four `small` (4 GiB, 2 CPU) orbs. Each orb also uses disk on its node: the 7 GiB orb image once per node, plus
whatever the orb writes.

Orbs request their whole CPU because they are rarely idle: compilers and browsers keep them
busy, and every orb slows down when a node admits more orb CPU than it has. Earlier versions
requested 750m. On the [Performance](#performance) machine (4 cores), 750m fit three `tiny`
orbs. Three orbs running a CPU and file-writing loop together left about a quarter of the CPU
idle. At 250m, six fit and kept the CPU saturated: their jobs ran 4 to 7 times slower, the
provider's probes timed out and the kubelet restarted it, spawns took up to 94 s, and orbs'
outbound connections timed out.

CPU sharing also decides how fast real work runs. On the same machine, three `tiny` orbs looping
`npm ci`, `tsc`, ESLint, tests and a `docker build` took 2.2 to 4.4 times as long per step as one
orb alone, and two took about 1.5 times as long. A `tiny` orb also sat at its 2 GiB limit during
builds, and earlyoom killed `tsc` once. For builds, use `small` and plan on about two busy orbs per
4 cores.

An orb holds its worker until it pauses, at least 5 minutes after its agent goes idle. A spawn
that finds no free worker waits about 9.5 minutes for one, then fails, and Amp retries it. So
when more orbs start at once than fit, expect some to fail once before they run. After orbs
pause, the provider waits 1 minute (10 minutes unpatched) before it shrinks each pool back to its
warm workers (one for `small`, none for the others), so the idle workers keep their CPU and memory
requests until then.

The chart gives each worker pod 1 GiB on top of the orb's memory. The worker keeps only 64 MiB of
that for itself, kills an orb that stays over its own `memoryGi`, and limits a pause's page cache
to what the orb leaves unused, so the pod stays under its limit with any extra of at least 64 MiB.
The rest only lets a pause write faster. The patch requests plus 128 MiB and limits the pod at
plus 256 MiB, since the kubelet's `LimitedSwap` gives no swap to a container whose limit equals
its request; a pod over its request is among the first evicted under node memory pressure, but
the worker holds the orb at its size, so only a pause's page cache uses that room. On the
[Performance](#performance) machine at plus 128 MiB, `small` orbs holding over 3 GiB came within 44 MiB of the pod's limit while pausing, and
no pod reached it. An orb that goes over its own memory is killed at any extra, and Amp's
provider then deletes it with its snapshots, so give orbs a size with room to spare and see
[Running out of memory](#running-out-of-memory).

A paused orb's snapshot holds the memory it uses as well as its file changes. Each paused orb
keeps its latest snapshot on its node for a day (see [Snapshot timing](#snapshot-timing)) and
its two newest in the snapshot store: a pause deletes the snapshot before the previous one. On
the [Performance](#performance) test, an orb holding 1 GiB took about 2 × 1.4 GB in the store.

### Machine roles

Each machine has a `role` in the module:

- **server:** the control plane and the shared services, which are required to run here
  (`node-role.kubernetes.io/control-plane`): Postgres keeps its local volume on the node it first
  ran on, and the other machines may be off. It runs orbs too. In a wake of three orbs from the
  store the snapshot gateway used about 1 core; on a busy server, raise its CPU request in
  `orbs.nix` from 250m.
- **apps:** the apps platform and the apps; apps also run on the server. It takes orbs too,
  as a burst machine does: a `PreferNoSchedule` taint makes the scheduler pick it after the
  server, though not strictly. The platform's namespaces carry `PodNodeSelector` and `PodTolerationRestriction`
  annotations, which the API server adds to every pod in them: a selector for the machine's
  `amp-orbs/role=apps` label (`amp-orbs/runs-apps=true` in `apps`, which the server has too) and a
  toleration for its taint. An agent cannot move an app off these machines: a pod's own
  conflicting selector is refused.
- **burst:** orbs, when the server is full: a `PreferNoSchedule` taint makes the scheduler pick
  it after the server, though not strictly. The apps machine has the same kind of taint, so
  neither goes first: the scheduler's other scores decide, mostly free CPU and memory and
  whether the worker image is already on the node, so a large burst machine usually wins.
  With `preferOrbs`, for a fast machine, the scheduler favours it for orbs while it is up and
  has room: it gets the `amp-orbs/prefer-orbs=true` label, which the orb workers' preferred node
  affinity (`provider.nix`) favours, and no taint, since the scheduler weighs an untolerated
  `PreferNoSchedule` taint above a preferred affinity. It is a preference, not an order: once a
  few workers of one orb type are there, the scheduler's spreading across nodes can cancel it,
  and a node that already holds the worker image or has much more room can outscore it. K3s
  never removes a label and sets taints only when a node first registers: a machine registered as a plain
  burst machine keeps its taint (`kubectl taint node <name> amp-orbs/burst=true:PreferNoSchedule-`),
  and one that drops `preferOrbs` keeps the label (`kubectl label node <name> amp-orbs/prefer-orbs-`).

  Its shutdown waits, up to an hour, until its orbs are paused and their snapshots are on the
  server: a snapshot that stays only on the burst machine makes waking that orb elsewhere fail,
  which deletes it (see [Snapshot store](#snapshot-store)). The kubelet's own graceful shutdown
  is off on burst machines, since it stops atelet, which uploads, minutes after the orbs pause.
  Instead `amp-orbs-shutdown-drain` ([`shutdown-drain/`](../shutdown-drain), in Go) holds a logind
  delay lock; when a shutdown or reboot starts, before any unit stops, it:

  - cordons the node with the node's own credentials, marked with the annotation
    `amp-orbs/drained-by=shutdown` (a node someone had cordoned already stays unmarked; one
    cordoned by hand during the drain is uncordoned with it);
  - evicts its task pods, so their Jobs run them elsewhere without counting a failure;
  - waits for the orb workers to go: the provider counts a cordoned node as draining, pauses its
    orbs and deletes their workers. Workers still there after 10 minutes are deleted, and each
    pauses its orb as it exits; after 20, also while the cluster does not answer, it goes on
    without them;
  - waits until atelet's `atelet_snapshot_undurable_age_max_seconds`, the age of its oldest
    snapshot not yet uploaded, reads 0 three times in a row, then releases the lock. If the
    metric cannot be read for 3 minutes, it logs an error and lets the shutdown go on.

  It shows its progress on text console 12, which it switches to, as a screen with a step list,
  a progress bar of paused orbs and each worker's state (Bubble Tea, limited to the 16 colours and
  the characters the console's Terminus font has), and in `journalctl -u amp-orbs-shutdown-drain`. With no orb worker on the machine and nothing left to
  upload, it lets the shutdown go on after about 15 s. When the shutdown is cancelled
  (`shutdown -c`) during the drain, it uncordons the node, switches back to the console that was
  shown and keeps the lock, so a shutdown right after still drains; after a boot it uncordons the
  node if the annotation is there. An upload cut off anyway, by the hour running out or a power cut, resumes when the
  machine boots again; boot it before waking such an orb. The hour is logind's
  `InhibitDelayMaxSec`, which applies to every delay lock on the machine.

  An uploaded snapshot still ties its orb to the machine: atelet keeps the local copy for 24 h
  (see [Snapshot timing](#snapshot-timing)), so a wake on the same machine is fast and keeps the
  orb's memory. A wake elsewhere first asks that machine's atelet to give the copy up, and while
  the machine is off this hangs until the spawn times out (10 minutes), for every orb paused
  there. So `amp-orbs-forget-burst` on the server deletes the Node of a burst machine that our
  drain shut down (annotation `amp-orbs/drained-by=shutdown`) once it has been NotReady for
  5 minutes. Substrate then counts the node as gone and wakes its orbs from the snapshot store,
  in about 20 s, with their files but not their memory: a memory snapshot restores only on a
  CPU like the one it was taken on. A machine that comes back within the 5 minutes keeps its
  Node. Its next boot registers the Node again with its labels and taints (K3s sets both on
  registration), and atelet deletes the old local copies. A machine that lost power without a
  drain is not deleted: its snapshots may not be uploaded, so boot it again before waking its
  orbs.

  A suspend would cut the orbs off without a pause, and they would be lost, so
  `amp-orbs-no-sleep` refuses it with a logind block lock, also a desktop's idle suspend: shut a
  burst machine down instead.

  It also runs tasks, short compute-heavy Jobs such
  as test sweeps (see [Tasks](#tasks)), and never apps: it has no `amp-orbs/runs-apps` label.
- **tasks:** a K3s agent for compute tasks only. It has `amp-orbs/role=tasks` and
  `amp-orbs/runs-tasks=true`, but neither `amp-orbs/runs-apps` nor `ate.dev/sandboxClass`, so apps,
  orb workers and atelet do not select it. Kubernetes system pods and other workloads without
  restrictive selectors may still run here: this role adds no taint. It has neither the orb
  checkpoint workaround nor the burst machine's shutdown drain and sleep inhibitor. Tasks follow
  the normal Kubernetes node-failure and Job retry behavior when this machine goes offline.

K3s adds a machine's labels again each time it starts, but its taints only when the node first
registers. To change a machine's role later, remove the old label and change its taints with
`kubectl label` and `kubectl taint` as well, or delete the node and restart K3s on it. An apps
machine registered before it took orbs keeps its old `NoSchedule` taint; swap it with
`kubectl taint node <name> amp-orbs/apps=true:NoSchedule- amp-orbs/apps=true:PreferNoSchedule`.
Before changing an existing orb-capable machine to `tasks`, drain its orbs and preserve their
snapshots, then remove its old workload labels (including `ate.dev/sandboxClass` and, if present,
`amp-orbs/runs-apps` and `amp-orbs/prefer-orbs`) and taints. Changing `role` alone does not remove them.

The module sets `nodeIP` on every node to its LAN IPv4 address. Otherwise K3s also records
the node's IPv6 address, and when the router hands out a new IPv6 prefix, K3s exits on its next
start ("NodeIPs changed for the node") before systemd restarts it.

On a server with 8 cores, 16 threads and 24 GB, memory runs out first: after the reservation and
the control plane, 4 `small` orbs fit, or 1 `small` and about 7 `tiny`, the warm `small` worker
counted as one `small` orb; while idle, it holds 2 CPU and about 4.1 GiB (measured: 23868316Ki allocatable, 2412Mi requested before
any orb). Those orbs can use at most 8 or 9 threads between them, so the shared services keep
the rest even when every orb is busy.

### Running out of memory

gVisor has no OOM killer, and Amp does nothing about memory in self-hosted orbs: it showed no
warning and stopped nothing with an orb at 88% of its memory. Without help, one process that grows
too far takes the whole orb with it: the worker kills the sandbox, and the provider deletes the
orb with its snapshots, so uncommitted and unpushed work in it is lost.

So [`provider.nix`](../provider.nix) starts every new orb with a short shell wrapper
instead of Amp's `orbd` directly. The wrapper installs Debian's
[earlyoom](https://github.com/rfjakob/earlyoom) in the background, retrying until apt works,
runs it as `earlyoom -m 10 -r 3600 --avoid '^(orbd|amp|dockerd|containerd)$'` and restarts it if
it exits, then hands PID 1 to `orbd`. earlyoom stops the largest process while 10% of the orb's
memory is still free. Every `oom_score` is 0 under gVisor, so it picks by size alone, and
`--avoid` keeps Amp's own processes and Docker's daemons out of that choice. It logs to
`/var/log/earlyoom.log` in the orb. A woken orb keeps earlyoom running from its memory snapshot.

On the [Performance](#performance) machine, earlyoom was running 5 s after a new `small` orb
booted. It stopped a process growing 128 MiB/s when 350 MiB was free, and the orb's other
processes, Amp's agent included, kept running; in an earlier run the sandbox stayed 249 MiB under
its limit. It did the same after the orb was paused and woken. An orb is unprotected for those
first seconds, and because earlyoom picks only by size, a large build or test run can still be the
one it stops. Orbs created before the patch keep their old setup until they are recreated.

What kills an orb is its worker on the host, not anything in the orb. The worker runs the
sandbox in a cgroup whose `memory.high` is the orb's size, and every 250 ms Substrate's memory
guard ([`memwatch.go`](https://github.com/agent-substrate/substrate/blob/main/internal/ateworker/cgroup/memwatch.go))
kills the sandbox when its memory besides page cache (anon, shmem, kernel, sock) is more than
16 MiB over that size, or when it stays within 1/16 of it while stalled on memory for a quarter
of the last 2 s. gVisor keeps the orb's memory in shmem, which the kernel can only move to swap,
and gVisor's own memory (hundreds of MiB) counts too while the orb cannot see it: an orb that
shows 1.8 GiB available can already be at its limit on the host, so earlyoom never acts. The
kubelet's `LimitedSwap` (`nixos.nix`) lets worker containers swap, in proportion to their memory
request, on machines with swap (only containers whose limit is above their request, hence the
patch's extra 128 MiB of limit): about 2.9 GiB for a `small` orb on a machine with 23 GiB of
memory and 16 GiB of swap. Swap also takes pages a pause briefly pushes over the worker
container's own limit.

### Snapshot store

Paused orbs live in the `versitygw` pod on the server, one plain file per object under
`/var/lib/amp-orbs/snapshots` (metadata in extended attributes), next to the 24-hour local
copies under `/var/lib/ate`. Nothing else holds them: if the server's disk is lost, so is every
paused orb, so back that directory up (restic or rsync to a NAS works, while nothing pauses) if
that matters. Use disk encryption such as LUKS: a snapshot holds the orb's memory, tokens
included. Turn on **Idle Orb Cleanup** for the provider in Amp, or the store only grows: about
half of orbs are done within an hour, so the store holds roughly the orbs created over the
cleanup period, each 0.1 to 1.5 GB.

**Outages of the store can delete orbs.** When a wake has no local copy (see
[Snapshot timing](#snapshot-timing)), atelet downloads the snapshot from the gateway. If that
download fails, Substrate marks the orb crashed, and the provider deletes it together with every
snapshot it has in the store; Amp then gives the thread a new, empty orb. With the plugin's default
of 3 attempts, a 60 s gateway outage during two such wakes deleted both orbs. The overlay therefore
gives atelet's objectstore plugin 20 attempts (`AWS_MAX_ATTEMPTS`), and the same outage then only
delayed the wake by about 95 s. Wakes from a local copy do not read the store. A pause during an
outage takes about 1.5 minutes longer and leaves the snapshot it replaces in the store until the
orb is deleted.

Uploads from atelet to the gateway are plain HTTP inside the cluster: from a burst machine they
cross your LAN unencrypted, unless K3s runs with `--flannel-backend=wireguard-native`.

### Snapshot timing

Each pause writes the snapshot to the node's disk first, then atelet uploads it to the gateway.
The overlay changes these atelet defaults for a homelab store:

- **Upload time limit:** atelet cancels and retries an upload after `--snapshot-upload-timeout`
  plus the data it holds in the upload buffer at `--snapshot-upload-est-throughput-mib`, and
  doubles the limit after each failure. The defaults (2m, 100 MiB/s) cut off two 2 GB snapshots
  uploading together to a slow store; the overlay sets 3m and 5 MiB/s, so a 416 MiB memory image gets
  about 4.4 minutes.
- **One upload at a time:** `--snapshot-upload-workers=1`. Uploads share the objectstore
  plugin's 512 MiB buffer, and an upload waiting there for room counts that wait against its
  limit. With three busy `tiny` orbs, two uploads failed three times each that way and finished
  57 minutes after their pause. With one worker, the next upload waits in atelet's queue instead.
  The gateway also requests 250m CPU: at 50m on a busy node it took up to 7 minutes to assemble
  one memory image. With both changes, three orbs paused together on a busy node uploaded one
  after another in 19, 22 and 52 s, each on its first try.
- **Local copy:** atelet keeps the latest snapshot on the node for `--snapshot-detach-delay`
  (default 30m, here 24h). Until then a wake restores from that copy without touching the store,
  and the orb is pinned to that node; if the node is full, the orb moves to another node and
  restores from the store. Local copies are uncompressed, about 1 to 3 GB per paused `small`
  orb, and atelet does not delete them early when the disk fills, so lower the delay on nodes
  with little free disk.

## Memory snapshots

Amp's provider asks for file-only snapshots: a resumed orb keeps its files, but its processes
start again. Substrate's gVisor worker can also save process memory (`runsc checkpoint`), and
[`provider.nix`](../provider.nix) turns that on. It also makes a pause return as soon
as the snapshot is on the node's disk, while the upload to the gateway continues in the
background, so a pause takes a few seconds instead of waiting for the upload.

The provider has no setting for either, so the build replaces two exact strings in its `main.js`,
plus three for the worker's memory (limit and request) and CPU and one for earlyoom. The build fails unless each string
occurs exactly once (`the provider has 0 occurrences of …`), so a chart that moves them cannot
silently run without them. To run without the patches, remove the `provider-main` volume and mount
from the `amp-orb-provider` patch in `orbs.nix` and deploy: new orbs take file-only snapshots and
run without earlyoom.
The chart's default is file-only, so memory snapshots are less tested.

To use file-only snapshots and keep the other patches, delete the `SNAPSHOT_FIDELITY_MEMORY` entry
from the list in `provider.nix` and deploy. The provider writes the setting into the
template each orb is created from, and a wake does not read the template again, so an orb keeps
the kind of snapshot it was created with for life: switching affects only orbs created afterwards.

On the [Performance](#performance) machine, `tiny` orbs woken one at a time, in seconds from the
thread being unarchived to the agent's first command in the orb (median of 3 wakes from the
node's copy and 2 from the NAS), and the size of each snapshot in the store:

| Orb | Memory: node's copy / NAS | File-only: node's copy / NAS | Store, memory / file-only |
| --- | --- | --- | --- |
| A repository after `npm ci`, with a running server | 12.6 / 14.8 s | 33.4 / 38.5 s | 169 / 116 MB |
| 768 MiB of random data in memory and 200 MB of random files | 14.9 / 30.8 s | 34.2 / 35.8 s | 1271 / 285 MB |

A memory wake restored the processes, so the server answered and the agent's connection carried on.
A file-only wake booted the orb again with only its files, and Amp then set up its connection anew,
which took about 20 s more before the agent could run a command. File-only pauses took about 1.3 s
instead of 2 to 4.5 s, and their uploads 6 to 12 s instead of 9 to 59 s.

Things to know:

- **Docker inside an orb:** containers that were running keep running across a pause, but the
  `docker0` bridge is gone after a restore. New containers on the default bridge network fail with
  "Device does not exist"; `--network host` works. Restarting dockerd brings the bridge back but
  stops the running containers.
- **Runtime changes:** a memory snapshot only restores on a worker with the same gVisor build and
  compatible CPU features. When none matches, such as after a chart upgrade that changes the
  gVisor worker, Substrate's code restores the orb's files without its memory, but an orb whose
  snapshot is still on its node first tries to move to a matching node. This has not been tested
  here: after such an upgrade, resume a test orb before relying on it.
- **Leftover cgroups:** each file-only pause leaves a few empty cgroups for the orb on its
  worker's node. They hold no processes and are removed slowly.

### Paused orbs that hang

A pause saves the orb's memory and every file it has written: gVisor keeps those files in the
rootfs overlay, so an orb with many GB of build output writes that much on every pause, with
either kind of snapshot. Substrate's gVisor worker (agent-substrate/substrate `c4c6e1b`) first
moves the sandbox into a cgroup `<uid>-_ckpt` whose `memory.high` is the worker's memory limit
minus what the pod already uses, mostly the sandbox's page cache. After a resume that can be below
the sandbox's own memory, and with no swap every allocation stalls at `memory.high`. Measured on
`tiny` orbs after a long build session, the second pause of each:

- the checkpoint stops writing, two sandbox threads sit in `__mem_cgroup_handle_over_high`, and
  `runsc debug` stops answering;
- at 600 s the provider gives up (`DEADLINE_EXCEEDED`); the sandbox then finishes the save with
  nobody waiting and exits, and the orb stays `SUSPENDING`;
- on the next resume the provider retries the pause, `runsc checkpoint` exits with 128 because
  there is no sandbox, and the reaper deletes the orb with all its snapshots: the thread gets an
  empty orb.

A first pause gets enough headroom and is only slow: 153 s and 351 s for 15 and 21 GB, slower still
while another orb on the node pauses. `tiny` orbs, with the least headroom, are the most exposed.

`nixos.nix` works around it: `amp-orbs-ckpt-memory` sets `memory.high` to `max` on every `*_ckpt`
cgroup within a second (`journalctl -u amp-orbs-ckpt-memory` lists each one). In the test, a stuck
pause wrote again within 5 s and finished. The pod's `memory.max` still bounds it. Remove the
service once Substrate stops capping the checkpoint below the sandbox's memory.

## Monitoring

Set `services.amp-orbs.monitoring.enable = true` on the **server** and deploy its NixOS
configuration normally. Disabled by default. This is part of the **provider distribution**, not
an apps-platform app: the pinned community `prometheus` and `grafana` charts
([`monitoring.nix`](../monitoring.nix)) install through K3s's Helm controller in a dedicated
`monitoring` namespace, with no operator and no CRDs. Grafana, Prometheus and kube-state-metrics
run on the provider server; node-exporter runs on every node, including tainted burst machines, without
opening a host port. It adds no permissions to agents or apps. There is no Alertmanager or
log/event collector. The only apps-platform dependency is the existing Traefik/tailnet entry point.

Open `https://grafana.<appsDomain>` over the tailnet. Traefik serves it with the existing wildcard
certificate; Prometheus has no Ingress. Log in as `admin` with the password from
`/var/lib/amp-orbs/grafana-admin-password` on the server (root-only), generated once by
`amp-orbs-secrets.service` and copied to `monitoring/grafana-admin`. Do not put it in Nix or chat.
Viewing needs no login: anonymous visitors are **Viewers** of the dashboards. Log in as `admin`
only to change anything. Self-signup is disabled. Because Grafana is served through Traefik,
orbs and apps can also open it anonymously and run read-only PromQL queries through its data
source: they can see pod, node and worker names and their resource use (no Secrets).
Grafana stores its database on a 1 GiB local PVC; changing the bootstrap password file does not reset the password of an existing Grafana database.

The home dashboard, **Cluster & Orb Capacity**, is provisioned from
[`monitoring-dashboard.nix`](../monitoring-dashboard.nix), not fetched from Grafana.com:

- Actual host CPU/memory load, and separate per-node requested/allocatable CPU and memory
  histories. Reservations use the scheduler's **effective pod requests**, including native
  sidecars and init containers, rather than summing only regular containers.
- CPU and memory headroom **on each eligible node**, never pooled into a misleading cluster-wide
  number of free orb slots. NotReady, cordoned and non-gVisor nodes are excluded. This is a
  resource bound, not a guarantee that affinity, taints, storage or pod-count limits allow a pod.
- Running workers (including warm workers), Pending workers, unschedulable workers, their pool,
  age since creation and effective CPU request, plus worker reservations by node and pool.
  **Workers are not active orbs**, and this is not the provider's internal request queue.
  Worker panels are cluster-wide; the Node filter applies to host and node capacity panels.
- Node pressure/NotReady, failed pods, restart history, and scrape health. Empty problem tables
  are expected when nothing is wrong; always check scrape health before trusting zero counts.
- Resource-starvation panels: CPU quota throttling for the top 10 pods (weighted across
  containers), per-node kernel OOM kills over the last hour, and containers whose last
  termination was `OOMKilled` (including init containers/native sidecars). The latter is a
  retained reason, not an event count or evidence of a kill within the selected time range.
- Per-node CPU, memory and I/O pressure-stall information (PSI), expressed as a percentage of
  wall time. `some` means at least one task was waiting; `full` means all non-idle tasks were
  stalled (memory and I/O only). These use node-exporter's default pressure collector and
  require the host kernel to expose `/proc/pressure`. Missing series remain **No data**,
  not zero pressure, even if the exporter scrape itself succeeds.
- Disk space used per local filesystem, and each disk's SMART data: overall health verdict,
  SSD wear (rated endurance used), spare blocks left, temperature, and media errors (NVMe) or
  reallocated, pending and uncorrectable sectors (SATA).

Every panel's ⓘ icon explains what it measures and how to read it.

SMART data comes from the host, not a pod: on every machine with the module,
`amp-orbs-smart-metrics.timer` runs `smartctl` as root 2 minutes after boot and then every 15
minutes ([`smart-metrics.nix`](../smart-metrics.nix)), skipping sleeping disks rather than
waking them. It writes `/var/lib/amp-orbs-metrics/smart.prom`, which node-exporter reads through
its read-only host mount, so no pod gets raw disk access and no port opens. Set
`services.amp-orbs.smartMetrics.enable = false` on a machine to turn it off. A machine that has not
yet been upgraded to this module version shows no SMART data. If `smartctl` stops working, the last
written values stay until it works again.

CPU throttling is the fraction of quota periods throttled, not CPU utilization or a percentage
of time lost; pods without CPU quotas may have no CFS metrics. Pod throttling and OOM-reason
panels are cluster-wide; the Node filter applies to PSI and kernel OOM-kill panels. The chart's
kubelet/cAdvisor scrape keeps only the CFS period counters, kube-state-metrics supplies
termination reasons, and node-exporter supplies PSI and kernel OOM counts. These are host and
container symptoms, not a complete view inside gVisor orbs: an earlyoom kill inside an orb, for
example, need not terminate its Kubernetes container. No automatic alerts are configured.

Prometheus does not have scheduler event messages. For the actual reason a worker is blocked,
a cluster admin runs `kubectl -n <namespace> describe pod <pod>` and reads Events: insufficient
CPU/memory, affinity, taints, image pulls, etc. Pending does not by itself mean insufficient
resources. The provider's internal orb-request queue is not instrumented by this template.

K3s normally binds the scheduler to loopback. With monitoring enabled, it binds to the server's
`nodeIP` on **10259**, authenticated with Prometheus's ServiceAccount token. The module does not
open that port in the LAN firewall: trusted pod interfaces reach it. Because the K3s scheduler
certificate names loopback, this scrape skips server certificate verification; do not expose
the port to untrusted networks. Its `/metrics/resources` endpoint supplies effective requests.
Headroom disappears when that scrape fails, rather than treating missing reservations as free
capacity. kube-state-metrics watches only the configured workload resources, never Secrets.
Scrape jobs and recording rules are plain Prometheus configuration in `monitoring.nix`. The
prometheus chart's own ClusterRole is off (`rbac.create = false`) because it reads every
ConfigMap; `monitoring.nix` instead lets Prometheus list nodes, read kubelet and scheduler
metrics, and list pods only in `monitoring`, where it discovers node-exporter. Every Role and
ClusterRole is read-only. No lasting ServiceAccount token Secret is created: kubelet and
scheduler scrapes use Prometheus's rotated projected token. The `grafana-host` admission policy rejects
Ingresses for `grafana.<appsDomain>` in every namespace except `monitoring`, so an app cannot take
Grafana's login page. Grafana mounts its
dashboard and datasource configuration directly, with no discovery sidecars, Kubernetes API
permissions or mounted ServiceAccount token. Ingress NetworkPolicies allow
monitoring pods to scrape each other and Traefik to reach Grafana, not ordinary apps to query
Prometheus directly.

Budget about **350m CPU and 704 MiB of memory requests** on the server, plus 20m CPU/32 MiB per
node for node-exporter (the Prometheus config reloader requests nothing). This reservation reduces room for orbs on
the server. Prometheus has a 2 GiB memory limit; actual use grows with cluster size. It keeps up
to **7 days or 8 GB** of samples on a **10 GiB local-path PVC**. These metrics and Grafana's
database are **not backed up** by the SQLite/Litestream gateway. The dashboard itself is
reproducible from this repo. Turning the option off stops managing the manifest; it is not an
uninstall or a data-deletion procedure. Removing the Helm releases and deciding what to do with
its PVCs is a separate admin action.

To check an installation as cluster admin, inspect `kubectl -n kube-system get helmchart
amp-prometheus amp-grafana`, `kubectl -n monitoring get pods,pvc,ingress`, and the dashboard's **Telemetry
health** panel. All scrape jobs should report 1 on healthy online nodes; burst nodes intentionally
powered off may report failures. The recording-rule and opt-in tests need no KVM:
`nix build -L ./tests#checks.x86_64-linux.monitoring`. The existing cluster VM tests still need KVM.

## Apps platform

The same cluster hosts long-running apps next to the orbs, like self-hosted Amp Boxes. An agent
builds an app's image in the cluster, deploys it, and you open it at
`https://<app>.apps.example.com` from any device on your tailnet. It lives in
[`platform/`](../platform). The module always installs it with the orbs
(see the README); the orbs neither use nor need it.

- **Traefik** ([`traefik.yaml`](../platform/traefik.yaml)) is the single entry point. Each app is a
  Deployment, a Service and an Ingress with its own hostname, served with one wildcard
  certificate; HTTP redirects to HTTPS.
- **Tailscale** ([`tailscale.yaml`](../platform/tailscale.yaml)): the
  [Kubernetes operator](https://tailscale.com/kb/1236/kubernetes-operator) exposes only Traefik's
  Service, so the cluster is one tailnet device, `k3s-apps`, however many apps it hosts. Traefik
  gets no node ports, so nothing listens on your LAN.
- **TLS** ([`cert-manager.yaml`](../platform/cert-manager.yaml), [`certs/`](../platform/certs)): a
  Let's Encrypt wildcard certificate over DNS-01, so nothing has to be reachable from the
  internet.
- **DNS** ([`coredns-custom.yaml`](../platform/coredns-custom.yaml)): inside the cluster, the apps'
  names resolve to Traefik's ClusterIP, so orbs and apps reach `https://crm.apps.example.com` too.
- **Isolation** ([`apps.yaml`](../platform/apps.yaml)): apps run in the namespace `apps`, with a
  quota, default container sizes and Pod Security `restricted` (non-root, no added capabilities,
  no host access). They accept connections only from Traefik and each other, and reach only each
  other, the cluster's DNS and the internet: not the LAN, the NAS, the nodes or other namespaces.
  Admission refuses LoadBalancer and NodePort Services, `externalIPs` and Tailscale annotations
  there, so every app goes through Traefik. Pods labelled `kube-api: allow` also reach the K3s
  API, so an app can show the cluster's state with a ServiceAccount an agent creates for it.
  Admission policies check what agents create, change and delete by its shape: a Role that only
  gets, lists and watches, without Secrets, exec or other subresources than `pods/log`
  (`app-roles`), bound to ServiceAccounts in `apps` other than `default` (`app-rolebindings`),
  and no ServiceAccount token Secrets (`app-token-secrets`). The platform's own Roles and
  RoleBindings, such as `agent` and the users' bindings to it, do not have that shape, so agents
  cannot change or delete them. The policies cover `amp:` users only. An app's token lives as
  long as its pod, which can outlive its user's RoleBinding: when you remove a user, also delete
  the ServiceAccounts and RoleBindings of their apps (`kubectl -n apps get rolebindings -o wide`).
- **Agent access** ([`amp-auth.yaml`](../platform/amp-auth.yaml)): orbs sign in to the K3s API with
  Amp's workload identity, a 10-minute token `amp orb id-token` mints for each command, so no
  credential is stored anywhere. The API sees the thread's creator as `amp:<Amp user ID>`, and a
  RoleBinding per user gives the Role `agent` in `apps`, and one in `tasks` (see [Tasks](#tasks)):
  nothing in `amp-orbs` or `ate-system`. A ClusterRoleBinding to `amp-agent-nodes` adds a
  read-only view of the nodes and their usage, so agents see how much room is left.
- **Images** ([`registry.yaml`](../platform/registry.yaml)): an in-cluster registry. Docker inside
  a gVisor orb cannot build, so agents build each app's image with Nix in their orb
  (`dockerTools`, from the app's `flake.nix`) and push it with `skopeo` over plain HTTP. Apps need
  a `flake.nix`; a Dockerfile alone cannot be built. The registry has no login: orbs reach it,
  and apps and tasks do not. Any orb could replace a tag, so the skill deploys the digest it
  pushed.
- **Agents' instructions**: the skill
  [`deploying-k3s-apps`](../skills/deploying-k3s-apps/SKILL.md) covers setup in an orb, build, push,
  deploy and its checks, Secrets the user types in themselves, roll back with `kubectl rollout
  undo`, and removal. It deploys only when the user asks.

Together the platform requests about 0.1 CPU and 320 MiB, plus the Tailscale proxy. Charts are
pinned (Traefik 42.4.0, cert-manager v1.21.3, Tailscale operator 1.104.7)
and installed by K3s's own Helm controller, so no Helm is needed for them.

### What orbs can reach

Checked from an orb on the [Performance](#performance) machine. An orb's connections leave
through the egress gateway, which resolves names with the cluster's DNS:

- **The K3s API** at `https://kubernetes.default.svc.cluster.local`: reachable, with K3s's own
  certificate. Orbs get no ServiceAccount token, and an anonymous request gets 401, so only a
  token the API accepts gets in.
- **Services**: TLS to any port by hostname (`metrics-server.kube-system.svc` answered 403), and
  cleartext HTTP on ports 80, 8080, 8000 and 3000 only, which is why the registry listens on
  8080.
- **SSH** (temporary workaround, to be removed once the projects that still clone over SSH use
  HTTPS, which orbs already reach GitHub with): the gateway refuses SSH, so every orb sends SSH
  for `github.com` through Traefik instead: `/etc/ssh/ssh_config.d/github.conf` wraps it in TLS to `github-ssh.<apps' domain>`,
  and Traefik relays it to github.com:22 and nowhere else
  ([`traefik.yaml`](../platform/traefik.yaml)). GitHub's host keys are preinstalled in the global
  and the user's `known_hosts`, because `ssh-keyscan` cannot use the proxy. SSH to any other host
  still fails.
- **Apps**: through Traefik only. NetworkPolicies see the egress gateway's pod in `ate-system` as
  the source, not the orb, and the policy in `apps` admits only Traefik and other apps.
- The chart's `ate-system-observability` policy admits every pod to metrics ports, so orbs can
  read `ate-system` metrics over HTTP on 8080 (`ate-controller` answered). This overlay does not
  change that.

### Apps and orbs

Apps run on the apps machine and the server, wherever the scheduler finds room; orbs run on the
apps machine when the server is full (see [Machine roles](#machine-roles)). The `apps` namespace selects nodes
labelled `amp-orbs/runs-apps=true`, which the module sets on both. The rest of the platform
(Traefik, the registry, cert-manager, the Tailscale operator) stays on the apps
machine. On a machine that runs orbs, an app's memory request comes out of what orbs can reserve. Unlike
orbs, apps mostly idle, so they are overprovisioned on CPU: an app container that sets nothing
requests 50m and has no CPU limit, so it uses whatever CPU its machine has free, and its
memory limit equals its 128 MiB request. The quota in `apps.yaml` caps all apps together at
3 CPU and 6 GiB of requests and 8 GiB of limits; raise it to what the apps machine holds.

### Tasks

Short, compute-heavy work, such as a test or simulation sweep, runs as Jobs in the namespace
`tasks` ([`tasks.yaml`](../platform/tasks.yaml)), on burst and task-only machines, never the
server or apps machine. The namespace selects nodes labelled `amp-orbs/runs-tasks=true`,
which the module sets on both task-capable roles, and an agent cannot move a task elsewhere: a
conflicting selector is refused, and any other is added to it. Apps stay off the burst and
task-only machines the same way, since those lack `amp-orbs/runs-apps=true`. While all
task-capable machines are off, tasks wait Pending.

The rest matches `apps`, without the serving: Pod Security `restricted`; a quota (78 CPU, 96 GiB
of requests); containers that set nothing get 1 CPU and 1 GiB, with no CPU limit; tasks reach
each other, Traefik, the cluster's DNS and the internet. The Role `agent` there covers Pods, Jobs,
ConfigMaps and Secrets, and no Services, Ingresses or volumes. Images come from the same registry;
every node pulls from it.

The CPU quota matches the current task-capable nodes' combined allocatable CPU (31 + 47), not
capacity reserved for tasks. Size Job parallelism below it to leave room for orbs and host activity.

Tasks share burst machines with orbs; task-only machines never take orbs. Under CPU contention, pods
share CPU in proportion to their requests. Tasks run at the lowest priority: the mutating admission
policy `amp-tasks-priority` gives every pod in `tasks` the PriorityClass `amp-tasks` (-1000),
whatever it asks for, and every other pod has priority 0 (orb workers among them) or higher (atelet
and K3s's system pods). So an orb worker that fits on no machine evicts enough tasks on a burst
machine to fit there (the scheduler's preemption), after their termination grace period, and a
pending worker schedules before pending tasks. A worker that fits elsewhere, such as on the server,
goes there and evicts nothing, even when it would rather be on a `preferOrbs` machine. Orb workers
are not raised above 0 instead, since they would then evict apps and the shared services too. The
policy's API is stable from Kubernetes 1.36, which the server needs.

Tasks are evicted by an orb that needs room, as above, and by a burst machine's shutdown, which
evicts its task pods first (see [Machine roles](#machine-roles)). Either way the skill's Jobs
count it as a disruption, not a failure, and run the pods again on a task-capable machine, from
the start, once there is room. On shutdown the pods get their termination grace period while the
orbs pause. The shutdown eviction is not tested yet on a burst machine.

The registry prunes itself every Sunday at 03:00 UTC. The CronJob `registry-prune` records every
image the `apps` and `tasks` namespaces still name (pods, Deployments with their rollback
history, Jobs and the like), then restarts the registry. Before it serves again, its init
container keeps the 5 most recently pushed tags of each repository plus every image still
named, and runs the registry's garbage collection, so no push can race it. The registry is
down for that minute or so. To prune now: `kubectl -n registry create job --from=cronjob/registry-prune
prune-now`; `kubectl -n registry logs deploy/registry -c prune` shows what it removed.

### Backups

Apps keep their data in SQLite on a PersistentVolumeClaim, which lives on one machine's disk, and
[Litestream](https://litestream.io) streams every change off it (the skill has the pattern). With
`backups.nas` set, the server runs a second Versity S3 gateway for that,
[`backups.nix`](../backups.nix), in the namespace `backups`, separate from the snapshot gateway, so
paused orbs never depend on the NAS:

- **Storage**: the gateway's POSIX backend is a [gocryptfs](https://nuetzlich.net/gocryptfs/)
  mount on the NFS export's `litestream` directory, so the NAS only holds encrypted file names and
  contents. gocryptfs's master key is stored on the NAS, encrypted with
  `/var/lib/amp-orbs/litestream.key`, which the server generates once: without a copy of that file
  off the server, losing the server loses the backups too. NFS has no extended attributes, so
  Versity keeps object metadata in sidecar files on the same mount. FUSE needs a privileged
  container, the only one here.
- **Access**: apps reach the gateway at `http://versitygw.backups.svc:7070` (a NetworkPolicy on
  each side allows only that), with the credentials in the Secret `apps/litestream`. Every app
  shares them, so an app can read or delete another app's backups; agents can read the Secret.
  The bucket is `litestream`, one path per app.
- **NAS outages**: the mount is hard, so requests wait while the NAS is away. Litestream keeps
  the database working locally and catches up afterwards; apps are not affected.

### kubectl over Tailscale

Set `apiServerProxyConfig.mode` to `"true"` in `platform/tailscale.yaml` (in your fork or branch of this repo), deploy, and grant
yourself access in the tailnet policy. This maps tailnet admins to cluster admins:

```json
"grants": [{
  "src": ["autogroup:admin"],
  "dst": ["tag:k8s-operator"],
  "ip": ["tcp:443"],
  "app": {"tailscale.com/cap/kubernetes": [{"impersonate": {"groups": ["system:masters"]}}]}
}]
```

Then `tailscale configure kubeconfig k3s-operator` on your machine. For narrower access,
impersonate a group of your own and bind it with a RoleBinding, such as `edit` in `apps`. The
admission policies for agents' Roles and RoleBindings do not apply to such a group. Not tested
yet.

## Troubleshoot

If an orb does not start, read the thread's setup log and the provider's logs:

```sh
kubectl -n amp-orbs logs deploy/amp-orb-provider -c provider
kubectl -n amp-orbs logs deploy/amp-orb-provider -c spawner
```

If the wildcard certificate stays pending and `kubectl -n traefik describe order` shows
`429 rateLimited`, Let's Encrypt has already issued 5 certificates this week for the same names,
which happens after several reinstalls on one domain. Wait until the retry time it gives, or
issue the wildcard alone, a different set of names with its own limit:

```sh
kubectl -n traefik patch certificate wildcard --type=merge -p '{"spec":{"dnsNames":["*.<domain>"]}}'
```

K3s restores both names when it next applies the manifests (on a restart or a deploy that changes
them), so do either only after the retry time.

To replace the provider token, write the new one to `/var/lib/amp-orbs/orb-provider-token`, then:

```sh
systemctl restart amp-orbs-secrets
kubectl -n amp-orbs rollout restart deployment/amp-orb-provider
```

If the manifests do not seem applied, `kubectl -n kube-system get addon` lists each one K3s
applied, and `kubectl -n kube-system describe addon amp-orbs` and `journalctl -u k3s` show why one
failed. The bootstrap Job's log is `kubectl -n amp-orbs logs job/substrate-bootstrap-<hash>`.

## Upgrade

This overlay is checked against chart 0.20261216.1730, which `orbs.nix` pins by version and hash.
To upgrade, update the flake input (`nix flake update amp-k3s`) and deploy. To try a new chart,
run `./update-chart.sh` (or `./update-chart.sh <version>`): it moves `orbs.nix` to the newest
chart, refills the chart's and the provider `main.js`'s hashes, and renders the manifest, which
fails if a patch no longer applies. Then check that the provider's patches still mean what they
did, and test on a cluster before committing.

K3s deletes the resources a new version leaves out of a manifest, as Helm did, but not those of a
manifest file that is removed. So removing a namespace from `orbs.nix` deletes it and everything
in it, including the snapshot gateway and Postgres.

Before moving to a new chart version, read `changelog.md` in Amp's
[install bundle](https://ampcode.com/docs/orbs/self-hosted/bundle.zip) for releases that need a
manual step. The build fails if the chart renames or removes any workload, container, volume or
argument the overlay patches, or if any string the provider's patches replace no longer occurs
exactly once; see [Memory snapshots](#memory-snapshots).

## Uninstall

Delete the provider in Amp first. That revokes its token, and threads on it stop working. Then
remove `services.amp-orbs` from the machines' configuration and deploy, which stops K3s. To
clean up a cluster you keep running for other things, delete what K3s leaves behind:

```sh
kubectl delete ns amp-orbs ate-system otel-system podcertificate-controller-system --ignore-not-found
kubectl delete crd actortemplates.ate.dev csidriverconfigs.ate.dev sandboxconfigs.ate.dev workerpools.ate.dev --ignore-not-found
kubectl delete clusterrole,clusterrolebinding amp-orb-provider-nodes ate-api-server ate-controller \
  atelet atenet-router podcert-ate-dev-signer substrate-bootstrap --ignore-not-found
kubectl delete validatingadmissionpolicy,validatingadmissionpolicybinding sandboxconfig-assets --ignore-not-found
kubectl delete role,rolebinding atenet-dns -n kube-system --ignore-not-found
```

Deleting `ate-system` also deletes the gateway. Removing K3s entirely leaves `/var/lib/rancher`,
`/var/lib/ate` and `/var/lib/amp-orbs`.
