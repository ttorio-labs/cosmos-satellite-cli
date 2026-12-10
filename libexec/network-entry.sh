#!/bin/bash
# The network entry of the machine (spec machine-setup, Entrada a la máquina). launchd runs it, as root, at load and at
# each change of the network configuration; it classifies the interfaces and loads the rules of the pf anchor of Hangar.
# Entry comes by the direct cable (a port with link-local addresses only) to SSH and Bonjour, by the Wi-Fi that the
# machine shares (bridge100 and on) to its basic services, by the interface of a network only when the pair (Wi-Fi name,
# or port if wired; physical address of the router) is in the list of private networks, and by the interface of Nebula,
# the one utunN that has the address of NEBULA_ADDRESS. Screen Sharing never comes in from a network, and Bonjour never
# goes out to a public one. When it cannot read something, it loads the rules of the direct cable only.
# "network-entry.sh current" prints the pair of the current network, as "name<TAB>address", for the cosmos program to
# save.
set -euo pipefail
# It looks for its commands only in the system's folders, whatever PATH it was started with; the tests put their fake
# commands first through COSMOS_TEST_BIN, which use_test_bin honours only when this is not root.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
use_test_bin
# The pf anchor, under com.apple/ because the pf.conf of macOS already evaluates that one.
readonly ANCHOR="com.apple/250.cosmos-entry"
readonly ENTRY_LOCK="$COSMOS_RUN/entry.lock"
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

