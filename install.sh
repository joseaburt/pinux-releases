#!/bin/sh
# Installs pinux on Debian or Ubuntu with systemd (amd64 or arm64).
#
#   curl -fsSL https://joseaburt.github.io/pinux-releases/install.sh | sh
#   curl -fsSL https://joseaburt.github.io/pinux-releases/install.sh | sh -s -- --yes --json
#
# What it does, in order (docs: proceso-linux.md). Each step leaves its mark in
# /var/lib/pinux/install.state, so running the command again continues.
#
#   1. system     Debian or Ubuntu, amd64 or arm64, systemd, curl and a SHA-256 tool.
#   2. download   pinux-linux-<arch>.tar.gz, checked against the checksum written
#                 INSIDE this script when the release was packed (no OpenSSL). A
#                 file that does not match is never unpacked.
#   3. sudo       says what it will do with sudo and asks for the password once.
#   4. doctor     pinuxd doctor --stage install: an error stops here.
#   5. docker     reuses a docker that answers; else offers docker.io from the distribution.
#   6. files      /opt/pinux (links in /usr/local/bin), /etc/pinux, /var/lib/pinux.
#   7. node       pinuxd init --setup --service: the cell, its service, the console on 127.0.0.1.
#   8. link       the one-time link that opens the set-up in the browser.
#
# Options: --yes (answer yes, never ask), --json (one JSON line per step),
#          --version <vX.Y.Z> (this script installs only the version it was packed
#          with), --release <url or directory> (where releases are downloaded from).
#          `--version` alone prints the version of this installer.
#
# Questions are read from /dev/tty, so they work through a pipe. Test hooks (not
# for people): PINUX_TTY (a file with the answers), PINUX_TEST_ROOT (prefix of the
# system files read by step 1), PINUX_TEST_KILL=<step>:before|after (kills the script).
#
# macOS and Windows run this same script inside their Linux VM (fases 05 and 06). On a
# Mac the script is only the door: it downloads install-macos.sh of this version, checks it
# against the SHA-256 written in SUMS (like the archives), and runs it; that one creates the
# VM with Lima and calls this script in it. `--no-open` prints the set-up link without
# opening the browser (macOS).
#
# The whole script is a function called on the last line: a shell reading it from a
# pipe has parsed everything before running, and the commands it starts cannot eat
# the rest of the script from standard input.

INSTALLER_VERSION='v0.2.0-rc.1'
# SHA-256 of the archives of that version, "<sum>  <file>" per line (tools/release writes them).
SUMS='ef8d6a30e61b81618892aca685efc1f47e7c568b60b3166bb7368c2a060937cf  install-macos.sh
be76387a7826888aa87f7214dcab99b75f0491f86be15e3d1eb30aab5a64f29a  pinux-darwin-arm64.tar.gz
2af6d117cf3116101a9fdf1835560427822b79338747a66d63355eb01c61cbb1  pinux-linux-amd64.tar.gz
e4029b73dd9131b6df282ecd646a0524dee647f90654d99fe5ed9652678df907  pinux-linux-arm64.tar.gz'
# Where the guides for people are (tools/release site publishes them next to the scripts).
GUIDES='https://joseaburt.github.io/pinux-releases/guides'

