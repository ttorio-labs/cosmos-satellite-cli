# shellcheck shell=bash
# What the scripts of the cosmos program share: where its files are, the messages, and the options in
# /etc/cosmos/options. The options file is read line by line and never run as shell: a line that is not KEY=value
# for a known key, with a value that fits that key's pattern, is an error.
COSMOS_ETC="${COSMOS_ETC:-/etc/cosmos}"
COSMOS_STATE="${COSMOS_STATE:-/var/db/cosmos}"
COSMOS_LOG="${COSMOS_LOG:-/var/log/cosmos.log}"
# The locks of the runs that are going on live here, and not in the state: macOS empties /var/run at boot, so a lock
# can never outlive the machine's restart.
COSMOS_RUN="${COSMOS_RUN:-/var/run/cosmos}"
# One lock for every run that changes the machine (an apply, a revert, a confirm, a marking of a network).
readonly LOCK="$COSMOS_RUN/cosmos.lock"

# The scripts of root pin PATH to the system's folders. The tests add their fake commands first through COSMOS_TEST_BIN,
# and this honours it only when the process is not root (the user id is $EUID, which cannot be faked, or $1 for the
# tests): a run as root never takes a command from any other folder.
use_test_bin() {
  [ -n "${COSMOS_TEST_BIN:-}" ] || return 0
  [ "${1:-$EUID}" -ne 0 ] || return 0
  PATH="$COSMOS_TEST_BIN:$PATH"
}

say() { printf '%s\n' "$*"; }

die() {
  printf 'cosmos: %s\n' "$*" >&2
  exit 1
}

# Appends a line to the log of the program.
log() {
  local now
  now="$(date '+%Y-%m-%d %H:%M:%S')"
  printf '%s %s\n' "$now" "$*" >>"$COSMOS_LOG"
}

# One of the four numbers of an IPv4 address, 0 to 255, without zeros in front.
readonly OCTET='(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'

# The pattern that the value of an option must match; fails for a key that is not an option.
option_pattern() {
  case "$1" in
  MACHINE_TYPE) printf '%s' '^(server|mixed)$' ;;
  DEDICATED_SETTINGS | CABLE_ACCESS | PREVIEWS | PREVIEW_TUNNEL | PREVIEW_HTTPS | NEBULA) printf '%s' '^(on|off)$' ;;
  ISOLATE_INTERNAL_DISK | STARTUP_CHECK) printf '%s' '^(on|off)$' ;;
  AGENT_ACCOUNT) printf '%s' '^[a-z_][a-z0-9._-]{0,30}$' ;;
  PERSONAL_VOLUMES) printf '%s' '^[^,=#[:cntrl:]]+(,[^,=#[:cntrl:]]+)*$' ;;
  CABLE_PORT) printf '%s' '^en[0-9]+$' ;;
  PREVIEW_DOMAIN) printf '%s' '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?[.])+[a-z]{2,63}$' ;;
  NEBULA_ADDRESS) printf '^(%s[.]){3}%s$' "$OCTET" "$OCTET" ;;
  *) return 1 ;;
  esac
}

# What the pattern of an option cannot say. The address of Nebula is the one that a network gives a machine: never one
# of "this network" (0/8), a loopback (127/8), a link-local (169.254/16) or a multicast one, nor one of the reserved
# block that ends in the broadcast address (224/4 and 240/4). The domain of the previews leaves room for the label of
# the Mac in front of it: a DNS name has 253 characters at most, and a label 63.
value_allowed() {
  case "$1=$2" in
  NEBULA_ADDRESS=0.* | NEBULA_ADDRESS=127.* | NEBULA_ADDRESS=169.254.*) return 1 ;;
  NEBULA_ADDRESS=22[4-9].* | NEBULA_ADDRESS=2[3-5][0-9].*) return 1 ;;
  PREVIEW_DOMAIN=*) [ "${#2}" -le 189 ] ;;
  *) return 0 ;;
  esac
}

# The value that an option has when the file does not set it. The cable's port, the address of Nebula, the domain of
# the previews, the agents' account and the personal volumes have none: the person gives them, and the machine assumes
# none.
option_default() {
  case "$1" in
  CABLE_PORT | NEBULA_ADDRESS | PREVIEW_DOMAIN | AGENT_ACCOUNT | PERSONAL_VOLUMES) ;;
  MACHINE_TYPE) printf '%s' mixed ;;
  *) printf '%s' off ;;
  esac
}

# The value of an option in a file (the last line that sets it), or its default.
option_in() {
  local value=""
  if [ -r "$1" ]; then
    value="$(awk -F= -v key="$2" '$1 == key { value = substr($0, length(key) + 2) } END { print value }' "$1")"
  fi
  if [ -z "$value" ]; then
    value="$(option_default "$2")"
  fi
  printf '%s' "$value"
}

