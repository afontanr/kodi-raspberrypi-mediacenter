# Shared helpers and container definitions for start.sh and update.sh.
# POSIX sh (LibreELEC ships busybox, not bash). Sourced, not executed.

REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
ENV_FILE=${MEDIACENTER_ENV:-$REPO_DIR/mediacenter.env}
NETWORK=media-network

ALL_SERVICES="qbittorrent jackett sonarr radarr bazarr lidarr navidrome jellyfin slskd duckdns wireguard library caddy"

# Images built elsewhere and loaded with `docker load` (never pulled).
LOCAL_IMAGE_SERVICES="library"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

require_docker() {
    command -v docker >/dev/null 2>&1 || die "docker not found. Install the Docker add-on from Kodi first."
    docker info >/dev/null 2>&1 || die "docker daemon is not reachable."
}

load_env() {
    [ -f "$ENV_FILE" ] || die "config not found: $ENV_FILE
Copy the template and fill it in:
  cp $REPO_DIR/mediacenter.env.example $REPO_DIR/mediacenter.env"
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    BASE_DIR=${BASE_DIR:-/storage/external_disk}
    PUID=${PUID:-1000}
    PGID=${PGID:-1000}
    WG_DEFAULT_DNS=${WG_DEFAULT_DNS:-1.1.1.1}
}

# --- service selection -------------------------------------------------------

is_service() {
    # sh has no local variables: don't reuse a caller's loop variable name.
    for _svc in $ALL_SERVICES; do
        [ "$_svc" = "$1" ] && return 0
    done
    return 1
}

# Prints the services to act on: all of them, or the validated arguments.
resolve_services() {
    if [ $# -eq 0 ]; then
        echo "$ALL_SERVICES"
        return
    fi
    for s in "$@"; do
        is_service "$s" || die "unknown service '$s'. Valid: $ALL_SERVICES"
    done
    echo "$*"
}

# Is $1 in the space-separated list $2?
in_list() {
    case " $2 " in *" $1 "*) return 0 ;; esac
    return 1
}

# --- container state ---------------------------------------------------------

container_exists() {
    docker ps -a --format '{{.Names}}' | grep -qx "$1"
}

container_running() {
    docker ps --format '{{.Names}}' | grep -qx "$1"
}

ensure_network() {
    if docker network inspect "$NETWORK" >/dev/null 2>&1; then
        ok "network $NETWORK exists"
    else
        docker network create "$NETWORK" >/dev/null
        ok "network $NETWORK created"
    fi
}

# --- service definitions -----------------------------------------------------

service_image() {
    case "$1" in
        qbittorrent) echo linuxserver/qbittorrent ;;
        jackett)     echo linuxserver/jackett ;;
        sonarr)      echo linuxserver/sonarr ;;
        radarr)      echo linuxserver/radarr ;;
        bazarr)      echo linuxserver/bazarr ;;
        lidarr)      echo linuxserver/lidarr:nightly ;;
        navidrome)   echo deluan/navidrome ;;
        jellyfin)    echo linuxserver/jellyfin ;;
        slskd)       echo slskd/slskd ;;
        duckdns)     echo linuxserver/duckdns ;;
        wireguard)   echo ghcr.io/wg-easy/wg-easy ;;
        library)     echo personal-library:latest ;;
        caddy)       echo caddy:2 ;;
    esac
}

# Env vars a service needs from mediacenter.env.
service_requires() {
    case "$1" in
        duckdns)   echo "DUCKDNS_SUBDOMAINS DUCKDNS_TOKEN" ;;
        wireguard) echo "WG_HOST" ;;
        slskd)     echo "SLSKD_USERNAME SLSKD_PASSWORD SLSKD_WEB_PASSWORD" ;;
        caddy)     echo "PUBLIC_HOSTS" ;;
    esac
}

# Returns 1 (with a warning) if any required variable is empty.
check_requirements() {
    missing=""
    for var in $(service_requires "$1"); do
        eval "val=\${$var:-}"
        [ -n "$val" ] || missing="$missing $var"
    done
    if [ -n "$missing" ]; then
        warn "skipping $1: set$missing in $ENV_FILE"
        return 1
    fi
}

run_qbittorrent() {
    docker run -d \
      --name qbittorrent \
      --network "$NETWORK" \
      -p 8080:8080 \
      -p 8999:8999 \
      -v "$BASE_DIR/config/qbittorrent:/config" \
      -v "$BASE_DIR/downloads:/downloads" \
      -e PUID="$PUID" -e PGID="$PGID" \
      --restart unless-stopped \
      "$(service_image qbittorrent)"
}

run_jackett() {
    docker run -d \
      --name jackett \
      --network "$NETWORK" \
      -p 9117:9117 \
      -v "$BASE_DIR/config/jackett:/config" \
      -v "$BASE_DIR/downloads:/downloads" \
      -e PUID="$PUID" -e PGID="$PGID" \
      --restart unless-stopped \
      "$(service_image jackett)"
}

run_sonarr() {
    docker run -d \
      --name sonarr \
      --network "$NETWORK" \
      -p 8989:8989 \
      -v "$BASE_DIR/config/sonarr:/config" \
      -v "$BASE_DIR/media/tv:/tv" \
      -v "$BASE_DIR/downloads:/downloads" \
      -e PUID="$PUID" -e PGID="$PGID" \
      --restart unless-stopped \
      "$(service_image sonarr)"
}

