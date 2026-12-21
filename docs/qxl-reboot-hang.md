# Reboot hang: QXL virtual GPU (kernel 7.0)

On 2026-12-01 `sudo reboot` on `kube-cp-01` never completed. The node stayed
off the network for about three hours, and the Strato web console showed a
login prompt that ignored all keys. A hard stop and "Start Server OS" in the
Strato portal brought it back.

## What the logs show

- The VM is KVM with a Red Hat **QXL** virtual GPU (`lspci`, `fb0 = qxldrmfb`).
- Boot of 2026-12-01 00:39 (kernel 7.0.0-44): `[TTM] Buffer eviction failed`
  every ~15 s from 01:58 on (2,870 lines by 14:12). Earlier boots had none:
  four on kernel 6.8 over six weeks, and 53 minutes on 7.0 right after the
  upgrade.
- Reboot requested 11:24. At 11:28 `INFO: task systemd:1 blocked for more than
  122 seconds`, repeated for hours. The trace is systemd writing to the console
  (`fbcon_switch` → `drm_fb_helper_pan_display` → `drm_modeset_lock`) with the
  worker `drm_fb_helper_damage_work` also stuck. PID 1 is blocked, so shutdown
  never finishes, while the kernel keeps running and services stop one by one.
- No OOM, disk or memory pressure explains it (MemAvailable ~6 GB, flat).

## Likely cause

A known QXL problem: the SPICE host only drains the QXL command ring while a
display client is attached, so release fences never signal, VRAM buffers cannot
be evicted, and the console path blocks PID 1 on shutdown. An LKML patch
([drm/qxl: avoid hangs on an unresponsive SPICE host](https://lkml.iu.edu/2607.3/00892.html),
2026-07-24) describes exactly this chain; it shows no review or merge. The
Ubuntu bug is [LP #2065153](https://bugs.launchpad.net/bugs/2065153)
(Confirmed, High, open since 2024). Not verified here: why this boot started
failing 79 minutes in, and whether kernel 7.0 is the trigger or 6.8 was just
lucky.

## Why it matters

`unattended-upgrades` plus kured reboot the node on their own (window 04:00-05:00
UTC). A hung reboot then leaves the node dead until someone notices; the
in-cluster monitoring cannot alert about it. Better Stack checks from outside and
alerts in Slack instead (README, [Uptime alert](../README.md#uptime-alert)).

## Before a planned reboot

```bash
sudo journalctl -k -b | grep -c 'Buffer eviction failed'
```

Needs `sudo`: without it the journal hides kernel messages and the count is a
misleading 0. Non-zero means the GPU is already stalled: expect the reboot to
hang and have the Strato portal ready (stop, then start the server OS). This
also applies to the first reboot after the mitigation below. In the first hour
or so after a boot the count was 0 (errors began 79 minutes in).

## Mitigation: blacklist the qxl driver

`common_blacklist_qxl: true` is set for `kube-cp-01` in `ansible/inventory/hosts.yml`.
`roles/common` then writes `/etc/modprobe.d/blacklist-qxl.conf` (`blacklist qxl`)
and rebuilds the initramfs for all installed kernels. Apply with `provision`
(`limit: k3s_cp`). It takes effect at the next boot; the running driver is not
unloaded.

The only evidence that this works is one comment in the Ubuntu bug ("hopefully"
stops it), so confirm after the next boot and over the following days:

```bash
lsmod | grep -c '^qxl'                                    # 0
sudo journalctl -k -b | grep -c 'Buffer eviction failed'  # 0
```

Also open the Strato console: it should still show the login prompt (legacy VGA
text). If it is blank, the console is only a lost break-glass tool; SSH works.
To undo (setting the variable to `false` does not remove the file):

```bash
sudo rm /etc/modprobe.d/blacklist-qxl.conf && sudo update-initramfs -u -k all
```

## Other options (not applied)

1. **Ask Strato to switch the VM's graphics to standard VGA.** Proxmox users do
   this for the same bug; it cannot be done from inside the guest.
2. **Wait for the kernel fix** (patch above, no release known).
