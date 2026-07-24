#!/usr/bin/env bash
# fan-noise-guard.sh
#
# Watchdog for a Dell PowerEdge R-family server's iDRAC manual fan control.
# iDRAC ramps fans to a loud fixed speed because it can't read thermal
# sensors on a third-party PCIe GPU (an NVIDIA card, in the case this was
# built for) — especially painful if that GPU is a passively-cooled
# datacenter card with no fan of its own. Manual IPMI fan control fixes the
# noise but disables iDRAC's own thermal response entirely, so this script
# is the replacement thermal response: it polls CPU/GPU temps and steps fan
# speed up as they rise.
#
# Safety model:
#  - Any failure to read a temperature (probe missing/erroring, hung command,
#    non-numeric output), or a temp >= PANIC_C, immediately (a) blasts fans
#    to 100% manually as a first response that doesn't depend on iDRAC
#    reacting quickly, then (b) hands control back to automatic/dynamic
#    iDRAC control, and STAYS there (does not re-arm manual mode) until this
#    script is restarted, so a human notices instead of the watchdog
#    silently flapping or running blind.
#  - Sensor reads are wrapped in `timeout` so a hung nvidia-smi/sensors call
#    can't block the loop forever with fans stuck at a stale speed — a
#    timeout is treated the same as any other failed read.
#  - The companion systemd unit's ExecStopPost also forces automatic
#    control, so a stopped or crashed watchdog never leaves fans pinned
#    low with nothing minding them.
#  - Requesting a fan speed is only half the loop — temperature is also
#    checked every poll, so the same discipline applies here: the current
#    tier's manual speed command is re-sent every poll, not just once when
#    the tier changes (see the main loop). This is what protects against
#    something silently overriding or dropping the request afterward — e.g.
#    iDRAC re-asserting its own "unsupported PCIe card" cooling floor at
#    boot before our manual-mode command won the race — since the script
#    would otherwise have no way to notice: it only compares its *intended*
#    tier against the last one it set, never the hardware's actual state.
#    Actual RPM is also read back from the BMC every poll and compared
#    against the quietest RPM ever observed at the current tier (see
#    check_fan_rpm), purely to log a WARNING on a sustained mismatch — a
#    missing/failed RPM read just skips that check for the poll, it isn't
#    fatal.
#
# Must run as root (ipmitool needs the raw IPMI device).

set -uo pipefail

IPMI="/usr/bin/ipmitool"
POLL_INTERVAL=10       # seconds between checks
READ_TIMEOUT=5         # max seconds to wait on nvidia-smi/sensors before treating as a failed read
LOG_TAG="fan-noise-guard"
DRY_RUN="${DRY_RUN:-0}"   # DRY_RUN=1 ./fan-noise-guard.sh: log decisions, never touch fans

# Fan-speed verification (see check_fan_rpm): how many polls to wait after a
# tier change before trusting an RPM reading — fans take a few seconds to
# physically spin up/down, so checking immediately would mistake that lag
# for a mismatch. RPM_MISMATCH_RATIO_X10=14 means "more than 1.4x the
# quietest RPM ever seen at this tier" counts as a mismatch worth
# re-asserting over; integer math (x10) since bash has no floats.
RPM_SETTLE_POLLS=3
RPM_MISMATCH_RATIO_X10=14

# STATS_FILE=/path/to/stats.csv ./fan-noise-guard.sh: append one CSV row per
# poll with everything we can measure — temps, GPU load/power, whole-chassis
# power draw (leading indicators of heat generation, available before
# temperature itself moves), and the *actual* fan RPM read back from the BMC
# (ground truth, not just the speed we requested). This is deliberately not
# used for any control decision — it's pure observability, meant as
# system-identification data for evaluating/retuning profiles later. Unset
# (default) disables it entirely with zero overhead.
STATS_FILE="${STATS_FILE:-}"
STATS_HEADER="ts,profile,panicked,gpu_temp_c,cpu_temp_c,gpu_util_pct,gpu_power_w,chassis_power_w,load1,tier,target_fan_pct,fan_rpm_avg"
stats_warned=0

