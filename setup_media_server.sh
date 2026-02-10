#!/bin/bash
#
# This script automates the setup of a comprehensive media server on a fresh
# Debian 13.3 installation using Docker and Caddy.
#
# It is designed to be idempotent. On re-runs, it will skip user creation
# and only prompt for a Plex token if explicitly asked.
#
# Flags:
#   --test: Runs in non-interactive mode with test credentials. Skips Tailscale.
#   --new-plex-token: Forces the script to prompt for a new Plex token on a re-run.
#   --authkey=<key>: Use a specific Tailscale auth key instead of the default.
#
# Services installed:
# - Plex, Sonarr, Radarr, NZBGet, NZBHydra2, Overseerr, Portainer, Homepage, Caddy
# - Tailscale (for remote access)
#

set -e

# --- Configuration Variables ---
COMPOSE_DIR="/opt/compose"
MEDIA_DIR="/mnt/media"
TEST_MODE=false
FORCE_PLEX_PROMPT=false
FIRST_RUN=false
TAILSCALE_AUTHKEY="tskey-auth-kpQqykP53821CNTRL-r1MU1TNGQoQGDgmzEsh8oQemAACXMZ7h"

# --- Argument Parsing ---
for arg in "$@"
do
    case $arg in
        --test)
        TEST_MODE=true
        echo "🧪 Running in non-interactive test mode."
        shift
        ;;
        --new-plex-token)
        FORCE_PLEX_PROMPT=true
        echo "🔑 Will prompt for a new Plex token."
        shift
        ;;
        --authkey=*)
        TAILSCALE_AUTHKEY="${arg#*=}"
        echo "🔑 Using provided Tailscale auth key."
        shift
        ;;
    esac
done

# --- Sanity Checks and Pre-flight ---
if [ "$(id -u)" -ne 0 ]; then
  echo "This script must be run as root. Please use sudo." >&2
  exit 1
fi

if [ ! -d "${COMPOSE_DIR}" ]; then
    FIRST_RUN=true
    echo "🚀 First time setup. Welcome!"
fi

if ! grep -q "VERSION_ID=\"13\"" /etc/os-release; then
    echo "Warning: This script is designed for Debian 13. Your system may be different."
    if [ "$TEST_MODE" = false ]; then
        read -p "Do you want to continue anyway? [y/N] " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            exit 1
        fi
    else
        echo "Proceeding automatically in test mode."
    fi
fi

# --- Step 1: Gather User Input ---

if [ "$TEST_MODE" = true ]; then
    echo "--- Using test credentials ---"
    SETUP_USER="gemini-test"
    SETUP_PASSWORD="GeminiTestPassword123!"
elif [ "$FIRST_RUN" = true ]; then
    echo "--- User and Service Configuration ---"
    read -p "Enter the desired username for running services (e.g., kirk): " SETUP_USER
    if [ -z "$SETUP_USER" ]; then
        echo "A username is required. Exiting." >&2
        exit 1
    fi

    read -sp "Enter the password for the new user (will be hidden): " SETUP_PASSWORD
    echo
    if [ -z "$SETUP_PASSWORD" ]; then
        echo "A password is required. Exiting." >&2
        exit 1
    fi
else
    SETUP_USER=$(stat -c '%U' "${COMPOSE_DIR}")
    echo "🔁 Re-running setup. Detected existing user '${SETUP_USER}'."
fi

SETUP_GROUP="${SETUP_USER}"

# --- Step 2: System Preparation ---
echo "📦 Updating package list and installing prerequisites..."
apt-get update
apt-get install -y apt-transport-https ca-certificates curl gnupg lsb-release

echo "🔧 Installing Docker Engine and Docker Compose..."
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --batch --yes --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
  tee /etc/apt/sources.list.d/docker.list > /dev/null

apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
echo "✅ Docker installed successfully."

if [ "$TEST_MODE" = false ]; then
    echo "🔧 Installing Tailscale..."
    curl -fsSL https://tailscale.com/install.sh | sh
    echo "🔗 Joining Tailscale network..."
    tailscale up --authkey="${TAILSCALE_AUTHKEY}"
    echo "✅ Tailscale connected. IP: $(tailscale ip -4)"
