#!/usr/bin/env bash
# Tests for quectel-usbnet. No hardware needed: the AT conversation runs against
# a fake modem on a pty (tests/fake_modem.py), and everything that would touch
# sysfs, ModemManager or the journal is only checked on its refusal paths. The
# uplink manager is tested in tests/uplink.sh against fake nmcli, ip and ping.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TOOL="$HERE/../quectel-usbnet"
failures=0
checks=0

ok() {
  checks=$((checks + 1))
  echo "ok   $1"
}

fail() {
  checks=$((checks + 1))
  failures=$((failures + 1))
  echo "FAIL $1" >&2
  [ $# -lt 2 ] || echo "     $2" >&2
}

expect_eq() {
  if [ "$2" = "$3" ]; then
    ok "$1"
  else
    fail "$1" "wanted '$3', got '$2'"
  fi
}

expect_contains() {
  if [[ $2 == *"$3"* ]]; then
    ok "$1"
  else
    fail "$1" "'$3' not found in: $2"
  fi
}

# shellcheck source-path=SCRIPTDIR/..
# shellcheck source=quectel-usbnet
source "$TOOL"

# Privileged initialization is callable in this unprivileged test process.
secure_result=$(
  export MMCLI=/tmp/unsafe USB_SYSFS=/tmp/unsafe RECOVER_SLEEP=/tmp/unsafe XDG_RUNTIME_DIR=/tmp/unsafe QUECTEL_CGROUP_FILE=/tmp/unsafe
  secure_environment
  printf '%s|%s|%s|%s|%s' "$MMCLI" "${USB_SYSFS-unset}" "${RECOVER_SLEEP-unset}" "$XDG_RUNTIME_DIR" "${QUECTEL_CGROUP_FILE-unset}"
)
expect_eq "privileged environment ignores command and path overrides" "$secure_result" '/usr/bin/mmcli|unset|/usr/bin/sleep|/run/user/0|unset'

root_result=$(MMCLI=/tmp/unsafe bash -c 'source <(sed "s/\[ \"\$EUID\" -eq 0 \]/[ 0 -eq 0 ]/" "$1"); printf "%s" "$MMCLI"' _ "$TOOL")
expect_eq "root entry ignores command overrides" "$root_result" '/usr/bin/mmcli'
entry_result=$(MMCLI=/tmp/unsafe USB_SYSFS=/tmp/unsafe bash -c 'source "$1" recover --from-hook; printf "%s|%s" "$MMCLI" "$USB_SYSFS"' _ "$TOOL")
expect_eq "hook entry ignores command and root overrides" "$entry_result" '/usr/bin/mmcli|/sys/bus/usb/devices'

# --- mode mapping -----------------------------------------------------------
expect_eq "qmi maps to 0" "$(mode_to_value qmi)" 0
expect_eq "rmnet is an alias for qmi" "$(mode_to_value RMNET)" 0
expect_eq "ecm maps to 1" "$(mode_to_value ecm)" 1
expect_eq "mbim maps to 2" "$(mode_to_value mbim)" 2
expect_eq "a bare number passes through" "$(mode_to_value 3)" 3
if mode_to_value nonsense >/dev/null; then
  fail "an unknown mode is refused"
else
  ok "an unknown mode is refused"
fi
expect_eq "0 names qmi" "$(value_to_name 0)" qmi
expect_eq "2 names mbim" "$(value_to_name 2)" mbim
expect_eq "mbim expects cdc_mbim" "$(expected_driver 2)" cdc_mbim
expect_eq "qmi expects qmi_wwan" "$(expected_driver 0)" qmi_wwan
expect_eq "qmi_wwan reads as qmi" "$(driver_to_mode qmi_wwan)" qmi

# --- response parsing -------------------------------------------------------
expect_eq "parse_usbnet reads a CRLF response" \
  "$(printf '+QCFG: "usbnet",2\r\n\r\nOK\r\n' | parse_usbnet)" 2
expect_eq "parse_usbnet reads a spaced response" \
  "$(printf '+QCFG: "usbnet", 0\r\nOK\r\n' | parse_usbnet)" 0
expect_eq "parse_usbnet prints nothing on ERROR" \
  "$(printf 'ERROR\r\n' | parse_usbnet)" ""

# --- the AT conversation, against the fake modem ----------------------------
tmp=$(mktemp -d)
pty_file="$tmp/pty"
python3 -I "$HERE/fake_modem.py" >"$pty_file" &
fake_pid=$!
cleanup() {
  kill "$fake_pid" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT
for _ in $(seq 1 50); do
  [ -s "$pty_file" ] && break
  sleep 0.1
done
port=$(head -n 1 "$pty_file")
[ -n "$port" ] || {
  echo "fake modem did not start" >&2
  exit 1
}

reply=$(at_cmd "$port" ATI)
expect_contains "ATI is answered by something that says Quectel" "$reply" Quectel
expect_contains "ATI reports the revision" "$reply" "Revision: EM160RGLAUR02A07M4G"
expect_eq "the fake modem starts in MBIM" \
  "$(at_cmd "$port" 'AT+QCFG="usbnet"' | parse_usbnet)" 2
reply=$(at_cmd "$port" 'AT+QCFG="usbnet",0')
expect_contains "setting the mode is acknowledged" "$reply" OK
expect_eq "the new mode reads back" \
  "$(at_cmd "$port" 'AT+QCFG="usbnet"' | parse_usbnet)" 0
reply=$(at_cmd "$port" 'AT+NOPE')
expect_contains "an unknown command is an ERROR, not a hang" "$reply" ERROR
if at_cmd /nonexistent/tty ATI >/dev/null 2>&1; then
  fail "a missing port is an error"
else
  ok "a missing port is an error"
fi

# --- finding the AT ports through a symlinked device directory --------------
# /sys/bus/usb/devices/4-4 is a symlink; a plain `find` on it prints nothing.
mkdir -p "$tmp/real/4-4/4-4:1.2/ttyUSB2/tty" "$tmp/real/4-4/4-4:1.3/ttyUSB3/tty" "$tmp/devices"
ln -s "$tmp/real/4-4" "$tmp/devices/4-4"
expect_eq "device_ttys follows the symlinked device directory" \
  "$(device_ttys "$tmp/devices/4-4" | xargs -n1 basename | tr '\n' ' ')" "ttyUSB2 ttyUSB3 "

# --- explicit port validation ------------------------------------------------
DEV_ROOT="$tmp/dev"
TTY_SYSFS="$tmp/tty-class"
USB_SYSFS="$tmp/port-usb"
mkdir -p "$DEV_ROOT" "$TTY_SYSFS/ttyUSB0" "$TTY_SYSFS/ttyUSB1" "$USB_SYSFS/7-2/iface" "$USB_SYSFS/8-1/iface"
printf 2c7c >"$USB_SYSFS/7-2/idVendor"
printf 0620 >"$USB_SYSFS/7-2/idProduct"
printf 2c7c >"$USB_SYSFS/8-1/idVendor"
printf 0620 >"$USB_SYSFS/8-1/idProduct"
touch "$DEV_ROOT/ttyUSB0" "$DEV_ROOT/ttyUSB1" "$DEV_ROOT/ttyUSB2"
ln -s "$USB_SYSFS/7-2/iface" "$TTY_SYSFS/ttyUSB0/device"
ln -s "$USB_SYSFS/8-1/iface" "$TTY_SYSFS/ttyUSB1/device"
ln -s /etc/passwd "$DEV_ROOT/ttyUSB3"
port_is_character() { [[ $1 == "$DEV_ROOT/ttyUSB0" || $1 == "$DEV_ROOT/ttyUSB1" ]]; }
for bad in /etc/passwd "$DEV_ROOT/ttyUSB3" "$DEV_ROOT/ttyUSB2" "$DEV_ROOT/ttyUSB1"; do
  if validate_port "$bad" "$USB_SYSFS/7-2" >/dev/null 2>&1; then
    fail "reject invalid port $bad"
  else
    ok "reject invalid port $bad"
  fi
done
if validate_port "$DEV_ROOT/ttyUSB0" "$USB_SYSFS/7-2" >/dev/null 2>&1; then
  ok "accept selected device port"
else
  fail "accept selected device port"
fi
# Repoint the original symlink immediately after validation; cmd_set must use
# the canonical path that passed validation for its AT command.
ln -s "$DEV_ROOT/ttyUSB0" "$DEV_ROOT/selected"
(
  id() { [ "$1" = -u ] && echo 0; }
  quectel_devices() { echo "$USB_SYSFS/7-2"; }
  mm_active() { return 1; }
  at_cmd() {
    printf '%s' "$1" >"$tmp/validated-port"
    printf '+QCFG: "usbnet",0\nOK\n'
  }
  eval "$(declare -f validate_port | sed '1s/validate_port/validate_port_original/')"
  validate_port() {
    validate_port_original "$@" || return 1
    ln -sfn "$DEV_ROOT/ttyUSB1" "$DEV_ROOT/selected"
  }
  cmd_set qmi --port "$DEV_ROOT/selected" >/dev/null
)
expect_eq "set uses the validated port after the symlink changes" "$(cat "$tmp/validated-port")" "$DEV_ROOT/ttyUSB0"
unset -f port_is_character

# --- recover: the escalating ladder, against stub nmcli/mmcli/systemctl -------
# Every external command goes through a seam (NMCLI, MMCLI, SYSTEMCTL, USB_SYSFS,
# RECOVER_SLEEP, SLEEP_HOOK_DIR) or an overridable function (is_root, reexec_root,
# sysfs_write, at_cmd, find_at_port), so nothing here touches real hardware,
# services or sysfs. The stub keeps its state in files under $STATE.
STATE="$tmp/state"
STUB_LOG="$tmp/stub.log"
export STATE STUB_LOG
stubdir="$tmp/stubs"
mkdir -p "$stubdir"
cat >"$stubdir/stub" <<'STUB'
#!/usr/bin/env bash
# One stub for nmcli, mmcli and systemctl. $STATE/fixed_by names the rung that
# makes the system healthy; $STATE/listed says a (broken) modem is already listed.
name=$(basename "$0")
echo "$name $*" >>"$STUB_LOG"
fixed_by=$(cat "$STATE/fixed_by" 2>/dev/null || true)
fix() { [ "$fixed_by" = "$1" ] && touch "$STATE/healthy"; return 0; }
case "$name $*" in
  "nmcli radio wwan on")
    fix radio
    ;;
  "nmcli device set cdc-wdm0 managed yes")
    touch "$STATE/managed"
    ;;
  "nmcli device connect cdc-wdm0")
    [ -e "$STATE/managed" ] && [ -e "$STATE/mm_ok" ] && fix manage
    ;;
  "nmcli -t -f DEVICE,TYPE,STATE device")
    echo "wlan0:wifi:connected"
    if [ -e "$STATE/healthy" ]; then
      echo "cdc-wdm0:gsm:connected"
    elif [ -e "$STATE/nm_state" ]; then
      echo "cdc-wdm0:gsm:$(cat "$STATE/nm_state")"
    else
      echo "cdc-wdm0:gsm:unavailable"
    fi
    ;;
  "mmcli -L")
    if [ -e "$STATE/absent" ]; then
      # a modem object that appears only after N listings (a late object)
      c=$(cat "$STATE/lcount" 2>/dev/null || echo 0)
      if [ "$c" -lt "$(cat "$STATE/absent")" ]; then
        echo $((c + 1)) >"$STATE/lcount"
        echo "No modems were found" >&2
        exit 0
      fi
      touch "$STATE/listed"
    fi
    if [ -e "$STATE/healthy" ] || [ -e "$STATE/listed" ]; then
      echo "    /org/freedesktop/ModemManager1/Modem/22 [Quectel] EM160R-GL"
    else
      echo "No modems were found" >&2
    fi
    ;;
  "mmcli -m 22 -K")
    if [ -e "$STATE/mm_unreadable" ]; then
      exit 1
    elif [ -e "$STATE/enabled" ] || [ -e "$STATE/healthy" ]; then
      echo "modem.generic.state                      : enabled"
    elif [ -e "$STATE/mm_state" ]; then
      echo "modem.generic.state                      : $(cat "$STATE/mm_state")"
    else
      echo "modem.generic.state                      : disabled"
    fi
    ;;
  "mmcli -m 22 --enable")
    touch "$STATE/enabled" "$STATE/mm_ok"
    fix enable
    ;;
  "systemctl restart ModemManager")
    fix restart
    ;;
  "systemctl start ModemManager")
    [ -e "$STATE/cfun_done" ] && fix cfun
    ;;
  "systemctl is-active --quiet ModemManager") ;;
  "systemctl stop ModemManager") ;;
  *) exit 1 ;;
