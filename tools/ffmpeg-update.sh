#!/usr/bin/env bash
# ffmpeg-update.sh - install or update ffmpeg and ffprobe from the latest
# BtbN master build (GPL, static) on Ubuntu 24.04 and 26.04, amd64 or arm64.
#
# Usage:
#   sudo bash ffmpeg-update.sh            update when a newer build exists
#   sudo FORCE=1 bash ffmpeg-update.sh    reinstall even when up to date
#
# The binaries are checked (SHA-256, then a test run) before the installed
# ones are replaced, so a failed update leaves the current version in place.

set -Eeuo pipefail
umask 022

FORCE=${FORCE:-0}
INSTALL_DIR=/usr/local/bin
STATE_FILE=/var/lib/ffmpeg-update/archive.sha256
LOCK_FILE=/run/ffmpeg-update.lock
# The rolling "latest" tag. Not releases/latest/download/: GitHub may resolve
# that to a dated autobuild, whose files have other names (404).
BASE_URL=https://github.com/BtbN/FFmpeg-Builds/releases/download/latest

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
    amd64) ARCHIVE=ffmpeg-master-latest-linux64-gpl.tar.xz ;;
    arm64) ARCHIVE=ffmpeg-master-latest-linuxarm64-gpl.tar.xz ;;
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

# Prints the published SHA-256 of $ARCHIVE.
published_sha256() {
  local sum
  fetch checksums.sha256 --silent || die "could not download the checksum list."
  sum=$(awk -v f="$ARCHIVE" '$2 == f || $2 == "*" f { print $1 }' \
    "$WORK_DIR/checksums.sha256")
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "no valid checksum published for $ARCHIVE."
  printf '%s' "$sum"
}

# Downloads and verifies the archive; sets SHA256 to its checksum. Upstream
# replaces the files of the rolling tag daily, so a mismatch can just mean the
# release changed between the two downloads: read both again before giving up.
download_archive() {
  local attempt progress=--silent
  if [[ -t 2 ]]; then progress=--progress-bar; fi

  for attempt in 1 2 3; do
    log "Downloading $ARCHIVE..."
    fetch "$ARCHIVE" "$progress" || die "could not download $ARCHIVE."
    if printf '%s  %s\n' "$SHA256" "$WORK_DIR/$ARCHIVE" |
      sha256sum --check --status; then
      return 0
    fi
    log "Checksum mismatch (attempt $attempt of 3)."
    if ((attempt < 3)); then
      sleep 20
      SHA256=$(published_sha256) || exit 1
    fi
  done
  die "the download does not match its published checksum."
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
    version_of "$INSTALL_DIR/ffmpeg" >/dev/null 2>&1 &&
    version_of "$INSTALL_DIR/ffprobe" >/dev/null 2>&1
}

install_binaries() {
  local bin
  log "Extracting..."
  tar --extract --xz --file "$WORK_DIR/$ARCHIVE" --directory "$WORK_DIR" \
    --no-same-owner --strip-components=2 \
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

  SHA256=$(published_sha256) || exit 1
  if is_current; then
    log "FFmpeg is already up to date:"
  else
    download_archive
    install_binaries
    log "FFmpeg updated:"
  fi
  log "  $(version_of "$INSTALL_DIR/ffmpeg")"
  log "  $(version_of "$INSTALL_DIR/ffprobe")"
}

main "$@"