else
    echo "⏭️  Skipping Tailscale setup in test mode."
fi

# --- Step 3: User and Directory Setup ---
if [ "$FIRST_RUN" = true ]; then
    echo "👤 Creating user and group '${SETUP_USER}'..."
    if ! getent group "${SETUP_GROUP}" >/dev/null; then
        groupadd "${SETUP_GROUP}"
        echo "Group '${SETUP_GROUP}' created."
    fi
    if ! id -u "${SETUP_USER}" >/dev/null 2>&1; then
        useradd --shell /bin/bash -g "${SETUP_GROUP}" -p "$(openssl passwd -1 "$SETUP_PASSWORD")" "${SETUP_USER}"
        echo "User '${SETUP_USER}' created."
    fi
else
    echo "👤 User '${SETUP_USER}' already exists. Skipping creation."
fi

export PUID=$(id -u ${SETUP_USER})
export PGID=$(id -g ${SETUP_GROUP})
echo "✅ Services will run with UID=${PUID} and GID=${PGID}."

echo "📁 Creating new directory structure..."
mkdir -p "${COMPOSE_DIR}"
mkdir -p /opt/{caddy,homepage,portainer,plex,sonarr,radarr,nzbget,nzbhydra2,overseerr}/config
mkdir -p "${MEDIA_DIR}"/{tv,movies,downloads/completed,downloads/intermediate}

# --- Step 4: Pre-configure services for reverse proxy ---
echo "📝 Pre-configuring services for reverse proxy..."

# Sonarr
cat > "/opt/sonarr/config/config.xml" <<EOF
<Config>
  <UrlBase>/sonarr</UrlBase>
  <AuthenticationMethod>External</AuthenticationMethod>
  <AuthenticationRequired>DisabledForLocalAddresses</AuthenticationRequired>
</Config>
EOF

# Radarr
cat > "/opt/radarr/config/config.xml" <<EOF
<Config>
  <UrlBase>/radarr</UrlBase>
  <AuthenticationMethod>External</AuthenticationMethod>
  <AuthenticationRequired>DisabledForLocalAddresses</AuthenticationRequired>
</Config>
EOF

# NZBHydra2 - The container must generate its own valid config on first start.
# Remove any corrupted minimal config left by a previous script version.
if [ -f /opt/nzbhydra2/config/nzbhydra.yml ]; then
    if [ "$(wc -c < /opt/nzbhydra2/config/nzbhydra.yml)" -lt 500 ]; then
        rm -f /opt/nzbhydra2/config/nzbhydra.yml
    fi
fi

for dir in caddy homepage portainer plex sonarr radarr nzbget nzbhydra2 overseerr; do
    chown -R "${SETUP_USER}:${SETUP_GROUP}" "/opt/${dir}"
done
chown -R "${SETUP_USER}:${SETUP_GROUP}" "${MEDIA_DIR}"
chown -R "${SETUP_USER}:${SETUP_GROUP}" "${COMPOSE_DIR}"

for dir in caddy homepage portainer plex sonarr radarr nzbget nzbhydra2 overseerr; do
    chmod -R 775 "/opt/${dir}"
done
chmod -R 775 "${MEDIA_DIR}"
chmod -R 775 "${COMPOSE_DIR}"
echo "✅ Directory structure and pre-configurations are set."

# --- Step 5: Create Docker Compose and Caddy Files ---
cd "${COMPOSE_DIR}"
SERVER_IP=$(hostname -I | awk '{print $1}')