esac
exit 0
STUB
chmod +x "$stubdir/stub"
for n in nmcli mmcli systemctl; do ln -sf stub "$stubdir/$n"; done
export NMCLI="$stubdir/nmcli" MMCLI="$stubdir/mmcli" SYSTEMCTL="$stubdir/systemctl"
export RECOVER_SLEEP=true RECOVER_MM_WAIT=3 RECOVER_NM_WAIT=2

# A fake sysfs: the modem under a bus path the code must not hardcode, another
# Quectel product that must be left alone, and an unrelated vendor.
export USB_SYSFS="$tmp/usb"
mkdir -p "$USB_SYSFS/7-2" "$USB_SYSFS/3-1" "$USB_SYSFS/1-1" "$USB_SYSFS/7-2:1.4"
echo 2c7c >"$USB_SYSFS/7-2/idVendor"
echo 0620 >"$USB_SYSFS/7-2/idProduct"
echo 1 >"$USB_SYSFS/7-2/authorized"
echo 2c7c >"$USB_SYSFS/3-1/idVendor"
echo 0125 >"$USB_SYSFS/3-1/idProduct"
echo 8087 >"$USB_SYSFS/1-1/idVendor"
echo 0a2b >"$USB_SYSFS/1-1/idProduct"

QUECTEL_CGROUP_FILE="$tmp/cgroup"
printf '%s\n' '0::/system.slice/quectel-usbnet-resume.service' >"$QUECTEL_CGROUP_FILE"
ROOT_UID=$(id -u)
LOCK_DIR="$tmp/recover-lock"
LOCK_FILE="$LOCK_DIR/quectel-usbnet-recover.lock"
mkdir -p "$LOCK_DIR"
chmod 755 "$LOCK_DIR"
eval "$(declare -f validate_port | sed '1s/validate_port/validate_port_real/')"
validate_port() {
  VALIDATED_PORT=$1
  return 0
}
is_root() { [ "${TEST_ROOT:-yes}" = yes ]; }
reexec_root() { echo "REEXEC $*"; }
sysfs_write() {
  echo "sysfs_write $1 $2" >>"$STUB_LOG"
  [ "$1" = 1 ] && [ "$(cat "$STATE/fixed_by" 2>/dev/null)" = authorized ] && touch "$STATE/healthy"
  [ "$1" = 0 ] && [[ $2 == */disable ]] && [ "$(cat "$STATE/fixed_by" 2>/dev/null)" = portpower ] && touch "$STATE/healthy"
  [[ $2 == */bind ]] && [[ $2 != */unbind ]] && [ "$(cat "$STATE/fixed_by" 2>/dev/null)" = rebind ] && touch "$STATE/healthy"
  return 0
}
at_cmd() {
  echo "at_cmd $2" >>"$STUB_LOG"
  [ "$2" = "AT+CFUN=1,1" ] && touch "$STATE/cfun_done"
  echo OK
}
find_at_port() { echo /dev/ttyFAKE; }

# scenario FIXED_BY [listed]: reset the stub, name the rung that heals it.
scenario() {
  rm -rf "$STATE"
  mkdir -p "$STATE"
  : >"$STUB_LOG"
  echo "$1" >"$STATE/fixed_by"
  [ "${2:-}" = listed ] && touch "$STATE/listed"
  return 0
}
run_recover() {
  set +e
  out=$(cmd_recover "$@" 2>&1)
  code=$?
  set -e
}
calls() { cat "$STUB_LOG"; }
expect_called() { expect_contains "$1" "$(calls)" "$2"; }
expect_not_called() {
  if [[ $(calls) == *"$2"* ]]; then fail "$1" "'$2' was called: $(calls)"; else ok "$1"; fi
}

scenario none listed
: >"$LOCK_FILE"
chmod 600 "$LOCK_FILE"
(
  flock -x 8
  touch "$tmp/held"
  while [ ! -e "$tmp/unhold" ]; do sleep 0.1; done
) 8>"$LOCK_FILE" &
lock_pid=$!
for _ in $(seq 1 50); do
  [ -e "$tmp/held" ] && break
  sleep 0.1
done
run_recover --from 3
expect_eq "held lock refuses manual recovery" "$code" 1
expect_contains "held lock explains refusal" "$out" "recovery already running"
expect_eq "held lock runs no rung" "$(calls)" ""
run_recover --from-hook
expect_eq "held lock skips hook successfully" "$code" 0
expect_contains "held lock reports hook message" "$out" "recovery already running; this resume does nothing"
touch "$tmp/unhold"
wait "$lock_pid"
rm -f "$LOCK_FILE"
ln -s "$tmp/lock-target" "$LOCK_FILE"
run_recover --from 3
expect_eq "symlink lock refuses recovery" "$code" 1
expect_eq "symlink lock runs no rung" "$(calls)" ""
rm -f "$LOCK_FILE"
: >"$LOCK_FILE"
chmod 644 "$LOCK_FILE"
run_recover --from 3
expect_eq "public lock refuses recovery" "$code" 1
rm -f "$LOCK_FILE"
: >"$LOCK_FILE"
chmod 600 "$LOCK_FILE"
eval "$(declare -f root_safe | sed '1s/root_safe/root_safe_original/')"
root_safe() { [ "$1" = "$LOCK_DIR" ] || root_safe_original "$@"; }
ROOT_UID=99999
run_recover --from 3
expect_eq "foreign lock owner refuses recovery" "$code" 1
ROOT_UID=$(id -u)
unset -f root_safe
eval "$(declare -f root_safe_original | sed '1s/root_safe_original/root_safe/')"
unset -f root_safe_original
rm -f "$LOCK_FILE"
scenario none listed
(
  validate_port() { validate_port_real "$@"; }
  port_is_character() { [ "$1" = "$DEV_ROOT/ttyUSB0" ]; }
  mkdir -p "$USB_SYSFS/7-2/iface" "$TTY_SYSFS/ttyUSB0"
  ln -sfn "$USB_SYSFS/7-2/iface" "$TTY_SYSFS/ttyUSB0/device"
  rm -f "$DEV_ROOT/ttyUSB0"
  touch "$DEV_ROOT/ttyUSB0"
  find_at_port() {
    validate_port "$DEV_ROOT/ttyUSB0" "$1" || return 1
    rm -f "$DEV_ROOT/ttyUSB0"
    ln -s /etc/passwd "$DEV_ROOT/ttyUSB0"
    echo "$DEV_ROOT/ttyUSB0"
  }
  run_recover --from 5 --yes
  expect_contains "changed port refuses AT reset" "$out" "port no longer validates"
  expect_not_called "changed port sends no state-changing AT" "at_cmd AT+CFUN"
)
scenario none listed
touch "$STATE/healthy"
run_recover
expect_eq "already healthy: exits 0" "$code" 0
expect_not_called "already healthy: radio untouched" "radio wwan on"
expect_not_called "already healthy: ModemManager not restarted" "restart"

