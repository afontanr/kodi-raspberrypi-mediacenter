#!/bin/sh
# Bring up the media center: host setup (mount, directories, autostart,
# sysctl, slskd.yml), the Docker network and the containers.
# Every step is skipped if it already exists, so it is safe to re-run.
#
# Usage: start.sh                 # everything
#        start.sh sonarr radarr   # only these containers (host setup always runs)
set -eu

. "$(dirname "$0")/lib.sh"

AUTOSTART=/storage/.config/autostart.sh

DIRS="config/qbittorrent config/jackett config/sonarr config/radarr config/bazarr config/lidarr
config/navidrome config/slskd docker/config/jellyfin docker/config/wg-easy
config/personal-library config/caddy/data config/caddy/config
downloads/movies-radarr downloads/tv-sonarr downloads/music-lidarr downloads/incomplete
media/movies media/tv media/music"

is_root() { [ "$(id -u)" -eq 0 ]; }

setup_mount() {
    log "Storage"
    if [ ! -d "$BASE_DIR" ]; then
        mkdir -p "$BASE_DIR"
        ok "created mount point $BASE_DIR"
    fi
    if [ -z "${DISK_DEVICE:-}" ]; then
        ok "DISK_DEVICE not set, not mounting anything"
    elif grep -q " $BASE_DIR " /proc/mounts; then
        ok "$BASE_DIR already mounted"
    elif ! is_root; then
        die "$BASE_DIR is not mounted and mounting $DISK_DEVICE needs root"
    else
        [ -b "$DISK_DEVICE" ] || die "$DISK_DEVICE is not a block device (check with blkid)"
        mount "$DISK_DEVICE" "$BASE_DIR"
        ok "mounted $DISK_DEVICE on $BASE_DIR"
    fi
}

setup_dirs() {
    log "Directories in $BASE_DIR"
    created=0
    for d in $DIRS; do
        [ -d "$BASE_DIR/$d" ] && continue
        mkdir -p "$BASE_DIR/$d"
        # Only touch permissions on what we create (and its parents, non
        # recursively); never re-chmod the whole media tree.
        p=$d
        while [ "$p" != "." ]; do
            chmod 777 "$BASE_DIR/$p"
            p=$(dirname "$p")
        done
        ok "created $d"
        created=$((created + 1))
    done
    if [ ! -g "$BASE_DIR/downloads" ]; then
        chmod g+s "$BASE_DIR/downloads"
        ok "set setgid on downloads"
    fi
    [ "$created" -eq 0 ] && ok "all directories exist"
    return 0
}

# Append a line to autostart.sh unless it is already there.
autostart_add() {
    if grep -qxF "$1" "$AUTOSTART"; then
        ok "autostart already has: $1"
    else
        printf '%s\n' "$1" >>"$AUTOSTART"
        ok "autostart added: $1"
    fi
}

setup_autostart() {
    log "Boot configuration ($AUTOSTART)"
    if [ ! -d "$(dirname "$AUTOSTART")" ]; then
        warn "$(dirname "$AUTOSTART") not found (not LibreELEC?), skipping"
        return
    fi
    if [ ! -f "$AUTOSTART" ]; then
        printf '#!/bin/sh\n' >"$AUTOSTART"
        chmod +x "$AUTOSTART"
        ok "created $AUTOSTART"
    fi
    [ -n "${DISK_DEVICE:-}" ] && autostart_add "mount $DISK_DEVICE $BASE_DIR"
    if in_list wireguard "$SERVICES"; then
        autostart_add "sysctl -w net.ipv4.ip_forward=1"
        autostart_add "sysctl -w net.ipv4.conf.all.src_valid_mark=1"
    fi
    return 0
}