echo "📝 Creating docker-compose.yml..."
cat > "${COMPOSE_DIR}/docker-compose.yml" <<EOF
services:
  caddy:
    image: caddy:2
    container_name: caddy
    hostname: caddy
    restart: unless-stopped
    ports:
      - "80:80"
    environment:
      - PUID=\${PUID}
      - PGID=\${PGID}
      - TZ=auto
    volumes:
      - /opt/caddy/config/Caddyfile:/etc/caddy/Caddyfile
      - /opt/caddy/config/data:/data

  homepage:
    image: ghcr.io/gethomepage/homepage:latest
    container_name: homepage
    hostname: homepage
    restart: unless-stopped
    environment:
      - HOMEPAGE_ALLOWED_HOSTS=homepage:3000,${SERVER_IP}
    volumes:
      - /opt/homepage/config:/app/config
      - /var/run/docker.sock:/var/run/docker.sock:ro

  portainer:
    image: portainer/portainer-ce:latest
    container_name: portainer
    hostname: portainer
    restart: unless-stopped
    ports:
      - "9000:9000"
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - /opt/portainer/config:/data

  plex:
    image: lscr.io/linuxserver/plex:latest
    container_name: plex
    hostname: plex
    network_mode: host
    restart: unless-stopped
    environment:
      - PUID=\${PUID}
      - PGID=\${PGID}
      - TZ=auto
      - VERSION=docker
      - PLEX_CLAIM=\${PLEX_CLAIM}
    volumes:
      - /opt/plex/config:/config
      - ${MEDIA_DIR}/tv:/tv
      - ${MEDIA_DIR}/movies:/movies

  sonarr:
    image: lscr.io/linuxserver/sonarr:latest
    container_name: sonarr
    hostname: sonarr
    restart: unless-stopped
    environment:
      - PUID=\${PUID}
      - PGID=\${PGID}
      - TZ=auto
    volumes:
      - /opt/sonarr/config:/config
      - ${MEDIA_DIR}/tv:/tv
      - ${MEDIA_DIR}/downloads:/downloads

  radarr:
    image: lscr.io/linuxserver/radarr:latest
    container_name: radarr
    hostname: radarr
    restart: unless-stopped
    environment:
      - PUID=\${PUID}
      - PGID=\${PGID}
      - TZ=auto
    volumes:
      - /opt/radarr/config:/config
      - ${MEDIA_DIR}/movies:/movies
      - ${MEDIA_DIR}/downloads:/downloads

  nzbget:
    image: lscr.io/linuxserver/nzbget:latest
    container_name: nzbget
    hostname: nzbget
    restart: unless-stopped
    ports:
      - "6789:6789"
    environment:
      - PUID=\${PUID}
      - PGID=\${PGID}
      - TZ=auto
    volumes:
      - /opt/nzbget/config:/config
      - ${MEDIA_DIR}/downloads:/downloads

  nzbhydra2:
    image: lscr.io/linuxserver/nzbhydra2:latest
    container_name: nzbhydra2
    hostname: nzbhydra2
    restart: unless-stopped
    environment:
      - PUID=\${PUID}
      - PGID=\${PGID}
      - TZ=auto
    volumes:
      - /opt/nzbhydra2/config:/config
      - ${MEDIA_DIR}/downloads:/downloads

  overseerr:
    image: lscr.io/linuxserver/overseerr:latest
    container_name: overseerr
    hostname: overseerr
    restart: unless-stopped
    ports:
      - "5055:5055"
    environment:
      - PUID=\${PUID}
      - PGID=\${PGID}
      - TZ=auto
    volumes:
      - /opt/overseerr/config:/config
EOF

echo "📝 Creating Caddyfile..."
cat > "/opt/caddy/config/Caddyfile" <<EOF
:80 {
    route {
        handle /sonarr* {
            reverse_proxy http://sonarr:8989
        }
        handle /radarr* {
            reverse_proxy http://radarr:7878
        }
        handle /nzbhydra* {
            reverse_proxy http://nzbhydra2:5076
        }
        handle {
            reverse_proxy http://homepage:3000
        }
    }
}
EOF

echo "📝 Creating Homepage configuration..."
cat > "/opt/homepage/config/services.yaml" <<EOF
- Media:
    - Plex:
        href: http://${SERVER_IP}:32400/web
        icon: plex.png
    - Sonarr:
        href: http://${SERVER_IP}/sonarr
        icon: sonarr.png
    - Radarr:
        href: http://${SERVER_IP}/radarr
        icon: radarr.png
    - NZBGet:
        href: http://${SERVER_IP}:6789
        icon: nzbget.png
    - NZBHydra2:
        href: http://${SERVER_IP}/nzbhydra
        icon: nzbhydra2.png