main() {
  set -eu

  RELEASE="${PINUX_RELEASE:-https://github.com/joseaburt/pinux-releases/releases/download}"
  VERSION=$INSTALLER_VERSION
  YES=0
  JSON=0
  NO_OPEN=0
  OPT=/opt/pinux
  ETC=/etc/pinux
  STATE=/var/lib/pinux
  BINLINKS=/usr/local/bin
  TTY=${PINUX_TTY:-/dev/tty}
  ROOT=${PINUX_TEST_ROOT:-}
  START=$(date +%s)
  TMP=''
  KEEPALIVE=''
  ROOT_PLAN_SHOWN=0

  while [ $# -gt 0 ]; do
    case "$1" in
      --yes | -y) YES=1; shift ;;
      --json) JSON=1; shift ;;
      --no-open) NO_OPEN=1; shift ;;
      --release) [ $# -ge 2 ] || usage_error "--release needs a value"; RELEASE=$2; shift 2 ;;
      --version)
        if [ $# -ge 2 ] && case "$2" in -*) false ;; *) true ;; esac; then
          VERSION=$2; shift 2
        else
          echo "pinux installer $INSTALLER_VERSION"; exit 0
        fi ;;
      --help | -h) usage; exit 0 ;;
      *) usage_error "unknown option $1" ;;
    esac
  done
  RELEASE=${RELEASE%/}

  setup_output
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  TMP=$(mktemp -d)

  if [ "$JSON" = 0 ]; then echo "pinux installer $INSTALLER_VERSION"; fi
  if [ -z "$ROOT" ] && [ "$(uname -s)" = Darwin ]; then
    step_macos
    return 0
  fi
  step_system
  step_download
  step_root
  step_doctor
  step_docker
  step_files
  step_node
  step_link
  total=$(($(date +%s) - START))
  emit 'done' ok "" "installed in $total s"
  if [ "$JSON" = 0 ]; then echo "$M_OK Done in $total s."; fi
}

# ---------------------------------------------------------------- output

usage() {
  cat <<'EOT'
Usage: install.sh [--yes] [--json] [--no-open] [--version <vX.Y.Z>] [--release <url or directory>]

  --yes       answer yes to every question (needed when there is no terminal)
  --json      one JSON line per step: {"step","status","code"?,"message"?,"url"?}
  --no-open   macOS: print the set-up link and do not open the browser
  --version   the version this script installs; alone, prints the installer's version
  --release   where releases are downloaded from (default https://github.com/joseaburt/pinux-releases/releases/download)
EOT
}

usage_error() {
  echo "pinux: $1 (see --help)" >&2
  exit 2
}

setup_output() {
  case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
    *UTF-8* | *utf8* | *UTF8*) M_OK='✓'; M_WARN='!'; M_ERR='✗' ;;
    *) M_OK='ok'; M_WARN='!'; M_ERR='x' ;;
  esac
}

# json_text escapes a string for a JSON value (one line).
json_text() {
  printf '%s' "$1" | tr '\n\t' '  ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# emit <step> <status> [code] [message] [url]: a JSON line with --json.
emit() {
  [ "$JSON" = 1 ] || return 0
  line="{\"step\":\"$1\",\"status\":\"$2\""
  [ -z "${3:-}" ] || line="$line,\"code\":\"$3\""
  [ -z "${4:-}" ] || line="$line,\"message\":\"$(json_text "$4")\""
  [ -z "${5:-}" ] || line="$line,\"url\":\"$(json_text "$5")\""
  echo "$line}"
}

# good <step> <message>: a step that went well.
good() {
  emit "$1" ok "" "$2"
  if [ "$JSON" = 0 ]; then echo "$M_OK $2"; fi
}

skipped() {
  emit "$1" skipped "" "$2"
  if [ "$JSON" = 0 ]; then echo "$M_OK $2"; fi
}

# guide_url <code>: the guide of this system that explains the code.
guide_url() {
  case "$(uname -s)" in Darwin) guide_os=macos ;; *) guide_os=linux ;; esac
  echo "$GUIDES/$guide_os.es.html#$1"
}

# warn <step> <code> <message>
warn() {
  emit "$1" warning "$2" "$3"
  if [ "$JSON" = 0 ]; then echo "$M_WARN $3 [$2]"; echo "  Guide: $(guide_url "$2")"; fi
}

# fail <step> <code> <message> [fix]: stops, naming the code.
fail() {
  emit "$1" error "$2" "$3${4:+ $4}"
  echo "$M_ERR $3 [$2]" >&2
  [ -z "${4:-}" ] || echo "  $4" >&2
  echo "  Guide: $(guide_url "$2")" >&2
  exit 1
}

# run_logged <step> <what> <command...>: the command's output goes to a log,
# shown only when it fails.
run_logged() {
  rl_step=$1; rl_what=$2; shift 2
  if ! "$@" >>"$TMP/install.log" 2>&1; then
    tail -n 15 "$TMP/install.log" >&2 || true
    fail "$rl_step" install.step-failed "$rl_what failed." "The last lines of its output are above; fix the cause and run the command again: it continues."
  fi
}

