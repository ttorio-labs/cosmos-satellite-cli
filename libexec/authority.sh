#!/bin/bash
# The authority of the previews of this Mac (spec preview-gate, Autoridad de las vistas de cada Mac y Claves y archivos
# de la autoridad; spec machine-setup, Direcciones de las vistas con HTTPS). "authority.sh make", which the previews
# role of Ansible runs as root, makes a root and an intermediate with the openssl of the system, both limited to the
# names of this Mac, checks them and leaves nothing behind when the check fails. The key of the root lives only in a
# variable of this process and reaches openssl by its standard input: never a file, never an argument. "authority.sh
# show" prints what cosmos shows of an authority that is in place.
set -euo pipefail
# It looks for its commands only in the system's folders, whatever PATH it was started with; the tests put their fake
# commands first through COSMOS_TEST_BIN, which use_test_bin honours only when this is not root.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
use_test_bin
readonly ACCOUNT=_cosmospreview
# The intermediate and its key, which only root and the entry read; the root and the names, which every account reads.
readonly SECRET="${COSMOS_ETC:?}/preview/authority"
readonly PUBLIC="$COSMOS_ETC/preview-authority"
readonly DAYS=3650
readonly WARN_DAYS=60
readonly LABEL='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
readonly RENEW='run cosmos set preview-https off, cosmos apply, cosmos set preview-https on and cosmos apply'

# The names of this Mac, one per line: the local one, and the one of the previews domain when the options have it.
mac_names() {
  local mac domain
  mac="$(scutil --get LocalHostName | tr '[:upper:]' '[:lower:]')" || return 1
  [[ "$mac" =~ $LABEL ]] || return 1
  printf '%s.local\n' "$mac"
  domain="$(option PREVIEW_DOMAIN)"
  [ -z "$domain" ] || printf '%s.%s\n' "$mac" "$domain"
}

# The settings of openssl in the file $1, for the names $2 and on: the limits of the root and of the intermediate
# (these names and no address), and the four certificates that the check signs.
write_settings() {
  local file="$1" limits="" own="" name
  shift
  for name in "$@"; do
    limits+="permitted;DNS:$name, "
    own+="${own:+, }DNS:$name"
  done
  limits+='excluded;IP:0.0.0.0/0.0.0.0, excluded;IP:0:0:0:0:0:0:0:0/0:0:0:0:0:0:0:0'
  cat >"$file" <<EOF
[req]
distinguished_name = subject
[subject]
[root]
basicConstraints = critical, CA:TRUE, pathlen:1
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
nameConstraints = critical, $limits
[intermediate]
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
extendedKeyUsage = serverAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
nameConstraints = critical, $limits
[own]
subjectAltName = $own
[other]
subjectAltName = DNS:another-name.example
[address]
subjectAltName = IP:192.0.2.1
[address6]
subjectAltName = IP:2001:db8::1
EOF
}

# A serial number at random, as -set_serial takes it.
serial() {
  local digits
  digits="$(openssl rand -hex 16)" || return 1
  printf '0x%s' "$digits"
}

# The root and the intermediate of the Mac $2, in the folder $1. The key of the root is in a variable that ends with
# this function, and printf, which is of the shell, writes it to the standard input of openssl. The subjects have
# spaces: one that looks like a DNS name is held against the limits.
sign_chain() {
  local work="$1" mac="$2" root_key number
  root_key="$(openssl ecparam -genkey -name prime256v1 -noout)" || return 1
  number="$(serial)" || return 1
  printf '%s\n' "$root_key" | openssl req -new -x509 -key /dev/stdin -sha256 -days "$DAYS" -set_serial "$number" \
    -subj "/CN=Cosmos previews of $mac" -config "$work/settings" -extensions root -out "$work/root.crt" || return 1
  openssl ecparam -genkey -name prime256v1 -noout -out "$work/intermediate.key" || return 1
  openssl req -new -key "$work/intermediate.key" -subj "/CN=Cosmos previews intermediate of $mac" \
    -config "$work/settings" -out "$work/intermediate.csr" || return 1
  number="$(serial)" || return 1
  printf '%s\n' "$root_key" | openssl x509 -req -in "$work/intermediate.csr" -CA "$work/root.crt" \
    -CAkey /dev/stdin -sha256 -days "$DAYS" -set_serial "$number" -extfile "$work/settings" \
    -extensions intermediate -out "$work/intermediate.crt"
}

