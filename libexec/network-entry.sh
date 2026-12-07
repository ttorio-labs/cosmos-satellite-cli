#!/bin/bash
# The network entry of the machine (spec machine-setup, Entrada a la máquina). launchd runs it, as root, at load and at
# each change of the network configuration; it works out the rules of the pf anchor of Hangar and loads them. Entry
# comes by the cable always, and by the interface of a network only when the pair (Wi-Fi name, or port if wired;
# physical address of the router) is in the list of private networks, and by Nebula's interface when it exists. When
# it cannot read something, it loads the rules of the cable only. "network-entry.sh current" prints the pair of the
# current network, as "name<TAB>address", for the hangar program to save.
set -euo pipefail
# It looks for its commands only in the system's folders, whatever PATH it was started with; the tests put their fake
# commands first through HANGAR_TEST_BIN, which use_test_bin honours only when this is not root.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
use_test_bin
# The pf anchor, under com.apple/ because the pf.conf of macOS already evaluates that one.
readonly ANCHOR="com.apple/250.hangar-entry"
readonly ENTRY_LOCK="$HANGAR_RUN/entry.lock"
# The awk program that prints the kind of hardware port (Wi-Fi, Ethernet) of the port in the variable port.
# shellcheck disable=SC2016 # awk expands $0, $1 and $2, not the shell.
readonly PORT_KIND='/^Hardware Port:/ { kind = $0 } $1 == "Device:" && $2 == port { print kind }'

# The physical address in the same form always: two digits per byte, lower case.
normalized_address() {
  awk -F: '{ for (i = 1; i <= NF; i++) printf "%s%s", (i > 1 ? ":" : ""), (length($i) == 1 ? "0" $i : $i) }' |
    tr 'A-F' 'a-f'
}

# The name of the network of a port: the Wi-Fi's name, or the port's own name when it is wired. Fails when unreadable.
network_name() {
  local hardware name listing
  listing="$(networksetup -listallhardwareports)" || return 1
  hardware="$(printf '%s\n' "$listing" | awk -v port="$1" "$PORT_KIND")"
  if [[ "$hardware" != *Wi-Fi* ]]; then
    printf '%s' "$1"
    return 0
  fi
  # networksetup -getairportnetwork hides the name on recent macOS; the summary of the interface does not, for root.
  name="$(ipconfig getsummary "$1" | sed -n 's/^ *SSID : //p' | head -n 1)"
  [ -n "$name" ] && [ "$name" != '<redacted>' ] || return 1
  printf '%s' "$name"
}

# Prints "port<TAB>name<TAB>address of the router" of the network that the default route uses. Fails when any
# of them is unreadable.
current_network() {
  local route port gateway name address
  route="$(route -n get default)" || return 1
  port="$(printf '%s\n' "$route" | awk '$1 == "interface:" { print $2 }')"
  gateway="$(printf '%s\n' "$route" | awk '$1 == "gateway:" { print $2 }')"
  [ -n "$port" ] && [ -n "$gateway" ] || return 1
  name="$(network_name "$port")" || return 1
  address="$(arp -n "$gateway" | awk '{ print $4 }' | normalized_address)" || return 1
  [[ "$address" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || return 1
  printf '%s\t%s\t%s\n' "$port" "$name" "$address"
}

# Prints "ok" and the ports, besides the cable's, that the rules open: the current network's when it is private, and
# Nebula's. Fails when the list or the network cannot be read.
extra_ports() {
  local list="$HANGAR_ETC/private-networks" ports="" pair port name address nebula cable
  if [ -e "$list" ]; then
    list="$(cat "$list")" || return 1
  else
    list=""
  fi
  pair="$(current_network)" || return 1
  IFS=$'\t' read -r port name address <<<"$pair"
  [ -n "$address" ] || return 1
  # A network that comes in by the cable's port is never private: the cable has its own rule.
  cable="$(option CABLE_PORT)"
  if [ "$port" != "$cable" ] && printf '%s\n' "$list" | grep -qxF "$name"$'\t'"$address"; then
    ports="$port"
  fi
  nebula="$(option NEBULA_INTERFACE)"
  if ifconfig "$nebula" >/dev/null 2>&1; then
    ports="$ports $nebula"
  fi
  printf 'ok %s\n' "$ports"
}

# The rule of the cable, or nothing: only with CABLE_ACCESS on, only on the port of the options and only from the /24
# of the cable's address. It prints nothing when the access is off or the port or the address is not set.
cable_rule() {
  local port address access
  access="$(option CABLE_ACCESS)"
  [ "$access" = on ] || return 0
  port="$(option CABLE_PORT)"
  address="$(option CABLE_ADDRESS)"
  [ -n "$port" ] && [ -n "$address" ] || {
    log "network entry: the cable access is on without a port or an address, so there is no cable door"
    return 0
  }
  printf 'pass in quick on %s inet from %s/24 to any\n' "$port" "${address%.*}.0"
}

# The rules: what the machine started goes out and comes back, the answers and DHCP come in, the rule of the cable
# (the first argument, or an empty one) and the extra ports let in, and nothing else comes in.
write_rules() {
  local cable="$1"
  shift
  printf '%s\n' '# Written by the hangar network entry. Do not edit by hand.' \
    'pass out quick all keep state' 'pass in quick on lo0 all' \
    'pass in quick inet proto icmp all' 'pass in quick inet6 proto icmp6 all' \
    'pass in quick inet proto udp from any port 67 to any port 68' \
    'pass in quick inet6 proto udp from fe80::/10 port 547 to fe80::/10 port 546'
  [ -z "$cable" ] || printf '%s\n' "$cable"
  [ "$#" -eq 0 ] || printf 'pass in quick on %s all\n' "$@"
  printf '%s\n' 'block drop in quick all'
}

# Turns pf on only when it is off: every pfctl -E takes a reference to it that nothing gives back, and this runs every
# minute.
enable_pf() {
  local info
  info="$(pfctl -s info 2>/dev/null)" || info=""
  case "$info" in *'Status: Enabled'*) ;; *) pfctl -E >/dev/null 2>&1 || true ;; esac
}

