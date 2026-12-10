#!/bin/bash
# The Hangar installer (spec machine-setup). One line starts it, the same in an administrator account and in the
# account of the agent, and installs the latest version that the public repository published:
#   curl -fsSL https://raw.githubusercontent.com/ttorio-labs/cosmos-satellite-cli/main/installer.sh | bash
# A version can be pinned, and the test asked for, after "bash -s --": [vX.Y.Z] [--check].
# It asks GitHub which version is the latest, and downloads uv, which it checks against a SHA-256 written here, and
# the signed package of that version, and checks the signature with ssh-keygen -Y verify before it unpacks anything.
# Nothing is installed until all the downloads and checks pass. In an administrator account it installs the program,
# a Python and Ansible with uv, and runs cosmos apply; in any account it can install the part of the agent: mise,
# Claude Code and the guide cosmos-agent.md.
# --check installs nothing on the Mac: it unpacks the package in a temporary folder of root, runs Ansible in test mode
# from there, with its own files there too, and writes nothing outside it; in a standard account it has no effect.
# This file reaches the Mac over TLS from GitHub, without a signature of its own.
set -euo pipefail
# Whatever runs as root from here (through sudo, which looks the command up in this PATH) comes from the system's
# folders, and not from one of the person's; the tests put their fake commands first through COSMOS_TEST_BIN.
export PATH="${COSMOS_TEST_BIN:+$COSMOS_TEST_BIN:}/usr/bin:/bin:/usr/sbin:/sbin"

# The public repository that publishes the versions, as owner/name, which the user chose when they created it: this is
# the only place where installer.sh names it (the line above carries it too).
readonly COSMOS_REPO="ttorio-labs/cosmos-satellite-cli"
# The public half of the key that signs every version in the workflow of that repository.
readonly SIGNING_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIZts+UPyEDBo7XbgGTdWUzjg80NLg6VVXUdqsteac5P"
# uv, whose SHA-256 is the one that astral-sh publishes in uv-aarch64-apple-darwin.tar.gz.sha256 of that release.
readonly UV_VERSION="0.12.23"
readonly UV_SHA256="50487ae565ccd96e499056b4674d438f4c53170202617b4c759defe0c6a1b544"
readonly UV_URL="https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-aarch64-apple-darwin.tar.gz"
# mise, for the part of the agent; the Python that uv installs is checked by uv itself against its own metadata.
readonly MISE_VERSION="2026.11.15"
readonly MISE_SHA256="67b3b4ed4cbef2b67f077ca2f418886bc0ede86c88dcd606d8a7c3c908046b1a"
readonly MISE_URL="https://github.com/jdx/mise/releases/download/v$MISE_VERSION/mise-v$MISE_VERSION-macos-arm64.tar.gz"
readonly CLAUDE_INSTALLER_URL="https://claude.ai/install.sh"
readonly LIB="/usr/local/libexec/cosmos"
readonly COMMAND_LINK="/usr/local/bin/cosmos"
readonly ETC="${COSMOS_ETC:-/etc/cosmos}"
readonly STATE="${COSMOS_STATE:-/var/db/cosmos}"
# The questions go to the terminal, because the script itself comes in through the pipe.
readonly TTY_FILE="${COSMOS_TTY:-/dev/tty}"
VERSION="" CHECK=no ADMIN=no AGENT=no TYPE=mixed WORK="" ROOT_WORK=""

say() { printf '%s\n' "$*"; }

die() {
  printf 'cosmos installer: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  [ -z "$WORK" ] || rm -rf "$WORK" 2>/dev/null || sudo rm -rf "$WORK"
  [ -z "$ROOT_WORK" ] || sudo rm -rf "$ROOT_WORK"
}

valid_version() {
  [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# Without a version the latest one is installed; a version that is given has the form vX.Y.Z.
parse_args() {
  [ "$#" -gt 0 ] || return 0
  case "$1" in
  --check) CHECK=yes ;;
  *)
    VERSION="$1"
    valid_version "$VERSION" || die "the version has the form vX.Y.Z, or is left out to install the latest one"
    ;;
  esac
  shift
  case "${1:-}" in '') ;; --check) [ -n "$VERSION" ] && CHECK=yes ;; *) false ;; esac ||
    die "only a version vX.Y.Z and --check are accepted, in that order"
  [ "$#" -le 1 ] || die "only a version vX.Y.Z and --check are accepted, in that order"
}

