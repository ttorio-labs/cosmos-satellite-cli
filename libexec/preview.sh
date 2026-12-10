# shellcheck shell=bash
# The orders of the Internet gate of the previews (spec preview-gate, Credencial del túnel y contraseña): the
# credential of the tunnel and the password, asked on the terminal without echo and kept only where root and the
# service account read them. Neither goes in the options, the arguments of a process, the log or the output.
# cosmos.sh sources this file after lib.sh, and sets LIB, TTY_FILE and need_root.

# The files of the gate, which the previews role of Ansible makes: a folder of root and the service account alone.
readonly PREVIEW_ETC="${COSMOS_ETC:?}/preview"
readonly PREVIEW_ACCOUNT=_cosmospreview
# The user that the password goes with: the browser asks for both.
readonly PREVIEW_USER=cosmos
readonly PASSWORD_MIN=20
# bcrypt reads only the first 72 bytes: a longer password would match any other with the same start.
readonly PASSWORD_MAX_BYTES=72
readonly ENTRY_JOB=com.cosmos.preview-entry
readonly TUNNEL_JOB=com.cosmos.preview-tunnel

# The tunnel and HTTPS (the option $1) need the entry: it is where the first leads, and what serves the second.
previews_are_on() {
  local previews
  previews="$(option PREVIEWS)"
  [ "$previews" = on ] || die "$1 needs previews: run cosmos set previews on first"
}

# The names of an authority never change (spec machine-setup, Opciones de HTTPS de las vistas): the domain of the
# previews is written, or removed, only with HTTPS off and applied, which is when no authority is left.
https_is_off() {
  local https
  https="$(option PREVIEW_HTTPS)"
  [ "$https" != on ] ||
    die "preview-domain does not change with preview-https on: run cosmos set preview-https off and cosmos apply first"
  [ ! -e "$COSMOS_ETC/preview-authority/names" ] ||
    die "preview-domain does not change while the authority of the previews is there: run cosmos apply first"
}

# Asks for a line on the terminal (file descriptor 3) without echo, and prints it.
read_secret() {
  local secret
  printf '%s' "$1" >&2
  IFS= read -rs secret <&3 || secret=""
  printf '\n' >&2
  printf '%s' "$secret"
}

# Writes the text $2 in the file $1 of the gate, readable by root and the service account only, and never half written.
write_secret() {
  local file="$PREVIEW_ETC/$1"
  (
    umask 077
    printf '%s\n' "$2" >"$file.new"
  )
  chown "root:$PREVIEW_ACCOUNT" "$file.new"
  chmod 640 "$file.new"
  mv "$file.new" "$file"
}

# Starts the launchd job $1 again, so that it reads its files, or loads it when it is not loaded and its plist is there.
restart_job() {
  local plist="${COSMOS_LAUNCHD_DIR:-/Library/LaunchDaemons}/$1.plist"
  if launchctl print "system/$1" >/dev/null 2>&1; then
    launchctl kickstart -k "system/$1"
  elif [ -e "$plist" ]; then
    launchctl bootstrap system "$plist"
  fi
}

preview_token() {
  local token
  token="$(read_secret 'Credential of the tunnel, from Cloudflare: ')"
  [[ "$token" =~ ^[A-Za-z0-9+/=_-]{20,}$ ]] || die "that is not the credential of a tunnel: nothing changed"
  write_secret tunnel-token "$token"
  restart_job "$TUNNEL_JOB"
  say 'The credential of the tunnel is kept, and the tunnel starts with it.'
}

# Only the bcrypt hash is kept, which Caddy computes reading the password from its standard input.
preview_password() {
  local first second hash size
  first="$(read_secret "Password of the previews, $PASSWORD_MIN characters or more: ")"
  second="$(read_secret 'The same password again: ')"
  [ "${#first}" -ge "$PASSWORD_MIN" ] || die "the password needs $PASSWORD_MIN characters or more: nothing changed"
  [ "$first" = "$second" ] || die "the two passwords differ: nothing changed"
  size="$(LC_ALL=C && printf '%s' "${#first}")"
  [ "$size" -le "$PASSWORD_MAX_BYTES" ] ||
    die "the password has more than $PASSWORD_MAX_BYTES bytes, which bcrypt cuts: nothing changed"
  hash="$(printf '%s' "$first" | "${LIB:?}/preview/caddy" hash-password)" || hash=""
  [[ "$hash" =~ ^\$2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}$ ]] || die "the password could not be hashed: nothing changed"
  write_secret password "$PREVIEW_USER $hash"
  restart_job "$ENTRY_JOB"
  say "The password is kept, for the user $PREVIEW_USER, and the entry starts again with it."
}

cmd_preview() {
  local order="${1:-}" tunnel
  need_root
  case "$order" in token | password) ;; *) die "usage: cosmos preview token|password" ;; esac
  tunnel="$(option PREVIEW_TUNNEL)"
  [ "$tunnel" = on ] || die "preview-tunnel is off: run cosmos set preview-tunnel on and cosmos apply"
  # A cosmos apply that turns the previews off removes the folder of the gate: one at a time.
  hold_lock preview || lock_refused "$?"
  [ -d "$PREVIEW_ETC" ] || die "the gate is not installed: run cosmos apply first"
  exec 3<"${TTY_FILE:?}" || die "this order asks on a terminal"
  "preview_$order"
}
