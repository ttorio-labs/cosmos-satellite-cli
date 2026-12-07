#!/bin/bash
# The hangar program (spec machine-setup): the options of the machine and what is applied of them, and the entry rules.
# hangar.sh list | set NAME VALUE | apply [--check] | confirm | network private|public | init TYPE
# revert is for the launchd job that puts a change of the entry rules back when it is not confirmed.
set -euo pipefail
# The root program looks for its commands only in the system's folders, whatever PATH it was started with; the tests
# put their fake commands first through HANGAR_TEST_BIN, which use_test_bin honours only when this is not root.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"
use_test_bin
readonly LIB="${HANGAR_LIB:-${here%/*}}"
readonly APPLIED="$HANGAR_STATE/applied-options"
readonly PENDING="$HANGAR_STATE/pending"
# The mark that a confirm leaves when it comes while an apply runs, where the machine's restart empties it.
readonly CONFIRMED="$HANGAR_RUN/confirmed-during-apply"
readonly REVERT_PLIST="${HANGAR_LAUNCHD_DIR:-/Library/LaunchDaemons}/com.hangar.revert.plist"
readonly ALL_TAGS="cleanup,filevault,firewall,dedicated,cable,entry"
readonly OPTION_KEYS=(DEDICATED_SETTINGS CABLE_ACCESS CABLE_ADDRESS CABLE_PORT NEBULA_INTERFACE)
# pgrep -x compares the whole name of the process, so the names are written in full (probed on macOS:
# TeamViewer_Service matches and its first 16 characters do not). To be confirmed with the real pgrep on the Mac.
REMOTE_PROCESSES='sshd|sshd-session|screensharingd|ARDAgent|TeamViewer|TeamViewer_Service|AnyDesk|remoting_host'
REMOTE_PROCESSES+='|remoting_me2me_host'
REMOTE_PROCESSES+='|mosh-server|Xvnc|x11vnc|OSXvnc-server|vncserver'
readonly REMOTE_PROCESSES
readonly ANCHOR="com.apple/250.hangar-entry"
readonly ENTRY_PLIST="${HANGAR_LAUNCHD_DIR:-/Library/LaunchDaemons}/com.hangar.network-entry.plist"
readonly SSHD_LABEL="system/com.openssh.sshd"
readonly TTY_FILE="${HANGAR_TTY:-/dev/tty}"

usage() {
  say 'usage: hangar [list | set NAME on|off|VALUE | apply [--check] | confirm | network private|public]'
}

need_root() {
  local uid
  uid="$(id -u)"
  [ "$uid" = 0 ] || die "this order needs root: run it with sudo"
}

# The tag of Ansible that applies an option.
tag_of() {
  case "$1" in
  DEDICATED_SETTINGS) printf dedicated ;;
  CABLE_*) printf cable ;;
  *) printf entry ;;
  esac
}

cmd_list() {
  local key state value applied name
  check_options || exit 1
  value="$(option MACHINE_TYPE)"
  say "machine type: $value"
  say 'disk encryption: always on'
  say 'firewall: always on'
  for key in "${OPTION_KEYS[@]}"; do
    state=pending
    value="$(option "$key")"
    applied="$(option_in "$APPLIED" "$key")"
    if [ -e "$APPLIED" ] && [ "$applied" = "$value" ]; then
      state=applied
    fi
    name="$(printf '%s' "$key" | tr 'A-Z_' 'a-z-')"
    printf '%s: %s (%s)\n' "$name" "$value" "$state"
  done
}

# The warning that comes with the access by cable. Remote Login cannot be told apart from the unlocking of the disk over
# SSH (apple_ssh_and_filevault(7)), so turning it on opens that door before pf has loaded its rules.
confirm_cable() {
  local answer
  # The terminal is opened once, so that the answers that follow are read in order.
  exec 3<"$TTY_FILE" || exec 3</dev/null
  say 'Access by cable turns Remote Login on. With it, macOS accepts the password of an account over SSH to unlock the'
  say 'disk after a power cut, before pf loads its rules, which live on the encrypted disk: that door is open on every'
  say 'network. Use a strong password for every account of the machine.'
  printf 'Type yes to turn it on: ' >&2
  read -r answer <&3 || answer=""
  [ "$answer" = yes ]
}