- Server:
    - Portainer:
        href: http://${SERVER_IP}:9000
        icon: portainer.png
- Utilities:
    - Overseerr:
        href: http://${SERVER_IP}:5055
        icon: overseerr.png
EOF

cat > "/opt/homepage/config/widgets.yaml" <<EOF
- resources:
    label: System
    cpu: true
    memory: true
    disk: /
EOF

# --- Step 6: Service Start ---
echo "🔍 Pulling all Docker images (this may take a while)..."
docker compose pull

PLEX_CLAIM=""
if [ "$TEST_MODE" = true ]; then
    PLEX_CLAIM="CLAIM-PLACEHOLDER"
elif [ "$FIRST_RUN" = true ] || [ "$FORCE_PLEX_PROMPT" = true ]; then
    echo "🔑 Plex Setup (Final Step):"
    echo "Please generate a new Plex Claim Token by visiting https://www.plex.tv/claim"
    read -p "Enter your Plex Claim Token: " PLEX_CLAIM
    if [ -z "$PLEX_CLAIM" ]; then
        echo "Plex Claim Token is required. Exiting." >&2
        exit 1
    fi
fi
export PLEX_CLAIM

echo "📝 Writing .env file for Docker Compose..."
cat > "${COMPOSE_DIR}/.env" <<ENV
PUID=${PUID}
PGID=${PGID}
PLEX_CLAIM=${PLEX_CLAIM}
ENV

echo "🚀 Starting all services..."
docker compose up -d

# --- Post-start service configuration ---
# NZBGet and NZBHydra2 generate their configs on first start.
# We wait for that, then patch settings and restart.

echo "🔧 Waiting for services to generate default configs..."

# NZBGet: disable default authentication
for i in $(seq 1 30); do
    [ -f /opt/nzbget/config/nzbget.conf ] && break
    sleep 2
done
if [ -f /opt/nzbget/config/nzbget.conf ]; then
    sed -i 's/^ControlUsername=.*/ControlUsername=/' /opt/nzbget/config/nzbget.conf
    sed -i 's/^ControlPassword=.*/ControlPassword=/' /opt/nzbget/config/nzbget.conf
    docker restart nzbget
    echo "   ✅ NZBGet: authentication disabled."
else
    echo "   ⚠️  NZBGet config not found after 60s. Disable auth manually."
fi

# NZBHydra2: set URL base for reverse proxy
for i in $(seq 1 30); do
    [ -s /opt/nzbhydra2/config/nzbhydra.yml ] && break
    sleep 2
done
if [ -s /opt/nzbhydra2/config/nzbhydra.yml ]; then
    sed -i 's|urlBase:.*|urlBase: "/nzbhydra"|' /opt/nzbhydra2/config/nzbhydra.yml
    docker restart nzbhydra2
    echo "   ✅ NZBHydra2: URL base set to /nzbhydra."
else
    echo "   ⚠️  NZBHydra2 config not found after 60s. Set URL base manually."
fi

# --- Final Instructions ---
echo ""
echo "✅ Setup complete! Your services are starting up."
echo "   Please allow a few minutes for them to initialize."
echo ""
echo "--- Access Your Services ---"
echo "Homepage Dashboard: http://${SERVER_IP}"
echo "Plex:               http://${SERVER_IP}:32400/web"
echo "Portainer:          http://${SERVER_IP}:9000"
echo "NZBGet:             http://${SERVER_IP}:6789"
if command -v tailscale &>/dev/null && tailscale status &>/dev/null; then
    TS_IP=$(tailscale ip -4)
    echo ""
    echo "--- Remote Access (Tailscale) ---"
    echo "Homepage Dashboard: http://${TS_IP}"
    echo "Tailscale IP:       ${TS_IP}"
fi
echo ""
echo "Find more links on your Homepage dashboard."
echo ""
echo "--- Important Next Steps ---"
echo "1. On first launch, access Portainer and Plex to complete their setup wizards."
echo "2. Configure download clients in Sonarr, Radarr, etc."
echo "   - Internal download path is /downloads"
echo "   - Internal TV path is /tv and Movie path is /movies"