# Succeeds when the certificate $1 says, as critical, that it signs only for the names $2 and on, and for no address.
has_limits() {
  local text name file="$1"
  shift
  text="$(openssl x509 -in "$file" -noout -text)" || return 1
  [[ "$text" == *'X509v3 Name Constraints: critical'* ]] || return 1
  [[ "$text" == *'IP:0.0.0.0/0.0.0.0'* ]] && [[ "$text" == *'IP:0:0:0:0:0:0:0:0/0:0:0:0:0:0:0:0'* ]] || return 1
  for name in "$@"; do
    [[ "$text" == *"DNS:$name"$'\n'* ]] || return 1
  done
}

# Signs with the intermediate a certificate of the kind $2 (own, other, address or address6, as the settings name them)
# for the request of the check. Succeeds when a client that trusts the root accepts it, fails with 1 when the client
# rejects it, and with 2 when it could not be signed.
leaf_verifies() {
  local work="$1" kind="$2" number
  number="$(serial)" || return 2
  openssl x509 -req -in "$work/check.csr" -CA "$work/intermediate.crt" -CAkey "$work/intermediate.key" -sha256 \
    -days 1 -set_serial "$number" -extfile "$work/settings" -extensions "$kind" -out "$work/$kind.crt" \
    2>/dev/null || return 2
  openssl verify -CAfile "$work/root.crt" -untrusted "$work/intermediate.crt" "$work/$kind.crt" >/dev/null 2>&1 ||
    return 1
}

# Succeeds when what sign_chain left in the folder $1 is an authority of the names $2 and on, and of nothing else: the
# intermediate verifies against the root, both carry the limits, and of four certificates signed with the
# intermediate only the one of all the names of the Mac is accepted: not the one of another name, nor the ones of an
# IPv4 and an IPv6 address.
chain_is_sound() {
  local work="$1" key kind rc
  shift
  openssl verify -CAfile "$work/root.crt" "$work/intermediate.crt" >/dev/null 2>&1 || return 1
  has_limits "$work/root.crt" "$@" && has_limits "$work/intermediate.crt" "$@" || return 1
  key="$(openssl ecparam -genkey -name prime256v1 -noout)" || return 1
  printf '%s\n' "$key" | openssl req -new -key /dev/stdin -subj '/O=Cosmos previews check' \
    -config "$work/settings" -out "$work/check.csr" || return 1
  leaf_verifies "$work" own || return 1
  for kind in other address address6; do
    rc=0
    leaf_verifies "$work" "$kind" || rc=$?
    [ "$rc" -eq 1 ] || return 1
  done
}