cleanup() {
  [ -z "$KEEPALIVE" ] || kill "$KEEPALIVE" 2>/dev/null || true
  [ -z "$TMP" ] || rm -rf "$TMP"
}

# test_kill <step>:<before|after> kills the script the way a crash would.
test_kill() {
  if [ "${PINUX_TEST_KILL:-}" = "$1" ]; then kill -KILL $$; fi
}

# ---------------------------------------------------------------- privileges

if_root() { [ "$(id -u)" = 0 ]; }

# as_root runs a command as root: directly, or with sudo keeping the proxy
# settings that doctor and apt need.
as_root() {
  if if_root; then
    "$@"
  else
    sudo env "HTTPS_PROXY=${HTTPS_PROXY:-}" "https_proxy=${https_proxy:-}" "NO_PROXY=${NO_PROXY:-}" "no_proxy=${no_proxy:-}" "$@"
  fi
}

# step_root says what will be done with sudo, once, and asks for the password once.
step_root() {
  need_root
  good sudo "sudo is ready"
}

need_root() {
  [ "$ROOT_PLAN_SHOWN" = 0 ] || return 0
  ROOT_PLAN_SHOWN=1
  if if_root; then return 0; fi
  command -v sudo >/dev/null 2>&1 || fail sudo install.no-sudo "sudo is not installed and you are not root." "Run this command as root, or install sudo."
  if [ "$JSON" = 0 ]; then
    echo "pinux needs administrator rights (sudo), once, to:"
    echo "  - install Docker Engine from your distribution, if it is not installed;"
    echo "  - put the program in /opt/pinux, its links in /usr/local/bin, its settings in /etc/pinux and its data in /var/lib/pinux;"
    echo "  - create and start the pinux service."
  fi
  if ! sudo -v 2>"$TMP/sudo.err"; then
    fail sudo install.no-sudo "sudo did not give administrator rights." "Run this command as a user with sudo, or as root. $(head -n 1 "$TMP/sudo.err" 2>/dev/null)"
  fi
  # Keep the sudo timestamp fresh while the long steps run: one password in all.
  ( while sleep 45; do sudo -n true 2>/dev/null || exit 0; done ) &
  KEEPALIVE=$!
}

# ---------------------------------------------------------------- questions

have_tty() { ( : <"$TTY" ) 2>/dev/null; }

# ask_yes <question>: Y by default; --yes never asks.
ask_yes() {
  if [ "$YES" = 1 ]; then return 0; fi
  printf '%s [Y/n] ' "$1" >&2
  ans=''
  IFS= read -r ans <"$TTY" || ans=''
  case "$ans" in n | N | no | NO | No) return 1 ;; *) return 0 ;; esac
}

# ---------------------------------------------------------------- 1. system

