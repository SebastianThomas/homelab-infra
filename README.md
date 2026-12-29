# homelab-infra

Infrastructure-as-code for a small self-hosted **K3s** cluster.

- **Ansible** (`ansible/`) prepares the Debian hosts and installs a
  version-pinned K3s. Nothing else.
- **Kubernetes manifests** (`kubernetes/`) run on the cluster: Gateway API
  routing / TLS, CloudNativePG, a self-hosted **Headscale** (Tailscale control
  server) + web UI, and your apps.
- **GitHub Actions** (`.github/workflows/`) drive both — `provision` (Ansible)
  and `deploy` (`kubectl apply`). Secrets live in a GitHub **Environment**.

```
Fresh Debian ──ssh──▶ Ansible ──▶ host config ──▶ K3s server ──▶ working cluster
                                                                      │
                                                     kubectl / Kustomize
                                                                      ▼
                                        cert-manager · CloudNativePG · Headscale · apps
```

## Nodes

Hostname pattern `kube-<role>-<number>`.

| Node | Machine | Role |
|---|---|---|
| `kube-cp-01` | Strato VPS — `homelab.sthomas.ch` → `h2977839.stratoserver.net` (`81.169.131.24`) | K3s **server**, SQLite datastore, runs everything |
| `kube-worker-01` | Raspberry Pi 4 (8 GB) at home, Ubuntu Server arm64, behind NAT | K3s **agent**, opt-in workloads only (tainted) |