# Puts the authority of the folder $1 in its two places, with the names $2 and on: each folder is written whole under
# another name and then moved, the one that every account reads last, because its names file says that HTTPS is there.
put_in_place() {
  local work="$1"
  shift
  mkdir "$PUBLIC.new" || return 1
  printf '%s\n' "$@" >"$PUBLIC.new/names" || return 1
  mv "$work/root.crt" "$PUBLIC.new/root.crt" || return 1
  rm -f "$work/settings" "$work"/*.csr "$work"/own.crt "$work"/other.crt "$work"/address*.crt || return 1
  chown -R "root:$ACCOUNT" "$work" && chmod 750 "$work" && chmod 640 "$work"/intermediate.* || return 1
  chown -R root:wheel "$PUBLIC.new" && chmod 755 "$PUBLIC.new" && chmod 644 "$PUBLIC.new"/* || return 1
  mv "$work" "$SECRET" && mv "$PUBLIC.new" "$PUBLIC"
}

# Makes, checks and puts in place the authority of the names $1 and on.
build() {
  local work="$SECRET.new" mac="${1%.local}"
  mkdir "$work" || return 1
  write_settings "$work/settings" "$@" || return 1
  sign_chain "$work" "$mac" || return 1
  chain_is_sound "$work" "$@" || return 1
  put_in_place "$work" "$@"
}

# Removes the authority and what a run that did not end left of one.
remove_all() {
  rm -rf "$SECRET" "$SECRET.new" "$PUBLIC" "$PUBLIC.new"
}

cmd_make() {
  local uid listed name names=()
  uid="$(id -u)"
  [ "$uid" = 0 ] || die "this order needs root: cosmos apply runs it"
  [ -d "$COSMOS_ETC/preview" ] || die "the entry of the previews is not installed: there is no place for an authority"
  # The domain of the options is written into the limits: a line that is not a valid option stops here.
  check_options || exit 1
  if [ -e "$SECRET/intermediate.key" ] && [ -e "$SECRET/intermediate.crt" ] && [ -e "$PUBLIC/root.crt" ] &&
    [ -e "$PUBLIC/names" ]; then
    say 'The authority of the previews exists and stays as it is.'
    return 0
  fi
  listed="$(mac_names)" || die "the name of this Mac could not be read, or is no DNS label: no authority was made"
  while IFS= read -r name; do names+=("$name"); done <<<"$listed"
  umask 077
  remove_all
  if ! build "${names[@]}"; then
    remove_all
    die "the authority of the previews could not be made with its limits: nothing of it is left"
  fi
  say "authority made for: ${names[*]}"
}

# What cosmos shows of the authority in place: where the previews open, the fingerprint and the end of the root, the
# DNS record that the person creates by hand for Nebula, and the warnings.
cmd_show() {
  local name names=() print end now address
  [ -s "$PUBLIC/names" ] || return 0
  # A last line without its end is a name too, and an empty line is none: a file that names nothing shows nothing.
  while IFS= read -r name || [ -n "$name" ]; do
    [ -z "$name" ] || names+=("$name")
  done <"$PUBLIC/names"
  [ "${#names[@]}" -gt 0 ] || return 0
  print="$(openssl x509 -in "$PUBLIC/root.crt" -noout -fingerprint -sha256)" ||
    die "the root of the previews cannot be read"
  end="$(openssl x509 -in "$PUBLIC/root.crt" -noout -enddate)"
  for name in "${names[@]}"; do say "previews: https://$name:8080"; done
  say "previews root: https://${names[0]}:8080/.cosmos/authority.crt"
  say "previews root SHA-256: ${print#*=}"
  say "previews root expires: ${end#*=}"
  openssl x509 -in "$PUBLIC/root.crt" -noout -checkend "$((WARN_DAYS * 86400))" >/dev/null ||
    say "warning: the previews root expires in less than $WARN_DAYS days. For a new one, $RENEW."
  now="$(mac_names)" || now=""
  [ "$now" = "$(printf '%s\n' "${names[@]}")" ] ||
    say "warning: the names of this Mac are no longer the ones of the authority. For a new one, $RENEW."
  address="$(option NEBULA_ADDRESS)"
  [ -n "$address" ] || return 0
  if [ "${#names[@]}" -gt 1 ]; then
    say "DNS record to create by hand (not proxied): A ${names[1]} -> $address"
  else
    say 'No preview opens over Nebula until the previews have a domain: cosmos set preview-https off, cosmos apply,'
    say 'cosmos set preview-domain <domain>, cosmos set preview-https on and cosmos apply.'
  fi
}

case "${1:-}" in
make) cmd_make ;;
show) cmd_show ;;
*) die "authority.sh takes make or show" ;;
esac
