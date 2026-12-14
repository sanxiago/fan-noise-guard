# fan-noise-guard

A temperature-scaled fan speed watchdog for Dell PowerEdge R-family servers
(iDRAC7/iDRAC8-era) that are unbearably loud because of a third-party PCIe
GPU.

## The problem

If you've dropped a non-Dell-branded GPU (an NVIDIA compute/datacenter card,
for example) into a PowerEdge R-family server, you've probably noticed the
chassis fans jump to a very loud, mostly fixed high speed and stay there.

This isn't a fault — iDRAC manages cooling by reading device thermal sensors
over the backplane. It can't do that for a "not officially supported"
third-party card, so as a conservative safety fallback it stops trying to
respond to actual temperatures and just runs the fans loud and fixed
instead. This is especially relevant if the GPU is a passively-cooled
datacenter card (no fan of its own), since it depends entirely on chassis
airflow and Dell has no way to confirm that airflow is adequate for it.

## The fix

You can put iDRAC's fans into manual mode via IPMI and set a lower, quieter
fixed speed — but that also switches off iDRAC's own thermal response
*entirely*. Nothing will speed the fans back up if temperatures climb.

`fan-noise-guard` is the replacement thermal response: a small daemon that

- polls GPU temperature (`nvidia-smi`) and CPU package temperature
  (`lm-sensors`) on an interval,
- scales fan speed through configurable tiers as temperatures rise, with
  hysteresis so it doesn't chatter between two speeds at a tier boundary,
- and has hard failsafes: any failed/invalid/timed-out sensor read, or
  temperatures crossing a panic ceiling, immediately forces fans to 100%
  and hands control back to iDRAC's automatic mode — and stays there until
  the service is restarted, rather than silently retrying forever.

## Requirements

- A Dell PowerEdge R-family server with iDRAC7 or iDRAC8 (roughly the
  11th–13th generation range) — the raw IPMI OEM commands this uses
  (`0x30 0x30 ...`) are specific to that iDRAC generation. Other Dell
  generations or non-Dell BMCs will need different raw commands; check
  before relying on this.
- `ipmitool`, accessible via the local `/dev/ipmi0` device (root required).
- `nvidia-smi` for GPU temperature (adapt `read_gpu_temp` in the script if
  your GPU vendor's tooling differs, or if you don't have a GPU at all).
- `lm-sensors` (`sensors -u`) for CPU package temperature.
- `systemd`.

## Installation

```bash
sudo cp fan-noise-guard.sh /usr/local/sbin/fan-noise-guard.sh
sudo chmod 755 /usr/local/sbin/fan-noise-guard.sh
sudo cp fan-noise-guard.service /etc/systemd/system/fan-noise-guard.service
sudo systemctl daemon-reload
sudo systemctl enable --now fan-noise-guard.service
sudo systemctl status fan-noise-guard.service
```

Watch it operate:

```bash
sudo journalctl -u fan-noise-guard -f
```

Before installing the service, it's worth dry-running the script directly to
confirm it reads your sensors correctly without touching any hardware:

```bash
DRY_RUN=1 ./fan-noise-guard.sh
```

In dry-run mode every fan command is logged instead of executed.

## Profiles

Set `FAN_PROFILE` to trade noise for thermal headroom. `PANIC_C` (the hard
safety ceiling) is intentionally the same across all profiles — it's a
hardware safety limit, not a comfort preference, so no profile can relax it.