step_system() {
  test_kill system:before
  osr="$ROOT/etc/os-release"
  os_id=''; os_ver=''; os_name='this system'; os_like=''
  if [ -r "$osr" ]; then
    # Read in a subshell: os-release defines VERSION, which is ours too.
    # shellcheck disable=SC1090
    os_info=$( . "$osr"; printf '%s|%s|%s|%s' "${ID:-}" "${VERSION_ID:-}" "${ID_LIKE:-}" "${NAME:-}" )
    IFS='|' read -r os_id os_ver os_like os_pretty <<EOT
$os_info
EOT
    case "$os_id" in
      debian) os_name="Debian $os_ver" ;;
      ubuntu) os_name="Ubuntu $os_ver" ;;
      *) os_name="${os_pretty:-$os_id} $os_ver" ;;
    esac
  fi
  case "$(uname -m)" in
    x86_64 | amd64) ARCH=amd64 ;;
    aarch64 | arm64) ARCH=arm64 ;;
    *) fail system arch.unsupported "There is no pinux release for $(uname -m)." "pinux runs on amd64 and arm64." ;;
  esac
  case "$os_id $os_ver" in
    "debian 12" | "debian 13" | "ubuntu 22.04" | "ubuntu 24.04") SUPPORTED=1 ;;
    *) SUPPORTED=0 ;;
  esac
  [ -d "$ROOT/run/systemd/system" ] || fail system systemd.missing "systemd is not running on this machine." "Use a distribution with systemd (Debian 12 or 13, Ubuntu 22.04 or 24.04)."
  have_apt=0
  command -v apt-get >/dev/null 2>&1 && have_apt=1
  case "$os_id $os_like" in *debian* | *ubuntu*) ;; *) have_apt=0 ;; esac
  APT=$have_apt

  if [ "$YES" = 0 ] && ! have_tty; then
    fail system install.no-terminal "There is no terminal to ask questions." "Run it with --yes to answer yes to everything: curl -fsSL <site>/install.sh | sh -s -- --yes"
  fi

  case "$RELEASE" in
    http://* | https://*)
      if ! command -v curl >/dev/null 2>&1 || ! ca_certificates_present; then
        [ "$APT" = 1 ] || fail system install.step-failed "curl and the CA certificates are needed and this system has no apt." "Install curl and ca-certificates, then run the command again."
        need_root
        run_logged packages "Installing curl and ca-certificates" as_root env DEBIAN_FRONTEND=noninteractive sh -c 'dpkg --configure -a && apt-get update -qq && apt-get install -y -qq --no-install-recommends curl ca-certificates'
        good packages "curl and ca-certificates installed"
      fi ;;
  esac
  if command -v sha256sum >/dev/null 2>&1; then
    SHA='sha256sum'
  elif command -v shasum >/dev/null 2>&1; then
    SHA='shasum -a 256'
  else
    fail system install.step-failed "Neither sha256sum nor shasum is installed, so the download cannot be checked." "Install coreutils."
  fi

  mem_kb=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo 2>/dev/null || echo 0)
  mem=$(awk -v k="${mem_kb:-0}" 'BEGIN { printf "%.1f", k / 1048576 }')
  free_gb=$(df -Pk "$ROOT/var/lib" 2>/dev/null | awk 'NR == 2 { printf "%d", $4 / 1048576 }')
  good system "$os_name ($ARCH), $mem GB memory, ${free_gb:-?} GB free"
  if [ "$SUPPORTED" = 0 ]; then
    warn system os.unsupported "$os_name is not in the tested list (Debian 12 and 13, Ubuntu 22.04 and 24.04); it may still work."
  fi
  test_kill system:after
}

ca_certificates_present() {
  [ -s /etc/ssl/certs/ca-certificates.crt ] || [ -s /etc/pki/tls/certs/ca-bundle.crt ]
}

# ---------------------------------------------------------------- 2. download

# fetch <file>: the file of this version, from the release site or directory.
fetch() {
  case "$RELEASE" in
    http://* | https://*)
      curl -fsSL --proto '=https,http' --retry 3 --connect-timeout 20 "$RELEASE/$VERSION/$1" -o "$TMP/$1" 2>"$TMP/curl.err" ||
        fail download network.no-egress "Cannot download $1 from $RELEASE/$VERSION." "Check the connection, the firewall or the proxy (HTTPS_PROXY is respected). $(head -n 1 "$TMP/curl.err" 2>/dev/null)" ;;
    *)
      cp "$RELEASE/$VERSION/$1" "$TMP/$1" 2>/dev/null || fail download network.no-egress "There is no $1 in $RELEASE/$VERSION." ;;
  esac
}

# check_release <step>: this script has its sums and is the one for the version asked.
check_release() {
  case "$SUMS" in
    *@SUMS@*) fail "$1" install.checksum-mismatch "This script is a template: it has no checksums." "Use the install.sh published with a release." ;;
  esac
  case "$VERSION" in
    latest | "$INSTALLER_VERSION") VERSION=$INSTALLER_VERSION ;;
    *) fail "$1" install.version-unknown "This installer carries the checksums of $INSTALLER_VERSION only, not of $VERSION." "Use the install.sh published with $VERSION: $RELEASE/$VERSION/install.sh" ;;
  esac
}

