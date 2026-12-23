# Homelab Architecture

## Overview

Four NixOS hosts in one flake, joined by a Nebula mesh whose lighthouse is `remote`:

| Host      | Where            | Role                                                        |
|-----------|------------------|-------------------------------------------------------------|
| `remote`  | OVH, public IP   | Nebula lighthouse + relay, public ingress (TLS passthrough, nginx) |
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
        remote["<b>remote</b><br>10.20.0.1<br>nginx :80/:443 (SNI passthrough)<br>Nebula lighthouse + relay :4242"]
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
    remote == "TLS stream, untouched" ==> server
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

TLS ends on the server only. `remote` is a dumb gateway: it never holds a private key
and never sees a request in clear, so taking it over yields no password, session or
file.

- **Edge** (`remote`, `modules/nixos/edge.nix`): nginx `stream` owns 443. It reads the
  SNI of the ClientHello (`ssl_preread`) and splices the TCP stream of any
  `*.<domain>` (at any depth, like the wildcard DNS record) to `10.20.0.3:443` over
  Nebula, prefixed with a PROXY protocol header carrying the client's address. Other
  names, or no SNI, are closed at once. Port 80 only answers a redirect to HTTPS
  (`444` for unknown hosts).
- **Server** (`config/server/Caddyfile`, in docker-compose): terminates TLS with its own
  Let's Encrypt certificates, obtained through TLS-ALPN-01 (the challenge rides the same
  passthrough; HTTP-01 is off since port 80 is not forwarded). On `:443` it reads the
  PROXY header from `10.20.0.1` only; LAN and workstation clients connect without one.
  Routes by host to `localhost:<port>` or a socket.

```mermaid
sequenceDiagram
    autonumber
    actor U as Browser
    participant E as nginx (remote)
    participant C as Caddy (server)
    participant A as Authelia
    participant S as Service

    U->>E: TLS ClientHello, SNI sonarr.domain
    E->>C: PROXY header + same TCP stream over Nebula
    U->>C: TLS handshake, end to end
    C->>A: forward_auth /api/authz/forward-auth
    alt not logged in
        A-->>U: redirect to auth.domain (password + 2FA)
    else session valid
        A-->>C: 200 + Remote-User / Remote-Groups
        C->>S: localhost:port
        S-->>U: response
    end
```

What `remote` still sees: client addresses, the requested names, volumes and timing; it
can also cut the service. What it could still try is getting its own certificate, since
the DNS points at it: the CAA records of the domain (at OVH, not in this repository)
restrict issuance to Let's Encrypt and to the server's ACME account (`accounturi`), with
TLS-ALPN-01 as the only method (`issue`), and DNS-01 for future wildcards (`issuewild`).
A new account means updating them ([disaster-recovery.md](disaster-recovery.md#server)).

| Subdomain    | Service        | Auth                       |
|--------------|----------------|----------------------------|
| `auth`       | Authelia       | portal itself              |
| `assistant`  | Home Assistant | own login (also plain HTTP on the LAN, for the Android app) |
| `medias`     | Jellyfin       | own login                  |
| `files`      | FileBrowser Quantum | Authelia; share links (`/public/`) open, each with its code and expiration |
| `torrents`   | qBittorrent    | Authelia                   |
| `prowlarr`   | Prowlarr       | Authelia                   |
| `sonarr`     | Sonarr         | Authelia                   |
| `radarr`     | Radarr         | Authelia                   |
| `bazarr`     | Bazarr         | Authelia                   |
| `cleanuparr` | Cleanuparr     | Authelia                   |
| `autobrr`    | autobrr        | Authelia                   |
| `grafana`    | Grafana        | Authelia (signs in the same user) |

Adding a subdomain only touches the server's Caddyfile: the edge forwards every
`*.<domain>`, and Caddy gets the certificate on its first reload.

## Server services

```mermaid
flowchart LR
    in["Nebula / LAN"] --> caddy["Caddy"]

    caddy --> own["<b>Own login</b><br/>Home Assistant<br/>Jellyfin"]
    own -.- thread["OTBR + Matter server"]
    caddy -- "forward_auth" --> sso["<b>Behind Authelia</b><br/>*arr apps · FileBrowser<br/>autobrr · Grafana"]

    sso --> dl["<b>Download stack</b><br/>qBittorrent · Prowlarr<br/>(gluetun namespace)"]
    helpers["<b>No UI</b><br/>cross-seed · qbit-manage"] --> dl
    dl ==> vpn(("ProtonVPN"))
    dl --> media[("/srv/media")]
    media --> own
```

Most containers use host networking. qBittorrent, Prowlarr and Byparr use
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
  filebrowser/data/     files shared through FileBrowser (it also shows media/, read-only)
  filebrowser/state/    FileBrowser's database (its cache is on the RAID, /mnt/raid/cache/filebrowser)
  gluetun/  qbittorrent/  prowlarr/  sonarr/  radarr/  bazarr/  cleanuparr/  cross-seed/  autobrr/  qbit_manage/
  media/
    downloads/  tv/  movies/  ebooks/  audiobooks/  cross-seed/  autobrr/
```

The directories are created by `systemd.tmpfiles` in `hosts/server/default.nix`.

## Key decisions

| Decision | Rationale |
|----------|-----------|
| Hub on a rented server, clients dial out | No port forwarding at home; the home IP never matters |
| TLS passthrough on the edge, TLS ends on the server | The internet-facing machine holds no key and sees no plaintext; routing, auth and certificates stay next to the services, and also work on the LAN |
| Authelia on the server, not the edge | Same portal from the LAN and from outside; the edge has no state |
| Plain docker-compose rendered by Nix | Upstream images and compose syntax as documented, still deployed by `nixos-rebuild` alone |
| Download stack inside gluetun | Kill switch by construction: no route out except the VPN |
| HA Container over HA OS / Supervised | Supervised conflicts with NixOS; add-ons are just more containers |
| sops-nix for secrets | Encrypted in the public repo, decrypted on the host with its SSH key, never in the store |
| Backups to remote with restic, append-only | Off-site and always on; remote only sees ciphertext, a compromised server cannot delete its past backups |
| Nebula mesh, not a hub-and-spoke VPN | Direct tunnels between hosts (LAN at home), the public relay never sees cleartext, access by certificate group |
