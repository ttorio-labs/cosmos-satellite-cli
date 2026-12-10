#!/bin/bash
# The cosmos program (spec machine-setup): the options of the machine and what is applied of them, and the entry rules.
# cosmos.sh list | set NAME VALUE | apply [--check] | check | confirm | network private|public | preview token|password
# | nebula enroll|address | init TYPE
# revert is for the launchd job that puts a change of the entry rules back when it is not confirmed.
set -euo pipefail
# The root program looks for its commands only in the system's folders, whatever PATH it was started with; the tests
# put their fake commands first through COSMOS_TEST_BIN, which use_test_bin honours only when this is not root.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=origin.sh
. "$here/origin.sh"
# shellcheck source=preview.sh
. "$here/preview.sh"
# shellcheck source=nebula.sh
. "$here/nebula.sh"
use_test_bin
readonly LIB="${COSMOS_LIB:-${here%/*}}"
readonly APPLIED="$COSMOS_STATE/applied-options"
readonly APPLIED_CLIENT="$COSMOS_STATE/applied-nebula-client"
readonly PENDING="$COSMOS_STATE/pending"
# The mark that a confirm leaves when it comes while an apply runs, where the machine's restart empties it.
readonly CONFIRMED="$COSMOS_RUN/confirmed-during-apply"
readonly REVERT_PLIST="${COSMOS_LAUNCHD_DIR:-/Library/LaunchDaemons}/com.cosmos.revert.plist"
readonly ALL_TAGS="cleanup,filevault,firewall,dedicated,isolation,disks,cable,entry,previews,nebula"
readonly PREVIEW_KEYS=(PREVIEWS PREVIEW_TUNNEL PREVIEW_HTTPS PREVIEW_DOMAIN)
readonly ISO=(AGENT_ACCOUNT ISOLATE_INTERNAL_DISK PERSONAL_VOLUMES STARTUP_CHECK)
readonly OPTION_KEYS=(DEDICATED_SETTINGS CABLE_ACCESS CABLE_PORT "${PREVIEW_KEYS[@]}" NEBULA NEBULA_ADDRESS "${ISO[@]}")
readonly ANCHOR="com.apple/250.cosmos-entry"
readonly ENTRY_PLIST="${COSMOS_LAUNCHD_DIR:-/Library/LaunchDaemons}/com.cosmos.network-entry.plist"
readonly SSHD_LABEL="system/com.openssh.sshd"
readonly TTY_FILE="${COSMOS_TTY:-/dev/tty}"

usage() {
  say 'usage: cosmos [list | set NAME on|off|VALUE | apply [--check] | check | confirm | network private|public |'
  say '              preview token|password | nebula enroll|address]'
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
  AGENT_ACCOUNT) printf isolation ;;
  ISOLATE_INTERNAL_DISK | PERSONAL_VOLUMES) printf disks ;;
  STARTUP_CHECK) ;;
  CABLE_*) printf cable ;;
  PREVIEW*) printf previews ;;
  NEBULA) printf nebula ;;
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
  if swap_pending; then say 'nebula client: another one comes with this package (pending)'; fi
  say_previews
  say 'isolation of the agents: cosmos check (as root) says whether each measure is in place.'
}

