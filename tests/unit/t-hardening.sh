#!/usr/bin/env bash
# Unit tests for the 1.22.60 symlink-race fixes in root-run hardening: the
# log-directory mode repair (log_dir_modes), the malware quarantine and purge
# confined to the scanned WordPress root (harden_confined_op), the
# wp-config.php owner and mode set through one O_NOFOLLOW open
# (harden_wp_conf_perms) and the world-writable batch run as the pool user.
# Every tree has a symlink to an "outside" directory; the outside files must
# keep their mode and stay where they are.
# No root and no services: every file is a fixture under /tmp.
# Usage: bash tests/unit/t-hardening.sh
# shellcheck disable=SC2034,SC2317,SC2329
set -Eeuo pipefail

if [[ -n ${SCRIPT_VERSION:-} ]]; then
  exec bash "${BASH_SOURCE[0]}"
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
SKIP=0
TMP=$(mktemp -d /tmp/setup-test-hardening.XXXXXX)
trap 'chmod -R u+rwX "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
# shellcheck disable=SC1090,SC1091
source "$ROOT/setup.sh"
trap - ERR
WRITE_FAIL_LOG="$TMP/write-failures"

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_skip() { SKIP=$((SKIP + 1)); printf 'SKIP  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-hardening.sh,title=Hardening test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
mode() { stat -c %a -- "$1"; }
ROOT_USER=0
(( EUID == 0 )) && ROOT_USER=1

# ---------------------------------------------------------------------------
# log_dir_modes (repair_log_ownership)
# ---------------------------------------------------------------------------
L=$TMP/logs/php; O=$TMP/outside-logs
mkdir -p "$L/sub" "$O"
printf 'a\n' > "$L/php-error.log"; chmod 666 "$L/php-error.log"
printf 'b\n' > "$L/odd-exec.log"; chmod 755 "$L/odd-exec.log"
printf 'c\n' > "$L/sub/old.log"; chmod 644 "$L/sub/old.log"
chmod 777 "$L/sub" "$L"
printf 'root:x:0:0\n' > "$O/passwd"; chmod 755 "$O/passwd"; chmod 755 "$O"
ln -s "$O" "$L/x"
ln -s "$O/passwd" "$L/passwd-link"
rc=0; log_dir_modes "$L" || rc=$?
check "logs: log_dir_modes succeeds" test "$rc" = 0
check "logs: the service directory is 750" test "$(mode "$L")" = 750
check "logs: a subdirectory is 750" test "$(mode "$L/sub")" = 750
check "logs: a world-writable log becomes 640" test "$(mode "$L/php-error.log")" = 640
check "logs: an executable log becomes 640, not 750" test "$(mode "$L/odd-exec.log")" = 640
check "logs: a nested log becomes 640" test "$(mode "$L/sub/old.log")" = 640
check "logs: a file behind a symlinked subdirectory keeps its mode" test "$(mode "$O/passwd")" = 755
check "logs: the symlinked outside directory keeps its mode" test "$(mode "$O")" = 755
check "logs: the symlinks themselves are left" bash -c 'test -L "$1/x" && test -L "$1/passwd-link"' _ "$L"
rc=0; log_dir_modes "$TMP/logs/missing" || rc=$?
check "logs: a missing directory fails" test "$rc" = 1
repair_body=$(declare -f repair_log_ownership)
check "logs: repair_log_ownership uses log_dir_modes" has "$repair_body" "log_dir_modes"
check "logs: repair_log_ownership no longer runs find -exec chmod" lacks "$repair_body" "-exec chmod"
check "logs: repair_log_ownership passes the owner to log_dir_modes" has "$repair_body" 'log_dir_modes "$dir" "$owner"'
modes_body=$(declare -f log_dir_modes)
check "logs: the recursive chmod runs as the owner" has "$modes_body" 'runuser -u "$owner" -- chmod -R'
# A root file inside the tree stands in for a leaf swapped to a symlink after
# chmod's lstat: the owner's chmod is refused by the kernel.
if (( ROOT_USER )) && id -u nobody >/dev/null 2>&1; then
  LR=$TMP/logs-owner/php; mkdir -p "$LR"; chmod 755 "$TMP" "$TMP/logs-owner"
  printf 'x\n' > "$LR/own.log"; chmod 666 "$LR/own.log"
  chown -R nobody "$LR"
  printf 'x\n' > "$LR/root-file"; chmod 755 "$LR/root-file"
  rc=0; log_dir_modes "$LR" nobody || rc=$?
  check "logs: log_dir_modes as the owner succeeds" test "$rc" = 0
  check "logs: ... the owner's log becomes 640" test "$(mode "$LR/own.log")" = 640
  check "logs: ... a root-owned file in the tree keeps its mode" test "$(mode "$LR/root-file")" = 755
else
  t_skip "logs: chmod as the owner (needs root and a nobody account)"
fi

# ---------------------------------------------------------------------------
# harden_confined_op (malware quarantine and purge)
# ---------------------------------------------------------------------------
W=$TMP/wp/public; MO=$TMP/outside-wp; Q=$TMP/quarantine
mkdir -p "$W/wp-content/plugins/seo-0a1b2c3d4e" "$W/real" "$MO" "$Q"
printf '<?php\n' > "$W/wp-vcd.php"
printf '<?php\n' > "$W/real/wp-tmp.php"
printf '<?php\n' > "$W/wp-content/plugins/seo-0a1b2c3d4e/x.php"
printf '<?php\n' > "$MO/wp-tmp.php"
ln -s "$MO" "$W/swapped"
rc=0; harden_confined_op rm "$W/swapped/wp-tmp.php" "$W" || rc=$?
check "confine: rm below a symlinked directory is refused" test "$rc" = 1
check "confine: ... and the outside file is still there" test -f "$MO/wp-tmp.php"
rc=0; harden_confined_op mv "$W/swapped/wp-tmp.php" "$W" "$Q/stolen.php" || rc=$?
check "confine: mv below a symlinked directory is refused" test "$rc" = 1
check "confine: ... the outside file stays and nothing is moved" \
  bash -c 'test -f "$1/wp-tmp.php" && test ! -e "$2/stolen.php"' _ "$MO" "$Q"
rc=0; harden_confined_op rm "$MO/wp-tmp.php" "$W" || rc=$?
check "confine: a path outside the scanned root is refused" test "$rc" = 1
rc=0; harden_confined_op rm "$W/.." "$W" || rc=$?
check "confine: a .. name is refused" test "$rc" = 1
check "confine: ... and the root is still there" test -d "$W"
rc=0; harden_confined_op mv "$W/real/wp-tmp.php" "$W" "$Q/wp-tmp.php" || rc=$?
check "confine: mv of a real hit succeeds" test "$rc" = 0
check "confine: ... the hit is in the quarantine" bash -c 'test -f "$1/wp-tmp.php" && test ! -e "$2/real/wp-tmp.php"' _ "$Q" "$W"
rc=0; harden_confined_op rm "$W/wp-content/plugins/seo-0a1b2c3d4e" "$W" || rc=$?
check "confine: rm of a hit directory succeeds" bash -c '[[ $1 == 0 ]] && test ! -e "$2"' _ "$rc" "$W/wp-content/plugins/seo-0a1b2c3d4e"
# A root reached through a symlink (an operator's /var/www -> /srv/www) is
# fine: only components below the root must be real.
ln -s "$W" "$TMP/wp-link"
rc=0; harden_confined_op rm "$TMP/wp-link/wp-vcd.php" "$TMP/wp-link" || rc=$?
check "confine: a symlinked root itself is allowed" bash -c '[[ $1 == 0 ]] && test ! -e "$2"' _ "$rc" "$W/wp-vcd.php"
rc=0; harden_confined_op chmod "$W/real" "$W" || rc=$?
check "confine: an unknown operation is refused" test "$rc" = 1
check "confine: harden_hit_root picks the containing root" \
  test "$(harden_hit_root "$W/a/b.php" "$TMP/other" "$W")" = "$W"
rc=0; harden_hit_root "$MO/x.php" "$W" >/dev/null || rc=$?
check "confine: harden_hit_root fails outside every root" test "$rc" = 1

# The scan itself: a hit listed through a swapped directory (stubbed grep,
# as if the swap happened after the walk) is reported, never deleted.
printf '<?php\n' > "$W/wp-config.php"
printf '<?php\n' > "$W/wp-feed.php"
stub_planted="$W/swapped/wp-tmp.php"
scan_out=$(
  SETUP_WWW_ROOT=$TMP/wp SETUP_PURGE_MALWARE=1
  app_find_wordpress_configs() { printf '%s\n' "$W/wp-config.php"; }
  grep() { [[ $1 == -rIl ]] && printf '%s\n' "$stub_planted"; return 0; }
  harden_note() { printf 'NOTE %s\n' "$*"; }
  harden_warn() { printf 'WARN %s\n' "$*"; }
  scan_wordpress_malware
) || true
check "scan: the real dropper is deleted" test ! -e "$W/wp-feed.php"
check "scan: the outside file behind the swapped directory survives" test -f "$MO/wp-tmp.php"
check "scan: the purge counts only the confined delete" has "$scan_out" "deleted 1 known"
check "scan: the refused path is reported" has "$scan_out" "left 1 path(s) below a symlinked"
check "scan: ... with its name" has "$scan_out" "$W/swapped/wp-tmp.php"
scan_body=$(declare -f scan_wordpress_malware)
check "scan: no full-path rm -rf of a hit" lacks "$scan_body" 'rm -rf -- "$f"'
check "scan: no full-path mv of a hit" lacks "$scan_body" 'mv -- "$f"'

# ---------------------------------------------------------------------------
# harden_wp_conf_perms (wp-config.php owner and mode)
# ---------------------------------------------------------------------------
C=$TMP/wpconf; CO=$TMP/outside-conf
mkdir -p "$C/a" "$C/b" "$C/c" "$C/d" "$CO"
printf '<?php\n' > "$C/a/wp-config.php"; chmod 666 "$C/a/wp-config.php"
printf 'secret\n' > "$CO/shadow"; chmod 604 "$CO/shadow"
ln -s "$CO/shadow" "$C/b/wp-config.php"
mkfifo "$C/c/wp-config.php"
printf '<?php\n' > "$C/d/wp-config.php"; chmod 644 "$C/d/wp-config.php"
ln "$C/d/wp-config.php" "$CO/hardlink"
me_uid=$(id -u); me_grp=$(id -gn)
rc=0; harden_wp_conf_perms "$C/a/wp-config.php" "$me_uid" "$me_grp" || rc=$?
check "wp-config: a regular file is changed" test "$rc" = 0
check "wp-config: ... to 640" test "$(mode "$C/a/wp-config.php")" = 640
rc=0; harden_wp_conf_perms "$C/b/wp-config.php" "$me_uid" "$me_grp" || rc=$?
check "wp-config: a symlink is refused" test "$rc" != 0
check "wp-config: ... and its target keeps its mode" test "$(mode "$CO/shadow")" = 604
rc=0; out=$(timeout 10 bash -c "$(declare -f harden_wp_conf_perms); harden_wp_conf_perms \"\$1\" \"\$2\" \"\$3\"" _ "$C/c/wp-config.php" "$me_uid" "$me_grp") || rc=$?
check "wp-config: a FIFO is refused without blocking" test "$rc" = 3
rc=0; harden_wp_conf_perms "$C/d/wp-config.php" "$me_uid" "$me_grp" || rc=$?
check "wp-config: a hard-linked file is refused" test "$rc" = 3
check "wp-config: ... and keeps its mode" test "$(mode "$CO/hardlink")" = 644
rc=0; harden_wp_conf_perms "$C/a/wp-config.php" "$me_uid" setup-no-such-group-x || rc=$?
check "wp-config: an unknown group fails" test "$rc" = 2
wp_body=$(declare -f harden_wordpress)
check "wp-config: harden_wordpress uses harden_wp_conf_perms" has "$wp_body" "harden_wp_conf_perms"
check "wp-config: harden_wordpress has no path-based chmod 640" lacks "$wp_body" 'chmod 640 "$conf"'

# ---------------------------------------------------------------------------
# World-writable batch as the pool user (harden_wordpress_files)
# ---------------------------------------------------------------------------
files_body=$(declare -f harden_wordpress_files)
check "o-w: the batch runs as the pool user" has "$files_body" 'runuser -u "$www_user" -- xargs -0 -r chmod o-w --'
# A non-root pool user stands in for www-data; root runs the real runuser.
if (( ROOT_USER )) && id -u nobody >/dev/null 2>&1; then
  H=$TMP/hw; mkdir -p "$H/site"; chmod 755 "$TMP" "$H" "$H/site"
  printf 'x\n' > "$H/site/ww.txt"; chmod 666 "$H/site/ww.txt"; chown nobody "$H/site/ww.txt"
  printf 'x\n' > "$H/site/root-ww.txt"; chmod 666 "$H/site/root-ww.txt"
  (
    SETUP_WWW_ROOT=$H HARDEN_WWW_USER=nobody HARDEN_NGINX_DIR=$H/no-nginx
    harden_note() { :; }; harden_warn() { :; }
    harden_wordpress_files
  ) >/dev/null 2>&1 || true
  check "o-w: an entry the pool user owns loses o+w (as that user)" test "$(mode "$H/site/ww.txt")" = 664
  check "o-w: a root-owned world-writable file is left" test "$(mode "$H/site/root-ww.txt")" = 666
else
  t_skip "o-w: runuser as the pool user (needs root and a nobody account)"
fi

# 1.22.100: the wp-config helper edits the active define(), never a comment.
if command -v php >/dev/null 2>&1; then
  write_wp_config_helper; WH=$WP_HELPER
  wp_try() { # config text -> "get before|set rc|value PHP sees|commented line kept"
    local f=$TMP/wpc/wp-config.php rc=0 was
    mkdir -p "$TMP/wpc"; printf '<?php\n%s\n' "$1" > "$f"
    was=$(php "$WH" get "$f" DB_PASSWORD)
    WP_CFG_VALUE='New;p)w#1' php "$WH" set "$f" DB_PASSWORD "" >/dev/null 2>&1 || rc=$?
    printf '%s|%s|%s|%s' "$was" "$rc" "$(php -r 'error_reporting(0); include $argv[1]; echo DB_PASSWORD;' "$f")" "$(grep -c old "$f")"
  }
  A="define( 'DB_PASSWORD', 'cur;r)ent' );"
  C="define('DB_PASSWORD', 'old');"
  for case in "//|// $C" "#|# $C" "block|/* $C */" "doc block|/**
 * $C
 */"; do
    check "wp-config: ${case%%|*} comment before the active define" test "$(wp_try "${case#*|}"$'\n'"$A")" = 'cur;r)ent|0|New;p)w#1|1'
    check "wp-config: ${case%%|*} comment after it" test "$(wp_try "$A"$'\n'"${case#*|}")" = 'cur;r)ent|0|New;p)w#1|1'
  done
  check "wp-config: a // inside a string is no comment" test "$(wp_try "define('WP_HOME','http://a.example'); $A")" = 'cur;r)ent|0|New;p)w#1|0'
  check "wp-config: an apostrophe in a comment opens no string" test "$(wp_try "// don't touch"$'\n'"$A")" = 'cur;r)ent|0|New;p)w#1|0'
  check "wp-config: an apostrophe in a heredoc opens no string" test "$(wp_try "\$m = <<<EOT"$'\n'"Don't"$'\n'"EOT;"$'\n'"define('DB_PASSWORD','ab//c#d');")" = 'ab//c#d|0|New;p)w#1|0'
  printf '%s\n' '<?php' '$m = <<<EOT' "Don't" "$C" 'EOT;' > "$TMP/wpc/salts.php"
  for k in AUTH_KEY SECURE_AUTH_KEY LOGGED_IN_KEY NONCE_KEY AUTH_SALT SECURE_AUTH_SALT LOGGED_IN_SALT NONCE_SALT; do printf "define('%s', 'ab//c#%s-0123456789abcdef0123456789');\n" "$k" "$k" >> "$TMP/wpc/salts.php"; done
  was=$(md5sum < "$TMP/wpc/salts.php")
  check "wp-config: valid salts next to a heredoc are not rotated" test "$(php "$WH" salts "$TMP/wpc/salts.php")|$(md5sum < "$TMP/wpc/salts.php")" = "ok|$was"
  check "wp-config: ?> ends a // comment" test "$(wp_try "// x ?><?php $A")" = 'cur;r)ent|0|New;p)w#1|0'
else
  t_skip "wp-config helper (no php)"
fi
esc_db=my_site_db
check "the WordPress grant escapes _ (a wildcard in GRANT)" test "ON \`${esc_db//_/\\_}\`" = 'ON `my\_site\_db`'
check "... in the SQL it sends" bash -c 'sed -n "/^harden_wordpress_db()/,/^}/p" "$1/lib/security.sh" | grep -qF "{esc_db//_/"' _ "$ROOT"

printf '\nTOTAL pass=%d fail=%d skip=%d\n' "$PASS" "$FAIL" "$SKIP"
[[ $FAIL -eq 0 ]]
