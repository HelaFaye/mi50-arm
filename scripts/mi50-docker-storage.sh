#!/usr/bin/env bash
# Shared capacity checks for Docker's data root and an optional external
# containerd image/snapshot root (Docker Engine's containerd image store).

mi50_check_docker_storage() {
  local builder_root=$1 mode=$2
  local builder_fs docker_fs containerd_root containerd_fs
  local min_primary min_metadata primary_path primary_fs
  local -A checked_fs=()

  DOCKER_ROOT=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null) \
    || fail 'Docker daemon is unavailable to this user; verify docker info works without sudo.'
  [ -d "$DOCKER_ROOT" ] || fail "Docker reported a missing data root: $DOCKER_ROOT"
  builder_fs=$(stat -f -c '%d' "$builder_root") \
    || fail 'Could not identify the builder filesystem.'
  docker_fs=$(sudo -n stat -f -c '%d' "$DOCKER_ROOT") \
    || fail 'Could not identify the Docker data-root filesystem; refresh sudo with sudo -v.'

  min_primary=50
  min_metadata=10
  if [ "$mode" = patch ]; then min_primary=10; fi

  mi50_require_storage_capacity() {
    local path=$1 fs_id=$2 minimum_gib=$3 label=$4 available_kb
    if [ "$fs_id" = "$builder_fs" ]; then
      log "$label shares the builder filesystem; capacity is covered by the builder-space check."
      return 0
    fi
    if [ -n "${checked_fs[$fs_id]:-}" ]; then
      log "$label shares an already checked storage filesystem."
      return 0
    fi
    checked_fs[$fs_id]=1
    available_kb=$(sudo -n df -Pk "$path" | awk 'NR == 2 {print $4}')
    [[ "$available_kb" =~ ^[0-9]+$ ]] || fail "Could not determine free space on $label at $path."
    if [ "$((available_kb / 1024 / 1024))" -lt "$minimum_gib" ]; then
      fail "Need at least $minimum_gib GiB free on $label at $path; found $((available_kb / 1024 / 1024)) GiB."
    fi
    log "$label: $path ($((available_kb / 1024 / 1024)) GiB free)."
  }

  containerd_root=${MI50_CONTAINERD_ROOT:-}
  if [ -n "$containerd_root" ]; then
    [ -d "$containerd_root" ] || fail "MI50_CONTAINERD_ROOT does not exist: $containerd_root"
    # The daemon-owned root may be intentionally non-searchable to the build user.
    # Canonicalize the path lexically/symlink-wise without chdir; stat/df below use sudo.
    containerd_root=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$containerd_root") \
      || fail 'Could not resolve MI50_CONTAINERD_ROOT.'
    containerd_fs=$(sudo -n stat -f -c '%d' "$containerd_root") \
      || fail 'Could not identify the containerd storage filesystem; refresh sudo with sudo -v.'
    mi50_require_storage_capacity "$containerd_root" "$containerd_fs" "$min_primary" 'containerd image/snapshot storage'

    # DockerRootDir still contains daemon metadata, volumes, and other state
    # when the containerd image/snapshot store is on a separate filesystem.
    if [ "$docker_fs" = "$containerd_fs" ]; then
      mi50_require_storage_capacity "$DOCKER_ROOT" "$docker_fs" "$min_primary" 'Docker/containerd storage'
    else
      mi50_require_storage_capacity "$DOCKER_ROOT" "$docker_fs" "$min_metadata" 'Docker data root'
    fi
    primary_path=$containerd_root
    primary_fs=$containerd_fs
    log "Docker data root: $DOCKER_ROOT"
    log "Containerd storage root: $containerd_root"
  else
    mi50_require_storage_capacity "$DOCKER_ROOT" "$docker_fs" "$min_primary" 'Docker storage'
    primary_path=$DOCKER_ROOT
    primary_fs=$docker_fs
    log "Docker data root: $DOCKER_ROOT"
  fi

  if [ "$primary_fs" = "$builder_fs" ]; then
    DOCKER_FREE_KB=$FREE_KB
  else
    DOCKER_FREE_KB=$(sudo -n df -Pk "$primary_path" | awk 'NR == 2 {print $4}')
    [[ "$DOCKER_FREE_KB" =~ ^[0-9]+$ ]] || fail "Could not determine free space on primary container storage: $primary_path"
  fi
}
