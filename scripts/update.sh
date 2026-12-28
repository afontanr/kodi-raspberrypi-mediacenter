#!/bin/sh
# Pull the latest images and recreate the containers whose image changed.
# Config lives in bind-mounted volumes, so recreating a container keeps it.
#
# Usage: update.sh                 # every service
#        update.sh sonarr radarr   # only these
set -eu

. "$(dirname "$0")/lib.sh"

require_docker
load_env
SERVICES=$(resolve_services "$@")

updated=""
current=""
skipped=""

for s in $SERVICES; do
    image=$(service_image "$s")
    log "$s ($image)"

    if in_list "$s" "$LOCAL_IMAGE_SERVICES"; then
        # Loaded with `docker load`, nothing to pull: just recreate the
        # container if the loaded image is newer than the running one.
        if ! docker image inspect "$image" >/dev/null 2>&1; then
            warn "image $image not found, load it first"
            skipped="$skipped $s"
            continue
        fi
    elif ! docker pull -q "$image" >/dev/null; then
        warn "pull failed for $image"
        skipped="$skipped $s"
        continue
    fi

    if ! container_exists "$s"; then
        warn "container $s does not exist, run: scripts/start.sh $s"
        skipped="$skipped $s"
        continue
    fi

    latest=$(docker image inspect -f '{{.Id}}' "$image")
    running=$(docker inspect -f '{{.Image}}' "$s")
    if [ "$latest" = "$running" ]; then
        ok "already up to date"
        current="$current $s"
        continue
    fi

    # Check before removing anything, so a missing setting never leaves the
    # service without a container.
    if ! check_requirements "$s"; then
        skipped="$skipped $s"
        continue
    fi

    [ "$s" = wireguard ] || ensure_network >/dev/null
    docker stop "$s" >/dev/null
    docker rm "$s" >/dev/null
    create_container "$s"
    ok "recreated with new image"
    updated="$updated $s"
done

log "Summary"
echo "  updated:    ${updated:- none}"
echo "  up to date: ${current:- none}"
echo "  skipped:    ${skipped:- none}"
if [ -n "$updated" ]; then
    echo
    echo "Old images are kept. Reclaim space with: docker image prune"
fi
