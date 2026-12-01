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
- **Not known:** why the receiving process carries the stacked label
  `…//&unconfined`, so the profile's `peer=cri-containerd.apparmor.d` rule does
  not match it. No upstream bug for this exact denial was found (2026-12-01).
  Closest: Incus on Ubuntu 25.04+ sees the same `//&unconfined` peer suffix
  ([forum](https://discuss.linuxcontainers.org/t/apparmor-blocks-sending-signals-on-ubuntu-25-04-host/23962),
  [lxc/incus#3251](https://github.com/lxc/incus/issues/3251)).
- The link between the denials and the hang is strong but circumstantial. The
  one DR cluster (`std-dive-logger-db-dr`) stayed healthy despite denials, so
  the fix below also serves as the test.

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

New apps get it from the template. The existing clusters live in the app repos,
so each repo needs the same block in its `deploy/database.yaml`. Until then,
patch the live objects once (run from a machine with cluster access):

```bash
PATCH='{"spec":{"podSecurityContext":{"runAsNonRoot":true,"runAsUser":26,"runAsGroup":26,"fsGroup":26,"seccompProfile":{"type":"RuntimeDefault"},"appArmorProfile":{"type":"Unconfined"}}}}'
for c in hansenberg-alumni-map-dev/hansenberg-db hansenberg-alumni-map-prod/hansenberg-db \
         start-hack/start-hack-db std-dive-logger-dev/std-dive-logger-db \
         std-dive-logger-dev/std-dive-logger-db-dr type-safety-history/type-safety-history-db; do
  kubectl -n "${c%/*}" patch cluster.postgresql.cnpg.io "${c#*/}" --type merge -p "$PATCH"
done
```

The operator may not roll a stuck pod by itself. Delete it so it is recreated
with the new context, one cluster at a time:

```bash
kubectl -n <namespace> delete pod <cluster>-1
```

A later `kubectl apply` of the app's manifests should keep the patch (apply
only removes fields it set itself), but a rebuild from the app repos will not
have it, so add the block there too.

## Verify

```bash
kubectl get cluster.postgresql.cnpg.io -A                      # "Cluster in healthy state"
kubectl -n <ns> get pod <cluster>-1 -o jsonpath='{.spec.securityContext}{"\n"}'   # still runAsUser 26, appArmorProfile Unconfined
sudo journalctl -k --since "-10min" | grep 'apparmor="DENIED"' | grep -c 'comm="postgres"'   # on the node: 0
```

If the denials stop but a pod stays stuck, the AppArmor theory is wrong for
that pod and the cause is something else.

## Removing the workaround

When Ubuntu/containerd fix the label matching, drop the block from the template
and the app repos. Test on one dev cluster first: remove `podSecurityContext`,
delete the pod, and check it becomes `1/1` with no `signal=urg` denials for
`comm="postgres"` after 10 minutes.