setup_sysctl() {
    in_list wireguard "$SERVICES" || return 0
    log "Kernel settings for WireGuard"
    for kv in net.ipv4.ip_forward=1 net.ipv4.conf.all.src_valid_mark=1; do
        key=${kv%=*}
        if [ "$(sysctl -n "$key")" = "${kv#*=}" ]; then
            ok "$kv already set"
        elif is_root; then
            sysctl -w "$kv" >/dev/null
            ok "set $kv"
        else
            warn "$kv needs root, skipping"
        fi
    done
}

setup_slskd_config() {
    in_list slskd "$SERVICES" || return 0
    log "slskd configuration"
    cfg="$BASE_DIR/config/slskd/slskd.yml"
    if [ -f "$cfg" ]; then
        ok "$cfg exists, leaving it untouched"
        return
    fi
    check_requirements slskd || return 0
    api_key=${SLSKD_API_KEY:-}
    if [ -z "$api_key" ]; then
        command -v openssl >/dev/null 2>&1 || die "set SLSKD_API_KEY (openssl not available to generate one)"
        api_key=$(openssl rand -hex 16)
    fi
    cat >"$cfg" <<EOF
directories:
  downloads: /downloads/music-lidarr
  incomplete: /downloads/incomplete
  # shared:           # UNCOMMENT ONLY IF you want other Soulseek users to
  #   - /music        # download files from your library. Review what you own.
soulseek:
  username: $SLSKD_USERNAME
  password: $SLSKD_PASSWORD
web:
  port: 5030
  authentication:
    disabled: false
    username: admin
    password: $SLSKD_WEB_PASSWORD
    api_keys:
      tubifarry:
        key: $api_key
        role: ReadWrite
EOF
    # Holds credentials: readable only by the user slskd runs as.
    chmod 600 "$cfg"
    is_root && chown "$PUID:$PGID" "$cfg"
    ok "created $cfg"
    ok "Tubifarry API key for Lidarr: $api_key"
}

# Regenerated on every run from PUBLIC_HOSTS (it holds no state); caddy is
# restarted if it changed so the certificate covers the new names.
setup_caddy_config() {
    in_list caddy "$SERVICES" || return 0
    log "Caddy configuration"
    check_requirements caddy || return 0
    cfg="$BASE_DIR/config/caddy/Caddyfile"
    sites=""
    for h in $PUBLIC_HOSTS; do
        sites="${sites:+$sites, }https://$h:8443"
    done
    new=$(printf '{\n\tauto_https disable_redirects\n\tskip_install_trust\n}\n\n%s {\n\ttls internal\n\treverse_proxy library:8000\n}' "$sites")
    if [ -f "$cfg" ] && [ "$(cat "$cfg")" = "$new" ]; then
        ok "$cfg up to date"
        return
    fi
    printf '%s\n' "$new" >"$cfg"
    ok "wrote $cfg ($sites)"
    if container_running caddy; then
        docker restart caddy >/dev/null
        ok "caddy restarted"
    fi
}

# library keeps its database on the external disk: never start it against
# the SD card, it would come up with an empty collection.
library_ready() {
    if ! grep -q " $BASE_DIR " /proc/mounts; then
        warn "skipping library: $BASE_DIR is not a mount point"
        return 1
    fi
    if ! docker image inspect "$(service_image library)" >/dev/null 2>&1; then
        warn "skipping library: image $(service_image library) not found, load it with personal-library's scripts/deploy-pi.sh"
        return 1
    fi
}

start_containers() {
    log "Containers"
    for s in $SERVICES; do
        if container_running "$s"; then
            ok "$s already running"
        elif container_exists "$s"; then
            docker start "$s" >/dev/null
            ok "$s started"
        elif [ "$s" = library ] && ! library_ready; then
            continue
        elif check_requirements "$s"; then
            create_container "$s"
            ok "$s created"
        fi
    done
}

require_docker
load_env
SERVICES=$(resolve_services "$@")

setup_mount
setup_dirs
setup_autostart
setup_sysctl
setup_slskd_config
setup_caddy_config
log "Docker network"
ensure_network
start_containers

log "Status"
docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