# GitHub answers releases/latest with a redirect to the tag of the latest release, which is read without following
# it: the only host is github.com, the one that the downloads already use. A repository without releases redirects
# elsewhere.
find_latest() {
  local url tag prefix="https://github.com/$COSMOS_REPO/releases/tag/"
  url="$(curl -fsS --proto '=https' --proto-redir '=https' --max-time 60 -o /dev/null -w '%{redirect_url}' \
    "https://github.com/$COSMOS_REPO/releases/latest")" || die "GitHub could not be asked for the latest version"
  tag="${url#"$prefix"}"
  if [ "$tag" = "$url" ] || ! valid_version "$tag"; then
    die "GitHub names no published version vX.Y.Z of $COSMOS_REPO: nothing was installed"
  fi
  VERSION="$tag"
  say "The latest version is $VERSION."
}

check_machine() {
  local system chip product uid
  system="$(uname -s)"
  chip="$(uname -m)"
  product="$(sw_vers -productVersion)"
  uid="$(id -u)"
  [ "$system" = Darwin ] && [ "$chip" = arm64 ] || die "Hangar needs a Mac with Apple silicon"
  [ "${product%%.*}" -ge 26 ] || die "Hangar needs macOS 26 or later, and this is $product"
  [ "$uid" != 0 ] || die "run the installer from your own account, not as root"
}

# --check in a standard account would change nothing and check nothing.
die_check_standard() {
  say '--check has no effect in a standard account: nothing was checked and nothing was installed.'
  exit 0
}

# Asks a question on the terminal and prints the answer, or the default when there is none.
ask() {
  local answer=""
  printf '%s ' "$1" >&2
  read -r answer <&3 || answer=""
  printf '%s' "${answer:-$2}"
}

# An administrator account does the administrator part, and says whether it also works with the agent. A standard
# account has only the part of the agent. The first time, the person also chooses the type of the machine.
choose_parts() {
  local groups answer
  groups="$(id -Gn)"
  AGENT=yes
  case " $groups " in
  *" admin "*)
    ADMIN=yes
    exec 3<"$TTY_FILE" || die "the installer needs a terminal to ask you, and there is none"
    if [ "$CHECK" = yes ]; then
      AGENT=no
    else
      answer="$(ask 'Does this account also work with the agent? [y/N]' n)"
      case "$answer" in [yY]*) ;; *) AGENT=no ;; esac
    fi
    if [ ! -e "$ETC/options" ]; then
      TYPE="$(ask 'Type of machine, server or mixed? [mixed]' mixed)"
      [ "$TYPE" = server ] || [ "$TYPE" = mixed ] || die "the type of machine is server or mixed"
    fi
    ;;
  *)
    [ "$CHECK" = no ] || die_check_standard
    ;;
  esac
}

fetch() {
  curl -fsSL --proto '=https' --proto-redir '=https' --max-time 300 -o "$3" "$2" || die "the download of $1 failed: $2"
}

# Fails unless the file has the SHA-256 that this script pins.
check_sum() {
  local actual
  actual="$(shasum -a 256 "$1")"
  [ "${actual%% *}" = "$2" ] || die "the download of $3 does not have the SHA-256 that the installer expects"
}

download_all() {
  local base="https://github.com/$COSMOS_REPO/releases/download/$VERSION"
  if [ "$ADMIN" = yes ]; then
    fetch uv "$UV_URL" "$WORK/uv.tar.gz"
    check_sum "$WORK/uv.tar.gz" "$UV_SHA256" uv
  fi
  fetch "the package of $VERSION" "$base/hangar-installer-$VERSION.tar.gz" "$WORK/package.tar.gz"
  fetch "the signature of $VERSION" "$base/hangar-installer-$VERSION.tar.gz.sig" "$WORK/package.tar.gz.sig"
  [ -s "$WORK/package.tar.gz.sig" ] || die "the signature of $VERSION is empty: nothing was installed"
  if [ "$AGENT" = yes ]; then
    fetch mise "$MISE_URL" "$WORK/mise.tar.gz"
    check_sum "$WORK/mise.tar.gz" "$MISE_SHA256" mise
    fetch "the installer of Claude Code" "$CLAUDE_INSTALLER_URL" "$WORK/claude-install.sh"
  fi
}

