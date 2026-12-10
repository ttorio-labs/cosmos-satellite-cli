#!/bin/bash
# The isolation of the agents (spec machine-setup): what cosmos keeps apart from them, and the check of it.
# isolation.sh account NAME | plan | volumes | fstab-lines | mounted | drift | check | group-make GROUP ACCOUNT... |
#              access-ready | internal-check
# plan says, one line per change, what the accounts still need: filevault-remove ACCOUNT, group-create GROUP ACCOUNT...,
# group-add GROUP ACCOUNT, group-remove GROUP ACCOUNT and home PATH. volumes says the volumes that stay unmounted (UUID,
# name and device, separated by the unit separator 0x1f), fstab-lines the lines of /etc/fstab for them, and mounted the
# mount points of those that are mounted now. drift says the tags of Ansible that have something to do, and check tells
# whether each measure is in place. group-make makes an access group with its members, access-ready says whether Remote
# Login has a group fit to let it be turned on, and internal-check whether isolate-internal-disk could be on. The
# Ansible roles isolation and disks make the changes; this reads and decides.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
. "$here/lib.sh"
use_test_bin
readonly FSTAB="${COSMOS_FSTAB:-/etc/fstab}"
readonly FSTAB_BEGIN="# BEGIN cosmos: volumes not mounted"
readonly FSTAB_END="# END cosmos: volumes not mounted"
readonly ACCESS_GROUPS=(com.apple.access_ssh com.apple.access_screensharing)
readonly ARD_FLAG="${COSMOS_ARD_FLAG:-/Library/Application Support/Apple/Remote Desktop/RemoteManagement.launchd}"
readonly US=$'\x1f'
readonly OLD_BEGIN="# BEGIN hangar: internal disk not mounted"

# The members of a group, one per line; nothing when the group does not exist or has none.
members_of() {
  dscl . -read "/Groups/$1" GroupMembership 2>/dev/null |
    awk '/^GroupMembership:/ { for (i = 2; i <= NF; i++) print $i }' || true
}

group_exists() { dscl . -read "/Groups/$1" >/dev/null 2>&1; }

user_exists() { dscl . -read "/Users/$1" RecordName >/dev/null 2>&1; }

# Succeeds when the account $2 is among the members that the text $1 lists.
listed() { grep -qxF -- "$2" <<<"$1"; }

# The administrators' accounts that exist, one per line, in ADMINS: the members of the admin group, but root, the
# accounts of the system and the agents' ($1). Run in the main shell: a group that cannot be read, or that has no
# account, ends the run, because nothing may be done with the access groups then.
load_admins() {
  local name members
  members="$(dscl . -read /Groups/admin GroupMembership 2>/dev/null)" || die "dscl cannot read the admin group"
  ADMINS=""
  while read -r name; do
    case "$name" in '' | GroupMembership: | root | _* | "$1") continue ;; *) ;; esac
    ! user_exists "$name" || ADMINS="$ADMINS$name"$'\n'
  done <<<"${members//[[:space:]]/$'\n'}"
  [ -n "$ADMINS" ] || die "the admin group has no administrator account: the access groups would be empty"
}

# Dies when the tool $1 is not here (the shell says 127 when it cannot find a command), whose status was $2.
tool_here() { [ "$2" -ne 127 ] || die "$1 is not here"; }

# The home folder of an account, or nothing when it has none.
home_of() {
  dscl . -read "/Users/$1" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory: //p' || true
}

# The agents' account leaves FileVault, and an administrator must be left in it to unlock the disk.
plan_filevault() {
  local list users admin remaining=no rc=0
  list="$(fdesetup list 2>/dev/null)" || rc=$?
  tool_here fdesetup "$rc"
  [ "$rc" -eq 0 ] || die "fdesetup cannot list the users of FileVault"
  users="$(awk -F, 'NF && $1 != "" { print $1 }' <<<"$list")"
  listed "$users" "$1" || return 0
  while read -r admin; do
    [ -z "$admin" ] || ! listed "$users" "$admin" || remaining=yes
  done <<<"$ADMINS"
  [ "$remaining" = yes ] || die "no administrator is in FileVault apart from $1: add one to it before this"
  say "filevault-remove $1"
}