scenario radio listed
run_recover
expect_eq "rung 1 (wwan radio on) heals: exit 0" "$code" 0
expect_called "rung 1 turns the wwan radio on" "nmcli radio wwan on"
expect_not_called "rung 1 stops the ladder before enable" "--enable"
expect_not_called "rung 1 stops the ladder before the restart" "restart"
expect_contains "rung 1 prints what it did" "$out" "nmcli radio wwan on"
expect_contains "rung 1 prints the observed result" "$out" "recovered"

scenario enable listed
run_recover
expect_eq "rung 2 (mmcli --enable) heals: exit 0" "$code" 0
expect_called "rung 2 enables the disabled modem by its index" "mmcli -m 22 --enable"
expect_not_called "rung 2 stops the ladder before the restart" "restart"

scenario enable listed
touch "$STATE/enabled"
run_recover
expect_not_called "rung 2 does not enable a modem that is already enabled" "--enable"

scenario restart
run_recover
expect_eq "rung 3 (restart ModemManager) heals: exit 0" "$code" 0
expect_called "rung 3 restarts ModemManager" "systemctl restart ModemManager"
expect_not_called "rung 3 stops the ladder before sysfs" "sysfs_write"
expect_contains "rung 3 reports the modem appeared" "$out" "recovered"

scenario authorized
run_recover
expect_eq "rung 4 (authorized 0/1) heals: exit 0" "$code" 0
expect_eq "rung 4 toggles authorized 0 then 1 on the 2c7c:0620 device only" \
  "$(grep '^sysfs_write' "$STUB_LOG" | tr '\n' ';')" \
  "sysfs_write 0 $USB_SYSFS/7-2/authorized;sysfs_write 1 $USB_SYSFS/7-2/authorized;"
expect_not_called "rung 4 stops the ladder before the AT reset" "at_cmd"

scenario none
run_recover
expect_eq "nothing heals: exit 1" "$code" 1
expect_contains "nothing heals: the AT reset is only offered, not sent" "$out" "AT+CFUN=1,1"
expect_not_called "no --yes and no terminal: the modem is not reset" "at_cmd AT+CFUN"
expect_contains "nothing heals: says what to do next" "$out" "not recovered"

scenario cfun
run_recover --yes
expect_eq "rung 5 (AT+CFUN=1,1 with --yes) heals: exit 0" "$code" 0
expect_called "rung 5 resets the modem on the AT port" "at_cmd AT+CFUN=1,1"
expect_called "rung 5 stops ModemManager first" "systemctl stop ModemManager"
expect_called "rung 5 starts ModemManager again" "systemctl start ModemManager"

scenario none listed
TEST_ROOT=no run_recover
expect_contains "not root at rung 3: re-executes through a privilege helper" "$out" "REEXEC"
expect_contains "the re-exec resumes at rung 3, not rung 1" "$out" "--from 3"
expect_called "rungs 1 and 2 ran unprivileged first" "nmcli radio wwan on"
expect_not_called "nothing privileged ran before the re-exec" "restart"
expect_contains "the root message is clear" "$out" "need root"

scenario restart
run_recover --from 3
expect_not_called "--from 3 skips the radio rung" "radio wwan on"
expect_called "--from 3 still restarts ModemManager" "restart ModemManager"

scenario none
run_recover --dry-run
expect_eq "dry run exits 0" "$code" 0
expect_eq "dry run runs no external command" "$(calls)" ""
for want in "nmcli radio wwan on" "mmcli" "restart ModemManager" "authorized" "AT+CFUN=1,1" "nothing will be touched"; do
  expect_contains "dry run lists: $want" "$out" "$want"
done

# A device that never reappears must not hang the loop: the cap is the guard.
scenario none
RECOVER_MM_WAIT=2 run_recover
expect_eq "bounded waits: a modem that never comes back ends in exit 1" "$code" 1

# --- health: a listed modem is not enough (issue #34) ---------------------------
# listed but disabled, and NetworkManager has the device unmanaged: not healthy.
scenario none listed
echo unmanaged >"$STATE/nm_state"
run_recover --dry-run
expect_contains "dry run names the NetworkManager manage step" "$out" "managed yes"
scenario none listed
echo unmanaged >"$STATE/nm_state"
if rc_healthy; then fail "a disabled modem with an unmanaged device is not healthy"; else ok "a disabled modem with an unmanaged device is not healthy"; fi
# the sequence from the failed resume: the object appears late, disabled, and the
# device is unmanaged. Rung 2 enables it, then asks NetworkManager to manage it.
scenario manage
echo 3 >"$STATE/absent"
echo unmanaged >"$STATE/nm_state"
run_recover </dev/null
expect_eq "late disabled modem with an unmanaged device: recovered, exit 0" "$code" 0
expect_called "the modem is enabled" "mmcli -m 22 --enable"
expect_called "NetworkManager is asked to manage the device" "nmcli device set cdc-wdm0 managed yes"
expect_called "NetworkManager is asked to reconnect the device" "nmcli device connect cdc-wdm0"
expect_not_called "the manage step avoids the heavier rungs: no ModemManager restart" "restart ModemManager"
expect_not_called "the manage step avoids the heavier rungs: no sysfs write" "sysfs_write"
# an unmanaged device with a modem that is not working is left alone (nothing to manage yet)
scenario none listed
echo failed >"$STATE/mm_state"
echo unmanaged >"$STATE/nm_state"
run_recover </dev/null
expect_not_called "unmanaged device but the modem is not working: no manage attempt" "managed yes"
# a device name that is not cdc-wdmN never reaches nmcli
saved_nm_states=$(declare -f nm_wwan_states)
nm_wwan_states() { echo "cdc-wdm0;evil unmanaged"; }
scenario none listed
echo enabled >"$STATE/mm_state"
run_recover --from 2 </dev/null
expect_not_called "a odd device name is never passed to nmcli device set" "device set"
eval "$saved_nm_states"
# registered and connected modems stay healthy: nothing is touched
for st in registered connected enabled searching connecting; do
  scenario none listed
  echo "$st" >"$STATE/mm_state"
  echo connected >"$STATE/nm_state"
  run_recover </dev/null
  expect_eq "a $st modem is healthy: exit 0" "$code" 0
  expect_contains "a $st modem is healthy: says so" "$out" "already healthy"
  expect_not_called "a $st modem is left alone: no radio toggle" "radio wwan on"
  expect_not_called "a $st modem is left alone: no enable" "--enable"
  expect_not_called "a $st modem is left alone: no manage" "managed yes"
done
# an unknown, failed or unreadable state is not healthy, and the ladder stays bounded
for st in failed unknown locked initializing; do
  scenario none listed
  echo "$st" >"$STATE/mm_state"
  echo connected >"$STATE/nm_state"
  run_recover </dev/null
  expect_eq "a $st modem is not healthy and nothing heals it: bounded, exit 1" "$code" 1
  expect_called "a $st modem makes the ladder act" "radio wwan on"
done
scenario none listed
touch "$STATE/mm_unreadable"
echo connected >"$STATE/nm_state"
run_recover </dev/null
expect_eq "an unreadable modem state is not healthy: exit 1" "$code" 1
expect_called "an unreadable modem state makes the ladder act" "radio wwan on"
# NetworkManager unmanaged alone is enough to act, even with a working modem state
scenario manage listed
echo enabled >"$STATE/mm_state"
touch "$STATE/mm_ok"
echo unmanaged >"$STATE/nm_state"
run_recover </dev/null
expect_eq "an enabled modem with an unmanaged device is recovered by the manage step" "$code" 0
expect_called "an enabled modem with an unmanaged device: manage then connect" "nmcli device connect cdc-wdm0"
# a late modem object in hook mode: the retry loop finds it without the heavy rungs
scenario none
echo 5 >"$STATE/absent"
echo connected >"$STATE/nm_state"
echo registered >"$STATE/mm_state"
run_recover --from-hook </dev/null
expect_eq "hook mode: a modem object that appears late is found: exit 0" "$code" 0
expect_not_called "hook mode: the late object needs no ModemManager restart" "restart ModemManager"
expect_not_called "hook mode: the late object needs no AT reset" "at_cmd"
scenario none
echo 400 >"$STATE/absent"
RECOVER_HOOK_ITER=3 run_recover --from-hook </dev/null
expect_eq "hook mode: a modem object that never appears ends in exit 1" "$code" 1
# status says what recover would do
scenario none listed
echo unmanaged >"$STATE/nm_state"
out=$(status_health_lines 2>&1)
expect_contains "status shows the modem state" "$out" "modem 22 disabled"
expect_contains "status says recover would act" "$out" "would act"
scenario none listed
echo registered >"$STATE/mm_state"
echo connected >"$STATE/nm_state"
out=$(status_health_lines 2>&1)
expect_contains "status says a registered modem is healthy" "$out" "would find this healthy"