write_option() {
  local file="$HANGAR_ETC/options" temp="$HANGAR_ETC/options.new"
  [ -e "$file" ] || die "there is no options file: run the installer first"
  {
    grep -v "^$1=" "$file" || true
    printf '%s=%s\n' "$1" "$2"
  } >"$temp"
  chmod 644 "$temp"
  mv "$temp" "$file"
}

# Refuses a port that carries the default route: the cable is a way in, never the way out to the internet.
check_cable_port() {
  local current pattern
  pattern="$(option_pattern CABLE_PORT)"
  [[ "$1" =~ $pattern ]] || die "invalid value for cable-port: $1"
  current="$(default_interface)"
  [ -n "$current" ] || die "the default route cannot be read, so the cable's port cannot be checked"
  [ "$1" != "$current" ] || die "$1 carries the default route of this machine: it cannot be the cable's port"
}

# Asks on the terminal for the port and the address of the cable, checks them and prints "port address".
ask_cable() {
  local port address pattern
  printf 'Network port of the cable, such as en5 (not the one that gives the machine its internet): ' >&2
  read -r port <&3 || port=""
  check_cable_port "$port"
  printf 'Address that the machine has on the cable: ' >&2
  read -r address <&3 || address=""
  pattern="$(option_pattern CABLE_ADDRESS)"
  [[ "$address" =~ $pattern ]] || die "invalid value for cable-address: $address"
  printf '%s %s' "$port" "$address"
}

# What turning on the access by cable needs: the port and the address, asked when the options do not hold them.
ensure_cable() {
  local pair port address
  port="$(option CABLE_PORT)"
  address="$(option CABLE_ADDRESS)"
  if [ -z "$port" ] || [ -z "$address" ]; then
    pair="$(ask_cable)"
    write_option CABLE_PORT "${pair% *}"
    write_option CABLE_ADDRESS "${pair#* }"
  else
    check_cable_port "$port"
  fi
}

# Access by cable needs the typed yes of the warning, and then its port and address.
turn_cable_on() {
  confirm_cable || die "cable-access stays off: it was not confirmed"
  ensure_cable
}

# The checks and the questions that some options have before they are written.
prepare_option() {
  case "$1" in
  CABLE_PORT) check_cable_port "$2" ;;
  CABLE_ACCESS) [ "$2" != on ] || turn_cable_on ;;
  *) ;;
  esac
}

cmd_set() {
  local name="${1:-}" value="${2:-}" key pattern
  need_root
  case "$name" in filevault | firewall | disk-encryption) die "$name is always on" ;; *) ;; esac
  key="$(printf '%s' "$name" | tr 'a-z-' 'A-Z_')"
  [ "$key" != MACHINE_TYPE ] || die "the machine type is chosen when the installer runs"
  pattern="$(option_pattern "$key")" || die "unknown option: $name"
  [[ "$value" =~ $pattern ]] || die "invalid value for $name: $value"
  prepare_option "$key" "$value"
  write_option "$key" "$value"
  say "$name is $value; run hangar apply to apply it."
}

cmd_init() {
  local type="${1:-}" file="$HANGAR_ETC/options" pair="" dedicated=off cable=off
  need_root
  case "$type" in server | mixed) ;; *) die "the machine type is server or mixed" ;; esac
  if [ -e "$file" ]; then
    say 'The options already exist and stay as they are.'
    return 0
  fi
  mkdir -p "$HANGAR_ETC"
  [ "$type" != server ] || dedicated=on
  # Everything is asked before anything is written: a question that fails leaves no options file, and not half of one.
  if [ "$type" = server ]; then
    if confirm_cable; then
      pair="$(ask_cable)"
      cable=on
    else
      say 'Access by cable stays off: turn it on later with hangar set cable-access on.'
    fi
  fi
  {
    printf '%s\n' "MACHINE_TYPE=$type" "DEDICATED_SETTINGS=$dedicated" "CABLE_ACCESS=$cable"
    [ -z "$pair" ] || printf '%s\n' "CABLE_PORT=${pair% *}" "CABLE_ADDRESS=${pair#* }"
  } >"$file.new"
  chmod 644 "$file.new"
  mv "$file.new" "$file"
}