load_rules() {
  pfctl -a "$ANCHOR" -f "$1" || return 1
  enable_pf
}

# Puts the rules in pf and in the file, unless they are the ones that pf has already. It says whether they changed. The
# file takes the new rules only after pf has loaded them: a run that is cut in between leaves a file that does not say
# "new" while pf still has the old rules.
install_rules() {
  local file="$HANGAR_STATE/entry.rules" loaded=""
  if [ -e "$file" ] && cmp -s "$file.new" "$file"; then
    say 'entry rules unchanged'
    loaded="$(pfctl -a "$ANCHOR" -s rules 2>/dev/null)" || loaded=""
    rm -f "$file.new"
    # Even when nothing changed, pf is turned on again if something turned it off.
    if [ -n "$loaded" ]; then
      enable_pf
      return 0
    fi
    load_rules "$file"
  else
    say 'entry rules changed'
    load_rules "$file.new" || return 1
    mv "$file.new" "$file"
  fi
}

# Two runs at once (the job at load and the direct run of the role) would write the same files. A run that finds a live
# holder leaves the work to it, as the job does; with --wait (the run of the role, which has to do its own work and tell
# if it fails) it waits for the holder for up to HANGAR_LOCK_TRIES seconds and then fails.
lock_entry() {
  # A folder of the locks that is not root's alone ends the run with the rules that are loaded left as they are.
  (check_run_dir) || {
    DONE=yes
    exit 1
  }
  local rc=0
  if [ "$1" = --wait ]; then wait_lock "$ENTRY_LOCK" entry || rc=$?; else take_lock "$ENTRY_LOCK" entry || rc=$?; fi
  [ "$rc" -ne 0 ] || return 0
  DONE=yes
  [ "$rc" -ne 2 ] || die_no_start_time
  [ "$1" != --wait ] || die "the run of the entry that holds the lock did not finish in time"
  return 1
}

# The last resort, when the rules of the file cannot be loaded: a fixed set that lets out what the machine started, the
# answers and DHCP in, and shuts the rest. An empty anchor would leave what the pf.conf of macOS says, which lets
# everything in, so it is flushed only if even this does not load.
flush_unless_done() {
  [ "$DONE" = yes ] && return 0
  if write_rules "" | pfctl -a "$ANCHOR" -f - >/dev/null 2>&1; then
    log "network entry: the fixed minimal rules are loaded as the last resort"
    enable_pf
  else
    log "network entry: not even the minimal rules loaded, so the anchor is flushed"
    pfctl -a "$ANCHOR" -F rules >/dev/null 2>&1 || true
  fi
}

apply_rules() {
  local file="$HANGAR_STATE/entry.rules" ports="" cable=""
  DONE=no
  trap 'flush_unless_done; release_lock "$ENTRY_LOCK"' EXIT
  # Stopped by launchd (the entry job is booted out when a first apply is put back): it leaves no last resort behind.
  trap 'DONE=yes; exit 143' TERM
  mkdir -p "$HANGAR_STATE"
  if ! lock_entry "$1"; then
    # The run that holds the lock does the work, and a last resort here would shut what that run opens.
    DONE=yes
    say 'another run of the entry is in progress; it does the work'
    return 0
  fi
  if ! check_options; then
    log "network entry: the options cannot be read, so no door but the basic ones"
  else
    cable="$(cable_rule)"
    if ports="$(extra_ports)"; then
      ports="${ports#ok}"
    else
      ports=""
      log "network entry: the network or the list cannot be read, so the cable only"
    fi
  fi
  # shellcheck disable=SC2086 # ports are words that pf rules take one by one.
  write_rules "$cable" $ports >"$file.new"
  install_rules && DONE=yes && return 0
  log "network entry: pf did not load the rules, so it tries the cable only"
  write_rules "$cable" >"$file.new"
  install_rules || die "pf did not load any rule of the network entry"
  DONE=yes
}

case "${1:-apply}" in
apply | --wait) apply_rules "${1:-apply}" ;;
current) current_network | cut -f 2- ;;
*) die "network-entry.sh takes apply, --wait or current" ;;
esac