# The package says which version it is, and it has to be the one that the line asked for. With the administrator part
# it is read from the copy that root verified, and not from the folder of the account.
check_version() {
  [ "$1" = "$VERSION" ] || die "the package is not $VERSION: nothing was installed"
}

verify_package() {
  printf 'hangar-installer namespaces="hangar-installer" %s\n' "$SIGNING_KEY" >"$WORK/allowed-signers"
  ssh-keygen -Y verify -f "$WORK/allowed-signers" -I hangar-installer -n hangar-installer \
    -s "$WORK/package.tar.gz.sig" <"$WORK/package.tar.gz" >/dev/null ||
    die "the signature of $VERSION is not valid: nothing was installed"
}

apply() {
  sudo "$LIB/libexec/cosmos.sh" apply
}

# What root unpacks is a copy that only root can change, in a folder that root made, and it is checked there again with
# a list of signers that root writes from the key of this script: nothing that the account could change in between
# counts. Both the test and the installation take what they run from it.
stage_as_root() {
  local root actual
  root="$(sudo mktemp -d)"
  ROOT_WORK="$root"
  sudo mkdir "$root/uv" "$root/lib"
  printf 'hangar-installer namespaces="hangar-installer" %s\n' "$SIGNING_KEY" |
    sudo tee "$root/allowed-signers" >/dev/null
  sudo cp "$WORK/uv.tar.gz" "$WORK/package.tar.gz" "$WORK/package.tar.gz.sig" "$root/"
  actual="$(sudo shasum -a 256 "$root/uv.tar.gz")"
  [ "${actual%% *}" = "$UV_SHA256" ] || die "the copy of uv of root does not have the SHA-256 that is expected"
  sudo cat "$root/package.tar.gz" | sudo ssh-keygen -Y verify -f "$root/allowed-signers" -I hangar-installer \
    -n hangar-installer -s "$root/package.tar.gz.sig" >/dev/null ||
    die "the copy of the package of root has not a valid signature: nothing was installed"
  sudo tar -xzf "$root/uv.tar.gz" -C "$root/uv"
  sudo tar -xzf "$root/package.tar.gz" -C "$root/lib" --strip-components 1
  check_version "$(sudo cat "$root/lib/VERSION" 2>/dev/null || true)"
}

# The test: the package and its Python stay in a temporary folder that only root writes to, because root runs what is in
# it, and the options are the real ones when they exist, or the ones of a new installation made in that folder. Nothing
# is installed on the Mac, and Ansible keeps its own files in that folder too.
check_admin() {
  local etc="$ETC" root
  say 'The test needs your password: it runs the package as root, from a folder of root.'
  stage_as_root
  root="$ROOT_WORK"
  sudo env UV_PYTHON_INSTALL_DIR="$root/python" UV_PROJECT_ENVIRONMENT="$root/lib/venv" UV_CACHE_DIR="$root/cache" \
    UV_PYTHON_PREFERENCE=only-managed UV_NO_CONFIG=1 "$root/uv/uv-aarch64-apple-darwin/uv" sync --frozen --no-dev \
    --project "$root/lib"
  if [ ! -e "$ETC/options" ]; then
    etc="$root/etc"
    sudo env COSMOS_ETC="$etc" COSMOS_LIB="$root/lib" "$root/lib/libexec/cosmos.sh" init "$TYPE"
  fi
  sudo env COSMOS_ETC="$etc" COSMOS_LIB="$root/lib" ANSIBLE_HOME="$root/ansible" \
    ANSIBLE_LOCAL_TEMP="$root/ansible/tmp" "$root/lib/libexec/cosmos.sh" apply --check
}