# The tags of what changed since the last apply, or all of them when nothing was applied yet.
changed_tags() {
  local key tag tags="," before now
  if [ ! -e "$APPLIED" ]; then
    printf '%s' "$ALL_TAGS"
    return 0
  fi
  for key in "${OPTION_KEYS[@]}"; do
    before="$(option_in "$APPLIED" "$key")"
    now="$(option "$key")"
    if [ "$before" != "$now" ]; then
      tag="$(tag_of "$key")"
      case "$tags" in *",$tag,"*) ;; *) tags="$tags$tag," ;; esac
    fi
  done
  tags="${tags#,}"
  printf '%s' "${tags%,}"
}

run_ansible() {
  local args=(-i 'localhost,' -c local site.yml --tags "$1" -e "hangar_options_file=$HANGAR_ETC/options")
  [ "$2" = no ] || args+=(--check --diff)
  (cd "$LIB/ansible" && ANSIBLE_CONFIG="$LIB/ansible/ansible.cfg" "$LIB/venv/bin/ansible-playbook" "${args[@]}")
}

write_revert_plist() {
  cat >"$REVERT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.hangar.revert</string>
  <key>ProgramArguments</key><array><string>$here/hangar.sh</string><string>revert</string></array>
  <key>StartInterval</key><integer>300</integer>
  <key>StandardErrorPath</key><string>$HANGAR_LOG</string>
</dict>
</plist>
PLIST
  chmod 644 "$REVERT_PLIST"
}

# Keeps the entry options and the list of networks as they were applied, and starts a launchd job that puts them back
# in 5 minutes unless it is confirmed. A change made while one is waiting keeps the first state and the first timer. The
# first apply has nothing applied yet: what is put back then is nothing, which is the cable closed and the door shut.
arm_countdown() {
  [ ! -d "$PENDING" ] || return 0
  lib_is_safe "$LIB" || die "the folder of the program is not root's alone: no root job can run from it"
  mkdir -p "$PENDING"
  if [ -e "$APPLIED" ]; then
    { grep -E "$ENTRY_PATTERN" "$APPLIED" || true; } >"$PENDING/entry-options"
  else
    : >"$PENDING/entry-options"
    : >"$PENDING/first"
    remote_login_state >"$PENDING/remote-login"
  fi
  if [ -e "$HANGAR_ETC/private-networks" ]; then
    cp "$HANGAR_ETC/private-networks" "$PENDING/private-networks"
  fi
  { date -v+5M +%H:%M 2>/dev/null || printf '5 minutes from now\n'; } >"$PENDING/deadline"
  write_revert_plist
  launchctl bootstrap system "$REVERT_PLIST"
  say "The entry rules changed. Run hangar confirm within 5 minutes, or they are put back."
}

# How Remote Login is now, as "loaded|unloaded enabled|disabled", for the revert of a first apply.
remote_login_state() {
  local loaded=unloaded flag=enabled disabled
  if launchctl print "$SSHD_LABEL" >/dev/null 2>&1; then loaded=loaded; fi
  disabled="$(launchctl print-disabled system 2>/dev/null)" || disabled=""
  case "$disabled" in *'"com.openssh.sshd" => '[dt]*) flag=disabled ;; *) ;; esac
  printf '%s %s\n' "$loaded" "$flag"
}

# Puts Remote Login as it was before the first apply.
restore_remote_login() {
  local loaded=unloaded flag=enabled
  # Without a record nothing is known of how it was, so it is left as it is.
  [ -r "$PENDING/remote-login" ] || return 0
  read -r loaded flag <"$PENDING/remote-login" || true
  if [ "$flag" = disabled ]; then
    launchctl disable "$SSHD_LABEL" || true
  else
    launchctl enable "$SSHD_LABEL" || true
  fi
  if [ "$loaded" = loaded ]; then
    launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist || true
  else
    launchctl bootout "$SSHD_LABEL" || true
  fi
}

# Takes the countdown away. The job goes last: launchd ends it with the job that is running.
drop_countdown() {
  rm -rf "${HANGAR_STATE:?}/pending"
  rm -f "$REVERT_PLIST"
  launchctl bootout system/com.hangar.revert || true
}

# Turning the cable access off turns Remote Login off, and an installer that runs over SSH would cut its own session.
refuse_cutting_ssh() {
  local sshds access
  [ "$2" = no ] || return 0
  case ",$1," in *,cable,*) ;; *) return 0 ;; esac
  access="$(option CABLE_ACCESS)"
  [ "$access" != on ] || return 0
  sshds="$(ssh_ancestors)"
  [ -z "$sshds" ] || die "this would turn Remote Login off and cut this SSH session: run it at the machine's console"
}