# The agents' account is one that exists, is not a system account (UID 501 or more) and is a standard one: the
# membership of admin is asked of the system, which follows nested groups, and no answer is no answer.
account() {
  local uid answer home rc=0
  home="$(home_of "$1")" || home=""
  [ -n "$home" ] || die "there is no account named $1"
  uid="$(dscl . -read "/Users/$1" UniqueID 2>/dev/null | sed -n 's/^UniqueID: //p')" || uid=""
  { [[ "$uid" =~ ^[0-9]+$ ]] && [ "$uid" -ge 501 ]; } || die "$1 is not an account of a person (its UID is under 501)"
  answer="$(dsmemberutil checkmembership -U "$1" -G admin 2>&1)" || rc=$?
  tool_here dsmemberutil "$rc"
  case "$answer" in
  *"is not a member"*) ;;
  *"is a member"*) die "$1 is an administrator: make it a standard account first" ;;
  *) die "dsmemberutil cannot say whether $1 is an administrator" ;;
  esac
}

# Dies when the account $3 reaches the group $1 through a group inside it (it is not among the members $2): the
# person takes it out. A direct member is for the plan to take out.
agent_not_nested() {
  local answer rc=0
  ! listed "$2" "$3" || return 0
  answer="$(dsmemberutil checkmembership -U "$3" -G "$1" 2>&1)" || rc=$?
  tool_here dsmemberutil "$rc"
  case "$answer" in
  *"is not a member"*) ;;
  *"is a member"*) die "$3 is in $1 through a group inside it: take it out by hand" ;;
  *) die "dsmemberutil cannot say whether $3 is in $1" ;;
  esac
}

plan_agent() {
  account "$1"
  plan_filevault "$1"
}

# Remote Login and Screen Sharing let in the members of their access group alone, once it exists: the administrators
# are in it and the agents' account is not. A group that does not exist is made with its members in one step.
plan_groups() {
  local group admin members all
  all="$(paste -sd ' ' - <<<"$ADMINS")" || all=""
  for group in "${ACCESS_GROUPS[@]}"; do
    if ! group_exists "$group"; then
      say "group-create $group $all"
      continue
    fi
    members="$(members_of "$group")"
    while read -r admin; do
      [ -z "$admin" ] || listed "$members" "$admin" || say "group-add $group $admin"
    done <<<"$ADMINS"
    [ -z "$1" ] || ! listed "$members" "$1" || say "group-remove $group $1"
    [ -z "$1" ] || agent_not_nested "$group" "$members" "$1"
  done
}

# Makes an access group with its members in one step, and takes it away again when a member cannot be added: a group
# that exists and is empty would lock out every account.
group_make() {
  local group="$1" member
  shift
  ! group_exists "$group" || die "$group exists already: it is not made again"
  [ "$#" -gt 0 ] || die "an access group is made with its members"
  dseditgroup -o create -q "$group" || die "dseditgroup cannot make $group"
  for member in "$@"; do
    dseditgroup -o edit -a "$member" -t user "$group" || {
      dseditgroup -o delete -q "$group" || true
      die "$member could not be added to $group: the group was taken away"
    }
  done
}

# Succeeds when Remote Login has an access group that lets an administrator in and not the agents' account.
access_ready() {
  local group=com.apple.access_ssh members agent admin inside=no
  agent="$(option AGENT_ACCOUNT)"
  group_exists "$group" || die "$group does not exist"
  members="$(members_of "$group")"
  load_admins "$agent"
  while read -r admin; do
    [ -z "$admin" ] || ! listed "$members" "$admin" || inside=yes
  done <<<"$ADMINS"
  [ "$inside" = yes ] || die "$group has no administrator in it: nobody could come in"
  [ -z "$agent" ] || ! listed "$members" "$agent" || die "$agent is in $group"
  [ -z "$agent" ] || agent_not_nested "$group" "$members" "$agent"
}

# The home folders of the agents' account and of the administrators are closed to the other accounts.
plan_homes() {
  local name home info names
  names="$1"$'\n'"$ADMINS"
  while read -r name; do
    [ -n "$name" ] || continue
    home="$(home_of "$name")"
    [ -n "$home" ] || continue
    info="$(stat -f '%u %Lp' "$home")" || continue
    [ "${info#* }" = 700 ] || say "home $home"
  done <<<"$names"
}