`kube-cp-01` is the whole cluster on its own. A worker joins the pod network
over a dedicated point-to-point **WireGuard** link (`wg0`) — not the tailnet,
which stays admin-only — see [Adding a worker node](#adding-a-worker-node).

Node labels/taints (set by Ansible via `--node-label` / `--node-taint`):
`homelab.sthomas.ch/location=strato` on the VPS; `location=home` +
`homelab.sthomas.ch/edge=true:NoSchedule` on the Pi.

Namespaces are **not pinned to a node** — pods schedule wherever there is room,
so adding a node lets it pick up work with no per-repo edits. The Pi is kept out
by its taint, which nothing tolerates by default, and anything with a
`local-path` PVC is fixed to one node anyway by the PV's `nodeAffinity`.

### Running a workload on the Pi

Annotate the app's namespace. **Both** annotations are needed: the selector
picks the node, the toleration gets past the `NoSchedule` taint. With only the
selector, pods stay `Pending` forever.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: my-app
  annotations:
    scheduler.alpha.kubernetes.io/node-selector: "homelab.sthomas.ch/location=home"
    scheduler.alpha.kubernetes.io/defaultTolerations: >-
      [{"key":"homelab.sthomas.ch/edge","operator":"Equal",
        "value":"true","effect":"NoSchedule"}]
```

The Pi is **arm64**, so every image in that namespace needs an `arm64` variant
(build with `docker buildx --platform linux/amd64,linux/arm64`). A
manifest-list image works on both nodes unchanged.

Ingress is unaffected: Traefik stays on the VPS and reaches Pi pods over the
flannel-on-WireGuard pod mesh, so an `HTTPRoute` for a Pi workload looks like
any other.

---

## Requirements on the machine running Ansible

Only needed for **local** runs (CI has its own). `ansible` (≥ 2.15; the full
package, which bundles `community.general`), an OpenSSH client with a key on the
hosts, `openssl`, and — to talk to the cluster afterwards — `kubectl`.

```bash
pipx install --include-deps ansible      # or: brew install ansible
```

`kubectl` includes Kustomize; no separate install.

## Assumptions about the hosts

- Debian 12/13 or Ubuntu Server 24.04 (the Pi: Ubuntu Server arm64), freshly
  installed, reachable over SSH, with a `sudo`-capable user.
- The VPS has a mostly-static public IPv4 and its Strato hostname resolves to it.
- `python3` present (default on Debian).

The `common` role keeps hosts minimal: hostname, apt upgrade, a short package
list, timezone, swap off, `/etc/hosts` for the cluster, the `wireguard` module.

---

## Bootstrapping

### 1. GitHub Environment

Create an Environment named **`production`** (Settings → Environments) with:

**Secrets** (everything is a secret — no Environment variables needed)

| Name | Value / how |
|---|---|
| `SSH_PRIVATE_KEY` | private key with passwordless-`sudo` SSH access to the nodes |
| `SSH_KNOWN_HOSTS` | `ssh-keyscan kube-cp-01.ts.homelab.sthomas.ch homelab.sthomas.ch` output (optional) |
| `ANSIBLE_SSH_USER` | your SSH user, e.g. `sebas` |
| `SSH_HOST` | `kube-cp-01.ts.homelab.sthomas.ch` (tailnet) — `homelab.sthomas.ch` before the tailnet exists |
| `KUBE_API` | `https://kube-cp-01.ts.homelab.sthomas.ch:6443` (tailnet) |
| `HEADSCALE_URL` | `https://headscale.homelab.sthomas.ch` |
| `K3S_TOKEN` | `openssl rand -hex 32` — the cluster join secret |
| `WG_PRIVATE_KEYS` | JSON `{"kube-cp-01":"<wg genkey>","kube-worker-01":"<wg genkey>"}` — one WireGuard private key per pod-mesh node. Put each matching `wg pubkey` in `inventory/hosts.yml` (`wg_public_key`). Running a single node with no worker? Set `k3s_flannel_iface: ""` in `group_vars/all/main.yml` and skip this. |
| `HEADPLANE_COOKIE_SECRET` | `openssl rand -hex 16` (exactly 32 chars; set after first deploy) |
| `HEADPLANE_API_KEY` | `headscale apikeys create --expiration 8760h` output (set after first deploy) |
| `TS_AUTHKEY` | Headscale pre-auth key for CI runners, issued for the **`github`** user — `--reusable --ephemeral --expiration 8760h` (not `100y` — a headscale upgrade can reject those). Same value in every app repo. |
| `GRAFANA_ADMIN_PASSWORD` | Grafana admin password (optional — `bootstrap.sh` generates a random one otherwise) |
| `GRAFANA_ADMIN_USER` | Grafana admin username (optional, defaults to `admin`) |
| `TS_AUTHKEY_GRAFANA` | Headscale pre-auth key for the Grafana tailnet node, issued for the **`services`** user — `--reusable --expiration 8760h` (**not** `--ephemeral`). Without it Grafana has no way in at all. |
| `BETTERSTACK_API_TOKEN` | Better Stack team-based **Incidents** API token. `betterstack` applies `betterstack/monitors.json` with it; `deploy` reads the heartbeat URLs with it. See [Uptime alert](#uptime-alert). |
| `EXIT_NODE_HOME_DNS` | DynDNS name of the home connection, for the [exit node check](#exit-node-check). A secret only because this repo is public. |
| `ACME_DNS_JSON` | acme-dns accounts for the DNS-01 wildcard cert — one combined JSON `{ "<zone>": {username,password,fulldomain,subdomain,allowfrom}, … }`. `deploy` writes it to Secret `cert-manager/acme-dns`. See [DNS](#2-dns). |

> GitHub masks secret values in workflow logs, so `SSH_HOST` / `KUBE_API` etc.
> show up as `***` in run output — expected.

### 2. DNS

In your `sthomas.ch` zone, point the `homelab` subtree at the VPS (plain
A/CNAME — **no Cloudflare proxy**, it breaks the Tailscale control protocol):

| Name | Type | Value | Covers |
|---|---|---|---|
| `homelab.sthomas.ch` | CNAME (or A) | `h2977839.stratoserver.net` (or `81.169.131.24`) | the K3s API on `:6443` |
| `*.homelab.sthomas.ch` | CNAME | `homelab.sthomas.ch` | Headscale + every public app — one wildcard, no per-app records |

No wildcard support at your DNS host? Add a CNAME per name instead
(`headscale.homelab.sthomas.ch`, then one per app, all → `homelab.sthomas.ch`).

`ts.homelab.sthomas.ch` (the MagicDNS base domain) needs **no** record — it is
answered inside the tailnet only. Tailnet-only services live there: **Grafana is
`grafana.ts.homelab.sthomas.ch`**, and that name is not a DNS record at all —
it is a *Tailscale node*. The `grafana-tailnet` pod joins the tailnet as the
node `grafana`, so MagicDNS answers with the pod's own `100.64.0.0/10` address
and the only route to it is a WireGuard session. Traefik has no route for
Grafana, and no port on the VPS leads there. Its `_acme-challenge` name *is*
delegated, though — see below.

**TLS delegation.** Traefik serves one cert-manager DNS-01 *wildcard* cert. If
your DNS host has no ACME API (wint.global, Strato, …), CNAME-delegate the
challenge names to [acme-dns](https://github.com/joohoi/acme-dns):

1. Register once per zone: `curl -sX POST https://auth.acme-dns.io/register`
   (save each JSON). One account per `_acme-challenge.<zone>` name — the
   apex + `*` of the same zone share one; more than 2 challenges on one account
   collide (acme-dns keeps the last 2 TXT).
2. At your DNS host: `_acme-challenge.sthomas.ch`,
   `_acme-challenge.homelab.sthomas.ch`,
   `_acme-challenge.ts.homelab.sthomas.ch`, … → the returned
   `<uuid>.auth.acme-dns.io`. The `ts.` one is for `*.ts.homelab.sthomas.ch`,
   the cert the tailnet-only services serve themselves (Grafana today) — the
   *challenge* record is public even though the names it certifies are not, and
   so is the issued cert: Let's Encrypt publishes every name to the CT logs, so
   treat a MagicDNS name as unlisted, never as secret.
3. Combine the JSONs keyed by zone and store as the **`ACME_DNS_JSON`**
   Environment secret (the `deploy` workflow writes it to `cert-manager/acme-dns`):
   ```bash
   jq -n '{ "sthomas.ch": input, "homelab.sthomas.ch": input }' ~/acmedns-sthomas.json ~/acmedns-homelab.json | pbcopy
   ```
   **Adding a zone later, without rebuilding the whole thing** (dropping a zone
   here breaks issuance for every name that used it) — read the live secret,
   merge, put it back:
   ```bash
   kubectl -n cert-manager get secret acme-dns -o jsonpath='{.data.acmedns\.json}' | base64 -d \
     | jq --slurpfile new ~/acmedns-<zone>.json '. + {"<zone>": $new[0]}' > ~/acmedns-all.json
   ```
   Two zones may share one account (same object under both keys) — but only
   while their combined challenge count stays ≤ 2.
   Do this **before** deploying a `Certificate` that needs the new zone
   (`gateway-certs.yaml` for public names, `monitoring/tailnet-certificate.yaml`
   for the tailnet ones): cert-manager re-orders a cert whenever its name list
   changes, and an undelegated zone makes that order fail (the last good cert
   keeps serving, but stops renewing).

See [`docs/gateway-api.md`](docs/gateway-api.md#tls) and
`kubernetes/infrastructure/cert-manager/`.

### 3. Inventory & version

Edit `ansible/inventory/hosts.yml` (`ansible_host`, `ansible_user`) and
`ansible/group_vars/all/main.yml` (`k3s_version` — pin to a current release from
<https://github.com/k3s-io/k3s/releases>).

Starting single-node with no worker yet? Set `k3s_flannel_iface: ""` in
`group_vars/all/main.yml` — then `WG_PRIVATE_KEYS` and the `wg_*` inventory
fields aren't needed until you [add a worker](#adding-a-worker-node). Otherwise
generate `kube-cp-01`'s WireGuard keypair now (see that section) so `wg0` comes
up on the first provision.

### 4. Provision the host

Run the **`provision`** workflow (Actions tab → Run workflow). It writes the
vault from the Environment secrets, then `ansible-playbook site.yml`: base OS,
the `wg0` pod-mesh link, ufw, the K3s server, and it leaves a kubeconfig on the
node.

Local equivalent:

```bash
cd ansible
cp group_vars/all/vault.yml.example group_vars/all/vault.yml   # fill in, then:
ansible-vault encrypt group_vars/all/vault.yml
ansible-playbook site.yml --ask-vault-pass
export KUBECONFIG=$PWD/../kubeconfig/kube-cp-01.yaml
```

### 5. Deploy the cluster

Run the **`deploy`** workflow (or `kubernetes/bootstrap.sh` locally). It applies,
in order: Traefik config → cert-manager + issuers → CloudNativePG + catalog →
Headscale/Headplane → monitoring (VictoriaMetrics/Logs + Grafana) → the shared
`app-deployer` identity. Apps deploy themselves from their own repos.

### 5b. HTTP routing

Inside the cluster, routing is **Gateway API** — `HTTPRoute` objects attach to a
shared `traefik-gateway` served by the K3s-bundled Traefik (Gateway API CRDs
ship with K3s). See [`docs/gateway-api.md`](docs/gateway-api.md).

At the edge: **Traefik is the public edge**. `service.spec.type: LoadBalancer`
→ K3s ServiceLB (klipper) binds the host's `:80`/`:443` straight to Traefik;
`additionalArguments` sends HTTP → HTTPS (the chart's own `ports.web.redirectTo`
key is silently dropped by this chart/K3s version - verified on the live pod,
see the comment in `helmchartconfig.yaml`). TLS terminates on one cert-manager
DNS-01 **wildcard** cert (`gateway-tls`, `*.sthomas.ch` + `*.homelab.sthomas.ch`),
so a new hostname needs nothing at the edge.

### 6. Finish Headscale

Headplane needs an API key that only exists once headscale runs — do the
[bootstrap dance](kubernetes/infrastructure/headscale/README.md#first-time-bootstrap-the-api-key-dance):
generate the key, set `HEADPLANE_API_KEY` + `HEADPLANE_COOKIE_SECRET`, re-run
`deploy`. Then:

```bash
curl -sf https://headscale.homelab.sthomas.ch/health   # -> 200
```

and open `…/admin`.

### 7. Grafana

`deploy` brings up VictoriaMetrics + VictoriaLogs + Grafana (~40 dashboards, VM
and VL datasources pre-wired) at **`https://grafana.ts.homelab.sthomas.ch` —
tailnet only, enforced**: the `grafana-tailnet` pod is a Tailscale node and
terminates TLS itself, Grafana has no HTTPRoute, and nothing on the public IP
answers for it. Needs `TS_AUTHKEY_GRAFANA` (above) on the first run. Off the
tailnet, `kubectl -n monitoring port-forward
svc/victoria-metrics-k8s-stack-grafana 3000:80`. Log in as `admin`:

```bash
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo
```

(or set `GRAFANA_ADMIN_PASSWORD` in the `production` Environment before the run).

---

## Using the cluster

**On the node** — `provision` drops a working `~/.kube/config` for your SSH user,
so `kubectl` just works over SSH:

```bash
ssh sebas@homelab.sthomas.ch kubectl get nodes
```

**From your laptop** — a local Ansible run writes `kubeconfig/kube-cp-01.yaml`
(git-ignored, API address already rewritten to `homelab.sthomas.ch`):

```bash
export KUBECONFIG=$PWD/kubeconfig/kube-cp-01.yaml && kubectl get nodes
```

Or pull it over SSH (rewriting the loopback address):

```bash
ssh sebas@homelab.sthomas.ch sudo cat /etc/rancher/k3s/k3s.yaml | sed 's#127.0.0.1#homelab.sthomas.ch#' > ~/.kube/homelab.yaml
```

`kubeconfig/` and `*.kubeconfig` are git-ignored — never commit one.

## Adding an application

**The app lives entirely in its own repo** — namespace, Deployment, Service,
HTTPRoute, optional DB — and deploys itself on tag. homelab-infra carries no
per-app config; it just provides the shared `app-deployer` identity (one
`KUBE_TOKEN` for every app), the Gateway, cert-manager and the CNPG operator.

Copy [`kubernetes/apps/_template`](kubernetes/apps/README.md) into your app repo
as `deploy/`, add a `release.yml` that calls
[`SebastianThomas/homelab-actions`](https://github.com/SebastianThomas/homelab-actions)
(`headscale-connect` + `kube-deploy`), set the repo's `production` secrets, push a
tag. Live example: [`SebastianThomas/genie-web`](https://github.com/SebastianThomas/genie-web).
Full walkthrough: [`kubernetes/apps/README.md`](kubernetes/apps/README.md).

## Where things live

| | |
|---|---|
| `kubernetes/infrastructure/` | cluster-wide services (Gateway/Traefik, TLS, DB operator, Headscale, monitoring, app-deployer) |
| `kubernetes/apps/_template/` | copy-paste source for an app repo's `deploy/` |
| the app's own repo | **everything** for that app |
| `betterstack/` | Better Stack monitors, status page entries and heartbeat, applied by the `betterstack` workflow |

Ansible never deploys anything under `kubernetes/`.

---

## Private API access over Tailscale

`kube-cp-01` runs a standalone `tailscaled` on the Headscale tailnet
(`100.64.0.14`, the `infra` user), so `kubectl` — yours and CI's — reaches the
API by its MagicDNS name and public `:6443` is firewalled off:

- API cert carries `kube-cp-01.ts.homelab.sthomas.ch` + `100.64.0.14` (Ansible,
  from `k3s_cp_tailscale_ip`) **and** the pod-mesh IP `10.10.0.1` (the worker's
  `server:`).
- `KUBE_API` / `SSH_HOST` secrets point at the MagicDNS name; CI runners join
  the tailnet per-run with a `--reusable --ephemeral` Headscale key (`TS_AUTHKEY`,
  the `github` user).
- The `firewall` role deletes the public `:6443` rule and trusts `tailscale0`
  and `wg0` wholesale. `:22`/`:80`/`:443` and `51820/udp` (WireGuard) stay
  public. Emergency access if the tailnet breaks:
  `ssh <user>@homelab.sthomas.ch` → `sudo kubectl …`, or `sudo ufw allow 6443/tcp`.

The tailnet is **admin-plane only**. The cluster itself — the worker's join and
all pod traffic — rides the `wg0` WireGuard link, which has no control server, so
a Headscale outage never stops the cluster forming or `kube-cp-01` from booting.

## Adding a worker node

A worker joins the cluster over the `wg0` WireGuard link (flannel + the API
`server:` both ride it). It also joins the tailnet (as the **`infra`** user),
but only so Ansible can reach it (`ansible_host` is its MagicDNS name) and to
advertise itself as an exit node — nothing cluster-critical depends on the
tailnet. `kube-worker-01` (the Pi) is already in the inventory — for another
node, copy that block.

**Generate the node's WireGuard keypair** (anywhere `wg` is installed — one per
pod-mesh node, including `kube-cp-01` itself):

```bash
priv=$(wg genkey); printf 'private: %s\npublic:  %s\n' "$priv" "$(printf %s "$priv" | wg pubkey)"
```

Private key → `WG_PRIVATE_KEYS` (CI) / `vault_wg_private_keys` (local vault),
keyed by the inventory hostname. Public key → the node's `wg_public_key` in
`inventory/hosts.yml`. Pick its `wg_ip` from `wg_pod_mesh_subnet` (`.3`, `.4`, …;
`.1` is the hub, `.2` is the Pi).

**On the node** (console / LAN — Ansible can't reach it yet):

```bash
# 1. hostname = inventory name, BEFORE tailscale registers it
sudo hostnamectl set-hostname kube-worker-01

# 2. the ops user Ansible logs in as (name = your ANSIBLE_SSH_USER secret)
sudo adduser --disabled-password --gecos "" <user>
sudo usermod -aG sudo <user>
echo '<user> ALL=(ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/<user>
sudo install -d -m700 -o <user> -g <user> /home/<user>/.ssh
# BOTH keys. With only the CI key you cannot reach the node yourself when CI is
# down - and CI is the first thing that breaks when the cluster does.
printf '%s\n' '<public key matching the SSH_PRIVATE_KEY secret>' '<your own key>' \
  | sudo tee /home/<user>/.ssh/authorized_keys
sudo chown <user>:<user> /home/<user>/.ssh/authorized_keys && sudo chmod 600 "$_"

# 3. join the tailnet for admin reachability + exit-node. Headscale pre-auth key
#    for the `infra` user (get its ID from `headscale users list`):
#    `headscale preauthkeys create --user <infra-id> --reusable --expiration 8760h`
#    --accept-dns=false keeps the node's own resolver.
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up --login-server=https://headscale.homelab.sthomas.ch \
  --authkey=<key> --hostname=kube-worker-01 \
  --accept-dns=false --advertise-exit-node
```

Ansible's `wireguard` role writes `/etc/wireguard/wg0.conf` and starts
`wg-quick@wg0` — you do **not** configure WireGuard by hand on the node.

**On kube-cp-01** — approve the node's advertised routes (`--advertise-exit-node`
= `0.0.0.0/0,::/0`):

```bash
sudo k3s kubectl -n headscale exec deploy/headscale -- headscale nodes list
sudo k3s kubectl -n headscale exec deploy/headscale -- \
  headscale nodes approve-routes -i <id> -r 0.0.0.0/0,::/0
# also expire the pre-auth key now it has registered (it's reusable):
sudo k3s kubectl -n headscale exec deploy/headscale -- headscale preauthkeys expire -i <key-id>
```

**Then, as code:**

1. Fill in the node's inventory block: `wg_ip`, `wg_public_key`, and
   `node_ip:` (= `wg_ip`). Add its private key to the vault / `WG_PRIVATE_KEYS`.
   If the CP was bootstrapped single-node, also set `k3s_flannel_iface: "wg0"`
   and give `kube-cp-01` its own `wg_ip` / `wg_public_key` + key. Commit.
2. Run **`provision` `limit: k3s_cp`** first — brings up the hub end of `wg0`,
   opens `51820/udp`, adds `10.10.0.1` to the API cert, and (if `flannel-iface`
   changed) restarts k3s (~1 min; running pods and Traefik keep serving).
   `flannel-iface` is CNI-only: the CP's InternalIP and public `:80`/`:443` are
   untouched. Take a `/var/lib/rancher/k3s` backup first (see [Backups](#backups)).
3. Run **`provision` `limit: kube-worker-01`** — Pi prereqs (memory cgroup and
   `fsck.repair=yes` on `/boot/firmware/cmdline.txt` + a reboot, `vxlan` module), `wg0` (spoke end,
   dials the hub with a keepalive), the agent (joins over
   `https://10.10.0.1:6443` with `node-name` pinned to the inventory name),
   IP forwarding for the exit node, and a `~/.kube/config` for the login user
   pointing at the CP over the tailnet. It also wipes stale agent state /
   deletes an old node object if the Pi first registered under its image
   hostname.
4. Verify: `sudo wg show` on both nodes (a recent handshake + non-zero
   transfer), `kubectl get nodes -o wide` (`kube-worker-01` `Ready`), then a
   tolerating test pod:

   ```bash
   kubectl run pi-test --image=busybox --restart=Never --rm -it \
     --overrides='{"spec":{"nodeSelector":{"homelab.sthomas.ch/location":"home"},
     "tolerations":[{"key":"homelab.sthomas.ch/edge","operator":"Exists"}]}}' \
     -- sh -c 'nslookup kubernetes.default.svc.cluster.local && wget -qO- -T5 -S https://kubernetes.default/healthz --no-check-certificate 2>&1 | head -1'
   ```

   (DNS resolves + a `401` from the API both mean cross-node pod networking works.)

**Scheduling onto it:** nothing lands on the Pi unless it opts in. A namespace
does that with the annotations in
[`kubernetes/apps/_template/namespace.yaml`](kubernetes/apps/_template/namespace.yaml)
(`location=home` selector + the `edge` toleration).

### Reinstalling a node (same name)

For a worker that was reflashed. K3s and Headscale remember the old install and
reject the new one, so clear that first (while the old node is still up):

1. Remove what is pinned to it. A namespace with the `location=home` selector
   waits `Pending` until the node is back; the std-dive-logger DR standby has to
   go (its PVC goes with it): `kubectl -n std-dive-logger-dev delete
   cluster.postgresql.cnpg.io std-dive-logger-db-dr`. The nightly dumps are on this SD card
   too: copy the ones you want to keep first (`db/README.md` in each app's repo).
2. On kube-cp-01:

   ```bash
   kubectl delete node kube-worker-01
   kubectl -n kube-system delete secret kube-worker-01.node-password.k3s   # a reinstalled agent has a new password
   kubectl -n headscale exec deploy/headscale -- headscale nodes delete -i <id>   # id from `headscale nodes list`
   ```

   Without the last one the new node registers as `kube-worker-01-xxxx`. Register
   it under the **`infra`** user (the old Pi sat under `sebas`).
3. Before flashing, update the Pi's bootloader (`sudo rpi-eeprom-update -a`;
   Ubuntu requires a minimum EEPROM for the Pi 4 and 5). Flash a **second** SD
   card with Raspberry Pi Imager (Ubuntu Server LTS, 64-bit) so the old card
   stays as rollback, and put
   [`docs/pi-user-data.example.yaml`](docs/pi-user-data.example.yaml) on its boot
   partition as `user-data` (hostname, ops user, both SSH keys).
4. Wait for `cloud-init status --wait` (first boot runs apt for a few minutes),
   then continue with the tailnet step above, approve the exit routes, and run
   **`provision` `limit: kube-worker-01`**. WireGuard needs nothing new: the key
   comes from `WG_PRIVATE_KEYS` and the VPS keeps the same peer.
5. Re-create what you removed in step 1 through its workflow (`db` for the DR),
   and `ssh-keygen -R` the node's name on your laptop.
6. Rollback: put the old card back; its agent re-registers by itself once the
   node-password secret is gone.

### If the pod mesh (wg0) is down when kube-cp-01 boots

k3s is ordered `After=wg-quick@wg0` and `flannel-iface: wg0`. `wg0` is a static
kernel interface — `wg-quick` configures it in a second with nothing to reach
first — so k3s starts normally even with the tailnet or the Pi offline. The
worst case is the CP↔Pi mesh being down: `kube-cp-01` still runs the whole
cluster on its own; the Pi's pods go `NotReady` until the link is back.

```bash
sudo systemctl restart wg-quick@wg0     # re-read /etc/wireguard/wg0.conf
sudo wg show                            # handshake age, transfer counters
```

The Pi dials the VPS by IP (`node_ip_public` in the inventory). If that IP ever changes,
update it and run `provision` with `limit: kube-worker-01`; Ansible still gets there,
because the tailnet goes by name.

(The old flannel-over-tailscale deadlock — k3s waiting on `tailscale0`, which
needed Headscale, which needed k3s — is gone; that is why this link exists.)

---

## Updating the pinned K3s version

Bump `k3s_version` in `ansible/group_vars/all/main.yml` (one minor at a time),
run `provision`. `site.yml` does servers before agents. Renovate opens the PR
for you (label `k3s-upgrade`).

## Rebooting a node

`sudo reboot` (or `systemctl reboot`) is safe — no `kubectl drain` needed. The
kubelet is configured for **graceful node shutdown**
(`shutdownGracePeriod` / `shutdownGracePeriodCriticalPods` in a `kubelet.config`
file, `k3s_shutdown_*` in `group_vars`): it holds a systemd inhibitor lock and
terminates the node's pods in order — regular pods, then critical ones like
CoreDNS — before releasing the shutdown. PVCs are left attached; on boot the
controllers recreate the pods and the node clears its own "shutting down" state,
so there is nothing to uncordon.

- Every shutdown is delayed by up to `k3s_shutdown_grace_period` (45 s: 30 s for
  regular pods, then 15 s for critical ones). It never *blocks* — PodDisruption
  Budgets and single-node placement are ignored, and systemd force-proceeds at
  `k3s_shutdown_inhibit_delay` (60 s) regardless.
- `k3s_shutdown_inhibit_delay` (systemd `InhibitDelayMaxSec`, `roles/common`)
  must stay `>=` the grace period or systemd cuts the kubelet off early.
- On `kube-cp-01` this only makes the stop *graceful* (clean CNPG / SQLite
  shutdown instead of a SIGKILL when containerd dies) — it does **not** move
  pods elsewhere, there being no other node. Take a `/var/lib/rancher/k3s`
  backup first anyway (see [Backups](#backups)); expect a full ~2–5 min service
  outage.
- Verify it is active: `systemd-inhibit --list | grep kubelet` (a `shutdown`
  delay lock owned by `kubelet`), or
  `k3s kubectl get --raw "/api/v1/nodes/<node>/proxy/configz" | jq .kubeletconfig.shutdownGracePeriod`.
- Pods that were mid-termination can linger briefly as `Failed` after boot;
  the pod GC controller clears them.
- A reboot can **hang** on kernel 7.0 (QXL virtual GPU stalls PID 1; node dead
  until hard-stopped in the Strato portal). `roles/common` blacklists the driver
  (`common_blacklist_qxl`, effective from the next boot); until the node has
  rebooted with it, check
  `sudo journalctl -k -b | grep -c 'Buffer eviction failed'` first:
  [`docs/qxl-reboot-hang.md`](docs/qxl-reboot-hang.md).
- CNPG clusters set `smartShutdownTimeout: 0` (see the `_template`): with the
  180 s default the 30 s shutdown budget is spent waiting for sessions and
  Postgres is likely killed before its fast shutdown:
  [`docs/postgres-apparmor.md`](docs/postgres-apparmor.md#fast-shutdown-smartshutdowntimeout-0).

## If the Pi loses power

`kube-worker-01` should come back on its own: nothing on it waits for a login, a key or
an uncordon. The plug-pull test itself is **still to be done** (as of 2026-12-21); the
times below come from the Pi's logs of earlier boots.

| When | What happens |
|---|---|
| ~1 min after the cut | Node `NotReady`; `dev.sthomas.ch` and the std-dive-logger DR standby are down. Everything else runs on the VPS. |
| after 5 min | Its pods are evicted. They are pinned to the Pi, so the replacements stay `Pending` until it returns. |
| ~1 min after power is back | Tailnet up, then node `Ready` (35 s and 65 s in the reboot of 2026-09-02). |
| up to ~10 min | If the FRITZ!Box lost power too: DNS and time come from it, and took 3–5 min in the power cuts of October 2025. |

- **SD card:** ext4 replays its journal, and `fsck.repair=yes` on the kernel command line
  (`roles/k3s_worker`) repairs worse damage instead of stopping at an `(initramfs)`
  prompt. A dead card needs a [reinstall](#reinstalling-a-node-same-name).
- **Clock:** the Pi has no RTC and starts at the last saved time (at most about a minute
  before the cut) until NTP answers. `wg0` may need that long too: the VPS rejects
  handshakes older than the last one it saw.
- **Links:** `wg0` dials the VPS by IP, so it does not need DNS. Tailscale does, and
  retries until it works. Neither waits for the other.
- **DR standby:** it has no replication slot, so it only catches up while the primary still
  keeps the WAL it missed (`wal_keep_size`). `archive_timeout` closes a 16 MB segment every
  5 min, however little is written, so 512 MB (live on 2026-12-21) lasts under 3 hours and
  the 10 GB in the app's repo, live once its `db` workflow has run, about 2 days. After that
  its log repeats `requested WAL segment … has already been
  removed` while CNPG still says healthy: re-clone it as described in
  `db/dev/cluster-dr.yaml` of the app's repo.
- **Alerts:** no email expected. The rules that fire (`KubeNodeNotReady`, `TargetDown`,
  …, after 10–15 min) are warnings, so they only show in Grafana. If the Pi stays off for
  two nights, `DatabaseDumpMissing` (critical) does reach you.

Check afterwards, from the laptop:

```bash
kubectl get node kube-worker-01                       # Ready, without SchedulingDisabled
kubectl get pods -A -o wide --field-selector spec.nodeName=kube-worker-01
kubectl -n headscale exec deploy/headscale -- headscale nodes list   # kube-worker-01 online
tailscale set --exit-node=kube-worker-01 && curl -4 https://ifconfig.me; tailscale set --exit-node=   # the home IP
```

and on the Pi (`ssh kube-worker-01.ts.homelab.sthomas.ch`):

```bash
systemctl is-active wg-quick@wg0 k3s-agent tailscaled   # active, three times
sudo wg show wg0 latest-handshakes                      # under ~3 min old (compare with `date +%s`)
timedatectl show -p NTPSynchronized                     # yes
sudo cat /run/initramfs/fsck.log                        # what the check found and repaired
systemctl --failed
```

## If the pods run out of memory

All pods on `kube-cp-01` share one memory cap (`k3s_cp_*_reserved_memory`). When they
sit at that cap and stall for 20 seconds, `pod-stall-guard` kills the container that is
furthest above its memory **request**, and Kubernetes restarts it. So set requests close
to what an app really uses. Databases set requests = limits (CPU and memory, class
`Guaranteed`), so other pods are killed before them. kured is spared the same way, through
its priority class: killed in the middle of a drain, it does not reboot the node. To see
what it killed:

```sh
sudo journalctl -u pod-stall-guard
```

## Automatic updates and reboots

Every node (`hosts: all`) patches itself; nothing is done by hand.

- **Updates:** the `unattended_upgrades` role enables the daily apt cycle with
  the Ubuntu/Debian **security** pocket only (`apt-daily-upgrade.timer`, about
  06:30 local time). It never reboots by itself (`Automatic-Reboot "false"`).
- **Reboots:** `update-notifier-common` writes `/var/run/reboot-required`, and
  [kured](kubernetes/infrastructure/kured) reboots the node when it appears: one
  node at a time, only 04:00-05:00 UTC, draining for up to 15 min and then
  forcing. kured runs on both nodes (the worker through a toleration).
- **Single-instance databases** set `enablePDB: false`. With CNPG's default they refuse
  the eviction, so the drain waits its full 15 min with every app already stopped (20 min
  outage on 2026-12-24). Temporary: once more nodes (VMs) allow `instances: 2` or more,
  remove the line from that database, so a drain fails over instead of stopping it.
- **Not covered:** K3s (Renovate PR, then `provision`), container images, and
  third-party apt repos (Tailscale, Docker).
- **Release support:** non-LTS Ubuntu releases stop getting security updates after
  about 9 months, and then nothing here can patch the node. `provision` prints a
  `WARNING` for such a host (the Pi's Ubuntu 25.04, since January 2026); use LTS.
  `provision` also fails if another `apt.conf.d` file turns the daily upgrade off
  or enables `Automatic-Reboot`.
- **Check a node:** `systemctl list-timers 'apt-daily*'`,
  `tail /var/log/unattended-upgrades/unattended-upgrades.log`, and
  `kubectl -n kured logs ds/kured --tail=5` (one `Reboot not required` per night).
- **Caveat:** a release upgrade (`do-release-upgrade`) replaced the managed
  `50unattended-upgrades` with the stock file on 2026-11-30. The next `provision`
  restores it.

## Uptime alert

The in-cluster monitoring runs on `kube-cp-01` and dies with it, so
[Better Stack](https://betterstack.com/uptime) (free plan) checks the node from
outside. The monitors are code in [`betterstack/monitors.json`](betterstack/monitors.json):

| Monitor | Check | Covers |
|---|---|---|
| `homelab.sthomas.ch` | ping | the host itself, independent of K3s |
| `headscale.homelab.sthomas.ch/health` | HTTPS response contains `{"status":"pass"}` | Traefik, TLS, a pod |
| `sthomas.ch` | HTTPS `https://sthomas.ch` returns 2xx | the same, for an app |
| `std-dive-logger-dev.sthomas.ch` | HTTPS returns 2xx | the std-dive-logger web frontend |
| `ws.std-dive-logger-dev.sthomas.ch` | HTTPS `/v1/explore/count/users` returns 2xx | its backend and database (public route; the actuator is on an internal port) |
| `kochbuch.sthomas.ch` | HTTPS returns 2xx | the Kochbuch app |
| `hansenberg-alumni-map.sthomas.ch`, `hansenberg-alumni-map-dev.sthomas.ch` | HTTPS `HEAD /api/pins` returns 2xx | the alumni map and its database (`HEAD`, so no alumni names reach Better Stack) |

Every 3 min from North America, Europe and Asia; an incident needs failures from at least
3 locations and then 5 min of continued failure (`confirmation_period: 300`), so short
outages do not alert. A kured reboot stops the apps for several minutes and can still open
a short incident between 04:00 and 05:00 UTC. Keep it at 300 or below, so a real outage
still alerts within minutes. Australia is off (`regions`) because Strato's network drops the
replies to most of Better Stack's machines there; add `"au"` again once Strato has fixed
that, and don't go below three regions. Incidents go to the
connected Slack channel (push via the Slack app) and by email. The free plan has no TCP
port checks, SSL-expiry alerts or escalation policies, hence ping instead of SSH.

The status page [status.sthomas.ch](https://status.sthomas.ch) itself (name, domain,
look) is set up in the web UI. What it shows is code: each monitor or heartbeat with a
`status_page.public_name` gets an entry there, in the section and style set in
`status_page.resource_defaults`. Entries added in the web UI stay.

### Exit node check

Better Stack cannot join the tailnet, so a pod uses the exit node like a phone would and
pings the heartbeat `kube-worker-01 exit node`
([`exit-node-probe.yaml`](kubernetes/infrastructure/monitoring/exit-node-probe.yaml)).
Every 5 min it opens a website through `kube-worker-01`. The address that website sees must
be the one in the home connection's DynDNS name (`EXIT_NODE_HOME_DNS`).

- It alerts after 10 min of failures, with the reason; if the pod itself is gone, 20 min
  after its last ping. Quiet 04:00–05:30 UTC, like the other heartbeat.
- It runs on any node that is not labelled `location=home`, and stays `Pending` if there is
  none: from inside the home network it would prove nothing.
- The NetworkPolicy matters: without it Tailscale reaches the Pi over the cluster's own
  link (`wg0`), which works even when a phone on the road cannot connect.
- On the status page it is `internal VPN`.
- It joins as `exit-node-probe` (Headscale user `test`); `deploy` makes its key
  ([users as code](kubernetes/infrastructure/headscale/README.md#users-as-code)).
- It does not see networks that block Tailscale; it only tests the way from its own node.

What it found last: `kubectl -n monitoring logs deploy/exit-node-probe -c probe --tail 5`.
With this heartbeat the free plan is full (10 monitors and heartbeats together).

### Alerts from inside the cluster

Grafana is tailnet-only, so Better Stack cannot check it, and cert-manager has no URL
to check. The in-cluster alerting watches them instead, and Alertmanager reports to the
Better Stack heartbeat `homelab alerting`
([`vmalertmanagerconfig-betterstack.yaml`](kubernetes/infrastructure/monitoring/vmalertmanagerconfig-betterstack.yaml)).
Prometheus webhooks would give one incident per alert, but need a paid plan.

| Alertmanager sends | The heartbeat | Alerts you when |
|---|---|---|
| `Watchdog` (always firing), every minute | stays up | the pings stop for 6 min, i.e. the alerting itself is down |
| any `severity: critical` alert, to `<url>/fail` | goes down, with the alerts as details; Watchdog pauses until none fires, then closes it | the alert fires |

The heartbeat is quiet 04:00–05:30 UTC, the kured reboot window. Each alert in the
incident's details links to its query in Grafana (`generatorURL`, opens on the tailnet).
Alertmanager's own `…FailedToSendAlerts` alerts are left out: if sending to Better Stack
fails, `/fail` cannot get through either, and the missed pings already report it.

Critical rules include the chart's defaults (disk or volume nearly full, kubelet down,
…) plus [cert-manager](kubernetes/infrastructure/monitoring/vmrule-cert-manager.yaml)
(a certificate not ready for 1 h, under 21 days left, no metrics) and
[Grafana](kubernetes/infrastructure/monitoring/vmrule-grafana.yaml) (Grafana or its
tailnet pod without a ready pod for 15 min). Warnings stay in Grafana. Traefik needs no
rule: every monitor above goes through it.

The heartbeat's URL is a credential. `apply.sh` never prints it; `deploy` reads it from
the Better Stack API ([`betterstack/heartbeat-secrets.sh`](betterstack/heartbeat-secrets.sh))
into the Secret `monitoring/alertmanager-betterstack`. Until that Secret exists, the two
routes are skipped and nothing else changes.

The `betterstack` workflow applies the file on every push to `main` that touches
`betterstack/`, or by hand (tick **dry_run** to only see the plan).
[`betterstack/apply.sh`](betterstack/apply.sh) creates or updates monitors matched by
`pronounceable_name`, then the heartbeats matched by `name`, then the status page entries
of both. It never deletes: renaming or removing one in the file
leaves the old one in Better Stack (listed as `unmanaged`), so delete it in the web UI.
Field names and allowed values:
[create a monitor](https://betterstack.com/docs/uptime/api/create-a-new-monitor/),
[create a status page resource](https://betterstack.com/docs/uptime/api/create-a-new-status-page-resource/).

One-time setup (web UI, not code):

1. Sign up at betterstack.com (free, no card).
2. Integrations → Slack → **Add**, pick a channel, **Allow**. All new incidents then
   post there.
3. Settings → API tokens → **Team-based tokens**: copy (or create) an **Incidents**
   token and store it as `BETTERSTACK_API_TOKEN` in the `production` Environment.
4. Push: `betterstack` logs `create`, `update` or `ok` for each item. Then run it by
   hand with **dry_run**: every line should say `ok`.
5. Run `deploy` once `betterstack` has created the heartbeat (it warns
   `has no heartbeat` otherwise). Within a minute the heartbeat turns **Up**.
6. Optional: install the Better Stack app and try push on one monitor. It may need a
   paid Responder license; Slack covers the free plan either way.

## Host hardening

`roles/common` keeps these in code:

- **SSH:** key-only, no root login, no X11 forwarding
  (`sshd_config.d/10-hardening.conf`, checked with `sshd -t` before it is written,
  then `sshd -T` must show it; `common_ssh_hardening`). Root's `authorized_keys` is
  removed (`common_ssh_remove_root_keys`): while root login is off they can never be
  used. Root's *password* is a console-only credential; change it in the Strato
  console.
- **No SSH rate-limit rule, on purpose:** OpenSSH 9.8+ already penalises abusive
  sources (`sshd -T | grep persourcepenalties`), and a `ufw limit` rule could lock out
  your own parallel sessions or CI.
- **Docker** (`common_disable_docker`, on for `kube-cp-01`): the daemon, its socket and
  the system containerd are stopped and disabled, K3s has its own containerd.
  `/var/lib/docker` is untouched: it still holds the legacy sonar-protocol and
  start-hack Postgres volumes.
- **Left alone deliberately:** the journal (about 3 GB; it is the login history) and
  the containerd image store (51 GB of a 581 GB disk).

## Backups

Git holds **configuration**. Runtime **state** on `kube-cp-01` — everything
under `/var/lib/rancher/k3s/` — needs its own backup:

| Path | Contents | If lost |
|---|---|---|
| `server/db/state.db*` | SQLite datastore: every K8s object, incl. Secrets & CRs | the whole cluster |
| `server/tls/`, `server/token`, `server/cred/` | cluster CA + join secrets | nodes/kubeconfigs no longer trusted; agents can't rejoin |
| `storage/` | every `local-path` PVC: **CloudNativePG data**, Headscale `db.sqlite` + `noise_private.key`, Headplane state | DB data; losing the noise key ⇒ **every tailnet node must re-register** |

```bash
sudo systemctl stop k3s
sudo tar czf "/root/k3s-backup-$(date +%F).tgz" /var/lib/rancher/k3s
sudo systemctl start k3s
# then copy it off the box (cron / systemd-timer / rsync to the Pi or a NAS)
```

A filesystem/LVM/ZFS snapshot of `/var/lib/rancher/k3s` works without the stop.
CloudNativePG has **no** backups configured (by choice). Two apps dump their databases
themselves: std-dive-logger (dev) and hansenberg-alumni-map (prod) run a nightly `pg_dump`
onto the Pi's SD card, 7 daily and 8 weekly dumps, with the restore steps in `db/README.md`
of their repos. The critical alert `DatabaseDumpMissing` fires when a `*-db-dump` CronJob
has not succeeded for 50 h. For the other databases, dump by hand: `kubectl -n <ns> exec <cluster>-1 -- pg_dump -Fc <db>`.

To rebuild from scratch: fresh Debian → `provision` (same `k3s_version`) →
restore the tarball over `/var/lib/rancher/k3s` → `deploy` → re-add the Pi.