# The first apply changes how the machine is entered; over SSH it is accepted only from the cable, where the session
# survives a revert that puts the machine back as it was.
refuse_first_off_cable() {
  local sshds
  [ "$1" = no ] && [ ! -e "$APPLIED" ] || return 0
  sshds="$(ssh_ancestors)"
  [ -n "$sshds" ] || return 0
  # shellcheck disable=SC2086 # the pids are words.
  ssh_only_on_cable $sshds || die "the first apply over SSH is accepted only on the cable's address"
}

cmd_apply() {
  local check=no tags ENTRY_TOUCHED=no
  need_root
  case "${1:-}" in '') ;; --check) check=yes ;; *) die "apply takes only --check" ;; esac
  check_options || exit 1
  # Once, here: nothing reads what earlier versions kept in the state for their locks.
  [ "$check" = yes ] || clear_old_locks
  tags="$(changed_tags)"
  if [ -z "$tags" ]; then
    say 'Nothing to apply.'
    return 0
  fi
  if [ "$check" = no ]; then
    # Until it ends no revert runs, and no other apply: two Ansibles never run at once.
    hold_lock apply || lock_refused "$?"
    rm -f "$CONFIRMED"
  fi
  refuse_cutting_ssh "$tags" "$check"
  refuse_first_off_cable "$check"
  case ",$tags," in
  *,cable,* | *,entry,*)
    [ "$check" = yes ] || arm_countdown
    ENTRY_TOUCHED=yes
    ;;
  *) ;;
  esac
  run_ansible "$tags" "$check"
  if [ "$check" = no ]; then
    # A confirm made in another terminal while Ansible ran leaves its mark and is a good end. A countdown that is
    # gone without it was something else: the change must not be taken as applied.
    if [ "$ENTRY_TOUCHED" = yes ] && [ ! -d "$PENDING" ] && [ ! -e "$CONFIRMED" ]; then
      die "the change was put back before the apply finished: nothing was applied"
    fi
    rm -f "$CONFIRMED"
    mkdir -p "$HANGAR_STATE"
    cp "$HANGAR_ETC/options" "$APPLIED"
  fi
}

cmd_confirm() {
  local rc
  need_root
  if [ ! -d "$PENDING" ]; then
    say 'No change is waiting to be confirmed.'
    return 0
  fi
  # Never along with a revert (nothing to confirm while it is put back); an apply that runs takes the mark as its end.
  rc=0
  hold_lock confirm || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 2 ] || [ "$(cat "$LOCK/kind" 2>/dev/null || true)" != apply ]; then lock_refused "$rc"; fi
    : >"$CONFIRMED"
  fi
  drop_countdown
  say 'Confirmed: the entry rules stay.'
}

# Puts the entry options of the snapshot in a file, and leaves every other line as it is.
restore_entry_options() {
  local temp="$1.new"
  {
    grep -Ev "$ENTRY_PATTERN" "$1" || true
    cat "$PENDING/entry-options"
  } >"$temp"
  chmod 644 "$temp"
  mv "$temp" "$1"
}

# The first apply that was not confirmed puts the machine back as it was: no rules in the anchor, no entry job, Remote
# Login as it was, and the options kept as the person answered them, only not taken as applied.
revert_first() {
  rm -f "$APPLIED"
  # The job goes first, and its plist with it: a job that is running when it is stopped, or that would run before the
  # flush, must not load rules again with nothing left to put them right.
  launchctl bootout system/com.hangar.network-entry || true
  rm -f "$ENTRY_PLIST"
  pfctl -a "$ANCHOR" -F rules || log "revert: the anchor could not be flushed"
  restore_remote_login
}

# A later change that was not confirmed: only the entry options and the list of networks go back, in the options and in
# what is recorded as applied, so that the rest of the options stays as it is.
revert_change() {
  restore_entry_options "$HANGAR_ETC/options"
  restore_entry_options "$APPLIED"
  if [ -e "$PENDING/private-networks" ]; then
    cp "$PENDING/private-networks" "$HANGAR_ETC/private-networks"
  else
    rm -f "$HANGAR_ETC/private-networks"
  fi
  run_ansible cable,entry no || log "revert: ansible could not put the cable and the entry back"
  "$here/network-entry.sh" --wait || log "revert: the entry rules could not be recomputed"
}

