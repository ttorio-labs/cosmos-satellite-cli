# shellcheck shell=bash
# The orders of the private network (spec private-network, Alta en la red privada y Dirección de Nebula del Mac):
# cosmos nebula enroll enrolls this Mac in the user's network of Managed Nebula, and cosmos nebula address notes the
# address that the network gave it, which is how the entry rule knows the interface of Nebula. The enrollment code is
# asked on the terminal without echo and goes only to the standard input of the client: never in the options, the
# arguments of a process, the log, the output or a file. cosmos.sh sources this file after lib.sh, origin.sh and
# preview.sh, and sets LIB, APPLIED, APPLIED_CLIENT, TTY_FILE, here, need_root, write_option, rewrite_lines and
# arm_countdown. What cosmos apply needs to know of the client is here too: which one the package pins, whether it is
# another than the applied one, and whether its swap waits for another session.

# The shape of an enrollment code: 8 to 255 visible characters, with no space among them.
readonly CODE_SHAPE='^[[:graph:]]{8,255}$'

# The SHA-256 of the client of Nebula that the package pins, in the defaults of its role; nothing without them.
pinned_client() {
  local file="${LIB:?}/ansible/roles/nebula/defaults/main.yml"
  [ ! -e "$file" ] || sed -n 's/^nebula_client_sha256: *//p' "$file"
}

# Whether Nebula is on and the package pins another client than the one that the last apply took as applied.
client_to_swap() {
  local nebula before="" now
  nebula="$(option NEBULA)"
  [ "$nebula" = on ] || return 1
  [ ! -e "${APPLIED_CLIENT:?}" ] || before="$(cat "$APPLIED_CLIENT")"
  now="$(pinned_client)"
  [ "$before" != "$now" ]
}

# Whether a swap is pending: the client is installed and the package pins another one. Without the client there is
# nothing to stop, and what the role does then is an installation.
swap_pending() {
  [ -x "${LIB:?}/nebula/dnclient" ] && client_to_swap
}

# A client of Nebula is swapped with Nebula stopped: an SSH session that came through Nebula would go down with it and
# could leave the swap half done. Succeeds when a pending swap waits for that reason: this is an SSH session that does
# not come from the cable. At the console, and over SSH from the cable, it does not wait.
swap_waits() {
  local sshds
  swap_pending || return 1
  sshds="$(ssh_ancestors)"
  [ -n "$sshds" ] || return 1
  # shellcheck disable=SC2086 # the pids are words.
  ! ssh_only_on_cable $sshds
}

# Says what an apply from here does with a pending swap, before it does anything, and in a rehearsal too: the role of
# Nebula swaps the client when it is among what runs ($1 has the tags), and otherwise the swap waits.
say_client_swap() {
  swap_pending || return 0
  case ",$1," in
  *,nebula,*)
    say 'This package brings another client of Nebula: an apply from here swaps it, and Nebula stops meanwhile.'
    ;;
  *)
    say 'This package brings another client of Nebula. The swap stops Nebula, so it waits for a cosmos apply at the'
    say 'console or over SSH from the cable: from this session the client stays as it is, and the rest is applied.'
    ;;
  esac
}

# The addresses of the tunnels, one "utunN inet|inet6 ADDRESS" per line; nothing when ifconfig does not answer, which
# is then the status $1 for whoever must tell it apart from a Mac without tunnels.
tunnel_addresses() {
  local listing
  listing="$(ifconfig -a 2>/dev/null)" || return "${1:-0}"
  printf '%s\n' "$listing" | awk '
    /^[^ \t]/ { name = $1; sub(/:$/, "", name) }
    name ~ /^utun[0-9]+$/ && ($1 == "inet" || $1 == "inet6") { sub(/%.*$/, "", $2); print name, $1, $2 }'
}

# The lines of $2 that are not lines of $1.
lines_added() {
  local line
  while IFS= read -r line; do
    case $'\n'"$1"$'\n' in *$'\n'"$line"$'\n'*) ;; *) printf '%s\n' "$line" ;; esac
  done <<<"$2"
}

# Waits for an IPv4 address on a tunnel that was not among the lines of $1, since the client brings its tunnel up a
# moment after the enrollment, and prints the lines that are new: nothing when none came in time.
new_tunnel_addresses() {
  local now new="" tries=0
  while [ "$tries" -lt "${COSMOS_NEBULA_TRIES:-10}" ]; do
    now="$(tunnel_addresses)"
    new="$(lines_added "$1" "$now")"
    case "$new" in *' inet '*) break ;; *) ;; esac
    tries=$((tries + 1))
    sleep "${COSMOS_NEBULA_POLL:-1}"
  done
  printf '%s' "$new"
}

