#!/usr/bin/env bash
# ffmpeg-update.sh - install the pinned build of ffmpeg and ffprobe (BtbN, GPL,
# static) on Ubuntu 24.04 and 26.04, amd64 or arm64.
#
# Usage:
#   sudo bash ffmpeg-update.sh            install it, unless it is there already
#   sudo FORCE=1 bash ffmpeg-update.sh    reinstall it
#
# Every server gets the same build, and a new one only after it was tested: a
# daily build once changed how it writes video files, on one server only.  No
# cron job is needed.  Do not leave the pin alone for good, though: ffmpeg opens
# files of strangers, so look for a newer release every few months.
#
# To move the pin: take a release branch from the LAST autobuild of a month
# (upstream keeps those for two years, daily ones for 14 days), run the video
# tests with it, then change RELEASE, BUILD and both sums from its
# checksums.sha256.
#
# The binaries are checked (SHA-256, then a test run) before the installed
# ones are replaced, so a failed update leaves the current version in place.

set -Eeuo pipefail
umask 022

FORCE=${FORCE:-0}
INSTALL_DIR=/usr/local/bin
STATE_FILE=/var/lib/ffmpeg-update/archive.sha256
LOCK_FILE=/run/ffmpeg-update.lock
RELEASE=autobuild-2026-11-30-12-45
BUILD=n9.1-7-gb19b76de55 # and what `ffmpeg -version` begins with
BRANCH=9.1
SHA256_amd64=1baa4ab43583a6c9882e7c7e61ed3bf16f8f09254c9a4265d616c30fe1fdf173
SHA256_arm64=4d1269102e02fc809d6564c8c914b955e8210c7cda4a0ae6abaa8601a6388c0f
BASE_URL=https://github.com/BtbN/FFmpeg-Builds/releases/download/$RELEASE

WORK_DIR=

log() { printf '%s\n' "$*"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

cleanup() {
  if [[ -n $WORK_DIR ]]; then rm -rf -- "$WORK_DIR"; fi
}
trap cleanup EXIT
trap 'printf "Error: line %s failed: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

check_system() {
  [[ $(id -u) -eq 0 ]] || die "run this script as root (use sudo)."

  local os
  os=$(. /etc/os-release && printf '%s %s' "${ID:-}" "${VERSION_ID:-}")
  case $os in
    'ubuntu 24.04' | 'ubuntu 26.04') ;;
    *) die "only Ubuntu 24.04 and 26.04 are supported (found: $os)." ;;
  esac

  local arch
  arch=$(dpkg --print-architecture)
  case $arch in
    amd64) ARCHIVE=ffmpeg-$BUILD-linux64-gpl-$BRANCH.tar.xz SHA256=$SHA256_amd64 ;;
    arm64) ARCHIVE=ffmpeg-$BUILD-linuxarm64-gpl-$BRANCH.tar.xz SHA256=$SHA256_arm64 ;;
    *) die "unsupported architecture: $arch." ;;
  esac
}

install_dependencies() {
  local missing=()
  command -v curl >/dev/null || missing+=(curl)
  command -v xz >/dev/null || missing+=(xz-utils)
  [[ -s /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)
  if ((${#missing[@]} == 0)); then return 0; fi

  log "Installing dependencies: ${missing[*]}"
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
  apt-get -o DPkg::Lock::Timeout=300 update -qq
  apt-get -o DPkg::Lock::Timeout=300 install -y -qq \
    --no-install-recommends "${missing[@]}"
}

# fetch <file name> [extra curl options]
fetch() {
  local name=$1
  shift
  curl --fail --location --show-error --proto '=https' \
    --connect-timeout 15 --speed-limit 1024 --speed-time 60 \
    --retry 4 --retry-all-errors \
    "$@" --output "$WORK_DIR/$name" "$BASE_URL/$name"
}

# Downloads the archive and compares it with the pinned checksum.
download_archive() {
  local progress=--silent
  if [[ -t 2 ]]; then progress=--progress-bar; fi

  log "Downloading $ARCHIVE..."
  fetch "$ARCHIVE" "$progress" || die "could not download $ARCHIVE."
  printf '%s  %s\n' "$SHA256" "$WORK_DIR/$ARCHIVE" |
    sha256sum --check --status ||
    die "the download does not match the pinned checksum; nothing was changed."
}

# Prints the first line of "<binary> -version". Reads the whole output: piping
# it to head could fail with SIGPIPE under pipefail.
version_of() {
  local out
  out=$("$1" -version) || return 1
  printf '%s' "${out%%$'\n'*}"
}

is_current() {
  [[ $FORCE != 1 && -r $STATE_FILE && $(<"$STATE_FILE") == "$SHA256" ]] &&
    [[ $(version_of "$INSTALL_DIR/ffmpeg" 2>/dev/null) == "ffmpeg version $BUILD"* ]] &&
    [[ $(version_of "$INSTALL_DIR/ffprobe" 2>/dev/null) == "ffprobe version $BUILD"* ]]
}

install_binaries() {
  local bin
  log "Extracting..."
  tar --no-same-owner --extract --xz --file "$WORK_DIR/$ARCHIVE" \
    --directory "$WORK_DIR" --strip-components=2 \
    --wildcards '*/bin/ffmpeg' '*/bin/ffprobe'

  for bin in ffmpeg ffprobe; do
    chmod 0755 "$WORK_DIR/$bin"
    version_of "$WORK_DIR/$bin" >/dev/null ||
      die "the new $bin does not run on this system; nothing was changed."
  done

  # Without the state file, an interrupted swap is redone by the next run.
  rm -f -- "$STATE_FILE"
  # A rename is atomic and safe while the old binary is running.
  for bin in ffmpeg ffprobe; do
    mv -f -- "$WORK_DIR/$bin" "$INSTALL_DIR/$bin"
  done
  mkdir -p -- "${STATE_FILE%/*}"
  printf '%s\n' "$SHA256" >"$STATE_FILE"
}

main() {
  check_system

  exec 9>"$LOCK_FILE"
  flock --nonblock 9 || die "another ffmpeg update is already running."

  install_dependencies

  # Next to the target, not in /tmp: the final rename stays on one filesystem,
  # and a small or noexec /tmp does not matter.
  mkdir -p -- "$INSTALL_DIR"
  WORK_DIR=$(mktemp -d "$INSTALL_DIR/.ffmpeg-update.XXXXXX")

  if is_current; then
    log "The pinned FFmpeg is already installed:"
  else
    download_archive
    install_binaries
    log "FFmpeg installed:"
  fi
  log "  $(version_of "$INSTALL_DIR/ffmpeg")"
  log "  $(version_of "$INSTALL_DIR/ffprobe")"
}

main "$@"