# Where the previews open. With HTTPS applied, which the names file of the authority says, what authority.sh shows of
# it; without it, the index over Nebula, once the address of the Mac in it is noted and the previews are on.
say_previews() {
  local address previews
  if [ -e "$COSMOS_ETC/preview-authority/names" ]; then
    "$here/authority.sh" show
    return 0
  fi
  address="$(option NEBULA_ADDRESS)"
  previews="$(option PREVIEWS)"
  [ -n "$address" ] && [ "$previews" = on ] || return 0
  say "previews over Nebula: http://$address:8080"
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

# Leaves in the file $1 only the lines that do not match the pattern $2, and then the lines $3 and on. The file is
# never seen half written.
rewrite_lines() {
  local file="$1" pattern="$2"
  shift 2
  {
    grep -Ev "$pattern" "$file" || true
    [ "$#" -eq 0 ] || printf '%s\n' "$@"
  } >"$file.new"
  chmod 644 "$file.new"
  mv "$file.new" "$file"
}

write_option() {
  local file="$COSMOS_ETC/options"
  [ -e "$file" ] || die "there is no options file: run the installer first"
  rewrite_lines "$file" "^$1=" "$1=$2"
}

# The cable's port is only said, never assumed. It may carry a router too: then the rules take it for one more network.
check_cable_port() {
  local pattern
  pattern="$(option_pattern CABLE_PORT)"
  [[ "$1" =~ $pattern ]] || die "invalid value for cable-port: $1"
}

# Asks on the terminal for the port of the cable, checks it and prints it. The machine takes its address on the cable by
# itself: a link-local one, which the phone or the tablet finds by Bonjour.
ask_cable() {
  local port
  printf 'Network port of the cable, such as en5: ' >&2
  read -r port <&3 || port=""
  check_cable_port "$port"
  printf '%s' "$port"
}

# What turning on the access by cable needs: the port, asked when the options do not hold it.
ensure_cable() {
  local port
  port="$(option CABLE_PORT)"
  if [ -z "$port" ]; then
    port="$(ask_cable)"
    write_option CABLE_PORT "$port"
  else
    check_cable_port "$port"
  fi
}

# Access by cable needs the typed yes of the warning, and then its port.
turn_cable_on() {
  confirm_cable || die "cable-access stays off: it was not confirmed"
  ensure_cable
}

# The checks and the questions that some options have before they are written.
prepare_option() {
  case "$1" in
  CABLE_PORT) check_cable_port "$2" ;;
  AGENT_ACCOUNT) "$here/isolation.sh" account "$2" ;;
  ISOLATE_INTERNAL_DISK) [ "$2" != on ] || "$here/isolation.sh" internal-check ;;
  CABLE_ACCESS) [ "$2" != on ] || turn_cable_on ;;
  PREVIEW_TUNNEL) [ "$2" != on ] || previews_are_on preview-tunnel ;;
  PREVIEW_HTTPS) [ "$2" != on ] || previews_are_on preview-https ;;
  PREVIEW_DOMAIN) https_is_off ;;
  *) ;;
  esac
}

# What turning an option off takes with it.
turn_off_with() {
  local tunnel https address
  [ "$2" = off ] || return 0
  # Without the entry there is no gate and nothing serves HTTPS: turning the previews off turns both off with them.
  tunnel="$(option PREVIEW_TUNNEL)"
  if [ "$1" = PREVIEWS ] && [ "$tunnel" = on ]; then
    write_option PREVIEW_TUNNEL off
    say 'preview-tunnel is off too: it needs previews.'
  fi
  https="$(option PREVIEW_HTTPS)"
  if [ "$1" = PREVIEWS ] && [ "$https" = on ]; then
    write_option PREVIEW_HTTPS off
    say 'preview-https is off too: it needs previews.'
  fi
  # Without the client the address is nobody's: turning Nebula off closes its door too.
  address="$(option NEBULA_ADDRESS)"
  if [ "$1" = NEBULA ] && [ -n "$address" ]; then
    rewrite_lines "$COSMOS_ETC/options" '^NEBULA_ADDRESS='
    say 'nebula-address is removed too: without Nebula no interface has it.'
  fi
}

# The domain of the previews has no off: the word takes it out of the options.
remove_preview_domain() {
  https_is_off
  [ -e "$COSMOS_ETC/options" ] || die "there is no options file: run the installer first"
  rewrite_lines "$COSMOS_ETC/options" '^PREVIEW_DOMAIN='
  say 'preview-domain is removed; run cosmos apply to apply it.'
}

cmd_set() {
  local name="${1:-}" value="${2:-}" key pattern
  need_root
  case "$name" in filevault | firewall | disk-encryption) die "$name is always on" ;; *) ;; esac
  key="$(printf '%s' "$name" | tr 'a-z-' 'A-Z_')"
  [ "$key" != MACHINE_TYPE ] || die "the machine type is chosen when the installer runs"
  # The address is noted only after it is seen on the interface of Nebula, from the console or the cable.
  [ "$key" != NEBULA_ADDRESS ] || die "nebula-address is written by cosmos nebula address, not by cosmos set"
  pattern="$(option_pattern "$key")" || die "unknown option: $name"
  if [ "$key" = PREVIEW_DOMAIN ] && [ "$value" = off ]; then
    remove_preview_domain
    return 0
  fi
  if [ "$value" = off ] && { [ "$key" = AGENT_ACCOUNT ] || [ "$key" = PERSONAL_VOLUMES ]; }; then
    # The options that have no off: the word takes them out, and the measures they gave stay as they are.
    [ -e "$COSMOS_ETC/options" ] || die "there is no options file: run the installer first"
    rewrite_lines "$COSMOS_ETC/options" "^$key="
    say "$name is removed; run cosmos apply to apply it."
    return 0
  fi
  if ! [[ "$value" =~ $pattern ]] || ! value_allowed "$key" "$value"; then die "invalid value for $name: $value"; fi
  prepare_option "$key" "$value"
  write_option "$key" "$value"
  say "$name is $value; run cosmos apply to apply it."
  turn_off_with "$key" "$value"
}