# --- rung 4b: USB port power cycle, found by VID:PID through sysfs -------------
export USB_DRIVERS="$tmp/usbdrivers"
mkdir -p "$USB_DRIVERS/usb"
# A hub port with a power control: the modem is 7-2, so root hub usb7, port 2.
mkdir -p "$USB_SYSFS/usb7/usb7:1.0/usb7-port2"
echo 0 >"$USB_SYSFS/usb7/usb7:1.0/usb7-port2/disable"
scenario portpower
run_recover
expect_eq "rung 4b (hub port disable/enable) heals: exit 0" "$code" 0
expect_eq "rung 4b cycles the port of the 2c7c:0620 device only, after rung 4" \
  "$(grep '^sysfs_write' "$STUB_LOG" | tr '\n' ';')" \
  "sysfs_write 0 $USB_SYSFS/7-2/authorized;sysfs_write 1 $USB_SYSFS/7-2/authorized;sysfs_write 1 $USB_SYSFS/usb7/usb7:1.0/usb7-port2/disable;sysfs_write 0 $USB_SYSFS/usb7/usb7:1.0/usb7-port2/disable;"
expect_not_called "rung 4b stops the ladder before the AT reset" "at_cmd"
# No per-port power: fall back to unbinding and binding the device's driver.
rm -rf "$USB_SYSFS/usb7"
ln -s "$USB_DRIVERS/usb" "$USB_SYSFS/7-2/driver"
scenario rebind
run_recover
expect_eq "rung 4b (driver unbind/bind) heals: exit 0" "$code" 0
expect_contains "rung 4b says it has no per-port power here" "$out" "no per-port power control"
expect_eq "rung 4b unbinds then binds the device by name" \
  "$(grep -E '^sysfs_write 7-2 ' "$STUB_LOG" | tr '\n' ';')" \
  "sysfs_write 7-2 $USB_DRIVERS/usb/unbind;sysfs_write 7-2 $USB_DRIVERS/usb/bind;"
# Neither: say so, do nothing, and the ladder goes on.
rm -f "$USB_SYSFS/7-2/driver"
scenario none
run_recover --from 4
expect_contains "rung 4b with no port power and no driver says it did nothing" "$out" "nothing was power cycled"
expect_eq "rung 4b with no way to cycle writes nothing but the rung 4 toggle" \
  "$(grep -c '^sysfs_write' "$STUB_LOG")" 2

# --- rung 4b guards, with the real checks in front of a recording sysfs_write --
# These tests keep the production guards in the path: sysfs_write only records.
mkfake_modem() {
  rm -rf "$USB_SYSFS/7-2"
  mkdir -p "$USB_SYSFS/7-2" "$USB_SYSFS/7-2:1.4"
  echo 2c7c >"$USB_SYSFS/7-2/idVendor"
  echo 0620 >"$USB_SYSFS/7-2/idProduct"
  echo 1 >"$USB_SYSFS/7-2/authorized"
}
rung4b_writes() { grep -E '^sysfs_write .*(/disable|/unbind|/bind)$' "$STUB_LOG" | tr '\n' ';' || true; }
mkdir -p "$USB_SYSFS/usb7/usb7:1.0/usb7-port2"
# a symlinked disable control is refused (not followed)
echo 0 >"$tmp/symlink-target"
ln -s "$tmp/symlink-target" "$USB_SYSFS/usb7/usb7:1.0/usb7-port2/disable"
scenario none
run_recover --from 4 </dev/null
expect_eq "rung 4b refuses a symlinked disable control" "$(rung4b_writes)" ""
expect_eq "rung 4b leaves the symlink target alone" "$(cat "$tmp/symlink-target")" 0
rm -rf "$USB_SYSFS/usb7"
# bad driver names are refused
for badtarget in "$tmp/drv/bad name" "$tmp/drv/.." 'a;b' "$tmp/drv/x\$y" "$tmp/drv/-x y"; do
  ln -sfn "$badtarget" "$USB_SYSFS/7-2/driver"
  scenario none
  run_recover --from 4 </dev/null
  expect_eq "rung 4b refuses the driver name '$(basename "$badtarget")'" "$(rung4b_writes)" ""
done
rm -f "$USB_SYSFS/7-2/driver"
# the identity is read again just before the write: VID/PID changed after discovery
saved_recover_devices=$(declare -f recover_devices)
recover_devices() {
  echo 0125 >"$USB_SYSFS/7-2/idProduct"
  echo "$USB_SYSFS/7-2"
}
mkdir -p "$USB_SYSFS/usb7/usb7:1.0/usb7-port2"
echo 0 >"$USB_SYSFS/usb7/usb7:1.0/usb7-port2/disable"
scenario none
run_recover --from 4 </dev/null
expect_eq "rung 4b re-checks the identity before a port write" "$(rung4b_writes)" ""
expect_contains "rung 4b says the device no longer matches" "$out" "no longer reports"
rm -rf "$USB_SYSFS/usb7"
ln -s "$USB_DRIVERS/usb" "$USB_SYSFS/7-2/driver"
scenario none
run_recover --from 4 </dev/null
expect_eq "rung 4b re-checks the identity before an unbind" "$(rung4b_writes)" ""
eval "$saved_recover_devices"
echo 0620 >"$USB_SYSFS/7-2/idProduct"
# the bus name is reused by another device between unbind and bind
saved_sysfs_write=$(declare -f sysfs_write)
sysfs_write() {
  echo "sysfs_write $1 $2" >>"$STUB_LOG"
  [[ $2 == */unbind ]] && echo 0125 >"$USB_SYSFS/7-2/idProduct"
  return 0
}
scenario none
run_recover --from 4 </dev/null
expect_eq "rung 4b unbinds, then refuses to bind a replacement device" \
  "$(rung4b_writes)" "sysfs_write 7-2 $USB_DRIVERS/usb/unbind;"
expect_contains "rung 4b says it is a different device" "$out" "different device"
# ... but the same name gone entirely is allowed to bind (nothing to harm)
sysfs_write() {
  echo "sysfs_write $1 $2" >>"$STUB_LOG"
  [[ $2 == */unbind ]] && rm -rf "$USB_SYSFS/7-2"
  return 0
}
echo 0620 >"$USB_SYSFS/7-2/idProduct"
scenario none
run_recover --from 4 </dev/null
expect_eq "rung 4b binds again when the device is gone" \
  "$(rung4b_writes)" "sysfs_write 7-2 $USB_DRIVERS/usb/unbind;sysfs_write 7-2 $USB_DRIVERS/usb/bind;"
eval "$saved_sysfs_write"
mkfake_modem

# --- rung 4 guards: the authorized writes are not filtered out -----------------
authorized_writes() { grep -E '^sysfs_write .*/authorized$' "$STUB_LOG" | tr '\n' ';' || true; }
rung4_saved_rd=$(declare -f recover_devices)
rung4_saved_sw=$(declare -f sysfs_write)
# identity changed after discovery, before the first write
recover_devices() {
  echo 0125 >"$USB_SYSFS/7-2/idProduct"
  echo "$USB_SYSFS/7-2"
}
scenario none
run_recover --from 4 </dev/null
expect_eq "rung 4 writes no authorized value when the identity changed after discovery" "$(authorized_writes)" ""
expect_contains "rung 4 says the device no longer matches" "$out" "no longer reports"
eval "$rung4_saved_rd"
echo 0620 >"$USB_SYSFS/7-2/idProduct"
# identity changed between the 0 and the 1 write
sysfs_write() {
  echo "sysfs_write $1 $2" >>"$STUB_LOG"
  [[ $2 == */authorized && $1 == 0 ]] && echo 0125 >"$USB_SYSFS/7-2/idProduct"
  return 0
}
scenario none
run_recover --from 4 </dev/null
expect_eq "rung 4 does not write authorized 1 to a replacement device" \
  "$(authorized_writes)" "sysfs_write 0 $USB_SYSFS/7-2/authorized;"
expect_contains "rung 4 says it is a different device" "$out" "different device"
# gone between the writes: authorize again is still written
sysfs_write() {
  echo "sysfs_write $1 $2" >>"$STUB_LOG"
  [[ $2 == */authorized && $1 == 0 ]] && rm -rf "$USB_SYSFS/7-2"
  return 0
}
echo 0620 >"$USB_SYSFS/7-2/idProduct"
scenario none
run_recover --from 4 </dev/null
expect_eq "rung 4 still authorizes again when the device is gone" \
  "$(authorized_writes)" "sysfs_write 0 $USB_SYSFS/7-2/authorized;sysfs_write 1 $USB_SYSFS/7-2/authorized;"
eval "$rung4_saved_sw"
mkfake_modem

# --- rung 5 and the hook: no terminal needed with --from-hook ------------------
scenario cfun
run_recover --from-hook </dev/null
expect_eq "hook mode reaches rung 5 without a terminal or --yes: exit 0" "$code" 0
expect_called "hook mode sends AT+CFUN=1,1" "at_cmd AT+CFUN=1,1"
expect_contains "hook mode logs each step" "$out" "hook: step"
expect_contains "hook mode logs the rung that healed it" "$out" "hook: healthy after rung 5"
scenario cfun
run_recover </dev/null
expect_eq "a manual run with no terminal and no --yes does not heal at rung 5" "$code" 1
expect_not_called "a manual run with no terminal and no --yes does not send AT+CFUN" "at_cmd AT+CFUN"
scenario restart
run_recover --from-hook </dev/null
expect_eq "hook mode stops at the first rung that heals: exit 0" "$code" 0
expect_not_called "hook mode does not climb past a healing rung" "sysfs_write"
expect_not_called "hook mode does not reset the modem when a lower rung heals" "at_cmd"
# Guards the root and exact unit-cgroup check before dry-run or any rung.
scenario none listed
printf '%s\n' '0::/system.slice/not-quectel-usbnet-resume.service' >"$QUECTEL_CGROUP_FILE"
for args in '--from-hook' '--from-hook --from 5' '--from-hook --dry-run'; do
  # Intentional word splitting supplies the individual options.
  # shellcheck disable=SC2086
  run_recover $args
  expect_eq "outside hook unit ($args) is refused" "$code" 1
  expect_contains "outside hook unit ($args) explains refusal" "$out" "requires root in the quectel-usbnet-resume.service cgroup"
  expect_eq "outside hook unit ($args) runs no rung" "$(calls)" ""