option() { option_in "$COSMOS_ETC/options" "$1"; }

# The keys that earlier versions wrote and this one no longer reads, which cosmos apply takes out of the options: the
# fixed address of the cable, and the name of Nebula's interface, which says nothing of whose tunnel it is.
readonly RETIRED_KEYS='CABLE_ADDRESS|NEBULA_INTERFACE'

# Succeeds when every line of the options file is blank, a comment, a retired key, or KEY=value with a known key and a
# valid value.
check_options() {
  local file="$COSMOS_ETC/options" line number=0 key value pattern
  [ -e "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    number=$((number + 1))
    case "$line" in '' | '#'*) continue ;; *) ;; esac
    key="${line%%=*}"
    value="${line#*=}"
    ! [[ "$key" =~ ^($RETIRED_KEYS)$ ]] || continue
    if [ "$key" = "$line" ] || ! pattern="$(option_pattern "$key")" || ! [[ "$value" =~ $pattern ]] ||
      ! value_allowed "$key" "$value"; then
      printf 'cosmos: %s line %s is not a known option with a valid value: %s\n' "$file" "$number" "$line" >&2
      return 1
    fi
  done <"$file"
}

# The lines of the options that the entry rules read, which a revert puts back and nothing else.
# shellcheck disable=SC2034  # read by cosmos.sh, which sources this file
readonly ENTRY_PATTERN="^(CABLE_ACCESS|CABLE_PORT|NEBULA_ADDRESS)="

# The names of the interfaces that have the IPv4 address $1, one per line, as ifconfig -a tells them. Fails when
# ifconfig does not answer.
interfaces_with() {
  local listing
  listing="$(ifconfig -a 2>/dev/null)" || return 1
  printf '%s\n' "$listing" | awk -v address="$1" '
    /^[^ \t]/ { name = $1; sub(/:$/, "", name) }
    $1 == "inet" && $2 == address && name != "" { print name }'
}