plan() {
  local agent
  agent="$(option AGENT_ACCOUNT)"
  load_admins "$agent"
  [ -z "$agent" ] || plan_agent "$agent"
  plan_groups "$agent"
  plan_homes "$agent"
}

# The volumes of every container, one line each: container, physical store, UUID, name, roles (- when it has none) and
# device. The separator is not a blank one, so that an empty field stays a field.
volume_rows() {
  jq -r '.Containers[]? | .ContainerReference as $c | .DesignatedPhysicalStore as $s | .Volumes[]? |
    [$c, $s, .APFSVolumeUUID, ((.Name // "") | gsub("[\u0001-\u001f]"; "?")),
    (if ((.Roles // []) | length) == 0 then "-" else (.Roles | join(",")) end), .DeviceIdentifier] |
    join("\u001f")' <<<"$1"
}

# A field of what diskutil says of a disk, a volume or a path; nothing when it has none.
info_field() {
  diskutil info -plist "$1" | plutil -convert json -o - - | jq -r "$2"
}

# The container of the macOS that runs. Call it as RUNNING="$(running_container)" || exit 1: inside another command
# substitution a failure does not end anything, and an empty answer would let the macOS that runs be left unmounted.
running_container() {
  local running
  running="$(info_field / .APFSContainerReference)" || die "diskutil cannot say which disk this macOS runs from"
  [[ "$running" =~ ^disk[0-9]+$ ]] || die "diskutil does not say which disk this macOS runs from"
  printf '%s' "$running"
}

# A volume of the list: its UUID and its device are checked before they go into /etc/fstab.
emit_volume() {
  [[ "$1" =~ ^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$ ]] || die "diskutil gave a UUID that is not one: $1"
  [[ "$3" =~ ^disk[0-9]+s[0-9]+$ ]] || die "diskutil gave a device that is not one: $3"
  printf '%s%s%s%s%s\n' "$1" "$US" "$2" "$US" "$3"
}

# The System and Data volumes of the internal disk. A Mac that runs from it cannot leave them unmounted, and an
# internal disk that cannot be read, or that has no volume, is an error and not a measure that is skipped.
internal_volumes() {
  local container store uuid name roles device internal found=no
  while IFS="$US" read -r container store uuid name roles device; do
    case ",$roles," in *,System,* | *,Data,*) ;; *) continue ;; esac
    [[ "$container" =~ ^disk[0-9]+$ && "$store" =~ ^disk[0-9]+s[0-9]+$ ]] || die "diskutil gave no disk for $name"
    internal="$(info_field "$store" .Internal)" || die "diskutil cannot say whether $store is internal"
    case "$internal" in true) ;; false) continue ;; *) die "diskutil does not say whether $store is internal" ;; esac
    [ "$container" != "$RUNNING" ] || die "this Mac runs from its internal disk: macOS must run from an external one"
    emit_volume "$uuid" "$name" "$device"
    found=yes
  done <<<"$ROWS"
  [ "$found" = yes ] || die "isolate-internal-disk is on but no internal volume was found"
}

# The text without the blanks at its ends.
trim() {
  local text="$1"
  text="${text#"${text%%[![:space:]]*}"}"
  printf '%s' "${text%"${text##*[![:space:]]}"}"
}

# The volumes that the person named. Only a volume without a role of macOS can be one: the volumes of a macOS are not
# personal. One that is not plugged in is a line with a name and no UUID: it is warned about and skipped.
personal_volumes() {
  local wanted container store uuid name roles device found names
  names="$(option PERSONAL_VOLUMES)"
  [ -n "$names" ] || return 0
  while IFS= read -r wanted; do
    wanted="$(trim "$wanted")"
    found=no
    while IFS="$US" read -r container store uuid name roles device; do
      [ "$name" = "$wanted" ] || continue
      [ "$roles" = - ] || die "$wanted has the role $roles of macOS: only a volume without a role can be a personal one"
      emit_volume "$uuid" "$name" "$device"
      found=yes
    done <<<"$ROWS"
    [ "$found" = yes ] || printf '%s%s%s\n' "$US" "$wanted" "$US"
  done <<<"${names//,/$'\n'}"
}

# Reads the disks once, in the main shell: the container that runs (RUNNING) and the volumes (ROWS).
load_disks() {
  local json
  json="$(diskutil apfs list -plist | plutil -convert json -o - -)" || die "diskutil cannot list the APFS volumes"
  RUNNING="$(running_container)" || exit 1
  ROWS="$(volume_rows "$json")" || die "the list of the APFS volumes cannot be read"
}

# The volumes that stay unmounted: UUID, name and device, separated by the unit separator (0x1f). One that is named and
# not plugged in has no UUID and no device.
volumes() {
  local internal isolate personal
  isolate="$(option ISOLATE_INTERNAL_DISK)"
  personal="$(option PERSONAL_VOLUMES)"
  [ "$isolate" = on ] || [ -n "$personal" ] || return 0
  load_disks
  if [ "$isolate" = on ]; then
    internal="$(internal_volumes)" || exit 1
    printf '%s\n' "$internal"
  fi
  personal_volumes
}

# The lines of an earlier block for the volume named $1: its comment and its line, so that a volume that is not plugged
# in keeps what it had.
kept_lines() {
  fstab_block_now | awk -v name="# $1" '$0 == name { getline line; if (line ~ /^UUID=/) { print name; print line } }'
}

# What the block of cosmos in /etc/fstab should hold: the name of each volume in a comment, and its line.
fstab_lines() {
  local list uuid name device
  list="$(volumes)" || exit 1
  while IFS="$US" read -r uuid name device; do
    [ -n "$name" ] || continue
    if [ -n "$uuid" ]; then
      printf '# %s\nUUID=%s none apfs rw,noauto\n' "$name" "$uuid"
    else
      printf 'cosmos: %s is not plugged in: its line of fstab stays as it is\n' "$name" >&2
      kept_lines "$name"
    fi
  done <<<"$list"
}

# The mount points of the volumes that stay unmounted and are mounted now.
mounted() {
  local list uuid name device point
  list="$(volumes)" || exit 1
  while IFS="$US" read -r uuid name device; do
    [ -n "$uuid" ] || continue
    point="$(info_field "$device" '.MountPoint // empty')" || point=""
    [ -z "$point" ] || printf '%s\n' "$point"
  done <<<"$list"
}

# What the block of cosmos in /etc/fstab holds now.
fstab_block_now() {
  [ -r "$FSTAB" ] || return 0
  awk -v begin="$FSTAB_BEGIN" -v end="$FSTAB_END" \
    '$0 == end { inside = 0 } inside { print } $0 == begin { inside = 1 }' "$FSTAB"
}

# Succeeds when /etc/fstab has the block that an earlier Hangar wrote for the internal disk.
old_block_now() { grep -qxF "$OLD_BEGIN" "$FSTAB" 2>/dev/null; }

# The tags of Ansible with something to do: a measure that is not in place, or a block of fstab that is not the one that
# the options ask for. The block of an earlier Hangar is something to do only when the option that replaces it is on.
drift() {
  local tags="" wanted todo now internal
  todo="$(plan 2>/dev/null)" || todo=unknown
  [ -z "$todo" ] || tags=isolation
  wanted="$(fstab_lines 2>/dev/null)" || wanted=unknown
  now="$(fstab_block_now)"
  internal="$(option ISOLATE_INTERNAL_DISK)"
  if [ "$wanted" != "$now" ] || { old_block_now && [ "$internal" = on ]; }; then
    tags="${tags:+$tags,}disks"
  fi
  printf '%s' "$tags"
}

# Succeeds when the Mac starts, by default, the macOS that runs.
starts_this_macos() {
  local device default running
  device="$(bless --getBoot 2>/dev/null)" || return 1
  [[ "$device" =~ ^/dev/disk[0-9]+s[0-9]+(s[0-9]+)?$ ]] || return 1
  default="$(info_field "$device" .APFSContainerReference)" || return 1
  running="$(running_container)" || return 1
  [[ "$default" =~ ^disk[0-9]+$ ]] && [ "$default" = "$running" ]
}

CHECK_FAILED=no

# Says ok or MISSING for a measure, by the status of the command.
report() {
  local label="$1"
  shift
  if "$@"; then
    say "ok: $label"
  else
    say "MISSING: $label"
    CHECK_FAILED=yes
  fi
}

# Succeeds when the plan has no line that starts with $1.
plan_lacks() { ! grep -q "^$1" <<<"$PLAN"; }

# Says the members of an access group that are neither administrators nor the agents' account: the plan leaves them.
warn_members() {
  local group member agent list
  agent="$(option AGENT_ACCOUNT)"
  load_admins "$agent"
  for group in "${ACCESS_GROUPS[@]}"; do
    group_exists "$group" || continue
    list="$(members_of "$group")"
    while read -r member; do
      [ -z "$member" ] || [ "$member" = "$agent" ] || listed "$ADMINS" "$member" ||
        say "warning: $member is in $group and is not an administrator"
    done <<<"$list"
  done
}

check_accounts() {
  local agent
  agent="$(option AGENT_ACCOUNT)"
  if ! PLAN="$(plan 2>&1)"; then
    case "$PLAN" in
    *"is not here"*) say "skipped: ${PLAN#cosmos: }, so the accounts are not checked" ;;
    *) say "MISSING: the accounts cannot be checked: ${PLAN#cosmos: }" && CHECK_FAILED=yes ;;
    esac
    return 0
  fi
  if [ -n "$agent" ]; then
    report "the account $agent is out of FileVault" plan_lacks filevault-remove
  else
    say "skipped: agent-account is not set, so the account of the agents is not looked at"
  fi
  report "Remote Login and Screen Sharing: administrators in, agents' account out" plan_lacks group-
  warn_members
  report "the home folders of the agents and of the administrators are closed (700)" plan_lacks home
  # Neither is read by the groups above, so they are said and left to the person.
  [ ! -e "$ARD_FLAG" ] || say "warning: Remote Management is on: it lets in the accounts that it names"
  ! group_exists com.apple.access_ssh-disabled ||
    say "warning: the group com.apple.access_ssh-disabled exists: System Settings keeps it when all are allowed"
}