# Prints "name<TAB>address of the router" of the network of the port $1 behind the router $2. Fails when unreadable.
network_pair() {
  local name address
  name="$(network_name "$1")" || return 1
  address="$(arp -n "$2" | awk '{ print $4 }' | normalized_address)" || return 1
  [[ "$address" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || return 1
  printf '%s\t%s\n' "$name" "$address"
}

# Prints "port<TAB>name<TAB>address of the router" of the network that the default route uses. Fails when any
# of them is unreadable.
current_network() {
  local route port gateway pair
  route="$(route -n get default)" || return 1
  port="$(printf '%s\n' "$route" | awk '$1 == "interface:" { print $2 }')"
  gateway="$(printf '%s\n' "$route" | awk '$1 == "gateway:" { print $2 }')"
  [ -n "$port" ] && [ -n "$gateway" ] || return 1
  pair="$(network_pair "$port" "$gateway")" || return 1
  printf '%s\t%s\n' "$port" "$pair"
}

# The addresses of a port, as "inet ADDRESS" or "inet6 ADDRESS" lines without the scope. Fails when it cannot be read.
port_addresses() {
  local listing
  listing="$(ifconfig "$1" 2>/dev/null)" || return 1
  printf '%s\n' "$listing" |
    awk '$1 == "inet" || $1 == "inet6" { address = $2; sub(/%.*/, "", address); print $1, address }'
}

# Succeeds when the port has addresses and all of them are link-local (169.254/16, fe80::/10): a cable straight to a
# phone or a tablet, with no router that gave it a lease or a prefix of its own.
only_link_local() {
  local addresses
  addresses="$(port_addresses "$1")" || return 1
  [ -n "$addresses" ] || return 1
  printf '%s\n' "$addresses" | awk '
    !(($1 == "inet" && $2 ~ /^169[.]254[.]/) || ($1 == "inet6" && tolower($2) ~ /^fe[89ab][0-9a-f]:/)) { other = 1 }
    END { exit other }'
}

# The port of the direct cable, or nothing: only with CABLE_ACCESS on, on the port of the options, and only while that
# port has link-local addresses alone. With a router on it, the cable is one more network.
direct_cable() {
  local port access
  access="$(option CABLE_ACCESS)"
  [ "$access" = on ] || return 0
  port="$(option CABLE_PORT)"
  [ -n "$port" ] || {
    log "network entry: the cable access is on without a port, so there is no cable door"
    return 0
  }
  only_link_local "$port" || return 0
  printf '%s' "$port"
}

# The bridges of Internet Sharing with an address of their own (bridge100 and the next ones; bridge0 is the Thunderbolt
# bridge) and the interfaces in them (the Wi-Fi that the devices join, ap1), as "interface/bridge" words: pf may filter
# the packets on the members as well as on the bridge, and the same rules then hold on both. Nothing when the
# interfaces cannot be listed.
sharing_bridges() {
  local names name listing member
  names="$(ifconfig -l 2>/dev/null)" || return 0
  for name in $names; do
    [[ "$name" =~ ^bridge[1-9][0-9]{2,}$ ]] || continue
    listing="$(ifconfig "$name" 2>/dev/null)" || continue
    [[ "$listing" == *$'\tinet '* ]] || continue
    printf '%s/%s ' "$name" "$name"
    for member in $(printf '%s\n' "$listing" | awk '$1 == "member:" { print $2 }'); do
      if [[ "$member" =~ ^[a-z]+[0-9]+$ ]]; then printf '%s/%s ' "$member" "$name"; fi
    done
  done
}

# The addresses of the machine, sorted, on one line. pf reads self once, when the rules load: they carry these in a
# comment, so that a change of them changes the rules and loads them again. Fails when they cannot be read.
own_addresses() {
  local listing
  listing="$(ifconfig -a 2>/dev/null)" || return 1
  printf '%s\n' "$listing" | awk '$1 == "inet" || $1 == "inet6" { print $2 }' | LC_ALL=C sort | tr '\n' ' '
}

# Succeeds when the pair "name<TAB>address" ($2) is in the list of private networks ($1).
private_pair() {
  printf '%s\n' "$1" | grep -qxF "$2"
}

# Adds the port of the cable to PRIVATE when a router on it gives it a network that is marked private, and when it is
# not the network of the default route ($2), which is looked at already. A cable with an address and no router is a
# network that cannot be named: it stays closed. Fails when the router is there and cannot be read.
private_cable() {
  local port gateway pair
  port="$(option CABLE_PORT)"
  [ -n "$port" ] && [ "$port" != "$2" ] && [ "$port" != "$CABLE" ] || return 0
  port_addresses "$port" >/dev/null || return 0
  gateway="$(ipconfig getoption "$port" router 2>/dev/null)" || gateway=""
  [ -n "$gateway" ] || return 0
  pair="$(network_pair "$port" "$gateway")" || return 1
  if private_pair "$1" "$pair"; then PRIVATE="$PRIVATE $port"; fi
}

# The interface of Nebula, or nothing: the only utunN that has the IPv4 address of NEBULA_ADDRESS (spec
# private-network, Nebula como red privada). macOS numbers the tunnels as they start, so a name says nothing of whose
# tunnel it is, and the address does. With the address on no interface, on several or on one that is no utun, or when
# ifconfig does not answer, the door of Nebula stays shut.
nebula_interface() {
  local address names
  address="$(option NEBULA_ADDRESS)"
  [ -n "$address" ] || return 0
  names="$(interfaces_with "$address")" || return 0
  [ -n "$names" ] || return 0
  if [[ "$names" =~ ^utun[0-9]+$ ]]; then
    printf '%s' "$names"
    return 0
  fi
  log "network entry: the door of Nebula stays shut, its address is not on one utun alone (${names//$'\n'/ })"
}

# Reads the networks and sets what the rules open besides the direct cable: PRIVATE, the ports of the networks that are
# marked private; BRIDGES, the Wi-Fi that the machine shares, and OWN, the machine's addresses; and NEBULA, its
# interface when one is known to be its own. Fails when the list or a network cannot be read, and then the rules open
# the direct cable only.
read_networks() {
  local list="$COSMOS_ETC/private-networks" pair port name address
  if [ -e "$list" ]; then
    list="$(cat "$list")" || return 1
  else
    list=""
  fi
  pair="$(current_network)" || return 1
  IFS=$'\t' read -r port name address <<<"$pair"
  [ -n "$address" ] || return 1
  # The direct cable keeps its own door, which never opens the whole port.
  if [ "$port" != "$CABLE" ] && private_pair "$list" "$name"$'\t'"$address"; then PRIVATE="$port"; fi
  private_cable "$list" "$port" || return 1
  BRIDGES="$(sharing_bridges)"
  if [ -n "$BRIDGES" ]; then OWN="$(own_addresses)" || BRIDGES=""; fi
  NEBULA="$(nebula_interface)"
}

# The rules of the direct cable: SSH and Bonjour, and the entry of the previews when they are on (8080-8179), from
# link-local addresses only, in IPv4 and IPv6. reply-to sends the answers back by the cable's port, where macOS would
# send the ones to 169.254/16 by the main service (the Wi-Fi).
cable_rules() {
  local family service services=('tcp 22' 'udp 5353') previews
  previews="$(option PREVIEWS)"
  [ "$previews" != on ] || services+=('tcp 8080:8179')
  for family in 'inet 169.254.0.0/16' 'inet6 fe80::/10'; do
    for service in "${services[@]}"; do
      printf 'pass in quick on %s reply-to %s %s proto %s from %s to any port %s keep state\n' \
        "$1" "$1" "${family% *}" "${service% *}" "${family#* }" "${service#* }"
    done
  done
}

# The rules of the Wi-Fi that the machine shares, on the interface $1 of the bridge $2: DHCP, DNS, Bonjour and SSH to
# the machine; nothing else to it, its addresses or the broadcast and multicast that reach it; and the devices' traffic
# to the internet, which the NAT of Internet Sharing takes on from there.
bridge_rules() {
  printf '%s\n' "pass in quick on $1 proto udp from any port 68 to any port 67 keep state" \
    "pass in quick on $1 proto { tcp, udp } from any to any port 53 keep state" \
    "pass in quick on $1 proto udp from any to any port 5353 keep state" \
    "pass in quick on $1 proto tcp from any to any port 22 keep state" \
    "block drop in quick on $1 from any to self" \
    "block drop in quick on $1 from any to $2:broadcast" \
    "block drop in quick on $1 inet from any to { 255.255.255.255, 224.0.0.0/4 }" \
    "block drop in quick on $1 inet6 from any to ff00::/8" \
    "pass in quick on $1 all keep state"
}

# The rules, from the words of $1 the port of the direct cable, $2 the bridges (interface/bridge), $3 the private ports
# and $4 Nebula's interface, any of them empty, and $5 the machine's addresses when there are bridges: Screen Sharing
# is never let in from a network; Bonjour goes out only where it may be heard (lo0, the cable, the bridges and the
# private networks); what the machine started goes out and comes back; the answers and DHCP come in; then the doors,
# and nothing else comes in.
write_rules() {
  local port
  printf '%s\n' '# Written by the cosmos network entry. Do not edit by hand.'
  [ -z "${5:-}" ] || printf '# Addresses of the machine: %s\n' "$5"
  printf '%s\n' 'block drop in quick on ! lo0 proto { tcp, udp } from any to any port 5900' \
    'pass out quick on lo0 all keep state'
  for port in $1 $3; do printf 'pass out quick on %s all keep state\n' "$port"; done
  for port in $2; do printf 'pass out quick on %s all keep state\n' "${port%/*}"; done
  printf '%s\n' 'block drop out quick proto udp from any to any port 5353' \
    'block drop out quick proto udp from any port 5353 to any' \
    'pass out quick all keep state' 'pass in quick on lo0 all' \
    'pass in quick inet proto icmp all' 'pass in quick inet6 proto icmp6 all' \
    'pass in quick inet proto udp from any port 67 to any port 68' \
    'pass in quick inet6 proto udp from fe80::/10 port 547 to fe80::/10 port 546'
  [ -z "$1" ] || cable_rules "$1"
  for port in $2; do bridge_rules "${port%/*}" "${port#*/}"; done
  for port in $3 $4; do printf 'pass in quick on %s all\n' "$port"; done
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
  local file="$COSMOS_STATE/entry.rules" loaded=""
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
# if it fails) it waits for the holder for up to COSMOS_LOCK_TRIES seconds and then fails.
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
  [ "$rc" -ne 2 ] || die_no_lock
  [ "$1" != --wait ] || die "the run of the entry that holds the lock did not finish in time"
  return 1
}

# The last resort, when the rules of the file cannot be loaded: a fixed set that lets out what the machine started, the
# answers and DHCP in, and shuts the rest. An empty anchor would leave what the pf.conf of macOS says, which lets
# everything in, so it is flushed only if even this does not load.
flush_unless_done() {
  [ "$DONE" = yes ] && return 0
  if write_rules "" "" "" "" | pfctl -a "$ANCHOR" -f - >/dev/null 2>&1; then
    log "network entry: the fixed minimal rules are loaded as the last resort"
    enable_pf
  else
    log "network entry: not even the minimal rules loaded, so the anchor is flushed"
    pfctl -a "$ANCHOR" -F rules >/dev/null 2>&1 || true
  fi
}

apply_rules() {
  local file="$COSMOS_STATE/entry.rules"
  CABLE="" BRIDGES="" OWN="" PRIVATE="" NEBULA="" DONE=no
  trap 'flush_unless_done; release_lock "$ENTRY_LOCK"' EXIT
  # Stopped by launchd (the entry job is booted out when a first apply is put back): it leaves no last resort behind.
  trap 'DONE=yes; exit 143' TERM
  mkdir -p "$COSMOS_STATE"
  if ! lock_entry "$1"; then
    # The run that holds the lock does the work, and a last resort here would shut what that run opens.
    DONE=yes
    say 'another run of the entry is in progress; it does the work'
    return 0
  fi
  if ! check_options; then
    log "network entry: the options cannot be read, so no door but the basic ones"
  else
    CABLE="$(direct_cable)"
    read_networks || {
      BRIDGES="" PRIVATE="" NEBULA=""
      log "network entry: the network or the list cannot be read, so the direct cable only"
    }
  fi
  write_rules "$CABLE" "$BRIDGES" "$PRIVATE" "$NEBULA" "$OWN" >"$file.new"
  install_rules && DONE=yes && return 0
  log "network entry: pf did not load the rules, so it tries the direct cable only"
  write_rules "$CABLE" "" "" "" >"$file.new"
  install_rules || die "pf did not load any rule of the network entry"
  DONE=yes
}

case "${1:-apply}" in
apply | --wait) apply_rules "${1:-apply}" ;;
current) current_network | cut -f 2- ;;
*) die "network-entry.sh takes apply, --wait or current" ;;
esac
