# Postgres pods and AppArmor on Ubuntu 26.04

Since `kube-cp-01` was upgraded to Ubuntu 26.04 (2026-11-30), CloudNativePG
Postgres pods hang unless they run **without** containerd's default AppArmor
profile. Every CNPG `Cluster` therefore carries a `podSecurityContext` that
exempts it. The node-wide AppArmor setup is left untouched.

## Symptom

- `kubectl get cluster.postgresql.cnpg.io -A` shows `Waiting for the instances
  to become active`; the DB pod stays `0/1 Running`.
- Backends sit in `authentication`; apps depending on the DB crash-loop
  (`migrate-db` init containers, `CrashLoopBackOff`).
- Restarting the pod does not help.
- The node log fills with:

  ```
  apparmor="DENIED" operation="signal" profile="cri-containerd.apparmor.d"
  comm="postgres" requested_mask="send" signal=urg peer="cri-containerd.apparmor.d//&unconfined"
  ```

## What is known

| Boot (journal) | Kernel / AppArmor | `signal=urg` denials |
|---|---|---|
| 4 boots, 2026-10-14 → 11-30 23:32 | 6.8 / 4.0.1 | 0 |
| 2026-11-30 23:32 (upgrade running) | 6.8 / 5.0.2 unpacked 23:37 | 19, first at 23:42 |
| 2026-11-30 23:46 | 7.0 / 5.0.2 | 2,838 |
| 2026-12-01 00:39 (11 h) | 7.0 / 5.0.2 | 70,147 |

- The k3s binary and runc did not change (k3s since 2026-09-02), so this is
  new with the OS upgrade, and it started on the old kernel right after
  AppArmor 5.0.2 was unpacked: AppArmor userspace is implicated, not only
  kernel 7.0.
- Postgres 18 wakes sleeping processes with `SIGURG` and ignores a failed
  `kill()`, so a denied wake-up is lost silently and the backend waits forever.
  Go programs (headscale, grafana) are denied too, because the Go scheduler
  uses `SIGURG`, but they fall back to cooperative scheduling and keep working.
