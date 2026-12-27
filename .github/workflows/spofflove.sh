cat << 'EOF' > softplc.sh
#!/usr/bin/env bash
set -euo pipefail

# Required/tunable scan cycle in milliseconds (must be > 0 and <= 60000)
: "${CYCLE:?CYCLE must be set in milliseconds (e.g., CYCLE=100 ./softplc.sh)}"
THRESHOLD="${THRESHOLD:-80}"          # Raw/scaled sensor limit that triggers braking
RELEASE_THRESHOLD="${RELEASE_THRESHOLD:-$((THRESHOLD - 5))}" # Hysteresis band
DEBOUNCE_SAMPLES="${DEBOUNCE_SAMPLES:-3}"
MAX_CYCLES="${MAX_CYCLES:-0}"         # 0 = run until signal
SENSOR_CMD="${SENSOR_CMD:-}"          # Optional command that prints an integer reading
BRAKE_STATE_FILE="${BRAKE_STATE_FILE:-/tmp/softplc_brake.state}"

BRAKE_ACTIVE=1
TRIP_COUNT=0
CYCLE_INDEX=0

validate_uint_range() {
  local name="$1" val="$2" min="$3" max="$4"
  if [[ ! "$val" =~ ^[0-9]+$ ]]; then
    printf 'error: %s must be an integer (got "%s")\n' "$name" "$val" >&2
    exit 2
  fi
  if (( val < min || val > max )); then
    printf 'error: %s must be between %d and %d (got %d)\n' "$name" "$min" "$max" "$val" >&2
    exit 2
  fi
}

validate_uint_range "CYCLE" "$CYCLE" 1 60000
validate_uint_range "DEBOUNCE_SAMPLES" "$DEBOUNCE_SAMPLES" 1 100
validate_uint_range "MAX_CYCLES" "$MAX_CYCLES" 0 1000000000

if [[ ! "$THRESHOLD" =~ ^-?[0-9]+$ ]] || [[ ! "$RELEASE_THRESHOLD" =~ ^-?[0-9]+$ ]]; then
  printf 'error: THRESHOLD and RELEASE_THRESHOLD must be integers\n' >&2
  exit 2
fi

set_brake() {
  local state="$1" reason="$2"
  BRAKE_ACTIVE="$state"
  # Replace this block with your actual GPIO/sysfs/relay/SocketCAN write.
  printf '%s\n' "$BRAKE_ACTIVE" > "$BRAKE_STATE_FILE"
  printf 'cycle=%d idx=%d brake=%d reason=%s\n' \
    "$CYCLE" "$CYCLE_INDEX" "$BRAKE_ACTIVE" "$reason"
}

read_sensor() {
  local raw
  if [[ -n "$SENSOR_CMD" ]]; then
    raw="$(eval "$SENSOR_CMD" 2>/dev/null)" || return 1
  else
    # Fallback test input; replace with your real sensor source.
    raw="${SIM_SENSOR:-0}"
  fi
  raw="${raw//全部/}"
  raw="$(printf '%s' "$raw" | tr -d '[:space:]')"
  [[ "$raw" =~ ^-?[0-9]+$ ]] || return 1
  printf '%s\n' "$raw"
}

cleanup() {
  local rc=$?
  set_brake 1 "shutdown_or_exit_${rc}" || true
  exit "$rc"
}
trap cleanup INT TERM EXIT

# Engage brake before the first scan completes (fail-safe startup)
set_brake 1 "init_failsafe"

sleep_cycle() {
  # Convert ms to seconds with sub-second precision when available
  if (( CYCLE >= 1000 )); then
    sleep "$(( CYCLE / 1000 )).$(printf '%03d' "$(( CYCLE % 1000 ))")"
  else
    sleep "0.$(printf '%03d' "$CYCLE")"
  fi
}

while true; do
  CYCLE_INDEX=$((CYCLE_INDEX + 1))

  if sensor_val="$(read_sensor)"; then
    if (( sensor_val >= THRESHOLD )); then
      TRIP_COUNT=$((TRIP_COUNT + 1))
      if (( TRIP_COUNT >= DEBOUNCE_SAMPLES )); then
        set_brake 1 "threshold_exceeded(${sensor_val}>=${THRESHOLD})"
      fi
    elif (( sensor_val <= RELEASE_THRESHOLD )); then
      TRIP_COUNT=0
      set_brake 0 "nominal(${sensor_val}<=${RELEASE_THRESHOLD})"
    else
      # Inside hysteresis deadband: keep current brake state without toggling
      printf 'cycle=%d idx=%d brake=%d reason=hysteresis_hold(%s)\n' \
        "$CYCLE" "$CYCLE_INDEX" "$BRAKE_ACTIVE" "$sensor_val"
    fi
  else
    # Unreadable/corrupt sensor -> fail closed
    TRIP_COUNT="$DEBOUNCE_SAMPLES"
    set_brake 1 "sensor_read_error"
  fi

  if (( MAX_CYCLES > 0 && CYCLE_INDEX >= MAX_CYCLES )); then
    break
  fi

  sleep_cycle
done
EOF
chmod +x softplc.sh
