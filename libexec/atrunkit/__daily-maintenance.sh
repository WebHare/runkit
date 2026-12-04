#!/bin/bash

mkdir -p "$WHRUNKIT_DATADIR/_log"

# cleanup loadreports more than 4 weeks old
find "$WHRUNKIT_DATADIR/_log/loadreports" -mindepth 1 -type d -mmin +40320 -exec rm -rf {} \;

# log last daily-maintenance run
date > "$WHRUNKIT_DATADIR/_log/.last-daily-maintenance"

# Prune old containers
if hash podman >/dev/null 2>/dev/null ; then
  # Cleans all shutdown containers created more than 48 hours ago.
  podman container prune --force --filter until="48h"

  # List currently prepared images
  REFERREDIMAGES=()
  for IMAGEFILE in "$WHRUNKIT_DATADIR"/*/container.image ; do
    REFERREDIMAGES+=("$(cat "$IMAGEFILE" 2>/dev/null || true)")
  done

  # Images that others asked us to keep: every file in _settings/keep-images.d/ lists image references, one per line.
  # This protects the images of containers we don't manage ourselves while those containers are not running
  for KEEPFILE in "$WHRUNKIT_DATADIR"/_settings/keep-images.d/* ; do
    [ -f "$KEEPFILE" ] || continue
    while read -r KEEPIMAGE; do
      [ -n "$KEEPIMAGE" ] || continue
      # resolve to the full image ID, as that is what we compare with below. ignore images that aren't present
      KEEPIMAGEID="$(podman image inspect --format "{{.Id}}" "$KEEPIMAGE" 2>/dev/null || true)"
      [ -z "$KEEPIMAGEID" ] || REFERREDIMAGES+=("$KEEPIMAGEID")
    done < "$KEEPFILE"
  done

  # limiting created images older than 7 days to prevent too early removal of build artifacts. note that this looks at image creation time, not download time so it's not protecting pulled images
  # "Id" gives us the full image ID, "ID" gives us a truncated one
  # dangling=true are truly unconnected untagged aimges
  # containers=false are images currently unused by a container
  for IMAGE in $(podman images --filter until="168h" --filter dangling=true --format "{{.Id}}") $(podman images --filter until="168h" --filter containers=false --format "{{.Id}}"); do
    PRUNE_IMAGE=1
    # filter out images referenced by container.image or keep-images.d files but not currently used by a container
    for IMG in "${REFERREDIMAGES[@]}"; do
      if [[ "$IMG" == "$IMAGE" ]]; then
        PRUNE_IMAGE=0
        break
      fi
    done

    if [[ $PRUNE_IMAGE -eq 1 ]]; then
      podman image rm "$IMAGE"
    fi
  done

  podman volume prune --force
fi
