# shellcheck shell=bash
# Where an order of the cosmos program comes from (spec machine-setup, Marcar una red como privada solo en la máquina):
# the console, or an SSH session that comes in by the cable. It is worked out here, from the system and never from what
# the caller says or from its environment. cosmos.sh sources this file after lib.sh.
# cosmos.sh runs with pipefail; it is stated here too, so that a failing command in a pipe is the pipe's failure.
set -o pipefail

# pgrep -x compares the whole name of the process, so the names are written in full (probed on macOS:
# TeamViewer_Service matches and its first 16 characters do not). To be confirmed with the real pgrep on the Mac. Screen
# Sharing and Apple Remote Desktop are not here: their service may stay on, and only a session of theirs that is
# connected counts (remote_screen_session).
REMOTE_PROCESSES='sshd|sshd-session|TeamViewer|TeamViewer_Service|AnyDesk|remoting_host'
REMOTE_PROCESSES+='|remoting_me2me_host'
REMOTE_PROCESSES+='|mosh-server|Xvnc|x11vnc|OSXvnc-server|vncserver'
readonly REMOTE_PROCESSES

# An SSH session counts only when its own socket ends at an address of the cable's port and starts at a link-local
# address of another device, and the console only when nobody is in by SSH or Screen Sharing and the terminal belongs
# to the person at the console.
refuse_origin() {
  die "this order is accepted only at the console, or over SSH from the cable;" \
    "a terminal that who does not list (tmux, VS Code) is not the console, and a connected Screen Sharing session" \
    "(this Mac's too, to another) is not allowed"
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

# An address in the one form that the checks compare: lower case, without the scope (%en5), and a link-local IPv6
# without the number of the interface that the kernel of macOS may write in its second group (fe80:5::1).
same_form() {
  printf '%s\n' "$1" | tr 'A-F' 'a-f' | sed -e 's/%.*//' -e 's/^fe80:[0-9a-f]\{1,4\}::/fe80::/'
}

# "local peer" for each TCP connection of the lsof output on the input: the address that the machine has on it and the
# one of the other end, IPv4 or IPv6, in the form of same_form. A socket that only listens says nothing; any other line
# that cannot be read gives "unreadable unreadable", which is on no cable.
connection_ends() {
  awk '
    function form(address) {
      address = tolower(address); sub(/%.*/, "", address); sub(/^fe80:[0-9a-f]+::/, "fe80::", address)
      return address
    }
    function host(end) {
      if (end ~ /^\[[0-9A-Fa-f:.]+(%[A-Za-z0-9]+)?\]:[0-9]+$/) {
        sub(/^\[/, "", end); sub(/\]:[0-9]+$/, "", end); return form(end)
      }
      if (end ~ /^[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+:[0-9]+$/) { sub(/:[0-9]+$/, "", end); return end }
      return ""
    }
    /^n/ {
      line = substr($0, 2)
      if (line !~ /->/) {
        if (line !~ /^(\*|[0-9.]+|\[[0-9A-Fa-f:.]+(%[A-Za-z0-9]+)?\]):[0-9]+$/) print "unreadable unreadable"
        next
      }
      split(line, ends, "->")
      here = host(ends[1]); peer = host(ends[2])
      if (here == "" || peer == "") print "unreadable unreadable"; else print here, peer
    }'
}

# lsof with its warnings off (-w): the TCP sockets that it finds, or nothing when it finds none, which it says by
# failing without a word. Any message is an error, and then this fails: the caller cannot tell whether there was one.
tcp_sockets() {
  local out rc=0
  out="$(lsof "$@" -w 2>&1)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    [ -z "$out" ] || return 1
    return 0
  fi
  printf '%s\n' "$out"
}

# Succeeds when the address (in the form of same_form) is link-local: 169.254/16 or fe80::/10.
link_local() {
  [[ "$1" =~ ^169\.254\.[0-9]+\.[0-9]+$ ]] || [[ "$1" =~ ^fe[89ab][0-9a-f]: ]]
}

# The link-local addresses of the cable's port, one per line in the form of same_form; nothing when there are none.
cable_addresses() {
  local port listing address
  port="$(option CABLE_PORT)"
  [ -n "$port" ] || return 0
  listing="$(ifconfig "$port" 2>/dev/null)" || return 0
  for address in $(printf '%s\n' "$listing" | awk '$1 == "inet" || $1 == "inet6" { print $2 }'); do
    address="$(same_form "$address")"
    if link_local "$address"; then printf '%s\n' "$address"; fi
  done
}

# Succeeds when a connection comes in by the cable: it ends at a link-local address of the cable's port ($1 among the
# lines of $3) and starts at a link-local address ($2) that is not one of the machine's own (the lines of $4): an SSH
# hop from the machine into itself never comes from the cable.
from_the_cable() {
  printf '%s\n' "$3" | grep -qxF "$1" && link_local "$2" && ! printf '%s\n' "$4" | grep -qxF "$2"
}

# Succeeds when each connection of each sshd in the chain of this process comes in by the cable, and when no other SSH
# session of the machine comes from outside of it.
ssh_only_on_cable() {
  local cable access own pid ends here_address peer address
  access="$(option CABLE_ACCESS)"
  [ "$access" = on ] || return 1
  cable="$(cable_addresses)"
  [ -n "$cable" ] || return 1
  own="$(ifconfig -a | awk '$1 == "inet" || $1 == "inet6" { print $2 }')" || return 1
  own="$(for address in $own; do same_form "$address"; done)"
  for pid in "$@"; do
    ends="$(tcp_sockets -nP -a -p "$pid" -iTCP -Fn | connection_ends)" || return 1
    [ -n "$ends" ] || return 1
    while read -r here_address peer; do
      from_the_cable "$here_address" "$peer" "$cable" "$own" || return 1
    done <<<"$ends"
  done
  ends="$(tcp_sockets -nP -a -c sshd -iTCP -sTCP:ESTABLISHED -Fn | connection_ends)" || return 1
  while read -r here_address peer; do
    [ -n "$peer" ] || continue
    from_the_cable "$here_address" "$peer" "$cable" "$own" || return 1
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

# Succeeds when a session of Screen Sharing (5900) or of Apple Remote Desktop (3283) is connected now. Having the
# service on, with nobody connected, does not count. When lsof cannot tell, it counts as one. This Mac connected to the
# screen of another, or a tunnel to its own 5900, counts too: the refusal is then wider than it needs, never narrower.
remote_screen_session() {
  local sockets
  sockets="$(tcp_sockets -nP -sTCP:ESTABLISHED -i TCP:3283,5900 -Fn)" || return 0
  printf '%s\n' "$sockets" | grep -q -- '->'
}

# Succeeds when the person is at the machine and nobody is connected to it. A connected session of Screen Sharing or
# remote management, sshd and the remote desktops that the machine is known to run are looked for; others (a VNC server
# of another name) are not.
console_only() {
  local tty owner console
  if pgrep -x "$REMOTE_PROCESSES" >/dev/null; then return 1; fi
  if remote_screen_session; then return 1; fi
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