| Profile | Behavior |
|---|---|
| `silent` | Quietest. Tolerates running warmer within each tier before ramping up. |
| `balanced` (default) | Middle ground; the values this project ships with. |
| `performance` | Ramps sooner and harder to keep temps lower, at the cost of more fan noise even under light load. |
| `pi` | Closed-loop control instead of tiers: holds a target temperature. See [The `pi` profile](#the-pi-profile). |

```bash
FAN_PROFILE=silent DRY_RUN=1 ./fan-noise-guard.sh   # try it without touching hardware
```

For the systemd service, set it via an environment file instead of editing
the unit:

```bash
echo "FAN_PROFILE=silent" | sudo tee /etc/default/fan-noise-guard
sudo systemctl restart fan-noise-guard.service
```

An unrecognized `FAN_PROFILE` value fails fast at startup with a clear error
rather than silently falling back to a different profile.

## The `pi` profile

Instead of stepping between tiers, `pi` (PID, despite the name) adjusts the
fan in roughly 1% increments to hold the GPU at `PI_TARGET_C` (default 62°C)
and the CPUs at `PI_CPU_TARGET_C` (default 70°C). Both can be set in
`/etc/default/fan-noise-guard`.

- **PI + derivative:** corrects the temperature error, and reacts to a change
  of 2°C or more across two readings.
- **Power feedforward:** averages the last three GPU power readings and sets a
  minimum fan speed intended to keep the GPU from settling above
  `FF_LIMIT_C`, using the chassis inlet temperature (`ipmitool sdr type
  temperature`, sensor `Inlet Temp`; 30°C is assumed if it can't be read).
- **Integral reset:** about a minute after a load ends, the integral drops to
  its idle value so the fans don't stay high.
- **Backstops:** at least 60% from 75°C and 100% from 78°C. `PANIC_C` applies
  as in every profile. The RPM mismatch warning is off in this profile.

The thermal table (`FF_FAN`/`FF_R`), `PI_IDLE` and the gains were estimated
on one machine: a PowerEdge R730 with a Tesla P40, at a 24-26°C inlet. Treat
them as a starting point on anything else. GPU loads above 200 W and warm
rooms have not been tested, and in a simple model a sustained 250 W can reach
the panic limit.

## Tuning

Each profile's tiers live in `fan-noise-guard.sh`'s `case "$FAN_PROFILE"`
block, alongside the other top-of-file settings:

| Variable | Meaning |
|---|---|
| `POLL_INTERVAL` | Seconds between temperature checks. |
| `READ_TIMEOUT` | Max seconds to wait on a sensor command before treating it as a failed read. |
| `ENTER` / `EXIT` | Per-tier temperature thresholds (°C) for stepping fan speed up / back down. The gap between them is the hysteresis band — widen it if you still see chatter, narrow it for a snappier response. |
| `SPEEDS` | Fan speed percentages corresponding to each tier. |
| `PANIC_C` | Hard ceiling — at/above this, or on any failed read, the watchdog stops trusting itself and hands control to iDRAC. Shared across all profiles. |

The shipped values are conservative starting points, not a guarantee of
safety for your specific hardware — check your components' actual thermal
limits (`sensors` reports `high`/`crit` values for CPU packages; GPU vendors
publish throttle/max operating temperatures) and set `PANIC_C` comfortably
below them.

## Statistics mode

The hand-picked `ENTER`/`EXIT`/`SPEEDS` tiers above are a *bang-bang
controller with hysteresis* — simple and robust, but it can get stuck: a
tier's exit threshold may simply be unreachable at that fan speed for your
specific hardware (this happened during development — a profile's exit
target sat 3°C below what the GPU could actually reach at that speed, so it
never stepped back down, even though nothing was malfunctioning).

Set `STATS_FILE` to log one CSV row per poll — temperature, GPU
utilization/power draw, whole-chassis power draw (leading indicators of heat
generation, available *before* temperature itself moves), CPU load, and the
actual fan RPM read back from the BMC (ground truth, not just the speed
requested):

```bash
STATS_FILE=/var/log/fan-noise-guard/stats.csv ./fan-noise-guard.sh
```

or via the same `/etc/default/fan-noise-guard` environment file used for
`FAN_PROFILE`. It's pure observability — a broken stats write only disables
stats logging for that run (one warning, then silent) and never affects a
fan control decision.

Columns: `ts,profile,panicked,gpu_temp_c,cpu_temp_c,gpu_util_pct,gpu_power_w,chassis_power_w,load1,tier,target_fan_pct,fan_rpm_avg`

`chassis_power_w` is the whole-system draw at the PSU (via the BMC's DCMI
sensor) — it already includes `gpu_power_w`, the two are not additive.

This data is meant for offline analysis, not just record-keeping — it's
what you'd need for actual system identification if you want to graduate
past hand-tuned tiers to a closed-loop controller (the `pi` profile came out
of this). A feedback controller reacting to the measured component
temperature corrects for *any* disturbance that shows up in that reading —
room temp, dust buildup, airflow changes — without needing to know which one
it was. Feedforward acts before the temperature moves, so it does need the
ambient, which `pi` takes from the inlet sensor.

## Safety notes

- **This modifies real fan control on a physical server.** Manual IPMI fan
  control disables iDRAC's own thermal safety response for as long as it's
  active. Don't run this unattended without the watchdog itself running, and
  don't lower `PANIC_C` or the speed tiers below what your hardware actually
  needs to stay cool under full load — verify under real load, not just
  idle, before trusting a configuration.
- If you have a **passively-cooled** GPU (no fan of its own), it depends
  entirely on chassis airflow. Be extra conservative with low-tier fan
  speeds and test under sustained load before leaving a configuration
  unattended.
- The systemd unit's `ExecStopPost` forces automatic control whenever the
  service stops or crashes for any reason, so a dead watchdog can't leave
  fans pinned at a low manual speed with nothing monitoring temperatures.
- The watchdog's failure/panic response is intentionally sticky: it will not
  attempt to re-arm manual control on its own after a panic. A human needs
  to check the logs and restart the service.

## How the fan speed command works

These specific raw IPMI bytes are the commonly documented Dell iDRAC7/8 OEM
extension for manual fan control:

```
ipmitool raw 0x30 0x30 0x01 0x00              # enable manual fan control
ipmitool raw 0x30 0x30 0x02 0xff 0x1e         # set all fans to 0x1e = 30%
ipmitool raw 0x30 0x30 0x01 0x01              # return to automatic control
```

## License

MIT — see [LICENSE](./LICENSE).