- **Confirmed:** every process in a confined pod carries the stacked label
  `cri-containerd.apparmor.d//&unconfined` (`/proc/<pid>/attr/current`, 111
  Postgres processes in `hansenberg-db-1`), so the profile's
  `peer=cri-containerd.apparmor.d` rule matches no process. **Not known:** why
  the label is stacked. No upstream bug for this exact denial was found (2026-12-01).
  Closest: Incus on Ubuntu 25.04+ sees the same `//&unconfined` peer suffix
  ([forum](https://discuss.linuxcontainers.org/t/apparmor-blocks-sending-signals-on-ubuntu-25-04-host/23962),
  [lxc/incus#3251](https://github.com/lxc/incus/issues/3251)).
- **Shown on 2026-12-01:** after the exemption and a pod restart, the four DBs
  that were only hung (hansenberg dev/prod, start-hack, type-safety-history)
  came up with clean crash recovery, `unconfined` processes and no further
  Postgres denials. `std-dive-logger-db` had separate WAL damage (below).
  `std-dive-logger-db-dr` runs on the Pi (Ubuntu 25.04, kernel 6.14). Its
  processes carry the same stacked label, yet it replicated there for five days
  (2026-09-02 to 09-07) without hanging, so the label alone is harmless and the
  denials come from how AppArmor 5 / kernel 7.0 evaluate it. It is stale for
  another reason: its header comment says it needs a re-clone.

## Other workloads hit by the same cause (2026-12-01)

Every rule of the default profile that names its own label stops matching, not
only the `SIGURG` one:

- **VictoriaMetrics** `vmagent`, `vmalert` and `vmauth` send `SIGHUP` to
  themselves on a config reload and exit with `cannot send SIGHUP to itself:
  permission denied` (`CrashLoopBackOff`).
- **kochbuch Mongo** (`mongo:8.0`, starts as root): the entrypoint's
  `chown --dereference /proc/1/fd/1` needs `ptrace` read on PID 1, which is
  denied the same way (exit 2, `CrashLoopBackOff`).
- Go services such as the headplane healthcheck and headscale are denied
  `SIGURG` but keep working.

Fixes in the YAMLs: the monitoring values set `securityContext.appArmorProfile:
Unconfined` on vmagent, vmalert and the internal vmauth (those pods have no
other security context today), and kochbuch runs Mongo as uid 999, which skips
the root entrypoint and keeps AppArmor on for it.

## The fix

Every CNPG `Cluster` sets (already in `kubernetes/apps/_template/database.yaml`):

```yaml
spec:
  podSecurityContext:
    appArmorProfile: { type: Unconfined }
    runAsNonRoot: true
    runAsUser: 26
    runAsGroup: 26
    fsGroup: 26
    seccompProfile: { type: RuntimeDefault }
```

The last five lines restate the operator's defaults, because a user-supplied
`podSecurityContext` replaces them instead of merging.

**What it gives up:** AppArmor confinement of the Postgres pods only. The
default profile blocks `mount`, writes to `/proc/sys` and most of `/sys`,
`sysrq`/`kcore` and cross-container ptrace. For these pods that is largely
covered by non-root UID 26, all capabilities dropped, no privilege escalation,
seccomp `RuntimeDefault` and a read-only root filesystem. The added risk is
small, not zero.

**Rejected:** `disable_apparmor = true` in containerd. That turns AppArmor off
for every pod on the node.

## Rolling it out

New apps get it from the template. The existing clusters carry it in the `db/`
YAMLs of their app repos (hansenberg-alumni-map, std-dive-logger-backend,
start-hack, type-safety-history); the `db` workflow applies them. On 2026-12-01
the five clusters on the VPS were also patched live with the same block
(`kubectl patch --type merge`) and their pods recreated. `std-dive-logger-db-dr`
runs on the Pi (Ubuntu 25.04 so far) and needs the exemption only once the Pi
is reinstalled with 26.04; its YAML already carries it.

Recreating a hung DB pod needs care (procedure used on 2026-12-01):

1. **Copy the data dir first**: `/var/lib/rancher/k3s/storage/<pvc>_<ns>_<name>`
   on the node (a few hundred MB, `tar --numeric-owner -cpf`). A restart makes
   Postgres run crash recovery for real, which can expose damage the hang hid.
2. Patch the Cluster (if the `db` workflow has not applied it yet).
3. `kubectl -n <ns> delete pod <cluster>-1 --grace-period=1`. A plain delete
   uses the pod's 1800 s grace period, a hung Postgres cannot finish its
   shutdown checkpoint, and shortening the grace period afterwards did not take
   effect (a pod sat in `Terminating` for 15+ minutes). If the old container is
   still running after ~90 s, stop it through containerd:
   `sudo crictl stop --timeout 1 $(sudo crictl ps --pod <sandbox> --state running --name '^postgres$' -q)`.
   Never `--force --grace-period=0`: the new pod could start a second
   postmaster on the same volume.
4. Check the **new** pod (compare the pod uid, the name stays `<cluster>-1`):
   `kubectl logs <pod> -c postgres` should show crash recovery finishing and
   "ready to accept connections".

### If crash recovery PANICs

`std-dive-logger-db` did, with `could not locate a valid checkpoint record at
61/3C000060`: `pg_control` named a checkpoint there, but the WAL held an idle
`RUNNING_XACTS` record and then zeros. Both files were last written before the
restart (00:30 / 00:38), so the restart did not cause it. Repair, with the copy
from step 1 in hand:

1. Fence the instance, which stops Postgres and keeps the pod:
   `kubectl annotate cluster.postgresql.cnpg.io <cluster> 'cnpg.io/fencedInstances=["<cluster>-1"]'`.
2. `kubectl exec -it <cluster>-1 -c postgres -- sh`, then in
   `/usr/lib/postgresql/18/bin`: `pg_waldump -p $PGDATA/pg_wal -s <lsn>` to see
   what the WAL holds, and `pg_resetwal -n -D $PGDATA` for a dry run.
3. Reset only if the WAL after the last checkpoint carries no transactions
   (its `nextXid` equals the one in `pg_controldata`): `pg_resetwal -f -D $PGDATA`.
4. Unfence (`kubectl annotate ... cnpg.io/fencedInstances-`), wait for Ready,
   then take a logical dump (`pg_dump -Fc`) as an independent backup.

A later `kubectl apply` of the app's manifests keeps a live patch (apply only
removes fields it set itself), but a rebuild needs the block in the YAMLs.

## Verify

```bash
kubectl get cluster.postgresql.cnpg.io -A                      # "Cluster in healthy state"
kubectl -n <ns> get pod <cluster>-1 -o jsonpath='{.spec.securityContext}{"\n"}'   # still runAsUser 26, appArmorProfile Unconfined
sudo journalctl -k --since "-10min" | grep 'apparmor="DENIED"' | grep -c 'comm="postgres"'   # on the node: 0
```

If the denials stop but a pod stays stuck, the AppArmor theory is wrong for
that pod and the cause is something else.

## Fast shutdown: `smartShutdownTimeout: 0`

All cluster YAMLs also set `smartShutdownTimeout: 0`. Per the CRD, CNPG first
asks Postgres for a *smart* shutdown and waits up to `smartShutdownTimeout`
(default 180 s) for sessions to end before it requests the fast one (`stopDelay`
default 1800 s in total). The kubelet's graceful node shutdown gives regular pods
only 30 s (`k3s_shutdown_grace_period` 45 s, `roles/common`), so on a reboot the
window runs out while Postgres still waits for sessions, and the pod is likely
killed before the fast shutdown: crash recovery on every start. With `0` the
instance goes straight to the fast shutdown (checkpoint, then exit).

The live clusters still have the default 180 (checked 2026-12-01); the `db`
workflow applies the YAMLs. Verify at the next reboot: each Postgres log should
say `database system was shut down at ...`, not `was not properly shut down;
automatic recovery in progress`. Whether unclean shutdowns contributed to the
std-dive-logger WAL damage is not established.

## Removing the workaround

When Ubuntu/containerd fix the label matching, drop the block from the template
and the app repos. Test on one dev cluster first: remove `podSecurityContext`,
delete the pod, and check it becomes `1/1` with no `signal=urg` denials for
`comm="postgres"` after 10 minutes.