step_download() {
  test_kill download:before
  check_release download
  NAME="pinux-linux-$ARCH.tar.gz"
  fetch "$NAME"
  want=$(printf '%s\n' "$SUMS" | awk -v f="$NAME" '$2 == f || $2 == "*" f { print $1 }')
  got=$($SHA "$TMP/$NAME" | awk '{ print $1 }')
  if [ -z "$want" ] || [ "$want" != "$got" ]; then
    fail download install.checksum-mismatch "$NAME does not match its checksum; nothing was installed." "The download is damaged or was changed on the way. Run the command again; if it repeats, tell us."
  fi
  bytes=$(wc -c <"$TMP/$NAME" | tr -d ' ')
  good download "Downloaded $NAME ($(awk -v b="$bytes" 'BEGIN { printf "%d", (b + 500000) / 1000000 }') MB), checksum ok"
  mkdir "$TMP/x"
  tar -xzf "$TMP/$NAME" -C "$TMP/x" || fail download install.step-failed "Cannot unpack $NAME."
  test_kill download:after
}

# step_macos hands over to install-macos.sh, once it matches the sum written in this script.
step_macos() {
  check_release download
  SHA='shasum -a 256'
  command -v curl >/dev/null 2>&1 || fail download network.no-egress "curl is needed to download the installer."
  fetch install-macos.sh
  want=$(printf '%s\n' "$SUMS" | awk '$2 == "install-macos.sh" { print $1 }')
  got=$($SHA "$TMP/install-macos.sh" | awk '{ print $1 }')
  if [ -z "$want" ] || [ "$want" != "$got" ]; then
    fail download install.checksum-mismatch "install-macos.sh does not match its checksum; nothing was installed." "The download is damaged or was changed on the way. Run the command again; if it repeats, tell us."
  fi
  set -- --release "$RELEASE" --version "$VERSION"
  [ "$YES" = 0 ] || set -- "$@" --yes
  [ "$JSON" = 0 ] || set -- "$@" --json
  [ "$NO_OPEN" = 0 ] || set -- "$@" --no-open
  sh "$TMP/install-macos.sh" "$@"
}

# ---------------------------------------------------------------- 3-4. doctor

step_doctor() {
  test_kill doctor:before
  if as_root test -f "$STATE/node.args"; then
    skipped doctor "A node is already installed here; the install checks are skipped"
    return 0
  fi
  as_root "$TMP/x/bin/pinuxd" doctor --stage install --json --dir "$STATE" >"$TMP/doctor.out" 2>"$TMP/doctor.err" || true
  if [ ! -s "$TMP/doctor.out" ]; then
    cat "$TMP/doctor.err" >&2 2>/dev/null || true
    fail doctor install.step-failed "pinuxd doctor gave no answer."
  fi
  first_error=''
  while IFS= read -r line; do
    code=$(printf '%s' "$line" | sed -n 's/^{"code":"\([^"]*\)".*/\1/p')
    level=$(printf '%s' "$line" | sed -n 's/.*"level":"\([^"]*\)".*/\1/p')
    msg=$(printf '%s' "$line" | sed -n 's/.*"message":"\(.*\)","fix":.*/\1/p')
    fix=$(printf '%s' "$line" | sed -n 's/.*"fix":"\(.*\)"}$/\1/p')
    [ -n "$code" ] || continue
    case "$level" in
      error)
        first_error=${first_error:-$code}
        emit doctor error "$code" "$msg $fix"
        echo "$M_ERR $msg [$code]" >&2
        [ -z "$fix" ] || echo "  $fix" >&2 ;;
      warning)
        [ "$code" != docker.missing ] || continue # step 5 deals with it
        emit doctor warning "$code" "$msg $fix"
        if [ "$JSON" = 0 ]; then echo "$M_WARN $msg [$code]"; [ -z "$fix" ] || echo "  $fix"; fi ;;
    esac
  done <"$TMP/doctor.out"
  if [ -n "$first_error" ]; then exit 1; fi
  good doctor "Checks passed"
  test_kill doctor:after
}

# ---------------------------------------------------------------- 5. docker

docker_version() {
  as_root docker version --format '{{.Server.Version}}' 2>/dev/null || true
}