done
printf '%s\n' '0::/system.slice/quectel-usbnet-resume.service' >"$QUECTEL_CGROUP_FILE"
scenario none listed
TEST_ROOT=no run_recover --from-hook
expect_eq "non-root hook mode is refused" "$code" 1
expect_contains "non-root hook mode explains refusal" "$out" "requires root in the quectel-usbnet-resume.service cgroup"
expect_eq "non-root hook mode runs no rung" "$(calls)" ""
# Bounded retry: the cap and the deadline stop the climb.
scenario none
RECOVER_HOOK_ITER=2 run_recover --from-hook </dev/null
expect_eq "hook retry cap: a modem that never comes back ends in exit 1" "$code" 1
expect_called "hook retry cap: rung 1 ran" "nmcli radio wwan on"
expect_not_called "hook retry cap: rung 3 did not run past the cap of 2" "restart ModemManager"
expect_not_called "hook retry cap: the AT reset did not run past the cap" "at_cmd"
expect_contains "hook retry cap: says it stopped" "$out" "rung cap 2 reached"
scenario none
RECOVER_HOOK_DEADLINE=0 run_recover --from-hook </dev/null
expect_eq "hook deadline: no rung starts after the deadline" "$code" 1
expect_not_called "hook deadline: nothing ran" "nmcli radio"
# A late enumeration: the modem shows up during the wait after a rung.
cat >"$stubdir/latesleep" <<'LS'
#!/usr/bin/env bash
[ "$1" = 77 ] && touch "$STATE/healthy"
exit 0
LS
chmod +x "$stubdir/latesleep"
scenario none
RECOVER_SLEEP="$stubdir/latesleep" RECOVER_HOOK_GAP=77 run_recover --from-hook </dev/null
expect_eq "hook retry: a modem that enumerates late is found by the re-check" "$code" 0
expect_contains "hook retry: says it was a late enumeration" "$out" "late enumeration"
expect_not_called "hook retry: the late modem stops the climb before rung 2" "mmcli -m 22 --enable"