# temp (°C) -> fan speed (%) tiers, evaluated on max(cpu_package, gpu).
# ENTER[i] is the temp at/above which we escalate from tier i to tier i+1.
# EXIT[i] is the temp at/below which we may drop back from tier i+1 to tier
# i. The gap between ENTER and EXIT is hysteresis: it stops the watchdog
# from flapping between two speeds when temp is hovering right at a boundary
# (e.g. bouncing between 44C and 45C), by requiring temp to fall well below
# where it stepped up before stepping back down.
#
# FAN_PROFILE picks which ENTER/EXIT/SPEEDS set to use — it's the only
# thing that trades noise for headroom. PANIC_C is deliberately NOT part of
# a profile: it's the hardware safety ceiling, not a comfort preference, so
# it stays the same no matter which profile is picked.
FAN_PROFILE="${FAN_PROFILE:-balanced}"
case "$FAN_PROFILE" in
  silent)
    # Quietest. Runs warmer within each tier before ramping — fine as long
    # as your components' actual thermal limits leave margin for it.
    #
    # ENTER[0] widened from 50 to 53 (STATS_FILE data, 2026-07-15): once
    # ambient conditions let tier0 (20%) actually get reached, the 45/50
    # band was narrow enough that idle heat soak alone (~50W baseline draw)
    # re-triggered escalation every ~2.5min, producing a steady ~9-10min
    # limit cycle between 20%/30% — not unsafe, just needlessly audible.
    # The wider band damps that cycle without changing anything else.
    ENTER=(53 60 70 78)
    EXIT=(45 55 65 73)
    SPEEDS=(20 30 45 60 85)
    ;;
  balanced)
    ENTER=(45 55 65 75)
    EXIT=(40 50 60 70)
    SPEEDS=(30 40 55 70 90)
    ;;
  performance)
    # Ramps sooner and harder to keep temps lower, at the cost of more fan
    # noise even at idle-ish loads.
    ENTER=(38 46 54 65)
    EXIT=(33 41 49 60)
    SPEEDS=(40 55 70 85 100)
    ;;
  *)
    echo "fan-noise-guard: unknown FAN_PROFILE '${FAN_PROFILE}' (expected: silent, balanced, performance)" >&2
    exit 1
    ;;
esac
PANIC_C=82   # hard ceiling: bail to automatic control and stay there, regardless of profile

last_speed=-1
tier=0   # index into SPEEDS; current committed tier (persists across polls)
panicked=0
panic_log_counter=0
polls_since_tier_change=0
declare -a tier_min_rpm=()   # quietest RPM ever observed at each tier index, learned at runtime

log() {
  logger -t "$LOG_TAG" -- "$*" 2>/dev/null
  echo "$(date '+%F %T') $*"
}

is_valid_temp() {
  # Integers only (optionally negative, though a negative package/GPU temp
  # would itself be implausible sensor garbage worth rejecting too).
  [[ "$1" =~ ^-?[0-9]+$ ]]
}

read_gpu_temp() {
  timeout "$READ_TIMEOUT" nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null | head -n1
}

read_cpu_temp() {
  # Highest "Package id N" temp1_input across all coretemp adapters.
  timeout "$READ_TIMEOUT" sensors -u 2>/dev/null | awk '
    /^Package id [0-9]+:/ { inpkg=1; next }
    inpkg && /_input:/ { print $2; inpkg=0; next }
    /^[A-Za-z]/ { inpkg=0 }
  ' | sort -rn | head -n1 | cut -d. -f1
}

# Average RPM across every "Fan*" SDR entry iDRAC reports — the actual
# physical result, as opposed to the percentage we asked for. Useful since
# speed(%) -> RPM -> airflow -> cooling is not necessarily linear. Unlike
# the stats-only telemetry readers below, this one also feeds
# check_fan_rpm's control decision (re-asserting a commanded speed), so
# treat it as ground truth the same way read_gpu_temp/read_cpu_temp are —
# it just isn't fatal on failure the way a missing temperature is.
read_fan_rpm_avg() {
  timeout "$READ_TIMEOUT" "$IPMI" sdr type fan 2>/dev/null | awk -F'|' '
    {
      gsub(/^[ \t]+|[ \t]+$/, "", $5)
      split($5, a, " ")
      if (a[1] ~ /^[0-9]+$/) { sum += a[1]; n++ }
    }
    END { if (n > 0) printf "%.0f", sum / n }
  '
}

# --- Stats-mode telemetry readers -------------------------------------
# All of these are best-effort and MUST NOT affect control decisions: they
# set `stat_*` globals to blank on any failure instead of erroring, unlike
# the safety-critical read_gpu_temp/read_cpu_temp/read_fan_rpm_avg above. A
# broken telemetry read should never trigger emergency_response — it isn't
# part of the thing keeping the hardware safe, just a bystander recording it.