check_volumes() {
  local list uuid name device point internal
  internal="$(option ISOLATE_INTERNAL_DISK)"
  if ! list="$(volumes)"; then
    say "MISSING: the volumes cannot be checked (the reason is above)"
    CHECK_FAILED=yes
    return 0
  fi
  [ -n "$list" ] || say "skipped: isolate-internal-disk and personal-volumes are off"
  if old_block_now && [ "$internal" != on ]; then
    say "note: an earlier Hangar keeps the internal disk unmounted in /etc/fstab: cosmos set isolate-internal-disk on"
    say "      replaces its block with the one of this version; with it off the block stays as it is"
  fi
  while IFS="$US" read -r uuid name device; do
    [ -n "$name" ] || continue
    if [ -z "$uuid" ]; then
      say "skipped: $name is not plugged in, so it is not checked"
      continue
    fi
    report "$name is not mounted by itself (fstab)" grep -qxF "UUID=$uuid none apfs rw,noauto" "$FSTAB"
    point="$(info_field "$device" '.MountPoint // empty')" || point=""
    report "$name is not mounted now" test -z "$point"
  done <<<"$list"
}

check() {
  local startup
  startup="$(option STARTUP_CHECK)"
  check_accounts
  check_volumes
  if [ "$startup" = on ]; then
    report "the Mac starts this macOS by default (Startup Disk)" starts_this_macos
  fi
  [ "$CHECK_FAILED" = no ]
}

# Succeeds when isolate-internal-disk could be on: the Mac runs from an external disk and the internal one is read.
internal_check() {
  load_disks
  internal_volumes >/dev/null
}

case "${1:-}" in
account) account "${2:-}" ;;
plan) plan ;;
volumes) volumes ;;
fstab-lines) fstab_lines ;;
mounted) mounted ;;
drift) drift ;;
group-make) shift && group_make "$@" ;;
access-ready) access_ready ;;
internal-check) internal_check ;;
check) check ;;
*) die "usage: isolation.sh account|plan|volumes|fstab-lines|mounted|drift|check|group-make|access-ready|..." ;;
esac