# Succeeds when a path is owned by root and nobody else can write it: what root launchd jobs may run from.
root_only_path() {
  local info
  info="$(stat -f '%u %Lp' "$1")" || return 1
  [ "${info%% *}" = 0 ] || return 1
  [ $((8#${info##* } & 8#022)) -eq 0 ]
}

# Succeeds when the folder of the program and every folder above it are root's and closed to others.
lib_is_safe() {
  local path="$1"
  while [ -n "$path" ]; do
    root_only_path "$path" || return 1
    path="${path%/*}"
  done
}

# The start time of a process, as ps tells it: with the pid it says that a process is the one that took a lock. It is
# asked in the C locale and UTC, so that a run under sudo (which keeps LANG) and a launchd job (which has none) write
# and read the same text; in another locale the same process would look like another one, and a live lock stale.
proc_start() {
  local started=""
  started="$(LC_ALL=C TZ=UTC ps -o lstart= -p "$1" 2>/dev/null)" || started=""
  printf '%s' "$started"
}

# Succeeds when the process that wrote the holder file of the lock is still there: the pid exists and it started when
# the file says, so that a pid that the system gave to another process later is not taken for the holder. When ps says
# nothing about a pid that exists, the holder is taken as alive: a lock is never judged stale for a ps that failed.
lock_holder_alive() {
  local line pid started
  line="$(cat "$1/holder" 2>/dev/null || true)"
  pid="${line%% *}"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  started="$(proc_start "$pid")"
  [ -z "$started" ] || [ "$started" = "${line#* }" ]
}

# A lock is stale when its holder is gone, or when it has no holder file after 120 s (whoever made it died between
# making the folder and writing the file).
lock_is_stale() {
  if [ -e "$1/holder" ]; then
    if lock_holder_alive "$1"; then return 1; else return 0; fi
  fi
  local old
  old="$(find "$1" -maxdepth 0 -mmin +2 2>/dev/null || true)"
  [ -n "$old" ]
}

# Dies unless the folder of the locks is root's and closed to others: anyone who could write in it could hold the
# locks, or release them, in root's place.
check_run_dir() {
  mkdir -p "$COSMOS_RUN" 2>/dev/null || true
  root_only_path "$COSMOS_RUN" || die "the folder of the locks, $COSMOS_RUN, is not root's alone"
}

# Removes the files that earlier versions kept in the state for their locks.
clear_old_locks() {
  rm -rf "$COSMOS_STATE/apply.pid" "$COSMOS_STATE/entry.lock" "$COSMOS_STATE/confirmed-during-apply"
}

# Why the last lock could not be taken at all (status 2 of take_lock), for the caller to say.
LOCK_WHY=""

# Keeps why a lock cannot be taken at all, and writes it in the log.
no_lock() {
  LOCK_WHY="$1"
  log "lock: $1" || true
}

# Opens the guard of the lock at the folder $1 as the descriptor 9 of the run, and makes it when there is none, for
# root alone: whoever can open a guard, even only to read it, can hold it, and with it the lock.
open_guard() {
  local mask rc=0
  mask="$(umask)"
  umask 077
  { exec 9>>"$1.guard"; } 2>/dev/null || rc=1
  umask "$mask"
  return "$rc"
}

# Takes the lock at the folder $1 for the kind of run $2 (apply, revert, confirm, entry, network, preview, nebula). It
# fails with status 1 when a live run holds it, and with status 2 when it cannot be taken at all (LOCK_WHY and the log
# say why). A run looks at the lock, removes a stale one and makes its own only while it holds the guard of the lock:
# the file next to the folder that the kernel locks for the descriptor 9 of the run (lockf) and unlocks when the
# descriptor is closed or the run dies, so that a guard is never left held. Two runs therefore never judge the same
# lock at the same time, which is what let two of them win a stale lock, or none. The caller sets the trap that calls
# release_lock BEFORE this, so a signal in the middle leaves nothing behind that is not stale.
take_lock() {
  local dir="$1" started rc=0
  started="$(proc_start "$$")"
  # A holder without a start time could never be told from another process: no lock is better than that one.
  if [ -z "$started" ]; then
    no_lock "cannot read the start time of this process"
    return 2
  fi
  # The guard is opened once: the lock is looked at only with the descriptor that was opened.
  if ! open_guard "$dir"; then
    no_lock "cannot open the guard of the lock, $dir.guard"
    return 2
  fi
  guarded_take "$dir" "$2" "$started" || rc=$?
  exec 9>&-
  return "$rc"
}

# What take_lock does with the guard of the lock open as the descriptor 9. The folder is made with mkdir, and the
# holder file (pid and start time) is written in a temporary file and moved into place, so that a run that reads the
# lock without the guard never sees it half written.
guarded_take() {
  local rc=0
  lockf -s -t "${COSMOS_GUARD_WAIT:-5}" 9 || rc=$?
  # Another run holds the guard past the wait (75, EX_TEMPFAIL): it is taking the lock or giving it up right now.
  [ "$rc" -ne 75 ] || return 1
  if [ "$rc" -ne 0 ]; then
    no_lock "cannot lock the guard of the lock, $1.guard (lockf ended with $rc)"
    return 2
  fi
  if ! mkdir "$1" 2>/dev/null; then
    lock_is_stale "$1" || return 1
    rm -rf "$1" || return 1
    mkdir "$1" 2>/dev/null || return 1
  fi
  if printf '%s\n' "$2" >"$1/kind" && printf '%s %s\n' "$$" "$3" >"$1/holder.$$" && mv "$1/holder.$$" "$1/holder"; then
    return 0
  fi
  rm -rf "$1"
  return 1
}

# Takes the lock, trying every COSMOS_LOCK_POLL seconds up to COSMOS_LOCK_TRIES times.
wait_lock() {
  local tries=0 rc
  while :; do
    rc=0
    take_lock "$1" "$2" || rc=$?
    [ "$rc" -eq 1 ] || return "$rc"
    tries=$((tries + 1))
    [ "$tries" -lt "${COSMOS_LOCK_TRIES:-30}" ] || return 1
    sleep "${COSMOS_LOCK_POLL:-1}"
  done
}

# Gives the lock up, only if this process is the one that holds it: a run that did not get it must not remove another's.
# It is removed under the guard, as it was made, so that a run that is taking the lock never sees it half removed. When
# the guard cannot be had (it does not open, or it stays held past the wait), the lock is removed all the same.
release_lock() {
  local line
  line="$(cat "$1/holder" 2>/dev/null || true)"
  [ "${line%% *}" = "$$" ] || return 0
  if open_guard "$1"; then lockf -s -t "${COSMOS_GUARD_WAIT:-5}" 9 || true; fi
  rm -rf "$1"
  exec 9>&-
}

# Takes the lock of the machine's changes for the kind of run $1, and gives it up when the run ends or is stopped.
hold_lock() {
  trap 'release_lock "$LOCK"' EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  check_run_dir
  take_lock "$LOCK" "$1"
}

# Ends the run saying why the lock could not be taken at all (status 2 of take_lock).
die_no_lock() { die "$LOCK_WHY, so the lock cannot be taken"; }

# Says why the lock of the machine's changes was not taken, from the status $1 of take_lock, and ends the run.
lock_refused() {
  local kind
  [ "$1" -ne 2 ] || die_no_lock
  kind="$(cat "$LOCK/kind" 2>/dev/null || true)"
  die "the lock of the changes is held by: ${kind:-a run}; try again in a minute"
}

# Notes what is applied when there was nothing to apply, under the lock of the changes like every other writer.
record_idle() {
  hold_lock apply || lock_refused "$?"
  record_applied ""
}