read_gpu_extra() {
  local out
  out=$(timeout "$READ_TIMEOUT" nvidia-smi --query-gpu=utilization.gpu,power.draw --format=csv,noheader,nounits 2>/dev/null | head -n1)
  stat_gpu_util="$(cut -d',' -f1 <<< "$out" | tr -d ' ')"
  stat_gpu_power="$(cut -d',' -f2 <<< "$out" | tr -d ' ')"
}

read_load1() {
  cut -d' ' -f1 /proc/loadavg 2>/dev/null
}

# Whole-system power draw at the PSU, via the BMC's DCMI sensor — this
# already includes the GPU (and everything else), it is not additive with
# gpu_power_w above.
read_chassis_power() {
  timeout "$READ_TIMEOUT" "$IPMI" dcmi power reading 2>/dev/null | awk '
    /Instantaneous power reading/ { gsub(/[^0-9]/, "", $4); print $4 }
  '
}

log_stats() {
  [[ -z "$STATS_FILE" ]] && return 0
  [[ "$stats_warned" -eq 1 ]] && return 0   # already gave up this run, don't keep retrying every poll
  if [[ ! -f "$STATS_FILE" ]] && ! ( echo "$STATS_HEADER" > "$STATS_FILE" ) 2>/dev/null; then
    log "WARNING: cannot write STATS_FILE='${STATS_FILE}' (permissions? missing directory?) — stats logging disabled for this run"
    stats_warned=1
    return 0
  fi
  read_gpu_extra
  local load1 fanrpm fan_field chassis_power
  load1=$(read_load1)
  fanrpm=$(read_fan_rpm_avg)
  chassis_power=$(read_chassis_power)
  fan_field="$last_speed"
  [[ "$panicked" -eq 1 ]] && fan_field="auto"
  echo "$(date -Iseconds),${FAN_PROFILE},${panicked},${gpu:-},${cpu:-},${stat_gpu_util:-},${stat_gpu_power:-},${chassis_power:-},${load1:-},${tier},${fan_field},${fanrpm:-}" >> "$STATS_FILE" 2>/dev/null
}

set_manual_speed() {
  local pct="$1" hex
  hex=$(printf '0x%02x' "$pct")
  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] would set manual mode + fan speed ${pct}% (${hex})"
    return 0
  fi
  "$IPMI" raw 0x30 0x30 0x01 0x00 >/dev/null \
    && "$IPMI" raw 0x30 0x30 0x02 0xff "$hex" >/dev/null
}

set_automatic() {
  if [[ "$DRY_RUN" == "1" ]]; then
    log "[dry-run] would force automatic/dynamic fan control"
    return 0
  fi
  "$IPMI" raw 0x30 0x30 0x01 0x01 >/dev/null
}

# Shared failure/over-temp response: since we can't be sure *why* things
# went wrong (dead sensor, hung IPMI, dying BMC), don't rely on any single
# recovery path. First force fans to 100% manually — this doesn't depend on
# iDRAC reacting, and manual-mode IPMI commands are the same primitive we've
# been using successfully all along, so it's likely to work even if
# something else is degraded. Then hand off to iDRAC's automatic control as
# the sustained fallback. Sets `panicked=1`, which is sticky: the main loop
# won't attempt to re-arm manual control on its own, so a human has to look
# at the logs and restart the service.
emergency_response() {
  local reason="$1"
  log "PANIC: ${reason} -> forcing fans to 100% and handing off to automatic iDRAC control (sticky; restart service to re-arm)"
  set_manual_speed 100 || log "PANIC: manual 100% speed command also failed, continuing to automatic handoff anyway"
  set_automatic || log "PANIC: automatic control handoff command failed too — iDRAC/IPMI may be unresponsive; check hardware/BMC directly"
  panicked=1
}