# --- install-resume-hook: opt-in only, and never a user-writable path ---------
# The hook runs as root after every resume. It must point at a root-owned copy
# of the tool, never at the source tree or anything under $HOME. The tests stand
# in for "root" with the current user by reassigning ROOT_UID/ROOT_GID, and for
# /usr with directories under $tmp.
# Model the system-owned chain above the test sandbox; keep every sandbox
# component real so mode changes exercise the ancestry walk.
export Q38_SANDBOX="$tmp"
cat >"$tmp/q38-find" <<'FIND'
#!/bin/sh
case $1 in
  "$Q38_SANDBOX"|"$Q38_SANDBOX"/*) exec /usr/bin/find "$@" ;;
  *) if [ "$3" = 0 ] && [ "$5" = d ] && [ "$7" != 99999 ]; then printf '%s\n' "$1"; else exec /usr/bin/find "$@"; fi ;;
esac
FIND
chmod +x "$tmp/q38-find"
find() { "$tmp/q38-find" "$@"; }
export SLEEP_HOOK_DIR="$tmp/chain/sleep" LIBEXEC_DIR="$tmp/chain/libexec"
ROOT_UID=$(id -u)
ROOT_GID=$(id -g)
export QUECTEL_LOCK_DIR="$tmp/run"
LOCK_DIR="$QUECTEL_LOCK_DIR"
LOCK_FILE="$LOCK_DIR/quectel-usbnet-recover.lock"
mkdir -p "$SLEEP_HOOK_DIR" "$LIBEXEC_DIR" "$LOCK_DIR"
chmod 755 "$tmp/chain" "$SLEEP_HOOK_DIR" "$LIBEXEC_DIR" "$LOCK_DIR"
installed_files() { find "$SLEEP_HOOK_DIR" "$LIBEXEC_DIR" -mindepth 1; }
set +e
out=$(cmd_install_resume_hook --dry-run --tool "$HOME/src/quectel-usbnet/quectel-usbnet" 2>&1)
code=$?
set -e
expect_eq "install dry run exits 0" "$code" 0
expect_contains "install dry run shows the hook" "$out" "timeout"
expect_contains "install dry run names the root-owned copy" "$out" "$LIBEXEC_DIR/quectel-usbnet"
if [[ $out == *"$HOME"* ]]; then fail "the dry-run hook never mentions \$HOME"; else ok "the dry-run hook never mentions \$HOME"; fi
expect_eq "install dry run writes nothing" "$(installed_files)" ""
expect_eq "no other command installs a hook or a copy" \
  "$(
    cmd_status >/dev/null 2>&1 || true
    cmd_recover --dry-run >/dev/null 2>&1
    installed_files
  )" ""

# Exercise source checks, including the root-owned sticky /tmp ancestor.
sticky_source_dir=$(mktemp -d /tmp/q38-source.XXXXXX)
printf 'safe source\n' >"$sticky_source_dir/tool"
chmod 644 "$sticky_source_dir/tool"
source_root_uid=$(stat -c %u /)
source_user_uid=$(id -u)
for parent_mode in sticky nonsticky; do
  if /usr/bin/python3 - "$PWD/quectel-usbnet" "$sticky_source_dir/tool" "$tmp/source-copy" "$source_user_uid" "$(id -g)" "$parent_mode" <<'PY'
import os, stat, sys
script, source, destination, uid, gid, mode = sys.argv[1:]
code = open(script).read().split("<<'PYCODE'", 1)[1].split('\nPYCODE', 1)[0]
original = os.fstat
tmp_stat = os.stat('/tmp')
root_stat = os.stat('/')
def fake_fstat(fd):
    info = original(fd)
    if (info.st_dev, info.st_ino) == (root_stat.st_dev, root_stat.st_ino):
        values = list(info)
        values[stat.ST_UID] = 0
        return os.stat_result(values)
    if (info.st_dev, info.st_ino) == (tmp_stat.st_dev, tmp_stat.st_ino):
        values = list(info)
        values[stat.ST_UID] = 0
        values[stat.ST_MODE] = (info.st_mode | 0o002 | stat.S_ISVTX) if mode == 'sticky' else ((info.st_mode | 0o002) & ~stat.S_ISVTX)
        return os.stat_result(values)
    return info
os.fstat = fake_fstat
sys.argv = ['-', source, destination, uid, uid, gid, uid]
exec(code)
PY
  then result=accepted; else result=refused; fi
  if [[ $parent_mode == sticky && $result == accepted ]] || [[ $parent_mode == nonsticky && $result == refused ]]; then ok "uid-0-owned $parent_mode other-writable parent is $result"; else fail "uid-0-owned $parent_mode other-writable parent is $result"; fi
done
rm -rf "$sticky_source_dir"
source_test_dir=$(mktemp -d "$PWD/.q38-source.XXXXXX")
trap 'rm -rf "$source_test_dir"; cleanup' EXIT
printf 'safe source\n' >"$source_test_dir/tool"
chmod 644 "$source_test_dir/tool"
if trusted_source_copy "$source_test_dir/tool" "$tmp/source-copy" "$source_root_uid" "$source_user_uid"; then ok "trusted user-owned source is accepted"; else fail "trusted user-owned source is accepted"; fi
chmod 664 "$source_test_dir/tool"
if (trusted_source_copy "$source_test_dir/tool" "$tmp/source-copy" "$source_root_uid" "$source_user_uid") >/dev/null 2>&1; then fail "group-writable source is refused"; else ok "group-writable source is refused"; fi
chmod 644 "$source_test_dir/tool"
out=$(trusted_source_copy "$source_test_dir/tool" "$tmp/source-copy" "$source_root_uid" 123456 2>&1) || true
expect_contains "source owned by another user is refused" "$out" "unsafe source file"
chmod 707 "$source_test_dir"
if (trusted_source_copy "$source_test_dir/tool" "$tmp/source-copy" "$source_root_uid" "$source_user_uid") >/dev/null 2>&1; then fail "other-writable source parent is refused"; else ok "other-writable source parent is refused"; fi
chmod 770 "$source_test_dir"
if (trusted_source_copy "$source_test_dir/tool" "$tmp/source-copy" "$source_root_uid" "$source_user_uid") >/dev/null 2>&1; then fail "group-writable source parent is refused"; else ok "group-writable source parent is refused"; fi
chmod 700 "$source_test_dir"
# The source tree has safe ancestors. Map the sandbox's
# root-owned ancestors through the same invoking-user path used with sudo.
export SUDO_UID=$source_root_uid
hooktool="$source_test_dir/hooktool"
cat >"$hooktool" <<'HT'
#!/usr/bin/env bash
echo "hook ran: $*" | tee -a "$HOOK_LOG"
HT
chmod 755 "$hooktool"
export HOOK_LOG="$tmp/hook.log" RUN_ARGS="$tmp/run-args" RUN_STATUS="$tmp/run-status"
cat >"$tmp/systemd-run" <<'RUN'
#!/bin/sh
printf '%s\n' "$@" >"$RUN_ARGS"
while [ "$1" != -- ]; do shift; done
shift
"$@"
status=$?
printf '%s\n' "$status" >"$RUN_STATUS"
exit "$status"
RUN
chmod +x "$tmp/systemd-run"
cat >"$tmp/logger" <<'LOGGER'
#!/bin/sh
tee -a "${JOURNAL:-/dev/null}"
LOGGER
chmod +x "$tmp/logger"
prepare_test_hook() {
  sed -e "s|/usr/bin/systemd-run|$tmp/systemd-run|g" \
    -e "s|/usr/bin/logger|$tmp/logger|g" \
    -e "s|find \"|$tmp/q38-find \"|g" \
    -e "s|/usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin|/usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOOK_LOG=$HOOK_LOG RELEASE=${RELEASE:-$tmp/release} TEST_LOCK=$LOCK_FILE|" \
    -e 's/ quectel-usbnet-resume 5 / quectel-usbnet-resume 0 /' "$hook" >"$tmp/test-hook"
  chmod +x "$tmp/test-hook"
}
: >"$HOOK_LOG"
cmd_install_resume_hook --tool "$hooktool" >/dev/null
hook="$SLEEP_HOOK_DIR/quectel-usbnet-recover"
copy="$LIBEXEC_DIR/quectel-usbnet"
if [ -x "$hook" ]; then ok "install writes an executable hook"; else fail "install writes an executable hook"; fi
if [ -x "$copy" ]; then ok "install writes an executable copy of the tool"; else fail "install writes an executable copy of the tool"; fi
expect_eq "the copy is mode 0755" "$(stat -c %a "$copy")" 755
expect_eq "the copy is the given source" "$(cat "$copy")" "$(cat "$hooktool")"
hook_text=$(cat "$hook")
if [[ $hook_text == *QUECTEL_RESUME_* ]]; then fail "generated hook has no resume environment overrides"; else ok "generated hook has no resume environment overrides"; fi
quote_hook=$tmp/quote-hook.sh
hook_text "/tmp/a'b c" >"$quote_hook"
if sh -n "$quote_hook" 2>/dev/null; then ok "a tool path with an apostrophe still gives a valid hook"; else fail "a tool path with an apostrophe still gives a valid hook"; fi
quoted_value=$(sed -n "s/^tool=//p" "$quote_hook" | head -1)
if [ "$(sh -c "eval \"printf %s \$1\"" _ "$quoted_value")" = "/tmp/a'b c" ]; then ok "the quoted tool path round-trips"; else fail "the quoted tool path round-trips"; fi
expect_contains "the hook runs only the root-owned copy" "$hook_text" "tool='$copy'"
for bad in "$hooktool" "$HOME" "$HERE" "$TOOL"; do
  if [[ $hook_text == *"$bad"* ]]; then
    fail "the hook never names a source or user path" "found '$bad'"
  else
    ok "the hook never names a source or user path"
  fi
done
expect_contains "the hook starts bash with a scrubbed environment" "$hook_text" 'timeout 300 /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/bash "$3" recover --from-hook'
chmod 666 "$hooktool"
if (cmd_install_resume_hook --tool "$hooktool") >/dev/null 2>&1; then fail "install refuses an unsafe source"; else ok "install refuses an unsafe source"; fi
chmod 755 "$hooktool"
expect_contains "the hook is time limited" "$hook_text" "timeout"
if printf '%s\n' "$hook_text" | grep -Eq '(^|[[:space:]])&[[:space:]]*$'; then fail "the hook has no bare background operator"; else ok "the hook has no bare background operator"; fi

# Each mode mutation guards the loop that checks grandparents, not just parents.
chmod 775 "$tmp/chain"
if (cmd_install_resume_hook --tool "$hooktool") >/dev/null 2>&1; then fail "install refuses group-writable grandparent"; else ok "install refuses group-writable grandparent"; fi
prepare_test_hook
: >"$HOOK_LOG"
"$tmp/test-hook" post suspend >/dev/null
expect_eq "hook refuses group-writable grandparent" "$(cat "$HOOK_LOG")" ""
chmod 757 "$tmp/chain"
if (cmd_install_resume_hook --tool "$hooktool") >/dev/null 2>&1; then fail "install refuses other-writable grandparent"; else ok "install refuses other-writable grandparent"; fi
chmod 755 "$tmp/chain"
if ancestry_safe "$copy" f; then ok "clean ancestry passes"; else fail "clean ancestry passes"; fi
# Change the ancestor at the delay seam, after the outer check.
cat >"$tmp/q38-sleep" <<'SLEEP'
#!/bin/sh
chmod 775 "$Q38_SANDBOX/chain"
SLEEP
chmod +x "$tmp/q38-sleep"
sed -i "s|sleep \"\$1\"|$tmp/q38-sleep \"\$1\"|" "$tmp/test-hook"
out=$("$tmp/test-hook" post suspend 2>&1)
expect_contains "post-delay unsafe ancestry is logged" "$out" "ancestry is unsafe"
expect_eq "post-delay check refuses execution" "$(cat "$HOOK_LOG")" ""
expect_eq "post-delay unit exits nonzero" "$(cat "$RUN_STATUS")" 1
chmod 755 "$tmp/chain"
prepare_test_hook
"$tmp/test-hook" pre suspend
sleep 0.5
expect_eq "the hook does nothing before suspend" "$(cat "$HOOK_LOG")" ""
hook_output=$("$tmp/test-hook" post suspend)
expect_contains "recovery output reaches the logger" "$hook_output" "hook ran: recover --from-hook"
for _ in $(seq 1 50); do
  [ -s "$HOOK_LOG" ] && break
  sleep 0.1
done
expect_contains "the hook runs recover after resume" "$(cat "$HOOK_LOG")" "hook ran: recover"
expect_contains "runner uses no-block" "$(cat "$RUN_ARGS")" "--no-block"
expect_contains "runner collects the unit" "$(cat "$RUN_ARGS")" "--collect"
expect_contains "runner uses the fixed unit" "$(cat "$RUN_ARGS")" "--unit=quectel-usbnet-resume"
expect_contains "the hook tells recover it is the hook" "$(cat "$HOOK_LOG")" "hook ran: recover --from-hook"
: >"$HOOK_LOG"
sed "s|$tmp/systemd-run|$tmp/missing-runner|" "$tmp/test-hook" >"$tmp/missing-hook"
out=$(sh "$tmp/missing-hook" post suspend 2>&1)
expect_contains "missing runner is refused" "$out" "refusing to run: systemd-run is missing"
expect_eq "missing runner does not recover" "$(cat "$HOOK_LOG")" ""
cat >"$tmp/fail-runner" <<'RUN'
#!/bin/sh
exit 1
RUN
chmod +x "$tmp/fail-runner"
sed "s|$tmp/systemd-run|$tmp/fail-runner|" "$tmp/test-hook" >"$tmp/fail-hook"
out=$(sh "$tmp/fail-hook" post suspend 2>&1)
expect_contains "runner failure is logged as a start failure" "$out" "could not start the recovery unit"
# Wait (bounded) until nothing holds the hook's lock.
wait_lock_free() {
  local i
  for i in $(seq 1 100); do
    flock -n "$LOCK_FILE" true 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}
wait_lock_free || true

# Single flight: a second resume while a recovery is running does nothing, and the
# lock is held by the whole background run, not just until the hook returns.
blocktool="$source_test_dir/blocktool"
cat >"$blocktool" <<'BT'
#!/bin/sh
# quectel-usbnet: read or change the USB network mode
umask 077
exec 9>>"$TEST_LOCK"
if ! flock -n 9; then
  echo "recovery already running; this resume does nothing"
  exit 0
fi
echo "recover started: $*" >>"$HOOK_LOG"
n=0
while [ ! -e "$RELEASE" ] && [ "$n" -lt 150 ]; do
  sleep 0.1
  n=$((n + 1))
done
echo "recover finished" >>"$HOOK_LOG"
BT
chmod 755 "$blocktool"
export RELEASE="$tmp/release" JOURNAL="$tmp/journal"
rm -f "$RELEASE" "$JOURNAL"
: >"$HOOK_LOG"
cmd_install_resume_hook --tool "$blocktool" >/dev/null
prepare_test_hook
"$tmp/test-hook" post suspend &
hook_pid=$!
for _ in $(seq 1 50); do
  grep -q "recover started" "$HOOK_LOG" && break
  sleep 0.1
done
"$tmp/test-hook" post suspend
for _ in $(seq 1 50); do
  [ -s "$JOURNAL" ] && break
  sleep 0.1
done
sleep 0.3
expect_eq "two resumes: exactly one recovery reaches the tool" "$(grep -c 'recover started' "$HOOK_LOG")" 1
expect_eq "two resumes: the second logs one line and does nothing" "$(grep -c 'already running' "$JOURNAL")" 1
set +e
flock -n "$LOCK_FILE" true
code=$?
set -e
expect_eq "the lock is still held while the background recovery runs, after the hook returned" "$code" 1
touch "$RELEASE"
wait "$hook_pid"
for _ in $(seq 1 50); do
  grep -q 'recover finished' "$HOOK_LOG" && break
  sleep 0.1
done
if wait_lock_free; then ok "the lock is released when the recovery ends"; else fail "the lock is released when the recovery ends"; fi
rm -f "$RELEASE"
"$tmp/test-hook" post suspend &
hook_pid=$!
for _ in $(seq 1 50); do
  [ "$(grep -c 'recover started' "$HOOK_LOG")" -ge 2 ] && break
  sleep 0.1
done
expect_eq "a later resume runs again once the lock is free" "$(grep -c 'recover started' "$HOOK_LOG")" 2
touch "$RELEASE"
wait "$hook_pid"
wait_lock_free || true
rm -f "$RELEASE"
cmd_install_resume_hook --tool "$hooktool" >/dev/null
prepare_test_hook

# The hook refuses a copy that something else could have edited.
: >"$HOOK_LOG"
chmod 775 "$copy"
"$tmp/test-hook" post suspend
sleep 0.5
expect_eq "the hook refuses a group-writable copy" "$(cat "$HOOK_LOG")" ""
chmod 757 "$copy"
"$tmp/test-hook" post suspend
sleep 0.5
expect_eq "the hook refuses an other-writable copy" "$(cat "$HOOK_LOG")" ""
chmod 755 "$copy"
chmod 777 "$LIBEXEC_DIR"
"$tmp/test-hook" post suspend
sleep 0.5
expect_eq "the hook refuses a copy in a writable directory" "$(cat "$HOOK_LOG")" ""
chmod 755 "$LIBEXEC_DIR"
mv "$copy" "$copy.real"
ln -s "$copy.real" "$copy"
"$tmp/test-hook" post suspend
sleep 0.5
expect_eq "the hook refuses a symlinked copy" "$(cat "$HOOK_LOG")" ""
rm -f "$copy"
mv "$copy.real" "$copy"
# the stand-in owner is the current user; a different owner is refused too
sed -i "s/ROOT_UID=$ROOT_UID/ROOT_UID=99999/g" "$tmp/test-hook"
"$tmp/test-hook" post suspend
sleep 0.5
expect_eq "the hook refuses a copy with the wrong owner" "$(cat "$HOOK_LOG")" ""

# Re-running the install updates the copy.
cat >"$hooktool" <<'HT'
#!/usr/bin/env bash
echo "hook ran v2: $*" >>"$HOOK_LOG"
HT
cmd_install_resume_hook --tool "$hooktool" >/dev/null
prepare_test_hook
expect_contains "re-running install updates the copy" "$(cat "$copy")" "v2"
"$tmp/test-hook" post suspend
for _ in $(seq 1 50); do
  [ -s "$HOOK_LOG" ] && break
  sleep 0.1
done
expect_contains "the reinstalled hook works again" "$(cat "$HOOK_LOG")" "hook ran v2: recover"

# Refusals: a destination directory others can write, or a foreign file.
chmod 775 "$LIBEXEC_DIR"
set +e
out=$(cmd_install_resume_hook --tool "$hooktool" 2>&1)
code=$?
set -e
expect_eq "install refuses a group-writable destination directory" "$code" 1
expect_contains "the refusal names the directory" "$out" "not safe"
chmod 757 "$LIBEXEC_DIR"
set +e
(cmd_install_resume_hook --tool "$hooktool") >/dev/null 2>&1
code=$?
set -e
expect_eq "install refuses an other-writable destination directory" "$code" 1
chmod 755 "$LIBEXEC_DIR"
set +e
(
  ROOT_UID=99999
  cmd_install_resume_hook --tool "$hooktool"
) >/dev/null 2>&1
code=$?
set -e
expect_eq "install refuses a destination directory that is not root-owned" "$code" 1

rm -f "$hook" "$copy"
echo "# someone else's script" >"$hook"
set +e
out=$(cmd_install_resume_hook --tool "$hooktool" 2>&1)
code=$?
set -e
expect_eq "install refuses to overwrite a hook it did not write" "$code" 1
expect_contains "the refusal says why" "$out" "not written by"
expect_eq "a refused install leaves no copy behind" "$(ls "$LIBEXEC_DIR")" ""
rm -f "$hook"
echo "# someone else's tool" >"$copy"
set +e
(cmd_install_resume_hook --tool "$hooktool") >/dev/null 2>&1
code=$?
set -e
expect_eq "install refuses to overwrite a copy it did not write" "$code" 1
rm -f "$copy"

out=$(TEST_ROOT=no cmd_install_resume_hook --tool "$hooktool" 2>&1)
expect_contains "install without root re-executes through a privilege helper" "$out" "REEXEC"
expect_eq "install without root wrote nothing yet" "$(installed_files)" ""

# --- uninstall-resume-hook: removes only what the installer wrote -------------
# "Wrote" is recognised by the script's own header for the copy and a marker for
# the hook, so a real copy of this script is installed for these checks.
cmd_install_resume_hook --tool "$TOOL" >/dev/null
if [ -e "$hook" ] && [ -e "$copy" ]; then ok "install with the real script writes both files"; else fail "install with the real script writes both files"; fi
# status: is the hook installed, does the copy match this script, is PATH current.
mkdir -p "$tmp/pathok" "$tmp/pathold"
cp "$TOOL" "$tmp/pathok/quectel-usbnet"
echo "# an older build" >"$tmp/pathold/quectel-usbnet"
chmod +x "$tmp/pathok/quectel-usbnet" "$tmp/pathold/quectel-usbnet"
out=$(PATH="$tmp/pathok:$PATH" status_hook_lines 2>&1)
expect_contains "status: hook installed" "$out" "resume hook:   installed"
expect_contains "status: the copy matches by checksum" "$out" "matches this script"
expect_contains "status: tool on PATH is current" "$out" "is current"
out=$(PATH="$tmp/pathold:$PATH" status_hook_lines 2>&1)
expect_contains "status: an older tool on PATH is flagged" "$out" "NOT this script"
echo "# changed" >>"$copy"
out=$(status_hook_lines 2>&1)
expect_contains "status: a changed copy is flagged" "$out" "DIFFERS"
cmd_install_resume_hook --tool "$TOOL" >/dev/null
chmod 0775 "$copy"
out=$(status_hook_lines 2>&1)
expect_contains "status: a group-writable copy is flagged" "$out" "NOT root-owned"
chmod 0755 "$copy"
mkdir -p "$tmp/pathfifo"
mkfifo "$tmp/pathfifo/quectel-usbnet"
chmod +x "$tmp/pathfifo/quectel-usbnet"
set +e
out=$(PATH="$tmp/pathfifo:$PATH" timeout 20 bash -c 'source "$1"; status_hook_lines' _ "$TOOL" 2>&1)
code=$?
set -e
expect_eq "status does not hang on a FIFO named quectel-usbnet in PATH" "$code" 0
expect_contains "status says the FIFO is not hashed" "$out" "not a regular file"
cmd_uninstall_resume_hook >/dev/null
out=$(status_hook_lines 2>&1)
expect_contains "status: hook not installed" "$out" "not installed"
cmd_install_resume_hook --tool "$TOOL" >/dev/null
cmd_uninstall_resume_hook >/dev/null
expect_eq "uninstall removes the hook and the copy" "$(installed_files)" ""
set +e
(cmd_uninstall_resume_hook) >/dev/null 2>&1
code=$?
set -e
expect_eq "uninstall with nothing installed succeeds" "$code" 0
echo "# someone else's script" >"$hook"
echo "# someone else's tool" >"$copy"
cmd_uninstall_resume_hook >/dev/null 2>&1 || true
if [ -e "$hook" ] && [ -e "$copy" ]; then ok "uninstall leaves files it did not write"; else fail "uninstall leaves files it did not write"; fi
rm -f "$hook" "$copy"
out=$(TEST_ROOT=no cmd_uninstall_resume_hook 2>&1)
expect_contains "uninstall without root re-executes through a privilege helper" "$out" "REEXEC"

unset -f find
unset Q38_SANDBOX
unset NMCLI MMCLI SYSTEMCTL USB_DRIVERS USB_SYSFS RECOVER_SLEEP RECOVER_MM_WAIT RECOVER_NM_WAIT SLEEP_HOOK_DIR LIBEXEC_DIR
unset -f is_root reexec_root sysfs_write at_cmd find_at_port
# Put the real implementations back for the command-line checks below.
# shellcheck source=quectel-usbnet
source "$TOOL"

# --- the recover command line -----------------------------------------------
out=$("$TOOL" recover --dry-run 2>&1)
expect_contains "recover --dry-run works from the command line" "$out" "nothing will be touched"
out=$("$TOOL" install-resume-hook --dry-run 2>&1)
expect_contains "install-resume-hook --dry-run works from the command line" "$out" "post"
set +e
"$TOOL" recover --bogus >/dev/null 2>&1
code=$?
set -e
expect_eq "recover with an unknown option exits 2" "$code" 2

# --- the SIM application state, against a fake qmicli ------------------------
# A fake qmicli, systemctl and id go first on PATH. systemctl always reports
# ModemManager as running and logs what it was asked, so the tests can check
# that it was stopped before the power cycle and started again after.
bin="$tmp/bin"
qdir="$tmp/qmi"
mkdir -p "$bin" "$qdir"
cp "$HERE/fake_qmicli" "$bin/qmicli"
cat >"$bin/systemctl" <<SH
#!/usr/bin/env bash
echo "systemctl \$*" >>"$qdir/calls.log"
[ "\$1" != is-active ] || exit 0
SH
printf '#!/usr/bin/env bash\necho 0\n' >"$bin/id"
chmod +x "$bin/systemctl" "$bin/id"
export FAKE_QMI_DIR="$qdir"
export QUECTEL_SIM_OFF_WAIT=0 QUECTEL_SIM_READY_TIMEOUT=2 QUECTEL_SIM_POLL_INTERVAL=0.2
OLD_PATH=$PATH
PATH="$bin:$PATH"

new_scenario() {
  rm -f "$qdir/state" "$qdir/calls.log"
  touch "$qdir/calls.log"
  export FAKE_QMI_SCENARIO=$1
  unset FAKE_QMI_FAIL_OFF
}
calls() { tr '\n' '|' <"$qdir/calls.log"; }

expect_eq "parse_app_state reads a ready card" \
  "$(
    rm -f "$qdir/state"
    FAKE_QMI_SCENARIO=ready qmicli --uim-get-card-status | parse_app_state
  )" ready
expect_eq "parse_app_state reads an illegal card" \
  "$(
    rm -f "$qdir/state"
    FAKE_QMI_SCENARIO=illegal-fixed qmicli --uim-get-card-status | parse_app_state
  )" illegal
expect_eq "parse_app_state ignores a state that is not slot 1 application 1" \
  "$(printf "Slot [2]:\n\tApplication [1]:\n\t\tApplication state: 'ready'\n" | parse_app_state)" ""
expect_eq "parse_app_state prints nothing for garbage" \
  "$(printf 'error: no\n' | parse_app_state)" ""

new_scenario illegal-fixed
out=$(sim_status_lines /dev/fake-wdm)
expect_contains "status reads the SIM through the qmi proxy" "$(calls)" "qmicli -p -d /dev/fake-wdm --uim-get-card-status"
expect_contains "status names the USIM state" "$out" "USIM state:    illegal"
expect_contains "status flags an illegal USIM as wedged" "$out" "WEDGED"
expect_contains "status points at sim-recover" "$out" "sim-recover"
new_scenario ready
out=$(sim_status_lines /dev/fake-wdm)
expect_contains "status shows a ready USIM" "$out" "USIM state:    ready"
case $out in
  *WEDGED*) fail "a ready USIM is not flagged" ;;
  *) ok "a ready USIM is not flagged" ;;
esac

# The recovery tests use the same class and character-device seams as port validation.
DEV_ROOT="$tmp/sim-dev"
WDM_SYSFS="$tmp/wdm-class"
USB_SYSFS="$tmp/sim-usb"
mkdir -p "$DEV_ROOT" "$WDM_SYSFS/cdc-wdm0" "$USB_SYSFS/1-1/iface/usbmisc/cdc-wdm0"
printf 2c7c >"$USB_SYSFS/1-1/idVendor"
printf 0620 >"$USB_SYSFS/1-1/idProduct"
touch "$DEV_ROOT/cdc-wdm0" "$DEV_ROOT/other"
ln -s "$USB_SYSFS/1-1/iface" "$WDM_SYSFS/cdc-wdm0/device"
ln -s "$DEV_ROOT/other" "$DEV_ROOT/cdc-wdm1"
ln -s "$DEV_ROOT/cdc-wdm0" "$DEV_ROOT/selected"
port_is_character() { [[ $1 == "$DEV_ROOT/cdc-wdm0" ]]; }
id() { [ "$1" = -u ] && echo 0; }
SYSTEMCTL="$bin/systemctl"
SIM_OFF_WAIT=0 SIM_READY_TIMEOUT=2 SIM_POLL_INTERVAL=0.2
run_sim() { (cmd_sim_recover "$@"); }

# Guards the USB VID/PID ancestry checks and the validation before any calls.
for ids in '1234 0620' '2c7c 9999'; do
  read -r vid pid <<<"$ids"
  printf '%s' "$vid" >"$USB_SYSFS/1-1/idVendor"
  printf '%s' "$pid" >"$USB_SYSFS/1-1/idProduct"
  new_scenario illegal-fixed
  if run_sim --device "$DEV_ROOT/cdc-wdm0" >"$tmp/out" 2>"$tmp/err"; then
    fail "sim-recover rejects USB identity $ids"
  else
    ok "sim-recover rejects USB identity $ids"
  fi
  expect_eq "rejected USB identity makes no calls" "$(calls)" ""
  expect_contains "rejected USB identity explains refusal" "$(cat "$tmp/err")" "invalid cdc-wdm"
done
printf 2c7c >"$USB_SYSFS/1-1/idVendor"
printf 0620 >"$USB_SYSFS/1-1/idProduct"
# Guards canonical name validation, including a symlink to a different name.
for bad in "$DEV_ROOT/other" "$DEV_ROOT/cdc-wdm1"; do
  new_scenario illegal-fixed
  if run_sim --device "$bad" >"$tmp/out" 2>"$tmp/err"; then
    fail "sim-recover rejects invalid node $bad"
  else
    ok "sim-recover rejects invalid node $bad"
  fi
  expect_eq "invalid node makes no calls" "$(calls)" ""
done
# Guards the nearest-USB-ancestor rule against a nested foreign device.
mkdir -p "$USB_SYSFS/1-1/iface/child/iface"
printf 1234 >"$USB_SYSFS/1-1/iface/child/idVendor"
printf 9999 >"$USB_SYSFS/1-1/iface/child/idProduct"
ln -sfn "$USB_SYSFS/1-1/iface/child/iface" "$WDM_SYSFS/cdc-wdm0/device"
new_scenario illegal-fixed
if run_sim --device "$DEV_ROOT/cdc-wdm0" >"$tmp/out" 2>"$tmp/err"; then
  fail "sim-recover rejects nested foreign USB device"
else
  ok "sim-recover rejects nested foreign USB device"
fi
expect_eq "nested foreign device makes no calls" "$(calls)" ""
ln -sfn "$USB_SYSFS/1-1/iface" "$WDM_SYSFS/cdc-wdm0/device"
# Guards default selection and canonical path use for a valid Quectel node.
new_scenario ready
if run_sim >"$tmp/out" 2>"$tmp/err"; then
  ok "sim-recover accepts the default Quectel node"
else
  fail "sim-recover accepts the default Quectel node" "$(cat "$tmp/err")"
fi
expect_contains "default selection uses the canonical node" "$(calls)" "-d $DEV_ROOT/cdc-wdm0"

# Already ready: say so, change nothing, leave ModemManager alone.
new_scenario ready
set +e
out=$(run_sim --device "$DEV_ROOT/selected" 2>"$tmp/err")
code=$?
set -e
expect_eq "sim-recover on a ready SIM exits 0" "$code" 0
expect_eq "sim-recover on a ready SIM prints one result line" "$out" "sim-recover: ready"
case $(calls) in
  *power-off* | *stop*) fail "a ready SIM is not power cycled" "$(calls)" ;;
  *) ok "a ready SIM is not power cycled" ;;
esac

# Wedged, fixed by a power cycle.
new_scenario illegal-fixed
set +e
out=$(run_sim --device "$DEV_ROOT/selected" 2>"$tmp/err")
code=$?
set -e
expect_eq "sim-recover on a wedged SIM exits 0" "$code" 0
expect_eq "sim-recover reports recovered" "$out" "sim-recover: recovered"
expect_eq "sim-recover stops MM, cycles the SIM, polls, starts MM" \
  "$(calls | sed "s| -p -d $DEV_ROOT/cdc-wdm0||g; s| -d $DEV_ROOT/cdc-wdm0||g; s#systemctl is-active --quiet ModemManager|##g")" \
  "qmicli --uim-get-card-status|systemctl stop ModemManager|qmicli --uim-sim-power-off=1|qmicli --uim-sim-power-on=1|qmicli --uim-get-card-status|systemctl start ModemManager|"

# Wedged and a power cycle does not help: fail loudly, still hand MM back.
new_scenario never
set +e
out=$(run_sim --device "$DEV_ROOT/selected" 2>"$tmp/err")
code=$?
set -e
expect_eq "sim-recover exits 1 when the SIM never becomes ready" "$code" 1
expect_eq "sim-recover reports failed" "$out" "sim-recover: failed"
expect_contains "sim-recover says why on stderr" "$(cat "$tmp/err")" "did not become ready"
expect_contains "ModemManager is started again after a failure" "$(calls)" "systemctl start ModemManager"

# An error half way through: the EXIT trap still starts ModemManager.
new_scenario illegal-fixed
export FAKE_QMI_FAIL_OFF=1
set +e
out=$(run_sim --device "$DEV_ROOT/selected" 2>"$tmp/err")
code=$?
set -e
expect_eq "sim-recover exits 1 when power-off fails" "$code" 1
expect_eq "sim-recover reports failed when power-off fails" "$out" "sim-recover: failed"
expect_contains "ModemManager is started again after a power-off error" "$(calls)" "systemctl start ModemManager"

# The cdc-wdm node is found through the symlinked device directory.
mkdir -p "$tmp/real/4-4/4-4:1.4/usbmisc/cdc-wdm0" "$tmp/devices2"
ln -s "$tmp/real/4-4" "$tmp/devices2/4-4"
expect_eq "device_wdm follows the symlinked device directory" \
  "$(device_wdm "$tmp/devices2/4-4")" "$DEV_ROOT/cdc-wdm0"

unset -f id port_is_character
PATH=$OLD_PATH
unset FAKE_QMI_SCENARIO FAKE_QMI_FAIL_OFF

# --- uplink: one owner of the default routes (#25) ---------------------------
# shellcheck source=tests/uplink.sh
source "$HERE/uplink.sh"

# --- the command line -------------------------------------------------------
out=$("$TOOL" set qmi --dry-run 2>&1)
expect_contains "dry run names the AT command it would send" "$out" 'AT+QCFG="usbnet",0'
expect_contains "dry run says it touches nothing" "$out" "nothing will be touched"
out=$("$TOOL" set mbim --dry-run 2>&1)
expect_contains "dry run for mbim waits for cdc_mbim" "$out" cdc_mbim

set +e
out=$("$TOOL" set bogus 2>&1)
code=$?
set -e
expect_eq "an unknown mode exits 1" "$code" 1
expect_contains "an unknown mode says what is valid" "$out" "qmi, ecm, mbim, rndis"

set +e
"$TOOL" >/dev/null 2>&1
code=$?
set -e
expect_eq "no arguments exits 2 with usage" "$code" 2

expect_eq "--version prints the version" "$("$TOOL" --version)" "quectel-usbnet $VERSION"

echo
echo "$checks checks, $failures failed"
[ "$failures" -eq 0 ]