step_docker() {
  test_kill docker:before
  if command -v docker >/dev/null 2>&1 && as_root docker info >/dev/null 2>&1; then
    good docker "Docker Engine $(docker_version)"
    mark docker "$VERSION"
    test_kill docker:after
    return 0
  fi
  if command -v docker >/dev/null 2>&1; then
    # Installed but not answering: start it once before giving up.
    as_root systemctl start docker >/dev/null 2>&1 || true
    sleep 2
    if as_root docker info >/dev/null 2>&1; then
      good docker "Docker Engine $(docker_version)"
      mark docker "$VERSION"
      return 0
    fi
    fail docker docker.unreachable "docker is installed but does not answer." "sudo systemctl start docker, or add your user to the docker group; then run the command again."
  fi
  [ "$APT" = 1 ] || fail docker docker.missing "Docker Engine is not installed and this system has no apt." "Install Docker Engine and run the command again."
  if [ "$JSON" = 0 ]; then echo "$M_WARN Docker Engine is not installed."; fi
  if ! ask_yes "Install docker.io from $os_name?"; then
    fail docker install.declined "Docker Engine is needed for the cell's database, and you chose not to install it." "Install Docker Engine yourself and run the command again."
  fi
  need_root
  run_logged docker "Installing docker.io" as_root env DEBIAN_FRONTEND=noninteractive sh -c 'dpkg --configure -a && apt-get update -qq && apt-get install -y -qq --no-install-recommends docker.io'
  # On Debian 13 the docker command is its own package.
  if ! command -v docker >/dev/null 2>&1; then
    run_logged docker "Installing docker-cli" as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends docker-cli
  fi
  run_logged docker "Starting Docker Engine" as_root systemctl enable --now docker
  n=0
  until as_root docker info >/dev/null 2>&1; do
    n=$((n + 1))
    [ "$n" -lt 30 ] || fail docker docker.unreachable "Docker Engine was installed but does not answer." "sudo journalctl -u docker"
    sleep 1
  done
  good docker "Docker Engine $(docker_version)"
  mark docker "$VERSION"
  test_kill docker:after
}

# ---------------------------------------------------------------- state

# mark <step> <version> records a finished step in install.state.
mark() {
  as_root install -d -m 700 "$STATE"
  { as_root cat "$STATE/install.state" 2>/dev/null | grep -v "^$1 " || true; printf '%s %s\n' "$1" "$2"; } >"$TMP/state.new"
  as_root cp "$TMP/state.new" "$STATE/install.state.tmp"
  as_root mv "$STATE/install.state.tmp" "$STATE/install.state"
}

# marked <step> <version>: the step finished for that version.
marked() {
  as_root grep -qx "$1 $2" "$STATE/install.state" 2>/dev/null
}

# ---------------------------------------------------------------- 6. files

COMMANDS='init join invite enroll doctor status apply deploy service trust-ca recover new upgrade export uninstall backup edge setup-link'

step_files() {
  test_kill files:before
  if marked files "$VERSION" && as_root test -x "$OPT/bin/pinuxd" && as_root test -L "$BINLINKS/pinuxd"; then
    skipped files "pinux is already in $OPT"
    return 0
  fi
  as_root install -d -m 755 "$ETC"
  as_root install -d -m 700 "$STATE"
  # Built next to /opt/pinux and moved in, so a cut leaves the old or the new, never half.
  as_root rm -rf "$OPT.new"
  as_root cp -R "$TMP/x" "$OPT.new"
  as_root chmod 755 "$OPT.new"
  for c in $COMMANDS; do
    as_root ln -sf pinuxd "$OPT.new/bin/pinux-$c"
  done
  as_root ln -sf pinuxd "$OPT.new/bin/pinuxctl"
  as_root rm -rf "$OPT"
  as_root mv "$OPT.new" "$OPT"
  as_root install -d -m 755 "$BINLINKS"
  as_root ln -sf "$OPT/bin/pinuxd" "$BINLINKS/pinuxd"
  as_root ln -sf "$OPT/bin/pinuxctl" "$BINLINKS/pinuxctl"
  for c in $COMMANDS; do
    as_root ln -sf "$OPT/bin/pinux-$c" "$BINLINKS/pinux-$c"
  done
  # `pinux <command>` is the same binary, unless the npm CLI already owns that name.
  if [ ! -e "$BINLINKS/pinux" ] || [ "$(as_root readlink "$BINLINKS/pinux" 2>/dev/null)" = "$OPT/bin/pinuxd" ]; then
    as_root ln -sf "$OPT/bin/pinuxd" "$BINLINKS/pinux"
  fi
  printf 'version=%s\nrelease=%s\ninstalled=%s\n' "$VERSION" "$RELEASE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$TMP/install.conf"
  as_root cp "$TMP/install.conf" "$ETC/install.conf"
  as_root "$OPT/bin/pinuxd" --version >/dev/null 2>&1 || fail files install.step-failed "The installed pinuxd does not run on this machine."
  mark files "$VERSION"
  good files "pinux $VERSION is in $OPT"
  test_kill files:after
}