# Updates the global `tier` in place based on max temp `t`, using the
# ENTER/EXIT hysteresis bands, then sets the global `step_tier_speed`.
# Escalating can jump multiple tiers in one poll (no reason to delay cooling
# if temp spikes hard); de-escalating naturally happens one tier per poll
# since each EXIT check only fires once temp has dropped below that tier's
# own band.
#
# Must be called directly (not via `$(step_tier ...)`) — command
# substitution forks a subshell, which would silently discard the `tier`
# mutation on return and defeat the hysteresis entirely.
step_tier() {
  local t="$1"
  while (( tier < ${#SPEEDS[@]} - 1 )) && (( t >= ENTER[tier] )); do
    tier=$(( tier + 1 ))
  done
  while (( tier > 0 )) && (( t <= EXIT[tier - 1] )); do
    tier=$(( tier - 1 ))
  done
  step_tier_speed="${SPEEDS[tier]}"
}

# Diagnostic check only — correction happens unconditionally every poll in
# the main loop below (see the comment there for why: a baseline learned
# from a run that's *already* stuck on poll one would never notice its own
# baseline is bad, so this can't be the thing that fixes it). This just
# gives the mismatch a name in the logs: `tier_min_rpm[tier]` is the
# quietest RPM this run has ever measured while committed to this tier, and
# once things have had RPM_SETTLE_POLLS to physically settle, an RPM well
# above that baseline is worth a WARNING even though the unconditional
# re-send is already handling it. Must be called directly (not via
# `$(check_fan_rpm)`), same reason as step_tier: a subshell would discard
# the `tier_min_rpm` mutation.
check_fan_rpm() {
  local rpm
  rpm=$(read_fan_rpm_avg)
  [[ "$rpm" =~ ^[0-9]+$ ]] || return 0   # best-effort: a failed read just skips this poll's check

  if [[ -z "${tier_min_rpm[$tier]:-}" ]] || (( rpm < tier_min_rpm[tier] )); then
    tier_min_rpm[tier]="$rpm"
    return 0
  fi

  if (( polls_since_tier_change >= RPM_SETTLE_POLLS )) \
     && (( rpm * 10 > tier_min_rpm[tier] * RPM_MISMATCH_RATIO_X10 )); then
    log "WARNING: fan speed mismatch: tier ${tier} (target ${target}%) commanded but actual RPM=${rpm} (quietest seen at this tier: ${tier_min_rpm[tier]}) — this poll's re-assert should correct it"
  fi
}

on_signal() {
  log "signal received, restoring automatic fan control before exit"
  set_automatic
  exit 0
}
trap on_signal INT TERM

log "starting (profile=${FAN_PROFILE} dry_run=${DRY_RUN} stats_file=${STATS_FILE:-disabled}): poll=${POLL_INTERVAL}s enter=${ENTER[*]} exit=${EXIT[*]} speeds=${SPEEDS[*]} panic=${PANIC_C}C"

while true; do
  gpu=$(read_gpu_temp)
  cpu=$(read_cpu_temp)

  if [[ "$panicked" -eq 0 ]]; then
    if ! is_valid_temp "$gpu" || ! is_valid_temp "$cpu"; then
      emergency_response "failed to read temps (gpu='${gpu}' cpu='${cpu}') — probe missing, command hung/timed out, or unexpected output"
    else
      max_t=$(( gpu > cpu ? gpu : cpu ))

      if (( max_t >= PANIC_C )); then
        emergency_response "max temp ${max_t}C (gpu=${gpu}C cpu=${cpu}C) >= ${PANIC_C}C"
      else
        step_tier "$max_t"
        target="$step_tier_speed"
        if [[ "$target" != "$last_speed" ]]; then
          log "temp gpu=${gpu}C cpu=${cpu}C max=${max_t}C -> fan speed ${last_speed}% -> ${target}%"
          if set_manual_speed "$target"; then
            last_speed="$target"
            polls_since_tier_change=0
          else
            emergency_response "ipmitool command to set fan speed ${target}% failed"
          fi
        else
          polls_since_tier_change=$(( polls_since_tier_change + 1 ))
          # Backstop: re-send the same command every poll even when nothing
          # changed, the same cadence temperature itself gets re-checked at.
          # This is what actually closes the gap that let fans get stuck at
          # a high floor for two days straight: a command sent exactly once
          # at tier-entry has no way to recover if something (iDRAC's own
          # cooling policy, most likely) silently overrides or drops it
          # afterward — nothing was ever wrong from this script's point of
          # view, because it never checked again. A failed re-send here is
          # logged but not fatal: the tier was already established
          # successfully at least once, so one blip isn't the same
          # emergency as never having established it at all.
          if ! set_manual_speed "$target"; then
            log "WARNING: re-asserting fan speed ${target}% failed (ipmitool) — will retry next poll"
          fi
        fi

        [[ "$panicked" -eq 0 ]] && check_fan_rpm
      fi
    fi
  else
    panic_log_counter=$(( (panic_log_counter + 1) % 30 ))
    if [[ "$panic_log_counter" -eq 0 ]]; then
      log "still in PANIC/automatic-control state; restart the service to re-arm manual control"
    fi
  fi

  log_stats

  sleep "$POLL_INTERVAL"
done