install_admin() {
  local root
  say 'The administrator part needs your password.'
  sudo -v || die "the administrator part needs sudo"
  stage_as_root
  root="$ROOT_WORK"
  sudo install -d -m 755 "$LIB" /usr/local/bin
  sudo rm -rf "$LIB/libexec" "$LIB/ansible" "$LIB/bin"
  sudo cp -R "$root/lib/." "$LIB/"
  sudo install -m 755 "$root/uv/uv-aarch64-apple-darwin/uv" "$LIB/uv"
  sudo chown -R root:wheel "$LIB"
  sudo install -m 755 "$LIB/bin/cosmos" "$COMMAND_LINK"
  # The Python and the environment of Ansible live in the folder of the installer: neither the Python of the system
  # nor Homebrew is touched.
  sudo env UV_PYTHON_INSTALL_DIR="$LIB/python" UV_PROJECT_ENVIRONMENT="$LIB/venv" UV_CACHE_DIR="$LIB/cache" \
    UV_PYTHON_PREFERENCE=only-managed UV_NO_CONFIG=1 "$LIB/uv" sync --frozen --no-dev --project "$LIB"
  sudo "$LIB/libexec/cosmos.sh" init "$TYPE"
  apply
  say_confirm
}

# What to do about the countdown of the first apply, from what is on the machine: it is run right after the apply and
# again at the end, because the countdown keeps running while the part of the agent is installed.
say_confirm() {
  local deadline
  # The password may have expired while the part of the agent was installed: it is asked again, and if sudo fails the
  # state is not known, which is not the same as a countdown that ended.
  if ! sudo -p 'Password to read the countdown: ' -v; then
    say ''
    say 'sudo failed, so the countdown cannot be read from here. If it has not ended, run: sudo cosmos confirm'
    say 'If that says that nothing is waiting, the machine was put back: run sudo cosmos apply again.'
  elif sudo test -d "$STATE/pending"; then
    deadline="$(sudo cat "$STATE/pending/deadline" 2>/dev/null)" || deadline=""
    say ''
    say "TO KEEP THE ENTRY RULES, RUN THIS BEFORE ${deadline:-5 minutes from now}:  sudo cosmos confirm"
    say 'If it is not confirmed, Hangar puts the machine back as it was before this installation.'
  elif ! sudo test -e "$STATE/applied-options"; then
    say ''
    say 'THE COUNTDOWN ENDED: the machine was put back as it was and nothing was applied. Run cosmos apply again.'
  fi
}

# The part of the account that runs the installer: no sudo and no name of an account written anywhere.
install_agent() {
  local bin="$HOME/.local/bin"
  mkdir -p "$bin" "$WORK/mise"
  tar -xzf "$WORK/mise.tar.gz" -C "$WORK/mise"
  install -m 755 "$WORK/mise/mise/bin/mise" "$bin/mise"
  bash "$WORK/claude-install.sh"
  install -m 644 "$WORK/package/cosmos-agent.md" "$HOME/cosmos-agent.md"
  say "Open Claude Code in this account and ask it to follow $HOME/cosmos-agent.md."
}

main() {
  parse_args "$@"
  check_machine
  choose_parts
  [ -n "$VERSION" ] || find_latest
  WORK="$(mktemp -d)"
  trap cleanup EXIT
  download_all
  verify_package
  mkdir "$WORK/package"
  tar -xzf "$WORK/package.tar.gz" -C "$WORK/package" --strip-components 1
  if [ "$ADMIN" = no ]; then check_version "$(cat "$WORK/package/VERSION" 2>/dev/null || true)"; fi
  if [ "$CHECK" = yes ]; then
    check_admin
    say "Test of $VERSION done: nothing was installed."
    return
  fi
  if [ "$ADMIN" = yes ]; then install_admin; fi
  if [ "$AGENT" = yes ]; then install_agent; fi
  say "Hangar $VERSION is installed."
  # The agent part took time that the countdown kept counting: what to do is said again, last.
  if [ "$ADMIN" = yes ]; then say_confirm; fi
}

main "$@"