run_radarr() {
    docker run -d \
      --name radarr \
      --network "$NETWORK" \
      -p 7878:7878 \
      -v "$BASE_DIR/config/radarr:/config" \
      -v "$BASE_DIR/media/movies:/movies" \
      -v "$BASE_DIR/downloads:/downloads" \
      -e PUID="$PUID" -e PGID="$PGID" \
      --restart unless-stopped \
      "$(service_image radarr)"
}

# Mounts the media folders at the same paths as sonarr and radarr, so the paths
# they report are valid here too. Subtitles are written next to each video.
run_bazarr() {
    docker run -d \
      --name bazarr \
      --network "$NETWORK" \
      -p 6767:6767 \
      -v "$BASE_DIR/config/bazarr:/config" \
      -v "$BASE_DIR/media/tv:/tv" \
      -v "$BASE_DIR/media/movies:/movies" \
      -e PUID="$PUID" -e PGID="$PGID" \
      --restart unless-stopped \
      "$(service_image bazarr)"
}

run_lidarr() {
    docker run -d \
      --name lidarr \
      --network "$NETWORK" \
      -p 8686:8686 \
      -v "$BASE_DIR/config/lidarr:/config" \
      -v "$BASE_DIR/media/music:/music" \
      -v "$BASE_DIR/downloads:/downloads" \
      -e PUID="$PUID" -e PGID="$PGID" \
      --restart unless-stopped \
      "$(service_image lidarr)"
}

run_navidrome() {
    docker run -d \
      --name navidrome \
      --network "$NETWORK" \
      -p 4533:4533 \
      -v "$BASE_DIR/config/navidrome:/data" \
      -v "$BASE_DIR/media/music:/music:ro" \
      -e ND_MUSICFOLDER=/music \
      -e PUID="$PUID" -e PGID="$PGID" \
      --restart unless-stopped \
      "$(service_image navidrome)"
}

run_jellyfin() {
    docker run -d \
      --name jellyfin \
      --network "$NETWORK" \
      --device /dev/dri:/dev/dri \
      -p 8096:8096 \
      -v "$BASE_DIR/docker/config/jellyfin:/config" \
      -v "$BASE_DIR/media/tv:/data/tvshows" \
      -v "$BASE_DIR/media/movies:/data/movies" \
      -v "$BASE_DIR/media/music:/data/music" \
      -e PUID="$PUID" -e PGID="$PGID" \
      --restart unless-stopped \
      "$(service_image jellyfin)"
}

run_slskd() {
    docker run -d \
      --name slskd \
      --network "$NETWORK" \
      -p 5030:5030 \
      -p 5031:5031/udp \
      -v "$BASE_DIR/config/slskd:/app" \
      -v "$BASE_DIR/media/music:/music:ro" \
      -v "$BASE_DIR/downloads:/downloads" \
      -e PUID="$PUID" -e PGID="$PGID" \
      -e SLSKD_UMASK=002 \
      --restart unless-stopped \
      "$(service_image slskd)"
}

run_duckdns() {
    docker run -d \
      --name duckdns \
      --network "$NETWORK" \
      -e SUBDOMAINS="$DUCKDNS_SUBDOMAINS" \
      -e TOKEN="$DUCKDNS_TOKEN" \
      -e LOG_FILE=false \
      --restart unless-stopped \
      "$(service_image duckdns)"
}

run_wireguard() {
    docker run -d \
      --name wireguard \
      --cap-add NET_ADMIN \
      --cap-add SYS_MODULE \
      --network host \
      -v "$BASE_DIR/docker/config/wg-easy:/etc/wireguard" \
      -e WG_HOST="$WG_HOST" \
      -e WG_PORT=51820 \
      -e WG_DEFAULT_DNS="$WG_DEFAULT_DNS" \
      --restart unless-stopped \
      "$(service_image wireguard)"
}

# personal-library (https://github.com/afontanr/personal-library): its image
# is built on another machine and loaded with its scripts/deploy-pi.sh.
# No published port: only reachable through caddy. Runs as PUID:PGID (not
# root): if the disk is not mounted at boot, Docker creates the data dir on
# the SD card as root and the app fails instead of starting with an empty DB.
run_library() {
    docker run -d \
      --name library \
      --network "$NETWORK" \
      --user "$PUID:$PGID" \
      -v "$BASE_DIR/config/personal-library:/app/data" \
      ${GOOGLE_BOOKS_API_KEY:+-e GOOGLE_BOOKS_API_KEY="$GOOGLE_BOOKS_API_KEY"} \
      --restart unless-stopped \
      "$(service_image library)"
}

# HTTPS in front of library (the barcode scanner needs a secure context to use
# the camera). tls internal: its root CA lives in config/caddy/data and has to
# be installed once on each phone. The Caddyfile is generated by start.sh.
run_caddy() {
    docker run -d \
      --name caddy \
      --network "$NETWORK" \
      -p 8443:8443 \
      -v "$BASE_DIR/config/caddy/Caddyfile:/etc/caddy/Caddyfile:ro" \
      -v "$BASE_DIR/config/caddy/data:/data" \
      -v "$BASE_DIR/config/caddy/config:/config" \
      --restart unless-stopped \
      "$(service_image caddy)"
}

create_container() {
    "run_$1" >/dev/null
}