cmd_init() {
  local type="${1:-}" file="$COSMOS_ETC/options" port="" dedicated=off cable=off
  need_root
  case "$type" in server | mixed) ;; *) die "the machine type is server or mixed" ;; esac
  if [ -e "$file" ]; then
    say 'The options already exist and stay as they are.'
    return 0
  fi
  mkdir -p "$COSMOS_ETC"
  [ "$type" != server ] || dedicated=on
  # Everything is asked before anything is written: a question that fails leaves no options file, and not half of one.
  if [ "$type" = server ]; then
    if confirm_cable; then
      port="$(ask_cable)"
      cable=on
    else
      say 'Access by cable stays off: turn it on later with cosmos set cable-access on.'
    fi
  fi
  {
    printf '%s\n' "MACHINE_TYPE=$type" "DEDICATED_SETTINGS=$dedicated" "CABLE_ACCESS=$cable"
    [ -z "$port" ] || printf '%s\n' "CABLE_PORT=$port"
  } >"$file.new"
  chmod 644 "$file.new"
  mv "$file.new" "$file"
}

# The tags of the isolation (a comma after each) with something to do although no option changed: a measure undone.
isolation_drift() {
  local drift
  drift="$("$here/isolation.sh" drift 2>/dev/null)" || return 0
  printf '%s' "${drift:+$drift,}"
}

# The tags of what changed since the last apply, or all of them when nothing was applied yet. A fixed address of the
# cable that was applied puts the cable's service back to automatic, and a name of Nebula's interface, applied or only
# written in the options, has the entry rule computed again without it. A package that pins another client of Nebula
# than the one applied has the role of Nebula run again, with Nebula on, and that is what swaps the client: not from
# an SSH session that does not come from the cable, where the swap waits.
changed_tags() {
  local key tag tags="," before now
  if [ ! -e "$APPLIED" ]; then
    printf '%s' "$ALL_TAGS"
    return 0
  fi
  if grep -q '^CABLE_ADDRESS=' "$APPLIED"; then tags=",cable,"; fi
  if grep -qs '^NEBULA_INTERFACE=' "$APPLIED" "$COSMOS_ETC/options"; then tags="${tags}entry,"; fi
  if client_to_swap && ! swap_waits; then tags="${tags}nebula,"; fi
  tags="$tags$(isolation_drift)"
  for key in "${OPTION_KEYS[@]}"; do
    before="$(option_in "$APPLIED" "$key")"
    now="$(option "$key")"
    tag="$(tag_of "$key")"
    if [ "$before" != "$now" ] && [ -n "$tag" ]; then
      case "$tags" in *",$tag,"*) ;; *) tags="$tags$tag," ;; esac
    fi
  done
  tags="${tags#,}"
  printf '%s' "${tags%,}"
}

# The cable turns Remote Login on: the isolation, which makes its access group, goes with it; the revert ($3) skips it.
run_ansible() {
  local tags="$1" args=(-i 'localhost,' -c local site.yml)
  [ "${3:-}" != revert ] || args+=(--skip-tags "isolation,disks")
  [[ ",$tags," != *,cable,* || ",$tags," == *,isolation,* || "${3:-}" = revert ]] || tags="isolation,$tags"
  args+=(--tags "$tags" -e "cosmos_options_file=$COSMOS_ETC/options")
  [ "$2" = no ] || args+=(--check --diff)
  (cd "$LIB/ansible" && ANSIBLE_CONFIG="$LIB/ansible/ansible.cfg" "$LIB/venv/bin/ansible-playbook" "${args[@]}")
}