# What the launchd job runs when a change was not confirmed.
cmd_revert() {
  need_root
  # An apply that is running, or another revert, keeps the change as it is: a revert now would race with Ansible,
  # which would go on and load the rules again. The countdown stays and launchd tries again at its next interval.
  local rc=0
  hold_lock revert || rc=$?
  if [ "$rc" -ne 0 ]; then
    # No start time to write (take_lock logged it): it fails, so that the job is seen to fail. Busy: it goes on.
    [ "$rc" -eq 1 ] || return "$rc"
    log "revert: an apply or another revert is running, the countdown goes on"
    return 0
  fi
  [ -d "$PENDING" ] || return 0
  if [ -e "$PENDING/first" ]; then revert_first; else revert_change; fi
  log "revert: the entry rules were put back"
  drop_countdown
}

# Where a marking of the network comes from is worked out here, from the system and never from what the caller says or
# from its environment: an SSH session counts only when its own socket ends at the cable's address, and the console
# only when nobody is in by SSH or Screen Sharing and the terminal belongs to the person at the console.
refuse_origin() {
  die "marking a network private is accepted only at the console, or over SSH on the cable's address;" \
    "a terminal that who does not list (tmux, VS Code) is not the console"
}

# The pid and the name of the command of each process above this one, nearest first, as "pid name" lines.
process_chain() {
  local pid="$$" comm step=0
  while [ "$pid" -gt 1 ] && [ "$step" -lt 30 ]; do
    comm="$(ps -o comm= -p "$pid")" || return 0
    printf '%s %s\n' "$pid" "${comm##*/}"
    pid="$(ps -o ppid= -p "$pid" | tr -d ' ')" || return 0
    [ -n "$pid" ] || return 0
    step=$((step + 1))
  done
}

# The pids of every sshd that this process descends from: a hop from one SSH session into another has two.
ssh_ancestors() {
  process_chain | awk '$2 == "sshd" || $2 == "sshd-session" { print $1 }'
}

# "local peer" for each TCP connection of the lsof output on the input: the address that the machine has on it and the
# one of the other end, IPv4 or [IPv6]. A socket that only listens says nothing; any other line that cannot be read
# gives "unreadable unreadable", which is on no cable.
connection_ends() {
  awk '
    function host(end) {
      if (end ~ /^\[[0-9A-Fa-f:.]+\]:[0-9]+$/) { sub(/^\[/, "", end); sub(/\]:[0-9]+$/, "", end); return end }
      if (end ~ /^[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+:[0-9]+$/) { sub(/:[0-9]+$/, "", end); return end }
      return ""
    }
    /^n/ {
      line = substr($0, 2)
      if (line !~ /->/) {
        if (line !~ /^(\*|[0-9.]+|\[[0-9A-Fa-f:.]+\]):[0-9]+$/) print "unreadable unreadable"
        next
      }
      split(line, ends, "->")
      here = host(ends[1]); peer = host(ends[2])
      if (here == "" || peer == "") print "unreadable unreadable"; else print here, peer
    }'
}

# Succeeds when the cable's port has the cable's address.
cable_has_address() {
  local listing port address
  port="$(option CABLE_PORT)"
  address="$(option CABLE_ADDRESS)"
  listing="$(ifconfig "$port")" || return 1
  printf '%s\n' "$listing" |
    awk -v a="$address" '$1 == "inet" && $2 == a { found = 1 } END { exit !found }'
}

# Succeeds when the address is on the cable's /24 and is not an address of the machine itself, loopback included: an SSH
# hop from the machine into itself never comes from the cable. The arguments: the address, the cable's address, and the
# addresses of the machine, one per line.
from_the_cable() {
  [ "${1%.*}" = "${2%.*}" ] && [ "$1" != "$2" ] && ! printf '%s\n' "$3" | grep -qxF "$1"
}

# Succeeds when each connection of each sshd in the chain of this process ends at the cable's address and starts on the
# cable, and when no other SSH session of the machine comes from outside of it.
ssh_only_on_cable() {
  local cable access own pid ends here_address peer
  cable="$(option CABLE_ADDRESS)"
  access="$(option CABLE_ACCESS)"
  [ "$access" = on ] || return 1
  cable_has_address || return 1
  own="$(ifconfig -a | awk '$1 == "inet" { print $2 }')" || return 1
  for pid in "$@"; do
    ends="$(lsof -nP -a -p "$pid" -iTCP -Fn | connection_ends)" || ends=""
    [ -n "$ends" ] || return 1
    while read -r here_address peer; do
      [ "$here_address" = "$cable" ] && from_the_cable "$peer" "$cable" "$own" || return 1
    done <<<"$ends"
  done
  ends="$(lsof -nP -a -c sshd -iTCP -sTCP:ESTABLISHED -Fn | connection_ends)" || ends=""
  while read -r here_address peer; do
    [ -n "$peer" ] || continue
    from_the_cable "$peer" "$cable" "$own" || return 1
  done <<<"$ends"
}

# The terminal of the person who typed the order: under sudo, the terminal of the process that ran sudo, because the
# command itself may be on a terminal of its own.
caller_tty() {
  local sudo_pid pid="$$"
  sudo_pid="$(process_chain | awk '$2 == "sudo" { print $1; exit }')"
  if [ -n "$sudo_pid" ]; then pid="$(ps -o ppid= -p "$sudo_pid" | tr -d ' ')"; fi
  ps -o tty= -p "$pid" | tr -d ' '
}

# Succeeds when the person is at the machine and nobody is connected to it. Screen Sharing, remote management, sshd and
# the remote desktops that the machine is known to run are looked for; others (a VNC server of another name) are not.
console_only() {
  local tty owner console
  if pgrep -x "$REMOTE_PROCESSES" >/dev/null; then return 1; fi
  tty="$(caller_tty)"
  case "$tty" in '' | '??') return 1 ;; *) ;; esac
  tty_is_local "$tty" || return 1
  owner="$(stat -f %Su "/dev/$tty")" || return 1
  console="$(stat -f %Su /dev/console)" || return 1
  [ -n "$console" ] && [ "$console" != root ] && [ "$owner" = "$console" ]
}