# Ends the order unless $1 is an address that a network gives a machine and exactly one utun interface has it. What
# was typed is not repeated.
check_tunnel_address() {
  local pattern names
  pattern="$(option_pattern NEBULA_ADDRESS)"
  [[ "$1" =~ $pattern ]] || die "that is not an IPv4 address: nothing changed"
  value_allowed NEBULA_ADDRESS "$1" || die "that is no address that a private network gives a machine: nothing changed"
  names="$(interfaces_with "$1")" || die "ifconfig does not answer: nothing changed"
  [[ "$names" =~ ^utun[0-9]+$ ]] || die "that address is not on exactly one utun interface: nothing changed"
}

# Notes the address as cosmos network private notes a network: the countdown first, then the options and what is taken
# as applied, and the entry rule computed again.
note_address() {
  check_tunnel_address "$1"
  arm_countdown
  write_option NEBULA_ADDRESS "$1"
  rewrite_lines "${APPLIED:?}" '^NEBULA_ADDRESS=' "NEBULA_ADDRESS=$1"
  "${here:?}/network-entry.sh" --wait
  say "nebula-address is $1: the entry rule lets Nebula in through the interface that has it."
  say_previews
}

# Asks on the terminal for the address of the Mac in Nebula, and notes it.
nebula_address() {
  local address
  printf 'IPv4 address of this Mac in Nebula, as the panel of Managed Nebula shows it: ' >&2
  read -r address <&3 || address=""
  note_address "$address"
}

# The client did not enroll the Mac: the options and the entry rule stay as they are.
enroll_refused() {
  say 'A code works only once, even when it fails: ask for a new one in the panel of Managed Nebula (Enroll, in the'
  say 'menu of this Mac) and run this order again.'
  die "the client of Nebula did not enroll this Mac: nothing changed"
}

# What follows the enrollment. The address is proposed when exactly one new IPv4 address came up on a tunnel ($1 has
# the new lines), and noted only with a typed yes from who sees the same one in the panel; otherwise it is asked.
settle_address() {
  local address answer
  address="$(printf '%s\n' "$1" | awk '$2 == "inet" { print $3 }')"
  if [ -n "$1" ] && [ -z "$address" ]; then
    say 'The new tunnel has no IPv4 address. The previews need the IPv4 range of the network, which is set in the'
    say 'panel of Managed Nebula when the network is made and cannot be changed later.'
    die "this Mac is enrolled, and nothing opens: with an IPv4 address, run cosmos nebula address"
  fi
  if [ -z "$address" ] || [ "$address" != "${address%$'\n'*}" ]; then
    say 'No single new address came up on a tunnel: type it now, or later with cosmos nebula address.'
    nebula_address
    return 0
  fi
  say "The new address of this Mac in Nebula is $address."
  printf 'Type yes if the panel of Managed Nebula shows the same address for this Mac: ' >&2
  read -r answer <&3 || answer=""
  [ "$answer" = yes ] || die "the address was not confirmed, and nothing opens: run cosmos nebula address to note it"
  note_address "$address"
}

nebula_enroll() {
  local code before typed output new rc=0
  # The tunnels of before are read here, and without them the one of another network would look new: no code is asked
  # for, and none is used. They are read again once the code is typed, for a tunnel that came up meanwhile.
  before="$(tunnel_addresses 1)" || die "ifconfig does not answer: nothing changed, and no code was used"
  code="$(read_secret 'Enrollment code of this Mac, from the panel of Managed Nebula: ')"
  [[ "$code" =~ $CODE_SHAPE ]] || die "an enrollment code has 8 to 255 characters and no spaces: nothing changed"
  typed="$(tunnel_addresses 1)" || die "ifconfig does not answer: nothing changed, and no code was used"
  before="$before"$'\n'"$typed"
  output="$(printf '%s\n' "$code" | "${LIB:?}/nebula/dnclient" enroll -code-stdin 2>&1)" || rc=$?
  # What the client says is shown, but never the code, should the client repeat it.
  [ -z "$output" ] || printf '%s\n' "${output//"$code"/[code]}" >&2
  [ "$rc" -eq 0 ] || enroll_refused
  say 'This Mac is enrolled in the private network.'
  new="$(new_tunnel_addresses "$before")"
  settle_address "$new"
}

cmd_nebula() {
  local order="${1:-}" nebula
  need_root
  case "$order" in enroll | address) ;; *) die "usage: cosmos nebula enroll|address" ;; esac
  nebula="$(option NEBULA)"
  [ "$order" != enroll ] || [ "$nebula" = on ] || die "nebula is off: run cosmos set nebula on and cosmos apply first"
  # Noting the address opens a door, as marking a network private does: only at the console or from the cable.
  require_cable_origin
  # A cosmos apply that turns Nebula off removes its client: one at a time.
  hold_lock nebula || lock_refused "$?"
  [ -e "${APPLIED:?}" ] || die "the installation is not complete: run cosmos apply first"
  [ "$order" != enroll ] || [ -x "${LIB:?}/nebula/dnclient" ] ||
    die "nebula is on but its client is not installed: run cosmos apply first"
  exec 3<"${TTY_FILE:?}" || die "this order asks on a terminal"
  "nebula_$order"
}
