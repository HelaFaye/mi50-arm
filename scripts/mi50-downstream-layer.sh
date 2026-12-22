#!/usr/bin/env bash
# Sourceable validation for an optional downstream image customization hook.
# The core remains responsible for the kernel, firmware, coherency and ROCm.

mi50_downstream_error() {
  printf '[mi50-downstream] ERROR: %s\n' "$*" >&2
  return 1
}

mi50_validate_downstream_layer() {
  local fields=(
    MI50_DOWNSTREAM_ID
    MI50_DOWNSTREAM_ROOT
    MI50_DOWNSTREAM_REPOSITORY
    MI50_DOWNSTREAM_COMMIT
    MI50_DOWNSTREAM_HOOK_PATH
    MI50_DOWNSTREAM_HOOK_SHA256
  )
  local payload_fields=(
    MI50_DOWNSTREAM_PAYLOAD_PATH
    MI50_DOWNSTREAM_PAYLOAD_NAME
    MI50_DOWNSTREAM_PAYLOAD_SHA256
  )
  local present=0 payload_present=0 field value root_real top_real commit remote hook_real digest
  local payload_real payload_digest
  for field in "${fields[@]}"; do
    value="${!field-}"
    if [[ -n "$value" ]]; then
      present=$((present + 1))
    fi
  done
  for field in "${payload_fields[@]}"; do
    value="${!field-}"
    if [[ -n "$value" ]]; then
      payload_present=$((payload_present + 1))
    fi
  done

  if (( payload_present != 0 && payload_present != ${#payload_fields[@]} )); then
    mi50_downstream_error "downstream payload configuration is partial; set all three MI50_DOWNSTREAM_PAYLOAD_* values or none"
    return 1
  fi

  if (( present == 0 )); then
    if (( payload_present != 0 )); then
      mi50_downstream_error "a downstream payload requires a validated downstream image layer"
      return 1
    fi
    MI50_DOWNSTREAM_ENABLED=0
    MI50_DOWNSTREAM_ROOT_RESOLVED=
    MI50_DOWNSTREAM_HOOK_ABS=
    export MI50_DOWNSTREAM_ENABLED MI50_DOWNSTREAM_ROOT_RESOLVED MI50_DOWNSTREAM_HOOK_ABS
    return 0
  fi
  if (( present != ${#fields[@]} )); then
    mi50_downstream_error "downstream configuration is partial; set all six MI50_DOWNSTREAM_* values or none"
    return 1
  fi

  [[ "$MI50_DOWNSTREAM_ID" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] \
    || { mi50_downstream_error "invalid downstream layer ID: $MI50_DOWNSTREAM_ID"; return 1; }
  [[ "$MI50_DOWNSTREAM_COMMIT" =~ ^[0-9a-f]{40}$ ]] \
    || { mi50_downstream_error "downstream commit must be a full 40-character SHA"; return 1; }
  [[ "$MI50_DOWNSTREAM_HOOK_SHA256" =~ ^[0-9a-f]{64}$ ]] \
    || { mi50_downstream_error "downstream hook SHA-256 must be 64 lowercase hex characters"; return 1; }
  [[ "$MI50_DOWNSTREAM_REPOSITORY" == https://github.com/* ]] \
    || { mi50_downstream_error "downstream repository must be an HTTPS GitHub URL"; return 1; }
  [[ -n "$MI50_DOWNSTREAM_ROOT" && -d "$MI50_DOWNSTREAM_ROOT" ]] \
    || { mi50_downstream_error "downstream checkout does not exist: $MI50_DOWNSTREAM_ROOT"; return 1; }
  [[ -n "$MI50_DOWNSTREAM_HOOK_PATH" && "$MI50_DOWNSTREAM_HOOK_PATH" != /* ]] \
    || { mi50_downstream_error "downstream hook path must be relative to its checkout"; return 1; }
  case "/$MI50_DOWNSTREAM_HOOK_PATH/" in
    */../*|*/./*|*//*)
      mi50_downstream_error "downstream hook path contains an unsafe path component: $MI50_DOWNSTREAM_HOOK_PATH"
      return 1
      ;;
  esac

  root_real=$(cd -- "$MI50_DOWNSTREAM_ROOT" && pwd -P) \
    || { mi50_downstream_error "cannot resolve downstream checkout: $MI50_DOWNSTREAM_ROOT"; return 1; }
  top_real=$(git -C "$root_real" rev-parse --show-toplevel 2>/dev/null) \
    || { mi50_downstream_error "downstream root is not a Git worktree: $root_real"; return 1; }
  top_real=$(cd -- "$top_real" && pwd -P) \
    || { mi50_downstream_error "cannot resolve downstream Git worktree root"; return 1; }
  [[ "$top_real" == "$root_real" ]] \
    || { mi50_downstream_error "MI50_DOWNSTREAM_ROOT must be the checkout root, not a nested path"; return 1; }

  commit=$(git -C "$root_real" rev-parse HEAD 2>/dev/null) \
    || { mi50_downstream_error "cannot resolve downstream HEAD"; return 1; }
  [[ "$commit" == "$MI50_DOWNSTREAM_COMMIT" ]] \
    || { mi50_downstream_error "downstream HEAD $commit does not match pinned commit $MI50_DOWNSTREAM_COMMIT"; return 1; }

  if [[ -n "$(git -C "$root_real" status --porcelain --untracked-files=all 2>/dev/null)" ]]; then
    mi50_downstream_error "downstream checkout is dirty; commit or remove local changes before image assembly"
    return 1
  fi

  remote=$(git -C "$root_real" remote get-url origin 2>/dev/null) \
    || { mi50_downstream_error "downstream checkout has no origin remote"; return 1; }
  [[ "$remote" == "$MI50_DOWNSTREAM_REPOSITORY" ]] \
    || { mi50_downstream_error "origin URL '$remote' does not match declared repository '$MI50_DOWNSTREAM_REPOSITORY'"; return 1; }

  hook_real=$(realpath -e -- "$root_real/$MI50_DOWNSTREAM_HOOK_PATH" 2>/dev/null) \
    || { mi50_downstream_error "downstream hook does not exist: $MI50_DOWNSTREAM_HOOK_PATH"; return 1; }
  case "$hook_real" in
    "$root_real"/*) ;;
    *) mi50_downstream_error "downstream hook resolves outside its checkout: $MI50_DOWNSTREAM_HOOK_PATH"; return 1 ;;
  esac
  [[ ! -L "$root_real/$MI50_DOWNSTREAM_HOOK_PATH" && -f "$hook_real" ]] \
    || { mi50_downstream_error "downstream hook must be a regular, non-symlink file"; return 1; }
  git -C "$root_real" ls-files --error-unmatch -- "$MI50_DOWNSTREAM_HOOK_PATH" >/dev/null 2>&1 \
    || { mi50_downstream_error "downstream hook is not tracked by Git: $MI50_DOWNSTREAM_HOOK_PATH"; return 1; }

  digest=$(sha256sum -- "$hook_real" | awk '{print $1}') \
    || { mi50_downstream_error "cannot hash downstream hook"; return 1; }
  [[ "$digest" == "$MI50_DOWNSTREAM_HOOK_SHA256" ]] \
    || { mi50_downstream_error "downstream hook SHA-256 $digest does not match declared hash"; return 1; }
  bash -n "$hook_real" \
    || { mi50_downstream_error "downstream hook has invalid Bash syntax"; return 1; }

  if (( payload_present == ${#payload_fields[@]} )); then
    [[ "$MI50_DOWNSTREAM_PAYLOAD_PATH" == /* ]] \
      || { mi50_downstream_error "downstream payload path must be absolute"; return 1; }
    [[ "$MI50_DOWNSTREAM_PAYLOAD_PATH" != *  printf '[mi50-downstream] validated %s @ %s (%s)\n' \
    "$MI50_DOWNSTREAM_ID" "$MI50_DOWNSTREAM_COMMIT" "$MI50_DOWNSTREAM_HOOK_SHA256"
}
\\n'* && -f "$MI50_DOWNSTREAM_PAYLOAD_PATH" && ! -L "$MI50_DOWNSTREAM_PAYLOAD_PATH" ]] \
      || { mi50_downstream_error "downstream payload must be a regular, non-symlink file"; return 1; }
    [[ "$MI50_DOWNSTREAM_PAYLOAD_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$ ]] \
      || { mi50_downstream_error "invalid downstream payload filename: $MI50_DOWNSTREAM_PAYLOAD_NAME"; return 1; }
    [[ "$MI50_DOWNSTREAM_PAYLOAD_SHA256" =~ ^[0-9a-f]{64}$ ]] \
      || { mi50_downstream_error "downstream payload SHA-256 must be 64 lowercase hex characters"; return 1; }
    payload_real=$(realpath -e -- "$MI50_DOWNSTREAM_PAYLOAD_PATH" 2>/dev/null) \
      || { mi50_downstream_error "cannot resolve downstream payload: $MI50_DOWNSTREAM_PAYLOAD_PATH"; return 1; }
    payload_digest=$(sha256sum -- "$payload_real" | awk '{print $1}') \
      || { mi50_downstream_error "cannot hash downstream payload"; return 1; }
    [[ "$payload_digest" == "$MI50_DOWNSTREAM_PAYLOAD_SHA256" ]] \
      || { mi50_downstream_error "downstream payload SHA-256 $payload_digest does not match declared hash"; return 1; }
    MI50_DOWNSTREAM_PAYLOAD_ABS=$payload_real
  else
    MI50_DOWNSTREAM_PAYLOAD_ABS=
  fi

  MI50_DOWNSTREAM_ENABLED=1
  MI50_DOWNSTREAM_ROOT_RESOLVED=$root_real
  MI50_DOWNSTREAM_HOOK_ABS=$hook_real
  export MI50_DOWNSTREAM_ENABLED MI50_DOWNSTREAM_ROOT_RESOLVED MI50_DOWNSTREAM_HOOK_ABS MI50_DOWNSTREAM_PAYLOAD_ABS
  printf '[mi50-downstream] validated %s @ %s (%s)\n' \
    "$MI50_DOWNSTREAM_ID" "$MI50_DOWNSTREAM_COMMIT" "$MI50_DOWNSTREAM_HOOK_SHA256"
}