# ---------------------------------------------------------------- 7. node

step_node() {
  test_kill node:before
  PINUXD="$OPT/bin/pinuxd"
  LINK=''
  if as_root test -f "$STATE/node.args"; then
    # The node exists (a cut run, or a second run): make sure its service runs.
    run_logged node "Starting the service" as_root "$PINUXD" service install --dir "$STATE"
    skipped node "The node already exists; its service is running"
  else
    # No node.args means init never finished: what it left is a half-made node
    # with no data, safe to remove (the data directory only fills after the node starts).
    as_root rm -rf "$STATE/tls" "$STATE/data"
    if as_root "$PINUXD" init --setup --service --dir "$STATE" >"$TMP/init.out" 2>"$TMP/init.err"; then
      LINK=$(sed -n 's/^ *\(http:\/\/localhost:[0-9]*\/setup#[^ ]*\)$/\1/p' "$TMP/init.out" | tail -n 1)
    else
      cat "$TMP/init.out" "$TMP/init.err" >&2 2>/dev/null || true
      fail node install.step-failed "pinuxd init failed." "The messages above say why; fix it and run the command again."
    fi
    good node "pinux installed in $OPT, service started"
  fi
  mark node "$VERSION"
  test_kill node:after
}

# ---------------------------------------------------------------- 8. link

step_link() {
  test_kill link:before
  if [ -z "$LINK" ]; then
    if as_root "$PINUXD" setup-link --dir "$STATE" >"$TMP/link.out" 2>"$TMP/link.err"; then
      LINK=$(sed -n 's/^ *\(http:\/\/localhost:[0-9]*\/setup#[^ ]*\)$/\1/p' "$TMP/link.out" | tail -n 1)
    fi
  fi
  if [ -z "$LINK" ]; then
    msg="No new set-up link was issued (the set-up may be finished already). Open http://localhost:7480; to ask for a new link: sudo pinuxd setup-link"
    emit link ok "" "$msg" "http://localhost:7480"
    if [ "$JSON" = 0 ]; then echo "$M_OK $msg"; fi
    return 0
  fi
  emit link ok "" "Open this link to finish (it works once)" "$LINK"
  if [ "$JSON" = 0 ]; then
    echo "Open this link to finish (it works once):"
    echo "  $LINK"
  fi
  port=$(printf '%s' "$LINK" | sed -n 's#^http://localhost:\([0-9]*\)/.*#\1#p')
  if [ -n "${SSH_CONNECTION:-}" ]; then
    host=$(printf '%s' "$SSH_CONNECTION" | awk '{ print $3 }')
    # A proxied or socket connection (Lima, some bastions) reports no address.
    case "$host" in "" | UNKNOWN | unknown | 0.0.0.0 | ::) host="<address-of-this-machine>" ;; esac
    tunnel="ssh -L $port:127.0.0.1:$port ${SUDO_USER:-$(id -un)}@$host"
    emit tunnel ok "" "On your own computer, open the tunnel and then the link: $tunnel"
    if [ "$JSON" = 0 ]; then
      echo "You are connected by SSH: the console listens only on this machine. On your own computer run"
      echo "  $tunnel"
      echo "and open the link in its browser."
    fi
  elif { [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; } && command -v xdg-open >/dev/null 2>&1; then
    xdg-open "$LINK" >/dev/null 2>&1 </dev/null &
  fi
  test_kill link:after
}

main "$@" </dev/null
