# shellcheck shell=bash
# What the scripts of the hangar program share: where its files are, the messages, and the options in
# /etc/hangar/options. The options file is read line by line and never run as shell: a line that is not KEY=value
# for a known key, with a value that fits that key's pattern, is an error.
HANGAR_ETC="${HANGAR_ETC:-/etc/hangar}"
HANGAR_STATE="${HANGAR_STATE:-/var/db/hangar}"
HANGAR_LOG="${HANGAR_LOG:-/var/log/hangar.log}"
# The locks of the runs that are going on live here, and not in the state: macOS empties /var/run at boot, so a lock
# can never outlive the machine's restart.
HANGAR_RUN="${HANGAR_RUN:-/var/run/hangar}"
# One lock for every run that changes the machine (an apply, a revert, a confirm, a marking of a network).
readonly LOCK="$HANGAR_RUN/hangar.lock"

# The scripts of root pin PATH to the system's folders. The tests add their fake commands first through HANGAR_TEST_BIN,
# and this honours it only when the process is not root (the user id is $EUID, which cannot be faked, or $1 for the
# tests): a run as root never takes a command from any other folder.
use_test_bin() {
  [ -n "${HANGAR_TEST_BIN:-}" ] || return 0
  [ "${1:-$EUID}" -ne 0 ] || return 0
  PATH="$HANGAR_TEST_BIN:$PATH"
}

say() { printf '%s\n' "$*"; }

die() {
  printf 'hangar: %s\n' "$*" >&2
  exit 1
}

# Appends a line to the log of the program.
log() {
  local now
  now="$(date '+%Y-%m-%d %H:%M:%S')"
  printf '%s %s\n' "$now" "$*" >>"$HANGAR_LOG"
}

# The pattern that the value of an option must match; fails for a key that is not an option.
option_pattern() {
  case "$1" in
  MACHINE_TYPE) printf '%s' '^(server|mixed)$' ;;
  DEDICATED_SETTINGS | CABLE_ACCESS) printf '%s' '^(on|off)$' ;;
  CABLE_ADDRESS) printf '%s' '^([0-9]{1,3}\.){3}[0-9]{1,3}$' ;;
  CABLE_PORT) printf '%s' '^en[0-9]+$' ;;
  NEBULA_INTERFACE) printf '%s' '^[a-z]+[0-9]+$' ;;
  *) return 1 ;;
  esac
}

# The value that an option has when the file does not set it. The cable's port and address have none: the person
# gives them, and the machine assumes neither.
option_default() {
  case "$1" in
  CABLE_ADDRESS | CABLE_PORT) ;;
  NEBULA_INTERFACE) printf '%s' nebula1 ;;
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

option() { option_in "$HANGAR_ETC/options" "$1"; }

# Succeeds when every line of the options file is blank, a comment or KEY=value with a known key and a valid value.
check_options() {
  local file="$HANGAR_ETC/options" line number=0 key value pattern
  [ -e "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    number=$((number + 1))
    case "$line" in '' | '#'*) continue ;; *) ;; esac
    key="${line%%=*}"
    value="${line#*=}"
    if [ "$key" = "$line" ] || ! pattern="$(option_pattern "$key")" || ! [[ "$value" =~ $pattern ]]; then
      printf 'hangar: %s line %s is not a known option with a valid value: %s\n' "$file" "$number" "$line" >&2
      return 1
    fi
  done <"$file"
}

# The lines of the options that the entry rules read, which a revert puts back and nothing else.
# shellcheck disable=SC2034  # read by hangar.sh, which sources this file
readonly ENTRY_PATTERN="^(CABLE_ACCESS|CABLE_ADDRESS|CABLE_PORT|NEBULA_INTERFACE)="

# The network port that the default route uses, or nothing when it cannot be read.
default_interface() {
  local route
  route="$(route -n get default)" || return 0
  printf '%s\n' "$route" | awk '$1 == "interface:" { print $2; exit }'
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
  mkdir -p "$HANGAR_RUN" 2>/dev/null || true
  root_only_path "$HANGAR_RUN" || die "the folder of the locks, $HANGAR_RUN, is not root's alone"
}