# Succeeds when the terminal has an entry in utmp (what who lists) and the entry has no remote host: a session from
# mosh or from SSH leaves its host there, and an entry that cannot be read does not count as the console.
tty_is_local() {
  local entries
  entries="$(who)" || return 1
  printf '%s\n' "$entries" |
    awk -v t="$1" '$2 == t { found = 1; if ($0 ~ /\(.*\)/) remote = 1 } END { exit !(found && !remote) }'
}

require_cable_origin() {
  local sshds
  sshds="$(ssh_ancestors)"
  if [ -z "$sshds" ]; then
    console_only || refuse_origin
    return 0
  fi
  # shellcheck disable=SC2086 # the pids are words.
  ssh_only_on_cable $sshds || refuse_origin
}

change_list() {
  local list="$HANGAR_ETC/private-networks" kept="$HANGAR_ETC/private-networks.new"
  if [ "$1" = add ]; then
    if [ -e "$list" ] && grep -qxF "$2" "$list"; then return 0; fi
    printf '%s\n' "$2" >>"$list"
  else
    if [ -e "$list" ]; then
      grep -vxF "$2" "$list" >"$kept" || true
      mv "$kept" "$list"
    fi
  fi
}

cmd_network() {
  local action="${1:-}" pair verb=remove route port
  need_root
  case "$action" in
  private) require_cable_origin ;;
  public) ;;
  *) die "usage: hangar network private|public" ;;
  esac
  hold_lock network || lock_refused "$?"
  pair="$("$here/network-entry.sh" current)" || die "cannot read the name or the router of the current network"
  route="$(default_interface)"
  port="$(option CABLE_PORT)"
  [ "$action" = public ] || [ "$route" != "$port" ] ||
    die "the cable's port cannot be a private network: the cable has its own door"
  [ -e "$APPLIED" ] || die "the installation is not complete: run hangar apply first"
  arm_countdown
  mkdir -p "$HANGAR_ETC"
  [ "$action" != private ] || verb=add
  change_list "$verb" "$pair"
  "$here/network-entry.sh" --wait
}

command="${1:-list}"
[ "$#" -eq 0 ] || shift
case "$command" in
list) cmd_list ;;
set) cmd_set "$@" ;;
init) cmd_init "$@" ;;
apply) cmd_apply "$@" ;;
confirm) cmd_confirm ;;
revert) cmd_revert ;;
network) cmd_network "$@" ;;
*)
  usage >&2
  exit 1
  ;;
esac
