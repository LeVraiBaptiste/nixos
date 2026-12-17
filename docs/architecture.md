# Homelab Architecture

## Overview

Four NixOS hosts in one flake, joined by a Nebula mesh whose lighthouse is `remote`:

| Host      | Where            | Role                                                        |
|-----------|------------------|-------------------------------------------------------------|
| `remote`  | OVH, public IP   | Nebula lighthouse + relay, public ingress (native Caddy, Let's Encrypt) |
| `server`  | Home LAN, NAT    | Dell T330, every self-hosted service (one docker-compose)   |
| `desktop` | Home LAN, NAT    | Workstation, deploys the two machines above over SSH        |
| `laptop`  | Anywhere         | Roaming workstation, reaches the others through the mesh    |

Nothing at home is exposed: `remote` is the only machine with an open port on the
internet, and the server is reached through tunnels it opens itself.

## Network

```mermaid
flowchart LR
    internet(("Internet"))

    subgraph ovh["OVH"]
        remote["<b>remote</b><br>10.20.0.1<br>Caddy :80/:443<br>Nebula lighthouse + relay :4242"]
    end

    subgraph home["Home LAN (NAT)"]
        server["<b>server</b><br>10.20.0.3<br>Docker services"]
        desktop["<b>desktop</b><br>10.20.0.2"]
    end

    laptop["<b>laptop</b><br>10.20.0.5<br>roaming"]
    phone["<b>phone</b><br>10.20.0.4"]

    internet -- "HTTPS *.domain" --> remote
    server & desktop & laptop & phone -. "where is X?" .-> remote
    desktop <== "direct (LAN)" ==> server
    laptop <== "direct, or relayed as ciphertext" ==> desktop
    remote == "edge relay" ==> server
```

- Every pair of hosts gets its own end-to-end tunnel. `remote` is the lighthouse (address
  book) and a relay of last resort; it holds no CA key and only ever forwards ciphertext.
- Every host listens on UDP `4242`, so LAN peers reach each other directly
  (`preferred_ranges` = the home LAN); away from home, hole punching, else the relay.
- Access control is Nebula's firewall, by certificate group (`vars.nebula.hosts`): each
  host lists what it accepts in `homelab.nebula.inbound` (SSH and dictation for
  workstations, the server's 443 for the edge, Orca on the desktop for the phone). The
  `nebula.homelab` interface is trusted by iptables.

IPs and groups live in `vars.nebula`; certificates in `nebula/`. The CA, enrolling a host
and the phone setup are in [nebula-setup.md](nebula-setup.md).

## Ingress

There are two Caddy instances:

- **Edge** (`remote`, `modules/nixos/edge.nix`): native NixOS Caddy, owns 80/443 and gets
  real certificates. It declares one virtual host per server subdomain and relays it to
  `https://10.20.0.3` over Nebula, keeping the original `Host` and SNI. A catch-all on `:80`
  aborts requests for undeclared hosts; on 443 they fail the TLS handshake.
- **Server** (`config/server/Caddyfile`, in docker-compose): `tls internal`, routes by
  host to `localhost:<port>`, and trusts `X-Forwarded-*` only from `10.20.0.1`. The edge
  skips verification of its internal certificate.

```mermaid
sequenceDiagram
    autonumber
    actor U as Browser
    participant E as Caddy (remote)
    participant C as Caddy (server)
    participant A as Authelia
    participant S as Service

    U->>E: HTTPS sonarr.domain
    E->>C: reverse_proxy https://10.20.0.3 over Nebula (SNI kept)
    C->>A: forward_auth /api/authz/forward-auth
    alt not logged in
        A-->>U: redirect to auth.domain (password + 2FA)
    else session valid
        A-->>C: 200 + Remote-User / Remote-Groups
        C->>S: localhost:port
        S-->>U: response
    end
```

| Subdomain    | Service        | Auth                       |
|--------------|----------------|----------------------------|
| `auth`       | Authelia       | portal itself              |
| `assistant`  | Home Assistant | own login (also plain HTTP on the LAN, for the Android app) |
| `medias`     | Jellyfin       | own login                  |
| `audiobooks` | Audiobookshelf | own login                  |
| `files`      | FileBrowser    | Authelia                   |
| `torrents`   | qBittorrent    | Authelia                   |
| `prowlarr`   | Prowlarr       | Authelia                   |
| `sonarr`     | Sonarr         | Authelia                   |
| `radarr`     | Radarr         | Authelia                   |
| `bazarr`     | Bazarr         | Authelia                   |
| `cleanuparr` | Cleanuparr     | Authelia                   |
| `autobrr`    | autobrr        | Authelia                   |
| `shelfarr`   | Shelfarr       | Authelia                   |
| `grafana`    | Grafana        | Authelia (signs in the same user) |

Adding a subdomain means touching both sides: `serverSubdomains` in `edge.nix` and a
block in the server's Caddyfile. Apps hosted on `remote` itself just add their own
`services.caddy.virtualHosts`.

## Server services

```mermaid
flowchart TB
    mesh["Nebula (from remote)"] --> caddy["Caddy"]
    lan["LAN"] --> caddy

    caddy --> authelia["Authelia"]
    caddy --> ha["Home Assistant"]
    ha --> thread["OTBR + Matter server"]
    caddy --> jellyfin["Jellyfin"]
    caddy --> abs["Audiobookshelf"]
    caddy -- "forward_auth" --> protected

    subgraph protected["Behind Authelia"]
        filebrowser["FileBrowser"]
        sonarr["Sonarr"]
        radarr["Radarr"]
        bazarr["Bazarr"]
        cleanuparr["Cleanuparr"]
        autobrr["autobrr"]
        shelfarr["Shelfarr"]
        grafana["Grafana"]

        subgraph vpn["gluetun network namespace"]
            qbit["qBittorrent"]
            prowlarr["Prowlarr"]
            flare["FlareSolverr"]
        end
    end

    crossseed["cross-seed (no UI)"] -- "C411 torznab / inject" --> vpn
    qbm["qbit-manage (no UI)"] -- "deletes seeded torrents" --> vpn

    vpn ==> proton(("ProtonVPN"))
    qbit --> media[("/srv/media")]
    media --> jellyfin
    media --> abs
```

Most containers use host networking. qBittorrent, Prowlarr and FlareSolverr use
`network_mode: service:gluetun` instead, so their only way out is gluetun's ProtonVPN
tunnel (if it drops, they lose the internet rather than leaking). Home Assistant reaches
Thread devices through an OpenThread border router (Sonoff dongle) and Matter ones
through matter-server, both on 127.0.0.1.

### How compose is deployed

`modules/nixos/docker-compose.nix` defines `homelab.compose.files`. The server host fills
it with `config/server/*` templates passed through `pkgs.replaceVars` (domain, ports,
timezone from `vars`), and the module links them into `/etc/docker-compose`. A
`docker-compose` systemd unit runs `docker compose -p homelab up -d --remove-orphans`
and reloads (the same command) whenever one of the files changes, so `rebuild server`
is the only deployment step. `up -d` recreates only the containers whose definition
changed, so the Caddyfile and Authelia's configuration are mounted by their store path:
a change to them changes `docker-compose.yml`, and only that container restarts.

Secrets never go through the templates: sops-nix renders `authelia.env`,
`gluetun.env` and `authelia-users.yml` into `/run/secrets/rendered/`, which compose
mounts by absolute path. Each template restarts `docker-compose.service` when it
changes. See [secrets.md](secrets.md).

### Other server units

- Monitoring (`modules/nixos/monitoring.nix`): Prometheus (30 days) scrapes node_exporter,
  cAdvisor (per container), the Docker engine, a qBittorrent exporter, IPMI, smartctl,
  Caddy and Loki, all on 127.0.0.1. Grafana, behind Authelia, trusts the `Remote-User` header from Caddy and
  provisions its datasource and dashboards from Nix. Containers in gluetun's namespace share
  one network interface, so their traffic is reported together.
  Grafana alerts by email on late or failed backups and on system trouble (failed unit,
  container restart loop, full filesystem, SMART, IPMI sensors and event log, OOM kill,
  kernel errors).
- Logs (`modules/nixos/logging.nix`): Alloy ships the systemd journal (units, kernel, and
  the containers through Docker's journald driver) to Loki (30 days), on 127.0.0.1. Grafana
  queries it: the Logs dashboard, or Explore.
- `ipmi-fan-control`: adjusts the T330's fans to the CPU temperature through IPMI, and
  hands control back to the firmware when stopped.
- Backups (`modules/nixos/backup-client.nix`): every night at 03:30, restic pushes `/srv`
  (without the media) to an append-only repository on remote, over Nebula. See
  [backups.md](backups.md).

### Uplinks

`modules/nixos/server-network.nix`: the server is on Wi-Fi (USB adapter, 5 GHz) by default
and on powerline (`eno2`) as a fallback, through route metrics: NetworkManager switches
when the Wi-Fi association is lost, not when the Wi-Fi stays associated without working.
Both are on the same subnet, hence the ARP sysctls. The SSID and password are in
`secrets/server.yaml` (`wifi/ssid`, `wifi/psk`). `wake-desktop` always uses powerline.

## Deployment

```mermaid
flowchart LR
    pv["private/vars.yaml<br>(sops)"] -- "sops decrypt" --> tmp["tmpfs vars.json"]
    tmp -- "override-input private" --> flake{{"flake.nix"}}
    vars["vars.nix"] --> flake
    flake -- "switch" --> local["desktop / laptop"]
    flake -- "switch --target-host" --> server["server"]
    flake -- "switch --target-host" --> remote["remote"]
```

Everything goes through `scripts/rebuild.sh` from a workstation: it decrypts the personal
values and evaluates the flake locally, then switches the current host or pushes the
closure over SSH. `server` and `remote` have no copy of the repo to build from. A build
with the committed placeholders (`private/example/`) fails an assertion.

`remote` is partitioned with disko and boots GRUB in removable EFI mode, plus a copy to
`\EFI\debian\grubx64.efi`, the only path the OVH firmware reliably boots.

## Data layout (server)

```
/srv/
  hass/config/          Home Assistant
  otbr/  matter/        Thread border router, Matter server
  caddy/data/           internal CA, state
  authelia/data/        sessions, storage (users file comes from /run/secrets)
  jellyfin/config/
  filebrowser/{data,database,config}/
  gluetun/  qbittorrent/  prowlarr/  sonarr/  radarr/  bazarr/  cleanuparr/  cross-seed/  autobrr/  shelfarr/  qbit_manage/
  audiobookshelf/{config,metadata}/
  media/
    downloads/  tv/  movies/  ebooks/  audiobooks/  cross-seed/  autobrr/
```

The directories are created by `systemd.tmpfiles` in `hosts/server/default.nix`.

## Key decisions

| Decision | Rationale |
|----------|-----------|
| Hub on a rented server, clients dial out | No port forwarding at home; the home IP never matters |
| Two Caddys (edge + server) | The edge only relays and holds the public certificates; routing and auth stay next to the services, and also work on the LAN |
| Authelia on the server, not the edge | Same portal from the LAN and from outside; the edge has no state |
| Plain docker-compose rendered by Nix | Upstream images and compose syntax as documented, still deployed by `nixos-rebuild` alone |
| Download stack inside gluetun | Kill switch by construction: no route out except the VPN |
| HA Container over HA OS / Supervised | Supervised conflicts with NixOS; add-ons are just more containers |
| sops-nix for secrets | Encrypted in the public repo, decrypted on the host with its SSH key, never in the store |
| Backups to remote with restic, append-only | Off-site and always on; remote only sees ciphertext, a compromised server cannot delete its past backups |
| Nebula mesh, not a hub-and-spoke VPN | Direct tunnels between hosts (LAN at home), the public relay never sees cleartext, access by certificate group |