write_revert_plist() {
  cat >"$REVERT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.cosmos.revert</string>
  <key>ProgramArguments</key><array><string>$here/cosmos.sh</string><string>revert</string></array>
  <key>StartInterval</key><integer>300</integer>
  <key>StandardErrorPath</key><string>$COSMOS_LOG</string>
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
  if [ -e "$COSMOS_ETC/private-networks" ]; then
    cp "$COSMOS_ETC/private-networks" "$PENDING/private-networks"
  fi
  { date -v+5M +%H:%M 2>/dev/null || printf '5 minutes from now\n'; } >"$PENDING/deadline"
  write_revert_plist
  launchctl bootstrap system "$REVERT_PLIST"
  say "The entry rules changed. Run cosmos confirm within 5 minutes, or they are put back."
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
  rm -rf "${COSMOS_STATE:?}/pending"
  rm -f "$REVERT_PLIST"
  launchctl bootout system/com.cosmos.revert || true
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
  ssh_only_on_cable $sshds || die "the first apply over SSH is accepted only from the cable"
}

# Takes the retired keys out of the options, and says so: the fixed address of the cable and the name of Nebula's
# interface.
drop_retired_keys() {
  local file="$COSMOS_ETC/options"
  grep -Eq "^($RETIRED_KEYS)=" "$file" 2>/dev/null || return 0
  if grep -q '^CABLE_ADDRESS=' "$file"; then
    say 'The fixed address of the cable is retired: the cable takes a link-local address by itself.'
  fi
  if grep -q '^NEBULA_INTERFACE=' "$file"; then
    say 'The name of the interface of Nebula is retired: the entry rule opens no interface by its name. It finds the'
    say 'one of Nebula by the address that cosmos nebula address writes.'
  fi
  rewrite_lines "$file" "^($RETIRED_KEYS)="
}

# Takes the options as applied and, when the role of Nebula was among what ran ($1 has the tags), the client of
# Nebula that the package pins: a swap that waits stays pending.
record_applied() {
  mkdir -p "$COSMOS_STATE"
  cp "$COSMOS_ETC/options" "$APPLIED"
  case ",$1," in *,nebula,*) pinned_client >"$APPLIED_CLIENT" ;; *) ;; esac
}

cmd_apply() {
  local check=no tags ENTRY_TOUCHED=no
  need_root
  case "${1:-}" in '') ;; --check) check=yes ;; *) die "apply takes only --check" ;; esac
  check_options || exit 1
  # Once, here: nothing reads what earlier versions kept in the state for their locks.
  [ "$check" = yes ] || clear_old_locks
  tags="$(changed_tags)"
  say_client_swap "$tags"
  [ "$check" = yes ] || drop_retired_keys
  if [ -z "$tags" ]; then
    say 'Nothing to apply.'
    [ "$check" = yes ] || record_idle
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
    record_applied "$tags"
    case ",$tags," in *,previews,*) say_previews ;; *) ;; esac
  fi
}

# Tells, measure by measure, whether the isolation of the agents is in place.
cmd_check() {
  need_root
  check_options || exit 1
  "$here/isolation.sh" check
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
  launchctl bootout system/com.cosmos.network-entry || true
  rm -f "$ENTRY_PLIST"
  pfctl -a "$ANCHOR" -F rules || log "revert: the anchor could not be flushed"
  restore_remote_login
}

# A later change that was not confirmed: only the entry options and the list of networks go back, in the options and in
# what is recorded as applied, so that the rest of the options stays as it is.
revert_change() {
  restore_entry_options "$COSMOS_ETC/options"
  restore_entry_options "$APPLIED"
  if [ -e "$PENDING/private-networks" ]; then
    cp "$PENDING/private-networks" "$COSMOS_ETC/private-networks"
  else
    rm -f "$COSMOS_ETC/private-networks"
  fi
  run_ansible cable,entry no revert || log "revert: ansible could not put the cable and the entry back"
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

change_list() {
  local list="$COSMOS_ETC/private-networks" kept="$COSMOS_ETC/private-networks.new"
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
  local action="${1:-}" pair verb=remove
  need_root
  case "$action" in
  private) require_cable_origin ;;
  public) ;;
  *) die "usage: cosmos network private|public" ;;
  esac
  hold_lock network || lock_refused "$?"
  pair="$("$here/network-entry.sh" current)" || die "cannot read the name or the router of the current network"
  [ -e "$APPLIED" ] || die "the installation is not complete: run cosmos apply first"
  arm_countdown
  mkdir -p "$COSMOS_ETC"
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
check) cmd_check ;;
confirm) cmd_confirm ;;
revert) cmd_revert ;;
network) cmd_network "$@" ;;
preview) cmd_preview "$@" ;;
nebula) cmd_nebula "$@" ;;
*)
  usage >&2
  exit 1
  ;;
esac