# Removes the files that earlier versions kept in the state for their locks.
clear_old_locks() {
  rm -rf "$HANGAR_STATE/apply.pid" "$HANGAR_STATE/entry.lock" "$HANGAR_STATE/confirmed-during-apply"
}

# Takes the lock at the folder $1 for the kind of run $2 (apply, revert, confirm, entry), or fails when a live run
# holds it. The folder is made with mkdir, which only one run can win, and the holder file (pid and start time) is
# written in a temporary file and moved into place, so that it is never seen half written. A stale lock is moved to a
# name of its own (again only one run wins the move) and removed, and the lock is tried once more. The caller sets the
# trap that calls release_lock BEFORE this, so a signal in the middle leaves nothing behind that is not stale.
take_lock() {
  local dir="$1" attempt started
  started="$(proc_start "$$")"
  # A holder without a start time could never be told from another process: no lock is better than that one. It is
  # said (status 2, and the log), and not taken for a lock that a live run holds (status 1).
  if [ -z "$started" ]; then
    log "lock: cannot read the start time of this process" || true
    return 2
  fi
  for attempt in 1 2 3; do
    if mkdir "$dir" 2>/dev/null; then
      if printf '%s\n' "$2" >"$dir/kind" &&
        printf '%s %s\n' "$$" "$started" >"$dir/holder.$$" && mv "$dir/holder.$$" "$dir/holder"; then
        return 0
      fi
      rm -rf "$dir"
      return 1
    fi
    lock_is_stale "$dir" || return 1
    reclaim_lock "$dir" "$attempt"
  done
  return 1
}

# Takes a stale lock away: it is moved to a name of its own (only one of the runs that try wins the move) and removed.
# What was moved is looked at again: if a run made a new lock between the look at the old one and the move, what was
# moved is that live lock, and it is put back, unless yet another lock has been made in its place: then that one stays
# (a put-back into a folder that exists would end up inside it) and the moved one is discarded, and it is said.
reclaim_lock() {
  local gone="$1.stale.$$.$2"
  mv "$1" "$gone" 2>/dev/null || return 0
  if lock_is_stale "$gone"; then
    rm -rf "$gone"
  elif [ -e "$1" ]; then
    printf 'hangar: two locks at %s; the one made first is discarded\n' "$1" >&2
    rm -rf "$gone"
  else
    mv "$gone" "$1" 2>/dev/null || true
  fi
}

# Takes the lock, trying every HANGAR_LOCK_POLL seconds up to HANGAR_LOCK_TRIES times.
wait_lock() {
  local tries=0 rc
  while :; do
    rc=0
    take_lock "$1" "$2" || rc=$?
    [ "$rc" -eq 1 ] || return "$rc"
    tries=$((tries + 1))
    [ "$tries" -lt "${HANGAR_LOCK_TRIES:-30}" ] || return 1
    sleep "${HANGAR_LOCK_POLL:-1}"
  done
}

# Gives the lock up, only if this process is the one that holds it: a run that did not get it must not remove another's.
release_lock() {
  local line
  line="$(cat "$1/holder" 2>/dev/null || true)"
  if [ "${line%% *}" = "$$" ]; then rm -rf "$1"; fi
}

# Takes the lock of the machine's changes for the kind of run $1, and gives it up when the run ends or is stopped.
hold_lock() {
  trap 'release_lock "$LOCK"' EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  check_run_dir
  take_lock "$LOCK" "$1"
}

die_no_start_time() { die "cannot read the start time of this process, so the lock cannot be taken"; }

# Says why the lock of the machine's changes was not taken, from the status $1 of take_lock, and ends the run.
lock_refused() {
  local kind
  [ "$1" -ne 2 ] || die_no_start_time
  kind="$(cat "$LOCK/kind" 2>/dev/null || true)"
  die "the lock of the changes is held by: ${kind:-a run}; try again in a minute"
}
