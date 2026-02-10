# Media Server Setup

Automated setup script for a Docker-based media server stack on Debian 13. Designed for a home network accessed by IP address, with optional remote access via Tailscale.

## Services

| Service | Access | Description |
|---------|--------|-------------|
| **Homepage** | `http://<IP>` | Dashboard with links to all services |
| **Plex** | `http://<IP>:32400/web` | Media streaming server |
| **Sonarr** | `http://<IP>/sonarr` | TV show management |
| **Radarr** | `http://<IP>/radarr` | Movie management |
| **NZBGet** | `http://<IP>:6789` | Usenet downloader |
| **NZBHydra2** | `http://<IP>/nzbhydra` | Usenet indexer aggregator |
| **Overseerr** | `http://<IP>:5055` | Media request management |
| **Portainer** | `http://<IP>:9000` | Docker management UI |
| **Caddy** | Port 80 | Reverse proxy for subpath-capable services |
| **Tailscale** | -- | VPN mesh for remote access |

## Quick Start

```bash
sudo bash setup_media_server.sh
```

The script will prompt for:
1. A username and password for the service user
2. A Plex Claim Token (get one at https://www.plex.tv/claim)

## Flags

| Flag | Description |
|------|-------------|
| `--test` | Non-interactive mode with test credentials. Skips Tailscale. |
| `--new-plex-token` | Re-prompt for a Plex Claim Token on subsequent runs. |
| `--authkey=<key>` | Use a specific Tailscale auth key instead of the default. |

## Architecture

```
                        ┌─────────────────────────────────────┐
                        │             Caddy (:80)             │
                        │         Reverse Proxy               │
                        └──┬──────┬──────┬──────┬─────────────┘
                           │      │      │      │
                      /sonarr  /radarr /nzbhydra  /
                           │      │      │      │
                        Sonarr  Radarr  Hydra  Homepage
                        :8989   :7878   :5076   :3000

    Direct port access:
        Plex (:32400)  NZBGet (:6789)  Overseerr (:5055)  Portainer (:9000)
```

Services that support a URL base (Sonarr, Radarr, NZBHydra2) are reverse-proxied through Caddy on subpaths. Services that don't (Plex, NZBGet, Overseerr, Portainer) are exposed on their own ports.

## Directory Layout

```
/opt/
├── compose/                # docker-compose.yml and .env
├── caddy/config/           # Caddyfile and TLS data
├── homepage/config/        # Homepage dashboard config
├── plex/config/
├── sonarr/config/
├── radarr/config/
├── nzbget/config/
├── nzbhydra2/config/
├── overseerr/config/
└── portainer/config/

/mnt/media/
├── tv/
├── movies/
└── downloads/
    ├── completed/
    └── intermediate/
```

## Idempotency

The script is designed to be re-run safely:
- User creation is skipped if the user already exists
- Docker images are pulled fresh on each run
- Service configs are regenerated
- Plex token prompt is skipped unless `--new-plex-token` is passed

## Post-Setup

1. Complete the Plex and Portainer setup wizards on first launch.
2. Configure download clients in Sonarr/Radarr (internal paths: `/downloads`, `/tv`, `/movies`).
3. If using Tailscale, the device will need admin approval if your network requires it.
