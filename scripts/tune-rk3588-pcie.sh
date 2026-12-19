#!/usr/bin/env bash
# Conservative RK3588 host tuning for MI50. Dry-run unless --apply is explicit.
# Deliberately does not alter PCIe MRRS/MPS or configure zram: those require
# topology-specific evidence and a separate memory-budget decision.
set -u

ROOT="${MI50_TUNE_ROOT:-/}"
MODE=dry-run

usage() {
  cat <<'EOF'
Usage: tune-rk3588-pcie.sh [--dry-run | --apply]

Default is --dry-run. --apply changes only:
  * IRQ affinity for interrupt lines explicitly labelled amdgpu, selecting
    the highest-capacity online CPU from sysfs.
  * KSM /sys/kernel/mm/ksm/run (sets it to 1 if the interface exists).

It does not change PCIe MPS/MRRS, generic PCIe IRQs, zram, swappiness,
CPU online state, or persistent configuration. Review irqbalance and
service policy before applying. MI50_TUNE_ROOT is for dry-run fixtures only.
EOF
}

while (($#)); do
  case "$1" in
    --dry-run) MODE=dry-run ;;
    --apply) MODE=apply ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'ERROR: unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if [[ "$ROOT" != / && "$MODE" == apply ]]; then
  echo "ERROR: --apply is forbidden with MI50_TUNE_ROOT; fixture roots are read-only." >&2
  exit 2
fi
if [[ "$MODE" == apply && "$(id -u)" -ne 0 ]]; then
  echo "ERROR: --apply requires root." >&2
  exit 2
fi

say_action() {
  local description=$1 path=$2 value=$3
  if [[ "$MODE" == dry-run ]]; then
    printf '[dry-run] %s: %s=%s\n' "$description" "$path" "$value"
  else
    if [[ ! -w "$path" ]]; then
      printf 'WARN: cannot write %s; skipping %s.\n' "$path" "$description" >&2
      return 1
    fi
    printf '%s\n' "$value" > "$path" || {
      printf 'WARN: write failed for %s (%s).\n' "$description" "$path" >&2
      return 1
    }
    printf '[applied] %s: %s=%s\n' "$description" "$path" "$value"
  fi
}

echo "=== RK3588 / MI50 conservative host tuning ($MODE) ==="

# Fail closed unless a Vega 20 device is actually present in PCI sysfs.
GPU_BDF=""
for device_path in "$ROOT"/sys/bus/pci/devices/*; do
  [[ -r "$device_path/vendor" && -r "$device_path/device" ]] || continue
  vendor=$(cat "$device_path/vendor")
  device=$(cat "$device_path/device")
  case "$vendor:$device" in
    0x1002:0x66a0|0x1002:0x66a1|0x1002:0x66a2|0x1002:0x66a3|0x1002:0x66a7|0x1002:0x66af)
      GPU_BDF=${device_path##*/}
      break
      ;;
  esac
done
if [[ -z "$GPU_BDF" ]]; then
  echo "No supported AMD Vega 20 PCI device found; no host settings changed."
  exit 0
fi
echo "Found Vega 20 device at $GPU_BDF."

ONLINE="$ROOT/sys/devices/system/cpu/online"
CAPACITY_DIR="$ROOT/sys/devices/system/cpu"
TARGET_CPU=""
BEST_CAP=-1
if [[ -r "$ONLINE" ]]; then
  ONLINE_LIST=$(cat "$ONLINE")
  for capfile in "$CAPACITY_DIR"/cpu[0-9]*/cpu_capacity; do
    [[ -r "$capfile" ]] || continue
    cpu_dir=${capfile%/cpu_capacity}
    cpu=${cpu_dir##*cpu}
    if ! awk -v n="$cpu" -v list="$ONLINE_LIST" 'BEGIN {
      count=split(list, ranges, ",");
      for (i=1; i<=count; i++) {
        if (ranges[i] ~ /-/) {
          split(ranges[i], bounds, "-");
          if (n >= bounds[1] && n <= bounds[2]) found=1;
        } else if (n == ranges[i]) found=1;
      }
      exit !found;
    }'; then
      continue
    fi
    capacity=$(cat "$capfile")
    [[ "$capacity" =~ ^[0-9]+$ ]] || continue
    if (( capacity > BEST_CAP || (capacity == BEST_CAP && cpu > TARGET_CPU) )); then
      BEST_CAP=$capacity
      TARGET_CPU=$cpu
    fi
  done
fi

if [[ -n "$TARGET_CPU" ]]; then
  echo "Selected online CPU $TARGET_CPU (capacity $BEST_CAP; discovered from sysfs)."
  IRQ_FILE="$ROOT/proc/interrupts"
  if [[ -r "$IRQ_FILE" ]]; then
    IRQ_LIST=$(awk -F: 'tolower($0) ~ /amdgpu/ { gsub(/[[:space:]]/, "", $1); if ($1 ~ /^[0-9]+$/) print $1 }' "$IRQ_FILE")
    if [[ -n "$IRQ_LIST" ]]; then
      while IFS= read -r irq; do
        [[ -n "$irq" ]] || continue
        affinity="$ROOT/proc/irq/$irq/smp_affinity_list"
        if [[ -e "$affinity" ]]; then
          current=$(cat "$affinity" 2>/dev/null || echo unreadable)
          if [[ "$current" == "$TARGET_CPU" ]]; then
            echo "IRQ $irq already targets CPU $TARGET_CPU."
          else
            say_action "set amdgpu IRQ $irq affinity" "$affinity" "$TARGET_CPU" || true
          fi
        else
          echo "WARN: IRQ $irq has no smp_affinity_list; skipping."
        fi
      done <<< "$IRQ_LIST"
    else
      echo "No amdgpu-labelled IRQs found; no IRQ affinity changed."
    fi
  else
    echo "WARN: /proc/interrupts unavailable; skipping IRQ affinity."
  fi
else
  echo "WARN: no online CPU with a readable cpu_capacity value; skipping IRQ tuning."
fi

KSM_RUN="$ROOT/sys/kernel/mm/ksm/run"
if [[ -r "$KSM_RUN" ]]; then
  KSM_STATE=$(cat "$KSM_RUN")
  if [[ "$KSM_STATE" == 1 ]]; then
    echo "KSM is already enabled."
  else
    say_action "enable KSM" "$KSM_RUN" 1 || true
  fi
else
  echo "KSM interface unavailable; skipping."
fi

if [[ -e "$ROOT/run/irqbalance.pid" ]]; then
  echo "WARN: irqbalance appears active; it may overwrite manual IRQ affinity."
fi

echo "PCIe MPS/MRRS unchanged: endpoint and every upstream bridge must be inspected before selecting safe values."
echo "zram and vm.swappiness unchanged: configure only after measuring the board's memory budget."
echo "Tuning pass complete; this is not a performance or hardware qualification result."
