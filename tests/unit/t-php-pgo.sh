#!/usr/bin/env bash
# Unit tests for PHP PGO (1.22.48): tools/php-build.sh `pgo` and the
# training harness tools/php-pgo.sh.
#   - the setting (PHP_BUILD_PGO / PHP_PGO in the host file), the retry
#     rules, the URL filter of the guest crawl;
#   - the temporary php-fpm and nginx configurations, the conf.d copy;
#   - pgo_train on a fake world (perl php-fpm and nginx that honour SIGQUIT,
#     a fake curl): the master's environment, the deleted early profile,
#     SIGQUIT, one master per pool, the caps, a failing site given up,
#     nothing left running and nothing written to the fake /etc/php,
#     /etc/nginx or /run/php;
#   - the pass end to end with stubbed builds (cmd_pgo_run, pgo_locked,
#     cmd_activate_pgo): what is swapped (php-fpm, .lto, opcache.so; never
#     the CLI), the build.info fields, every failure stage leaving the live
#     files as they were, the retry cap, the opt-out, the cheap skips, the
#     timeout;
#   - the cmd_build wiring (static), the pair check, the rebuild / CPU
#     chains, `retune` and `status`.
# No root, no network, no compiler: every binary is a fake.
# Usage: bash tests/unit/t-php-pgo.sh
# shellcheck disable=SC2016,SC2034,SC2317,SC2329
if [[ ${BASH_SOURCE[0]} != "$0" ]]; then
  bash "${BASH_SOURCE[0]}"
  return
fi
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/setup-test-php-pgo.XXXXXX")
cleanup() {
  pkill -f "$TMP/" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
unset SETUP_PHP_PGO PHP_PGO PHP_BUILD_PGO SETUP_PHP_BUILD_PGO PHP_BUILD_PGO_FORCE PHP_BUILD_KEEP_WORK \
  LLVM_PROFILE_FILE PHP_INI_SCAN_DIR SETUP_BUILD_LOCK_HELD

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-php-pgo.sh,title=PHP PGO test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
not() { ! "$@"; }
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
file_has() { [[ -f $1 ]] && grep -qF -- "$2" "$1"; }
file_lacks() { [[ ! -f $1 ]] || ! grep -qF -- "$2" "$1"; }
info_of() { awk -F= -v k="$2" '$1 == k { print substr($0, length(k) + 2); exit }' "$1" 2>/dev/null || true; } # file key

# ---------------------------------------------------------------------------
# Fakes shared by the test shell and the tool shells
# ---------------------------------------------------------------------------
cat > "$TMP/fakes.sh" <<'EOF'
# A fake PHP binary: TAG on line 2 (what the swap tests compare), -v prints
# VERSION, everything else succeeds.
mk_fake() { # path tag version
  mkdir -p "${1%/*}"
  printf '#!/bin/bash\n# %s\ncase " $* " in *" -v "*) echo "PHP %s (fpm-fcgi) (built: Jan  1 2026)" ;; esac\nexit 0\n' "$2" "$3" > "$1"
  chmod 755 "$1"
}
EOF
# shellcheck disable=SC1091
. "$TMP/fakes.sh"

# llvm-profdata: merge writes the output (FAKE_FAIL=merge fails); show
# --all-functions --counts lists FAKE_FUNCS functions with non-zero block counts and one without (LLVM 23 format).
mk_profdata() { # dir
  mkdir -p "$1"
  cat > "$1/llvm-profdata" <<'EOF'
#!/bin/bash
case $1 in
  merge)
    out=""
    while (( $# )); do [[ $1 == -o ]] && { out=$2; shift; }; shift; done
    [[ ${FAKE_FAIL:-} == merge ]] && { echo "error: malformed instrumentation profile data" >&2; exit 1; }
    echo profdata > "$out" ;;
  show)
    n=${FAKE_FUNCS:-1500}
    # LLVM 23's real output for an IR profile (1.22.48 live test): no
    # "Function count:" line, only the block counts with --counts.  A hot
    # function whose first block is 0 still counts; a cold one does not.
    case " $* " in *" --counts "*) ;; *) n=0 ;; esac
    awk -v n="$n" 'BEGIN { print "Counters:"; for (i = 0; i < n; i++) { print "  f" i ":"; print "    Hash: 0x1"; print "    Counters: 3"; print "    Block counts: [0, 7, 2]" }
      print "  cold:"; print "    Hash: 0x2"; print "    Counters: 2"; print "    Block counts: [0, 0]"; print "Instrumentation level: IR  entry_first = 0"; print "Total functions: " n + 1 }' ;;
esac
exit 0
EOF
  chmod 755 "$1/llvm-profdata"
}

# A sandbox: ROOT, cache, /etc/php, /etc/nginx, /run, nginx binary, LLVM.
# VERS get a live plain build (8.4 with opcache.so); the first is active.
mk_sandbox() { # dir ver...
  local d=$1 v
  shift
  mkdir -p "$d/root/logs" "$d/cache" "$d/etc/php" "$d/etc/nginx" "$d/run" "$d/bin" "$d/units"
  printf 'MemTotal: 8000000 kB\nMemAvailable: %s kB\n' "${MEM_KB:-4000000}" > "$d/meminfo"
  printf '#!/bin/sh\nexit 0\n' > "$d/bin/nginx"; chmod 755 "$d/bin/nginx"
  mk_profdata "$d/llvm/bin"
  : > "$d/calls"
  for v in "$@"; do mk_live "$d" "$v"; done
  printf '%s\n' "$1" > "$d/etc/php/setup-active"
}
mk_live() { # dir ver
  local r=$1/root/$2
  mk_fake "$r/sbin/php-fpm" PLAIN-FPM "$2.3"
  mk_fake "$r/sbin/php-fpm.lto" PLAIN-LTO "$2.3"
  mk_fake "$r/bin/php" PLAIN-CLI "$2.3"
  if [[ $2 == 8.[0-4] ]]; then mkdir -p "$r/lib"; printf 'PLAIN-OPCACHE\n' > "$r/lib/opcache.so"; fi
  printf 'recipe=6\nversion=%s.3\nseries=%s\nllvm=23\nexts=ctype,opcache\nmalloc=mimalloc\ncpu=x\nbolt=%s\npgo=%s\n' \
    "$2" "$2" "${BOLT:-0}" "${PGO_STATE:-0}" > "$r/build.info"
  if [[ -n ${PGO_TRIES:-} ]]; then printf 'pgo_tries=%s\n' "$PGO_TRIES" >> "$r/build.info"; fi
  return 0
}

# Stubs every tool shell gets (the harness runs for real with these).
cat > "$TMP/stubs-base.sh" <<'EOF'
# shellcheck shell=bash
. "$FAKES"
logger() { :; }
need_root() { :; }
EOF
# Stubs of the orchestration (the builds, the toolchain, the training, the
# lock's timeout and the service).  CALLS records what ran.
cat > "$TMP/stubs.sh" <<'EOF'
# shellcheck shell=bash
. "${FAKES%/*}/stubs-base.sh"
build_space_check() { if [[ ${FAKE_FAIL:-} == disk ]]; then echo "ERROR: only 10 MB free on the build cache filesystem" >&2; exit 1; fi; }
build_deprioritize() { :; }
build_log_keep() { :; }
llvm_install() { echo "llvm_install $*" >> "$CALLS"; [[ ${FAKE_FAIL:-} != llvm ]]; }
llvm_use_recorded() { [[ ${FAKE_FAIL:-} != uselvm ]] || die "LLVM 23 is not installed and could not be installed"; LLVM_BIN=$FAKE_LLVM_BIN; }
pgo_runtime_probe() { echo "probe" >> "$CALLS"; [[ ${FAKE_FAIL:-} != runtime ]]; }
pgo_targets() {
  echo "targets $1" >> "$CALLS"
  if [[ -n ${FAKE_TARGETS+x} ]]; then printf '%s' "$FAKE_TARGETS"; else printf 'xenforo\t/srv/a\tsite-a.example\t-\twww\t\n'; fi
}
pgo_closed() { printf '%s' "${FAKE_CLOSED:-}"; }
pgo_train() { # ver instr targets out
  echo "train $1 $2" >> "$CALLS"
  mkdir -p "$4/prof/1"
  case ${FAKE_TRAIN:-0} in
    1) printf 'the temporary nginx did not start\n' > "$4/why"; return 1 ;;
    2) printf 'only 3 PHP pages answered 2xx (need 200)\n' > "$4/why"; return 2 ;;
    4) printf 'no site answered a PHP page with 2xx (40 requests: redirects or errors only; see the log)\n' > "$4/why"; return 4 ;;
    hang) exec sleep 31.7 ;;
  esac
  printf 'raw\n' > "$4/prof/1/fpm-1.profraw"
  # Before 8.5 the instrumented opcache.so writes its own %m file.
  if [[ -f $2/lib/opcache.so && ${FAKE_TRAIN:-0} != oneprof ]]; then printf 'raw\n' > "$4/prof/1/fpm-2.profraw"; fi
  printf 'apps=xenforo:site-a.example\nrequests=900/950\nseconds=200\npools=1\nprofiles=1\n' > "$4/summary"
  return 0
}
timeout() {
  if [[ $1 != --kill-after=* ]]; then command timeout "$@"; return; fi
  echo "timeout $1 $2" >> "$CALLS"
  if [[ ${FAKE_FAIL:-} == timeout ]]; then return 124; fi
  shift 2
  if [[ ${FAKE_TRAIN:-} == hang ]]; then
    # GNU timeout passes a TERM on to everything it started.
    local c
    "$@" & c=$!
    trap 'pkill -TERM -P "$c" 2>/dev/null; kill -TERM "$c" 2>/dev/null; wait "$c"; exit 143' TERM
    wait "$c"
    return
  fi
  "$@"
}
unit_is_ours() { [[ ${FAKE_UNIT:-0} == 1 ]]; }
systemctl() { echo "systemctl $*" >> "$CALLS"; return 0; }
restart_checked() {
  echo "restart $1" >> "$CALLS"
  if [[ ${FAKE_FAIL:-} == restart && ! -e $CALLS.restarted ]]; then : > "$CALLS.restarted"; return 1; fi
  return 0
}
readelf() { if grep -q INSTRUMENTED "$2" 2>/dev/null; then echo "  [21] __llvm_prf_cnts PROGBITS"; fi; return 0; }
fake_pgo_build() { # ver
  local ver=$1 d=$PHP_BUILD_ROOT/$1 st
  echo "pgo-build $PHP_BUILD_PGO_MODE ${PHP_BUILD_PGO_PROFILE:-}" >> "$CALLS"
  case $PHP_BUILD_PGO_MODE in
    gen)
      if [[ ${FAKE_FAIL:-} == instr-build ]]; then echo "ERROR: make failed (log: x)"; return 1; fi
      mkdir -p "$(pgo_dir "$ver")/instr/sbin"
      if [[ -f $d/lib/opcache.so ]]; then mkdir -p "$(pgo_dir "$ver")/instr/lib"; printf 'INSTR-OPCACHE\n' > "$(pgo_dir "$ver")/instr/lib/opcache.so"; fi ;;
    use)
      if [[ ${FAKE_FAIL:-} == use-build ]]; then echo "ERROR: PHP $ver: the PGO php-fpm failed the pair check with the live CLI; nothing was staged"; return 1; fi
      st=$d/staging-pgo; rm -rf "$st"; mkdir -p "$st/sbin" "$st/lib"
      mk_fake "$st/sbin/php-fpm" "PGO-FPM${FAKE_PGO_MARK:-}" "${FAKE_PGO_VERSION:-$ver.3}"
      mk_fake "$st/sbin/php-fpm.lto" PGO-LTO "${FAKE_PGO_VERSION:-$ver.3}"
      if [[ -f $d/lib/opcache.so ]]; then printf 'PGO-OPCACHE\n' > "$st/lib/opcache.so"; fi
      cp -p "$d/build.info" "$st/build.info"
      info_drop "$st/build.info" pgo_why pgo_tries
      info_put "$st/build.info" pgo 1
      info_put "$st/build.info" pgo_built 2026-12-02T00:00:00Z
      info_put "$st/build.info" pgo_cflags -fprofile-use
      info_put "$st/build.info" pgo_cli plain ;;
  esac
  return 0
}
bash() {
  case ${2:-} in
    pgo-run) ( set -eu; cmd_pgo_run "$3" ) ;;
    pgo-build) fake_pgo_build "$3" ;;
    activate-pgo) ( set -eu; cmd_activate_pgo "$3" ) ;;
    pgo) echo "pgo $3" >> "$CALLS"; return "${FAKE_PGO_RC:-0}" ;;
    bolt) echo "bolt $3" >> "$CALLS"; return 0 ;;
    rebuild-locked) rebuild_locked "$3" ;;
    *) command bash "$@" ;;
  esac
}
EOF

# T SANDBOX CODE [PRE]: bash with the tool sourced (no main) and every path
# in SANDBOX ($SB in CODE), PRE evaluated before the tool is sourced, the
# stubs after it (T_STUBS: stubs-base.sh keeps pgo_train real).
T() {
  local d=$1
  SB=$d FAKES=$TMP/fakes.sh CALLS=$d/calls FAKE_LLVM_BIN=$d/llvm/bin \
  PHP_BUILD_SOURCE_ONLY=1 PHP_BUILD_ROOT=$d/root PHP_BUILD_CACHE=$d/cache PHP_BUILD_ETC=$d/etc/php \
  PHP_BUILD_LOG_DIR=$d/root/logs PHP_BUILD_ACTIVE_FILE=$d/etc/php/setup-active PHP_BUILD_UNIT_DIR=$d/units \
  PHP_BUILD_LIB=$d/root/php-build-lib.sh PHP_BUILD_NGINX=$d/etc/nginx PHP_BUILD_NGINX_BIN=$d/bin/nginx \
  PHP_BUILD_PGO_RUN_BASE=$d/run SETUP_BUILD_TUNING_FILE=$d/setup-tuning SETUP_BUILD_LOCK=$d/build.lock \
  SETUP_RUN_LOCK=$d/setup.lock SETUP_MEMINFO=$d/meminfo SETUP_BUILD_LLVM_OPT=$d/llvm-opt \
  command bash -c 'eval "$4"; source "$1"; set +eEu; trap - ERR; source "$2"; eval "$3"' _ \
    "$ROOT/tools/php-build.sh" "${T_STUBS:-$TMP/stubs.sh}" "$2" "${3:-}" 2>&1
}
# The tool sourced with no sandbox (pure helpers).
P() { T "$TMP/pure" "$1" "${2:-}"; }
mkdir -p "$TMP/pure"

# ---------------------------------------------------------------------------
# 1. The setting
# ---------------------------------------------------------------------------
en() { # tuning-file-text [PHP_BUILD_PGO] -> on/off
  local d=$TMP/en-$RANDOM
  mkdir -p "$d"
  if [[ -n $1 ]]; then printf '%s\n' "$1" > "$d/setup-tuning"; fi
  if (( $# > 1 )); then
    T "$d" 'pgo_enabled && echo on || echo off' "export PHP_BUILD_PGO='$2'"
  else
    T "$d" 'pgo_enabled && echo on || echo off'
  fi
}
for v in 0 off No FALSE; do
  check "pgo_enabled: PHP_BUILD_PGO=$v is off" test "$(en '' "$v")" = off
done
check "pgo_enabled: PHP_BUILD_PGO=1 is on" test "$(en '' 1)" = on
check "pgo_enabled: the environment wins over the host file" test "$(en 'PHP_PGO=0' 1)" = on
check "pgo_enabled: no host file is on (the measured default)" test "$(en '')" = on
check "pgo_enabled: PHP_PGO=0 in the host file is off" test "$(en 'PHP_PGO=0')" = off
check "pgo_enabled: export PHP_PGO=\"off\" is off" test "$(en 'export PHP_PGO="off"')" = off
check "pgo_enabled: PHP_PGO='0' # comment is off" test "$(en "PHP_PGO='0' # opted out")" = off
check "pgo_enabled: persist_tuning_var's %q form (PHP_PGO=0) is off" test "$(en $'X=1\nPHP_PGO=0\nY=2')" = off
check "pgo_enabled: garbage is on" test "$(en 'PHP_PGO=maybe')" = on
check "pgo_enabled: \$(...) is never run and means on" test "$(en 'PHP_PGO=$(touch /tmp/x)0')" = on
check "pgo_enabled: a CR (a file saved on Windows) means on" test "$(en $'PHP_PGO=0\r')" = on
check "pgo_enabled: the last line wins" test "$(en $'PHP_PGO=0\nPHP_PGO=1')" = on
check "pgo_enabled: the last line wins (off last)" test "$(en $'PHP_PGO=1\nPHP_PGO=off')" = off
d=$TMP/tv; mkdir -p "$d"; printf 'ANUBIS="on"\n' > "$d/setup-tuning"
check "build_tuning_value reads another key with the same parser" test "$(T "$d" 'build_tuning_value ANUBIS')" = on
check "build_tuning_word: an unquoted export assignment" test "$(P 'build_tuning_word ANUBIS "export ANUBIS=yes # c"')" = yes
check "build_tuning_word: another key is no line for KEY" \
  test "$(P 'build_tuning_word ANUBIS "PHP_PGO=1" && echo assigned || echo none')" = none

# ---------------------------------------------------------------------------
# 2. The retry rules
# ---------------------------------------------------------------------------
due() { # state tries [PHP_BUILD_PGO]
  P "pgo_retry_due '$1' '$2' && echo due || echo no" "${3:+export PHP_BUILD_PGO=$3}"
}
check "pgo_retry_due: pgo=0 is due" test "$(due 0 0)" = due
check "pgo_retry_due: pgo=1 is not" test "$(due 1 0)" = no
check "pgo_retry_due: pgo=off is not while PGO is off" test "$(due off 0 0)" = no
check "pgo_retry_due: pgo=off is due once PGO is on" test "$(due off 0 1)" = due
for s in noapp nonginx memory disk; do
  check "pgo_retry_due: skipped:$s is always due (a cheap pre-build check)" test "$(due "skipped:$s" 9)" = due
done
check "pgo_retry_due: skipped:noanswer (no site answered 2xx) is always due, no try" test "$(due skipped:noanswer 9)" = due
check "pgo_retry_due: skipped:interrupted is always due" test "$(due skipped:interrupted 9)" = due
for s in skipped:thin failed:train failed:use-build failed:timeout; do
  check "pgo_retry_due: $s is due at tries 0" test "$(due "$s" 0)" = due
  check "pgo_retry_due: $s is due at tries 1" test "$(due "$s" 1)" = due
  check "pgo_retry_due: $s is not due at tries 2" test "$(due "$s" 2)" = no
done
check "pgo_retry_due: PHP_BUILD_PGO_MAX_TRIES raises the cap" \
  test "$(P 'pgo_retry_due failed:train 2 && echo due || echo no' 'export PHP_BUILD_PGO_MAX_TRIES=3')" = due

# ---------------------------------------------------------------------------
# 3. The URL filter
# ---------------------------------------------------------------------------
cat > "$TMP/page.html" <<'EOF'
<html><body>
<a href="/threads/hello.12/">t</a>
<a href="https://site-a.example/forums/general.3/#post-9">f</a>
<a href="HTTPS://Site-A.Example:443/members/alice.5/">m</a>
<a href="//site-a.example/whats-new/">n</a>
<a href="https://site-b.example/elsewhere/">x</a>
<a href="//cdn.site-b.example/a.png">x</a>
<a href="mailto:a@site-a.example">x</a> <a href="javascript:void(0)">x</a> <a href="tel:123">x</a>
<a href="relative/page">x</a>
<a href='/tags/single-quoted/'>q</a>
<a href="/page?a=1&amp;b=2">amp</a> <a href="/wp?a=1&#038;b=2">wp</a>
</body></html>
EOF
out=$(P 'pgo_links site-a.example < "$SB/../page.html"')
check "pgo_links: a root-relative link is kept" has "$out" $'/threads/hello.12/\n'
check "pgo_links: a same-host absolute link becomes its path, the #fragment dropped" has "$out" $'/forums/general.3/\n'
check "pgo_links: the host compares without case and port" has "$out" "/members/alice.5/"
check "pgo_links: //same-host/path is the path" has "$out" "/whats-new/"
check "pgo_links: other hosts are dropped" lacks "$out" "elsewhere"
check "pgo_links: //other-host is dropped" lacks "$out" "a.png"
check "pgo_links: mailto:, javascript:, tel: and relative links are dropped" \
  bash -c '[[ $1 != *mailto* && $1 != *javascript* && $1 != *tel:* && $1 != *relative* ]]' _ "$out"
check "pgo_links: single-quoted href" has "$out" "/tags/single-quoted/"
check "pgo_links: &amp; and &#038; decode to &" bash -c '[[ $1 == *"/page?a=1&b=2"* && $1 == *"/wp?a=1&b=2"* ]]' _ "$out"
check "pgo_links: no fragment survives" lacks "$out" "#"
ok_url() { [[ $(P "pgo_url_ok '$1' && echo ok || echo no") == ok ]]; }
for u in / /threads/hello.12/ /forums/general.3/ /members/alice.5/ '/index.php?threads/x.1/' /2026/12/a-post/ /album/abc /threads/install-guide.4/ /css.php?css=public:x; do
  check "pgo_url_ok: $u is crawled" ok_url "$u"
done
for u in /style.css /app.js /a.mjs /x.map /img.png /p.jpg /p.jpeg /a.gif /a.webp /a.avif /a.svg /favicon.ico /f.woff2 /f.ttf /f.eot /v.mp4 /v.webm /a.mp3 /f.zip /f.gz /d.pdf '/a.css?v=3'; do
  check "pgo_url_ok: a static asset ($u) is not requested" not ok_url "$u"
done
for u in /login/ /login /logout/?t=1 /register/ /lost-password/ /account/ /account/preferences /admin.php /admin.php?tools \
  /wp-admin/ /wp-login.php /xmlrpc.php /wp-json/wp/v2/posts /wp-cron.php /wp-comments-post.php /wp-content/plugins/x/run.php \
  /install/ /install/index.php /setup /upgrade /dashboard /settings /upload /signup /conversations/ /search/ \
  /search/?q=x /attachments/upload /misc/contact /misc/style /misc/language /misc/cookies /api/me /auth /proxy.php?image=x \
  /job.php /json; do
  check "pgo_url_ok: $u is never requested" not ok_url "$u"
done
# XenForo without full friendly URLs (its default): the route follows '?'.
for u in '/index.php?login/' '/index.php?logout/&t=1' '/index.php?register/' '/index.php?lost-password/' \
  '/index.php?account/' '/index.php?account/preferences' '/index.php?conversations/' '/index.php?misc/contact' \
  '/index.php?misc/style&style_id=2' '/index.php?search/member&user_id=1' '/index.php?search' '/index.php?login&x=1'; do
  check "pgo_url_ok: $u (index.php?route form) is never requested" not ok_url "$u"
done
check "pgo_url_ok: a query key named like a route (?api=1) is still crawled" ok_url '/x.php?api=1'
for u in '/threads/x.1/?_xfToken=abc' '/?_wpnonce=1' '/x?nonce=1' '/x?token=1' '/x?a=1&redirect_to=/' '/x?action=delete' \
  '/2026/a/?replytocom=5' '/x?share=twitter' '/?preview=true' '/?s=term'; do
  check "pgo_url_ok: a token or action query ($u) is never requested" not ok_url "$u"
done
for u in /posts/5/edit /posts/5/delete /posts/5/react?reaction_id=1 /posts/5/like /posts/5/report /posts/5/approve \
  /threads/x.1/watch /posts/5/bookmark /members/x.2/follow /members/x.2/ignore; do
  check "pgo_url_ok: an action path ($u) is never requested" not ok_url "$u"
done
check "pgo_url_ok: a path longer than 512 characters is dropped" not ok_url "/$(printf 'a%.0s' $(seq 1 520))"
check "pgo_url_ok: a path with a quote is dropped" not ok_url '/a"b'
check "pgo_url_ok: a path with a space is dropped" not ok_url '/a b'
out=$(P 'printf "%s\n" /b /a /b /login/ /a /c / | pgo_url_list')
check "pgo_url_list: / first, each path once, in order, the denied ones dropped" test "$out" = $'/\n/b\n/a\n/c'
out=$(P 'seq 1 50 | sed "s#^#/p#" | pgo_url_list | wc -l' 'export PHP_BUILD_PGO_MAX_URLS=10')
check "pgo_url_list: at most PHP_BUILD_PGO_MAX_URLS paths (/ included)" test "$(tr -d ' ' <<<"$out")" = 10

# ---------------------------------------------------------------------------
# 4-6. The temporary configurations
# ---------------------------------------------------------------------------
W=$TMP/world
mkdir -p "$W/etc/php/8.4/fpm/pool.d" "$W/etc/php/8.4/fpm/conf.d" "$W/etc/nginx/conf.d" "$W/run-php" "$W/www/a" "$W/www/b"
cat > "$W/etc/php/8.4/fpm/pool.d/www.conf" <<'EOF'
; Managed by setup.sh
[www]
user  = www-data
group = www-data
listen = /run/php/php-fpm.sock
listen.owner = www-data
listen.mode = 0660
pm = static
pm.max_children = 64
pm.max_requests = 65536
slowlog = /var/www/logs/php/php-fpm-slow.log
access.log = /var/www/logs/php/access.log
ping.path = /setup-fpm-ping
rlimit_files = 524288
prefix = /srv
php_admin_value[open_basedir] = /var/www/a:/tmp
php_admin_value[error_log] = /var/www/logs/php/www-error.log
php_value[memory_limit] = 256M
php_admin_flag[log_errors] = on
env[TMPDIR] = /tmp
chdir = /
clear_env = no
security.limit_extensions = .php
include = /etc/php/8.4/fpm/pool.d/extra.inc
EOF
cat > "$W/etc/php/8.4/fpm/pool.d/site-b.conf" <<'EOF'
[siteb]
user = siteb
group = siteb
listen = /run/php/site-b.sock
pm = ondemand
php_admin_value[session.save_path] = /var/lib/php/sessions-siteb
EOF
printf '[PHP]\nmemory_limit = 128M\n' > "$W/etc/php/8.4/fpm/php.ini"
printf '; Managed by setup.sh\nzend_extension=/usr/local/lib/setup-php/8.4/lib/opcache.so\n' > "$W/etc/php/8.4/fpm/conf.d/00-setup-opcache.ini"
printf 'opcache.jit = tracing\nopcache.huge_code_pages = 1\n[PATH=/var/www/wp]\nopcache.jit = off\n' > "$W/etc/php/8.4/fpm/conf.d/zz-setup-optimize.ini"
printf 'user www-data;\nworker_processes auto;\n' > "$W/etc/nginx/nginx.conf"
printf 'listen=/run/php/php-fpm.sock\n' > "$W/run-php/state"
printf '<?php echo 1;\n' > "$W/www/a/index.php"; printf '<?php echo 2;\n' > "$W/www/b/index.php"

out=$(P 'pgo_fpm_conf_text /run/setup-php-pgo-8.4.X 1 "$SB/../world/etc/php/8.4/fpm/pool.d/www.conf" www www-data www-data')
check "fpm conf: pm static with one worker, max_requests 0" \
  bash -c '[[ $1 == *$'"'"'\npm = static\npm.max_children = 1\npm.max_requests = 0\n'"'"'* ]]' _ "$out"
check "fpm conf: process_control_timeout = 60s, daemonize = no" bash -c '[[ $1 == *"process_control_timeout = 60s"* && $1 == *"daemonize = no"* ]]' _ "$out"
check "fpm conf: pid, error log and listen socket inside the run directory" \
  bash -c '[[ $1 == *"pid = /run/setup-php-pgo-8.4.X/fpm-1.pid"* && $1 == *"listen = /run/setup-php-pgo-8.4.X/sock/fpm-1.sock"* && $1 == *"error_log = /run/setup-php-pgo-8.4.X/fpm-1.log"* ]]' _ "$out"
check "fpm conf: the live pool's user, group and section name" bash -c '[[ $1 == *$'"'"'[www]\nuser = www-data\ngroup = www-data'"'"'* ]]' _ "$out"
check "fpm conf: php_admin_value[open_basedir], php_value, php_admin_flag, env, chdir, clear_env, security.limit_extensions copied" \
  bash -c 'for l in "php_admin_value[open_basedir] = /var/www/a:/tmp" "php_value[memory_limit] = 256M" "php_admin_flag[log_errors] = on" "env[TMPDIR] = /tmp" "chdir = /" "clear_env = no" "security.limit_extensions = .php"; do [[ $1 == *"$l"* ]] || exit 1; done' _ "$out"
check "fpm conf: never the live listen, pm, slowlog, access.log, ping, rlimit, prefix, error_log or include" \
  bash -c 'for l in /run/php/php-fpm.sock "pm.max_children = 64" "65536" slowlog access.log ping.path rlimit_files "prefix =" www-error.log "include"; do [[ $1 != *"$l"* ]] || exit 1; done' _ "$out"
out=$(P 'pgo_fpm_conf_text /r 2 "$SB/../world/etc/php/8.4/fpm/pool.d/site-b.conf" siteb www-data www-data')
check "fpm conf: another pool runs as its own user with its own session path" \
  bash -c '[[ $1 == *$'"'"'[siteb]\nuser = siteb\ngroup = siteb'"'"'* && $1 == *"php_admin_value[session.save_path] = /var/lib/php/sessions-siteb"* && $1 != *ondemand* ]]' _ "$out"
out=$(P 'pgo_fpm_conf_text /r 1 "" www www-data www-data')
check "fpm conf: no pool file means [www] as www-data" bash -c '[[ $1 == *"user = www-data"* && $1 != *"copied from"* ]]' _ "$out"

out=$(P 'pgo_nginx_conf_text /run/setup-php-pgo-8.4.X 47123 www-data www-data "$(printf "1\txenforo\t/var/www/a\tsite-a.example\twww.site-a.example\n2\twordpress\t/var/www/b\tsite-b.example\t\n")"')
check "nginx conf: 127.0.0.1 only, each site on its own port (PORT + index)" \
  bash -c '[[ $(grep -c "listen " <<<"$1") == 2 && $(grep -c "listen 127.0.0.1:47123;" <<<"$1") == 1 && $(grep -c "listen 127.0.0.1:47124;" <<<"$1") == 1 ]] && ! grep -qE "listen[[:space:]]+(80|443)|ssl|http2" <<<"$1"' _ "$out"
check "nginx conf: the first site is on PORT, the second on PORT+1" \
  bash -c '[[ $(grep -oE "listen 127\.0\.0\.1:[0-9]+;|server_name [a-z.-]+" <<<"$1" | tr "\n" " ") == "listen 127.0.0.1:47123; server_name site-a.example listen 127.0.0.1:47124; server_name site-b.example " ]]' _ "$out"
check "nginx conf: no keepalive towards PHP (no fastcgi_keep_conn, no upstream)" \
  bash -c '[[ $1 != *fastcgi_keep_conn* && $1 != *upstream* ]]' _ "$out"
check "nginx conf: HTTPS on, port 443 and the https scheme for the application" \
  bash -c '[[ $1 == *"fastcgi_param HTTPS on;"* && $1 == *"fastcgi_param SERVER_PORT 443;"* && $1 == *"fastcgi_param REQUEST_SCHEME https;"* ]]' _ "$out"
check "nginx conf: pid, lock, logs and temp paths inside the run directory" \
  bash -c 'for l in "pid /run/setup-php-pgo-8.4.X/nginx.pid;" "error_log /run/setup-php-pgo-8.4.X/nginx/error.log" "access_log /run/setup-php-pgo-8.4.X/nginx/access.log;" "client_body_temp_path /run/setup-php-pgo-8.4.X/nginx/temp/" "fastcgi_temp_path /run/setup-php-pgo-8.4.X/nginx/temp/" "proxy_temp_path /run/setup-php-pgo-8.4.X/nginx/temp/"; do [[ $1 == *"$l"* ]] || exit 1; done' _ "$out"
check "nginx conf: no uwsgi/scgi temp path (setup.sh's nginx is built without them)" \
  bash -c '[[ $1 != *uwsgi* && $1 != *scgi_temp* ]]' _ "$out"
check "nginx conf: one server per site with its names, root and pool socket" \
  bash -c '[[ $1 == *"server_name site-a.example www.site-a.example;"* && $1 == *"root \"/var/www/a\";"* && $1 == *"fastcgi_pass unix:/run/setup-php-pgo-8.4.X/sock/fpm-1.sock;"* && $1 == *"server_name site-b.example;"* && $1 == *"sock/fpm-2.sock"* ]]' _ "$out"
check "nginx conf: dotfiles and XenForo's internal directories are denied" \
  bash -c '[[ $1 == *"location ~ /\.(?!well-known) { deny all; }"* && $1 == *"internal_data|library|src|install"* ]]' _ "$out"
check "nginx conf: the worker user of the live nginx.conf" has "$out" "user www-data www-data;"

before=$(cd "$W" && find etc -type f -exec sha256sum {} + | sort; find etc -type f -printf '%p %T@\n' | sort)
out=$(P 'pgo_confd_copy "$SB/../world/etc/php/8.4/fpm/conf.d" "$SB/c84" /cache/pgo-8.4/instr/lib/opcache.so; pgo_confd_copy "$SB/../world/etc/php/8.4/fpm/conf.d" "$SB/c85"
  cat "$SB/c84/00-setup-opcache.ini"; echo ==; cmp "$SB/c84/zz-setup-optimize.ini" "$SB/../world/etc/php/8.4/fpm/conf.d/zz-setup-optimize.ini" && echo same-zz
  cmp "$SB/c85/00-setup-opcache.ini" "$SB/../world/etc/php/8.4/fpm/conf.d/00-setup-opcache.ini" && echo same-85')
check "conf.d copy (8.4): zend_extension loads the instrumented opcache.so" \
  bash -c '[[ $1 == *"zend_extension=/cache/pgo-8.4/instr/lib/opcache.so"* && $1 != *"setup-php/8.4/lib/opcache.so"* ]]' _ "$out"
check "conf.d copy: every other file is byte-identical (JIT, [PATH=] sections, huge_code_pages)" has "$out" same-zz
check "conf.d copy (8.5, nothing to rewrite): byte-identical" has "$out" same-85
after=$(cd "$W" && find etc -type f -exec sha256sum {} + | sort; find etc -type f -printf '%p %T@\n' | sort)
check "conf.d copy: the live conf.d and php.ini are untouched (content and mtime)" test "$before" = "$after"

# ---------------------------------------------------------------------------
# 7. pgo_train on a fake world
# ---------------------------------------------------------------------------
# php-fpm and nginx in perl: a bash script cannot trap SIGQUIT in a
# background job (it is ignored there, and bash cannot un-ignore it).
mkdir -p "$W/instr/sbin" "$W/instr/lib" "$W/bin"
cat > "$W/instr/sbin/php-fpm" <<'EOF'
#!/usr/bin/perl
use strict; use warnings;
my ($conf, $ini) = ('', '');
for (my $i = 0; $i < $#ARGV; $i++) { $conf = $ARGV[$i + 1] if $ARGV[$i] eq '-y'; $ini = $ARGV[$i + 1] if $ARGV[$i] eq '-c'; }
my $log = $ENV{FAKE_LOG};
sub note { open(my $l, '>>', $log) or return; print $l "@_\n"; close $l; }
note("fpm|conf=$conf|ini=$ini|scan=" . ($ENV{PHP_INI_SCAN_DIR} // 'unset') . "|prof=" . ($ENV{LLVM_PROFILE_FILE} // 'unset')
  . "|notify=" . ($ENV{NOTIFY_SOCKET} // 'unset') . "|args=@ARGV");
my ($pid, $listen) = ('', '');
open(my $c, '<', $conf) or exit 78;
while (<$c>) { $pid = $1 if /^pid = (\S+)/; $listen = $1 if /^listen = (\S+)/; }
close $c;
my $prof = $ENV{LLVM_PROFILE_FILE} // '';
$prof =~ s/%m/1/;
if ($prof ne '') { open(my $p, '>', $prof); print $p "master\n"; close $p; }
$SIG{QUIT} = sub {
  if ($prof ne '' && !$ENV{FAKE_FPM_NOPROF}) { open(my $p, '>>', $prof); print $p "worker\n"; close $p; }
  note("fpm-quit|$conf"); unlink $listen; exit 0;
};
$SIG{TERM} = sub { note("fpm-term|$conf"); exit 0; };
open(my $s, '>', $listen); close $s;
open(my $pf, '>', $pid); print $pf "$$\n"; close $pf;
sleep 1 while 1;
EOF
cat > "$W/bin/nginx" <<'EOF'
#!/usr/bin/perl
use strict; use warnings;
my $conf = '';
for (my $i = 0; $i < $#ARGV; $i++) { $conf = $ARGV[$i + 1] if $ARGV[$i] eq '-c'; }
my $pid = '';
open(my $c, '<', $conf) or exit 1;
while (<$c>) { $pid = $1 if /^pid (\S+);/; }
close $c;
open(my $l, '>>', $ENV{FAKE_LOG}); print $l "nginx|conf=$conf|args=@ARGV\n"; close $l;
exit 0 if fork();
open(my $pf, '>', $pid); print $pf "$$\n"; close $pf;
$SIG{QUIT} = sub { open(my $l2, '>>', $ENV{FAKE_LOG}); print $l2 "nginx-quit\n"; close $l2; unlink $pid; exit 0; };
sleep 1 while 1;
EOF
cat > "$W/bin/curl" <<'EOF'
#!/bin/bash
# A fake curl: -K FILE (the crawl: one code per url) or one URL (discovery:
# a fixture page).  Every request goes to FAKE_CURL_LOG as "host path", its
# port to FAKE_CURL_LOG.ports as "host port".  FAKE_CURL_REDIR=FROM=TO
# answers Host FROM with 301 to https://TO/; FAKE_CURL_SETUP=1 answers every
# request 302 to /wp-admin/setup-config.php (WordPress before its installer).
host="" cfg="" out="" url=""
while (( $# )); do
  case $1 in
    -H) [[ $2 == Host:* ]] && host=${2#Host: }; shift ;;
    -K) cfg=$2; shift ;;
    -o) out=$2; shift ;;
    -w|-A|--max-time|--connect-timeout) shift ;;
    http*) url=$1 ;;
  esac
  shift
done
code=200 loc=""
[[ $host == "${FAKE_CURL_BAD:-none}" ]] && code=500
if [[ -n ${FAKE_CURL_REDIR:-} && $host == "${FAKE_CURL_REDIR%%=*}" ]]; then code=301; loc="https://${FAKE_CURL_REDIR#*=}/"; fi
if [[ ${FAKE_CURL_SETUP:-0} == 1 ]]; then code=302; loc="https://$host/wp-admin/setup-config.php"; fi
port() { sed -nE 's#^http://[^/:]+:([0-9]+).*#\1#p' <<<"$1"; }
if [[ -n $cfg ]]; then
  while IFS= read -r line; do
    [[ $line == url\ =* ]] || continue
    u=${line#url = \"}; u=${u%\"}
    printf '%s %s\n' "$host" "$(sed -E 's#^http://[^/]+##' <<<"$u")" >> "$FAKE_CURL_LOG"
    printf '%s %s\n' "$host" "$(port "$u")" >> "$FAKE_CURL_LOG.ports"
    sleep "${FAKE_CURL_SLEEP:-0}"
    printf '%s\n' "$code"
  done < "$cfg"
  exit 0
fi
printf '%s %s\n' "$host" "$(sed -E 's#^http://[^/]+##' <<<"$url")" >> "$FAKE_CURL_LOG"
printf '%s %s\n' "$host" "$(port "$url")" >> "$FAKE_CURL_LOG.ports"
[[ -n $out ]] && printf '<a href="/threads/a.%s/">a</a><a href="https://%s/forums/f.1/">f</a><a href="/login/">l</a><a href="/x.css">c</a>\n' "$RANDOM" "$host" > "$out"
printf '%s %s' "$code" "$loc"
exit 0
EOF
chmod 755 "$W/instr/sbin/php-fpm" "$W/bin/nginx" "$W/bin/curl"
: > "$W/instr/lib/opcache.so"

TARGETS=$(printf 'xenforo\t%s\tsite-a.example\t%s\twww\twww.site-a.example\nwordpress\t%s\tsite-b.example\t%s\tsiteb\t\n' \
  "$W/www/a" "$W/etc/php/8.4/fpm/pool.d/www.conf" "$W/www/b" "$W/etc/php/8.4/fpm/pool.d/site-b.conf")
snapshot() { (cd "$W" && find etc run-php -type f -exec sha256sum {} + | sort; find etc run-php -printf '%p %T@ %m\n' | sort); }
train() { # name [PRE...] -> output; CALLS log in $W/<name>.calls
  local n=$1 pre=${2:-}
  rm -rf "$W/run-$n" "$W/out-$n"; mkdir -p "$W/run-$n"
  : > "$W/$n.fake"; : > "$W/$n.curl"; : > "$W/$n.curl.ports"
  T_STUBS=$TMP/stubs-base.sh T "$W/sb-$n" 'pgo_sock_ready() { [[ -e $1 ]]; }; pgo_has_worker() { return 0; }
    chown() { echo "chown $*" >> "$CALLS"; }
    mkdir -p "$SB"; : > "$CALLS"
    rc=0; pgo_train 8.4 "$W/instr" "$TARGETS" "$W/out-$N" || rc=$?
    echo "rc=$rc"; echo "why=$(pgo_train_why "$W/out-$N")"; cat "$W/out-$N/summary" 2>/dev/null' \
    "export W='$W' N='$n' TARGETS='$TARGETS' PATH='$W/bin:'\"\$PATH\" FAKE_LOG='$W/$n.fake' FAKE_CURL_LOG='$W/$n.curl' NOTIFY_SOCKET=/run/systemd/notify
     export PHP_BUILD_PGO_RUN_BASE='$W/run-$n' PHP_BUILD_ETC='$W/etc/php' PHP_BUILD_NGINX='$W/etc/nginx' PHP_BUILD_NGINX_BIN='$W/bin/nginx'
     export PHP_BUILD_PGO_TRAIN_SECONDS=4 PHP_BUILD_PGO_MIN_SHARE=2 PHP_BUILD_PGO_MAX_URLS=20 PHP_BUILD_PGO_DISCOVER_PAGES=2
     export PHP_BUILD_PGO_DISCOVER_SECONDS=2 PHP_BUILD_PGO_MIN_OK=1 PHP_BUILD_PGO_REQ_TIMEOUT=2 FAKE_CURL_SLEEP=0.02
     $pre" 2>&1
}
mkdir -p "$W/sb-ok" "$W/sb-cap" "$W/sb-bad" "$W/sb-thin" "$W/sb-noprof" "$W/sb-redir" "$W/sb-setup"
before=$(snapshot)
out=$(train ok)
check "pgo_train: trains both sites (rc 0)" has "$out" "rc=0"
fl=$(cat "$W/ok.fake")
check "pgo_train: the master gets LLVM_PROFILE_FILE=<run>/prof/<pool>/fpm-%m.profraw (never %p)" \
  bash -c 'grep -qE "\|prof=$2/setup-php-pgo-8\.4\.[^/]+/prof/1/fpm-%m\.profraw\|" <<<"$1" && ! grep -q "%p" <<<"$1"' _ "$fl" "$W/run-ok"
check "pgo_train: PHP_INI_SCAN_DIR is the run's conf.d copy and -c its php.ini" \
  bash -c 'grep -qE "\|ini=$2/setup-php-pgo-8\.4\.[^/]+/etc/php\.ini\|scan=$2/setup-php-pgo-8\.4\.[^/]+/etc/conf\.d\|" <<<"$1"' _ "$fl" "$W/run-ok"
check "pgo_train: NOTIFY_SOCKET is not passed to the temporary master" bash -c 'grep -q "|notify=unset|" <<<"$1" && ! grep -q "notify=/run" <<<"$1"' _ "$fl"
check "pgo_train: the master's error_log and file cache are overridden with -d" \
  bash -c 'grep -q -- "-d error_log=.*/prof/1/php-error.log -d opcache.file_cache= -d opcache.file_cache_only=0" <<<"$1"' _ "$fl"
check "pgo_train: one master per pool, in sequence (www, then siteb)" \
  bash -c '[[ $(grep -c "^fpm|" <<<"$1") == 2 ]] && grep "^fpm|\|^fpm-quit|" <<<"$1" | sed -n "1p;2p;3p;4p" | tr "\n" " " | grep -qE "fpm\|conf=[^ ]*fpm-1\.conf.*fpm-quit\|[^ ]*fpm-1\.conf.*fpm\|conf=[^ ]*fpm-2\.conf.*fpm-quit\|[^ ]*fpm-2\.conf"' _ "$fl"
check "pgo_train: every master is stopped with SIGQUIT (no TERM needed)" \
  bash -c '[[ $(grep -c "^fpm-quit|" <<<"$1") == 2 && $(grep -c "^fpm-term|" <<<"$1") == 0 ]]' _ "$fl"
check "pgo_train: nginx is stopped with SIGQUIT" bash -c 'grep -qx nginx-quit <<<"$1"' _ "$fl"
check "pgo_train: the master's early profile was deleted; the kept one is the worker's" \
  bash -c '[[ $(cat "$1/prof/1/fpm-1.profraw") == worker && $(cat "$1/prof/2/fpm-1.profraw") == worker ]]' _ "$W/out-ok"
check "pgo_train: each pool's profile directory goes to that pool's user" \
  bash -c 'grep -qE "^chown www-data:www-data .*/prof/1$" "$1" && grep -qE "^chown siteb:siteb .*/prof/2$" "$1"' _ "$W/sb-ok/calls"
check "pgo_train: the summary names both sites and the counts" \
  bash -c '[[ $1 == *"apps=xenforo:site-a.example,wordpress:site-b.example"* && $1 == *"pools=2"* && $1 == *"profiles=2"* ]] && grep -qE "^requests=[1-9][0-9]*/[1-9][0-9]*$" <<<"$1"' _ "$out"
cl=$(cat "$W/ok.curl")
check "pgo_train: the crawl starts at / and follows the site's own links, Host set" \
  bash -c 'grep -q "^site-a.example /$" <<<"$1" && grep -qE "^site-a.example /threads/a\.[0-9]+/$" <<<"$1" && grep -q "^site-a.example /forums/f.1/$" <<<"$1" && grep -q "^site-b.example /$" <<<"$1"' _ "$cl"
check "pgo_train: the denied and static links found on the pages are never requested" \
  bash -c '! grep -qE " /login/| /x\.css" <<<"$1"' _ "$cl"
check "pgo_train: nothing of the run is left (directory removed)" bash -c '[[ -z $(ls -A "$1") ]]' _ "$W/run-ok"
check "pgo_train: no fake php-fpm or nginx is left running" bash -c '! pgrep -f "$1/run-ok/" >/dev/null' _ "$W"
check "pgo_train: nothing under the fake /etc/php, /etc/nginx or /run/php changed" test "$before" = "$(snapshot)"

out=$(train cap 'export FAKE_CURL_SLEEP=0.4 PHP_BUILD_PGO_TRAIN_SECONDS=2 PHP_BUILD_PGO_MIN_SHARE=1')
n_a=$(grep -c '^site-a.example ' "$W/cap.curl" || true)
check "pgo_train: the crawl stops at its time share (slow site: few requests)" bash -c '(( $1 > 0 && $1 <= 12 ))' _ "$n_a"
out=$(train bad 'export FAKE_CURL_BAD=site-b.example PHP_BUILD_PGO_TRAIN_SECONDS=6 PHP_BUILD_PGO_MIN_SHARE=6')
check "pgo_train: a site answering only 5xx is given up" has "$out" "site-b.example: "
check "pgo_train: ... with the reason in the log" bash -c '[[ $1 == *"given up"* ]]' _ "$out"
check "pgo_train: ... after at most a streak of failures, not its whole share" \
  bash -c '(( $(grep -c "^site-b.example " "$1") <= 40 ))' _ "$W/bad.curl"
check "pgo_train: ... and the other site is still trained" bash -c '(( $(grep -c "^site-a.example " "$1") > 0 ))' _ "$W/bad.curl"
out=$(train thin 'export PHP_BUILD_PGO_MIN_OK=100000')
check "pgo_train: fewer 2xx answers than PHP_BUILD_PGO_MIN_OK is thin (rc 2)" bash -c '[[ $1 == *rc=2* && $1 == *"PHP pages answered 2xx (need 100000)"* ]]' _ "$out"
out=$(train redir 'export FAKE_CURL_REDIR=site-b.example=www.public-b.example')
check "pgo_train: a home page redirecting to a host the vhost does not name is crawled under that host" \
  bash -c '[[ $1 == *rc=0* && $1 == *"apps=xenforo:site-a.example,wordpress:www.public-b.example"* ]] && grep -q "^www.public-b.example /threads/" "$2"' _ "$out" "$W/redir.curl"
check "pgo_train: ... on the redirecting site's own port (each site has its own)" \
  bash -c 'a=$(awk "\$1 == \"site-a.example\" { print \$2 }" "$1" | sort -u); b=$(awk "\$1 ~ /b.example\$/ { print \$2 }" "$1" | sort -u)
    [[ $a =~ ^[0-9]+$ && $b =~ ^[0-9]+$ && $b == $(( a + 1 )) ]]' _ "$W/redir.curl.ports"
out=$(train setup 'export FAKE_CURL_SETUP=1')
check "pgo_train: not one 2xx from any site (a WordPress before its installer) is no answer (rc 4)" \
  bash -c '[[ $1 == *rc=4* && $1 == *"no site answered a PHP page with 2xx"* ]]' _ "$out"
check "pgo_train: ... the installer it redirects to is never requested" bash -c '! grep -q setup-config "$1"' _ "$W/setup.curl"
out=$(train noprof 'export FAKE_FPM_NOPROF=1')
check "pgo_train: no profile written is a failure (rc 1)" bash -c '[[ $1 == *rc=1* && $1 == *"no profile written"* ]]' _ "$out"
check "pgo_train: no fake process of any run is left" bash -c '! pgrep -f "$1/run-" >/dev/null' _ "$W"
mkdir -p "$W/run-stale/setup-php-pgo-8.4.old/etc"
out=$(T "$W/sb-stale" 'pgo_cleanup_stale; ls -A "$PGO_RUN_BASE"' "export PHP_BUILD_PGO_RUN_BASE='$W/run-stale'")
check "pgo_cleanup_stale: a killed run's directory is removed" test -z "$out"

# ---------------------------------------------------------------------------
# 8. The pass end to end (stubbed builds and training)
# ---------------------------------------------------------------------------
O=$TMP/orch
orch() { # name ver [PRE] -> output (rc=N last); sandbox $O/<name>
  local d=$O/$1
  rm -rf "$d"
  mk_sandbox "$d" "$2"
  printf 'fdata\n' > "$d/root/$2/sbin/php-fpm.fdata"
  T "$d" '( pgo_locked '"$2"' ); echo "rc=$?"' "${3:-}"
}
live_snap() { # sandbox ver: every live file but build.info, the CLI's inode, build.info without pgo fields
  local r=$1/root/$2
  (cd "$r" && find . -path ./staging-pgo -prune -o -type f ! -name build.info -print0 | sort -z | xargs -0 sha256sum)
  stat -c 'cli-inode %i' "$r/bin/php"
  grep -vE '^pgo(_[a-z]+)?=' "$r/build.info"
}

d=$O/ok84; rm -rf "$d"; mk_sandbox "$d" 8.4; cli_before=$(stat -c '%i' "$d/root/8.4/bin/php"); cp "$d/root/8.4/bin/php" "$TMP/cli84"
printf 'fdata\n' > "$d/root/8.4/sbin/php-fpm.fdata"
out=$(T "$d" '( pgo_locked 8.4 ); echo "rc=$?"')
r=$d/root/8.4
check "pgo (8.4): applied (rc 0)" has "$out" "rc=0"
check "pgo (8.4): php-fpm, php-fpm.lto and opcache.so are the PGO build" \
  bash -c 'grep -q PGO-FPM "$1/sbin/php-fpm" && grep -q PGO-LTO "$1/sbin/php-fpm.lto" && grep -q PGO-OPCACHE "$1/lib/opcache.so"' _ "$r"
check "pgo (8.4): the CLI is the same file (inode and bytes): never PGO" \
  bash -c '[[ $(stat -c %i "$1/bin/php") == "$2" ]] && cmp -s "$1/bin/php" "$3"' _ "$r" "$cli_before" "$TMP/cli84"
check "pgo (8.4): build.info pgo=1 with the profile fields and pgo_cli=plain" \
  bash -c 'f=$1/build.info; grep -qx pgo=1 "$f" && grep -qx "pgo_funcs=1500/1501" "$f" && grep -qE "^pgo_profile=[0-9a-f]{16}$" "$f" && grep -qx pgo_cli=plain "$f" && grep -qx "pgo_apps=xenforo:site-a.example" "$f" && grep -qx "pgo_requests=900/950" "$f"' _ "$r"
check "pgo (8.4): no pgo_why or pgo_tries is left" bash -c '! grep -qE "^pgo_(why|tries)=" "$1/build.info"' _ "$r"
check "pgo (8.4): pgo.profdata kept, mode 0600" bash -c '[[ $(stat -c %a "$1/pgo.profdata") == 600 ]]' _ "$r"
check "pgo (8.4): the work area, the run directory and staging-pgo are gone" \
  bash -c '[[ ! -e $1/cache/pgo-8.4 && ! -e $1/root/8.4/staging-pgo && -z $(ls -A "$1/run") ]]' _ "$d"
check "pgo (8.4): the BOLT profile of the old binary (php-fpm.fdata) is removed" test ! -e "$r/sbin/php-fpm.fdata"
check "pgo (8.4): no .prev file is left" bash -c '[[ -z $(find "$1" -name "*.prev") ]]' _ "$r"
check "pgo (8.4): the profile runtime is installed with the recorded LLVM" has "$(cat "$d/calls")" "llvm_install 23 clang-23 lld-23 llvm-23 libclang-rt-23-dev"
check "pgo (8.4): order: instrumented build, training, profile-use build with the merged profile" \
  bash -c 'grep -E "^(pgo-build|train)" "$1" | tr "\n" "|" | grep -qE "^pgo-build gen \|train 8\.4 [^|]*/pgo-8\.4/instr\|pgo-build use [^|]*/pgo-8\.4/php\.profdata\|$"' _ "$d/calls"
check "pgo (8.4): the pass runs under the PHP_BUILD_PGO_TIMEOUT cap" has "$(cat "$d/calls")" "timeout --kill-after=60 7200"
out=$(orch ok85 8.5)
check "pgo (8.5): applied without an opcache.so (compiled in)" \
  bash -c '[[ $1 == *rc=0* && ! -e $2/root/8.5/lib/opcache.so ]] && grep -q PGO-FPM "$2/root/8.5/sbin/php-fpm"' _ "$out" "$O/ok85"

# (b) BOLT state after the swap
for b in 1 0 nolbr noperf; do
  out=$(BOLT=$b orch "bolt-$b" 8.5)
  want=$b; [[ $b == 1 ]] && want=0
  check "pgo: bolt=$b before the swap is bolt=$want after (nolbr/noperf are host facts)" \
    test "$(info_of "$O/bolt-$b/root/8.5/build.info" bolt)" = "$want"
done

# (c) every failure stage leaves the live build as it was
fail_case() { # name stage expect-state expect-rc PRE
  local d=$O/f-$1 snap
  rm -rf "$d"; mk_sandbox "$d" 8.4
  snap=$(live_snap "$d" 8.4)
  out=$(T "$d" '( pgo_locked 8.4 ); echo "rc=$?"' "$5")
  check "pgo failure ($1): status $4" has "$out" "rc=$4"
  check "pgo failure ($1): recorded as pgo=$3 with a reason" \
    bash -c '[[ $(awk -F= "\$1 == \"pgo\" { print \$2 }" "$1") == "$2" ]] && grep -qE "^pgo_why=.+" "$1"' _ "$d/root/8.4/build.info" "$3"
  check "pgo failure ($1): every live file is unchanged (php-fpm, .lto, CLI, opcache.so, build.info but pgo fields)" \
    test "$snap" = "$(live_snap "$d" 8.4)"
  check "pgo failure ($1): no work area, run directory or staging-pgo left" \
    bash -c '[[ ! -e $1/cache/pgo-8.4 && ! -e $1/root/8.4/staging-pgo && -z $(ls -A "$1/run") ]]' _ "$d"
}
fail_case runtime runtime failed:runtime 1 'export FAKE_FAIL=runtime'
fail_case llvm llvm failed:runtime 1 'export FAKE_FAIL=llvm'
fail_case instr instr-build failed:instr-build 1 'export FAKE_FAIL=instr-build'
fail_case train train failed:train 1 'export FAKE_TRAIN=1'
fail_case thin-train thin skipped:thin 3 'export FAKE_TRAIN=2'
fail_case thin-funcs thin skipped:thin 3 'export FAKE_FUNCS=10'
fail_case merge merge failed:merge 1 'export FAKE_FAIL=merge'
fail_case use use-build failed:use-build 1 'export FAKE_FAIL=use-build'
fail_case version activate failed:activate 1 'export FAKE_PGO_VERSION=8.4.2'
fail_case prf activate failed:activate 1 'export FAKE_PGO_MARK=-INSTRUMENTED'
fail_case restart activate failed:activate 1 'export FAKE_FAIL=restart FAKE_UNIT=1'
fail_case timeout timeout failed:timeout 1 'export FAKE_FAIL=timeout'
fail_case noanswer noanswer skipped:noanswer 3 'export FAKE_TRAIN=4'
fail_case oc-prof train failed:train 1 'export FAKE_TRAIN=oneprof'
fail_case uselvm internal failed:internal 1 'export FAKE_FAIL=uselvm'
check "pgo noanswer: no site answering 2xx counts no try (always due again)" \
  bash -c '! grep -q "^pgo_tries=" "$1"' _ "$O/f-noanswer/root/8.4/build.info"
check "pgo failure (oc-prof, 8.4): a training without the opcache.so profile is refused" \
  bash -c 'grep -q "^pgo_why=the instrumented opcache.so wrote no profile" "$1"' _ "$O/f-oc-prof/root/8.4/build.info"
check "pgo failure (uselvm): a pgo-run that dies before recording is recorded by pgo_locked as one try" \
  bash -c 'grep -q "^pgo_why=pgo-run exited with status 1" "$1" && grep -qx "pgo_tries=1" "$1"' _ "$O/f-uselvm/root/8.4/build.info"
out=$(orch oc85 8.5 'export FAKE_TRAIN=oneprof')
check "pgo (8.5): one profiled module is enough (OPcache is compiled into php-fpm)" has "$out" "rc=0"
# Ctrl-C / TERM while pgo-run works: forwarded to timeout's process group,
# recorded as skipped:interrupted (no try), nothing left behind.
d=$O/intr; rm -rf "$d"; mk_sandbox "$d" 8.4; snap=$(live_snap "$d" 8.4)
out=$(T "$d" '( pgo_locked 8.4 ) & p=$!; sleep 2; kill -TERM "$p"; wait "$p"; echo "rc=$?"' 'export FAKE_TRAIN=hang')
check "pgo interrupted: TERM ends the pass with status 143" has "$out" "rc=143"
check "pgo interrupted: recorded as skipped:interrupted, no try counted" \
  bash -c 'grep -qx pgo=skipped:interrupted "$1" && ! grep -q "^pgo_tries=" "$1"' _ "$d/root/8.4/build.info"
check "pgo interrupted: the training is stopped with it (nothing left running)" bash -c '! pgrep -f "sleep 31[.]7" >/dev/null'
check "pgo interrupted: every live file is unchanged, no work area or stage left" \
  bash -c '[[ $1 == "$2" && ! -e $3/cache/pgo-8.4 && ! -e $3/root/8.4/staging-pgo ]]' _ "$snap" "$(live_snap "$d" 8.4)" "$d"
# A stop held across the swap: activate-pgo finishes, then exits 143.  The
# PGO build serves; it is never recorded as failed:activate (a retry).
# TERM, not INT: a suite started in the background ignores INT (untrappable).
d=$O/stop-swap; rm -rf "$d"; mk_sandbox "$d" 8.4
out=$(T "$d" 'eval "orig_$(declare -f swap_in)"; swap_in() { orig_swap_in "$@"; [[ $2 != */build.info ]] || kill -TERM "$BASHPID"; }; ( pgo_locked 8.4 ); echo "rc=$?"')
check "pgo stopped after the swap: status 143, the PGO build serves" \
  bash -c '[[ $1 == *rc=143* && $1 == *"stopped (signal) after the swap"* ]] && grep -q PGO-FPM "$2/sbin/php-fpm"' _ "$out" "$d/root/8.4"
check "pgo stopped after the swap: build.info keeps pgo=1, no failure and no try recorded" \
  bash -c 'grep -qx pgo=1 "$1" && ! grep -qE "^pgo_(why|tries)=" "$1"' _ "$d/root/8.4/build.info"
pl=$(sed -n '/^pgo_locked() {/,/^}/p' "$ROOT/tools/php-build.sh")
check "pgo_locked: the timeout runs in the background with INT/TERM forwarded (its own process group)" \
  bash -c '[[ $1 == *"pgo-run \"\$ver\" &"* && $1 == *"pgo_interrupted \$tpid 130\" INT"* && $1 == *"pgo_interrupted \$tpid 143\" TERM"* ]]' _ "$pl"
ap=$(sed -n '/^cmd_activate_pgo() {/,/^}/p' "$ROOT/tools/php-build.sh")
check "activate-pgo: a stop is deferred across the four swaps and honoured afterwards" \
  bash -c 'sed -n "/trap .PGO_STOP=143. TERM/,/trap - TERM INT/p" <<<"$1" | grep -c "swap_in" | grep -qx 4 && [[ $1 == *"exit \"\$PGO_STOP\""* ]]' _ "$ap"
check "pgo failure (train): the reason is the harness's" \
  bash -c 'grep -qx "pgo_why=the temporary nginx did not start" "$1"' _ "$O/f-train/root/8.4/build.info"
check "pgo failure (thin-funcs): the reason counts the functions" \
  bash -c 'grep -qF "pgo_why=10 of 11 php-fpm functions profiled (need 1000)" "$1"' _ "$O/f-thin-funcs/root/8.4/build.info"
check "pgo failure (restart): php-fpm was rolled back and restarted on the previous build" \
  bash -c '[[ $(grep -c "^restart 8.4" "$1/calls") == 2 ]] && grep -q PLAIN-FPM "$1/root/8.4/sbin/php-fpm"' _ "$O/f-restart"
check "pgo failure: a failure counts one try" test "$(info_of "$O/f-merge/root/8.4/build.info" pgo_tries)" = 1
check "pgo failure: a thin profile counts one try" test "$(info_of "$O/f-thin-train/root/8.4/build.info" pgo_tries)" = 1

# (d) the retry cap
out=$(PGO_STATE=failed:train PGO_TRIES=2 orch cap 8.4)
check "pgo: at the retry cap nothing is built (status 3)" \
  bash -c '[[ $1 == *rc=3* ]] && ! grep -qE "^(pgo-build|train|llvm_install)" "$2/calls"' _ "$out" "$O/cap"
out=$(PGO_STATE=failed:train PGO_TRIES=2 orch force 8.4 'export PHP_BUILD_PGO_FORCE=1')
check "pgo: PHP_BUILD_PGO_FORCE=1 runs at the cap" bash -c '[[ $1 == *rc=0* ]] && grep -q "^pgo-build gen" "$2/calls"' _ "$out" "$O/force"
out=$(PGO_STATE=1 orch applied 8.4)
check "pgo: pgo=1 is not run again (status 3)" bash -c '[[ $1 == *rc=3* ]] && ! grep -q "^pgo-build" "$2/calls"' _ "$out" "$O/applied"

# (e) the opt-out
out=$(orch off 8.4 'export PHP_BUILD_PGO=0')
check "pgo off: nothing built, pgo=off, status 3" \
  bash -c '[[ $1 == *rc=3* ]] && ! grep -qE "^(pgo-build|llvm_install|targets)" "$2/calls" && grep -qx pgo=off "$2/root/8.4/build.info"' _ "$out" "$O/off"
d=$O/stale; rm -rf "$d"; PGO_STATE=1 mk_sandbox "$d" 8.4
out=$(T "$d" 'resolve_all() { :; }; cpu_fingerprint_matches() { return 0; }; PHP_BUILD_PGO=0 cmd_check 8.4; echo "rc=$?"; PHP_BUILD_PGO=1 cmd_check 8.4; echo "rc=$?"')
check "check: a PGO build with PHP_PGO=0 is stale (pgo 1 -> off), and current when on" \
  bash -c '[[ $1 == *"stale: pgo 1 -> off"*rc=10*current*rc=0* ]]' _ "$out"
d=$O/stale0; rm -rf "$d"; PGO_STATE=0 mk_sandbox "$d" 8.4
out=$(T "$d" 'resolve_all() { :; }; cpu_fingerprint_matches() { return 0; }; PHP_BUILD_PGO=1 cmd_check 8.4; echo "rc=$?"')
check "check: switching PGO on is no rebuild (pgo=0 is current; the pass is just due)" bash -c '[[ $1 == *current*rc=0* ]]' _ "$out"

# (f)(g) the cheap skips: nothing built, no try counted
out=$(orch noapp 8.4 'export FAKE_TARGETS=""')
check "pgo noapp: skipped:noapp, status 3" bash -c '[[ $1 == *rc=3* ]] && grep -qx pgo=skipped:noapp "$2/root/8.4/build.info"' _ "$out" "$O/noapp"
check "pgo noapp: no build, no toolchain install, no try counted" \
  bash -c '! grep -qE "^(pgo-build|llvm_install|probe)" "$1/calls" && ! grep -q "^pgo_tries=" "$1/root/8.4/build.info"' _ "$O/noapp"
check "pgo noapp: without closed vhosts the reason points at --domain" grep -q "^pgo_why=.*the next --optimize after --domain trains" "$O/noapp/root/8.4/build.info"
out=$(orch noapp 8.4 'export FAKE_TARGETS="" FAKE_CLOSED="site-a, site-b and 2 more"')
check "pgo noapp: closed application vhosts are named in the reason (brackets kept)" \
  grep -qx "pgo_why=no XenForo/WordPress/Chevereto vhost open to guests (auth or deny all on home page or PHP): site-a, site-b and 2 more" "$O/noapp/root/8.4/build.info"
out=$(MEM_KB=800000 orch memory 8.4)
check "pgo memory: skipped:memory below PHP_BUILD_PGO_MIN_MEM_MB" \
  bash -c '[[ $1 == *rc=3* ]] && grep -qx pgo=skipped:memory "$2/root/8.4/build.info" && ! grep -q "^pgo-build" "$2/calls"' _ "$out" "$O/memory"
out=$(orch nonginx 8.4 'export PHP_BUILD_NGINX_BIN=/nonexistent/nginx')
check "pgo nonginx: skipped:nonginx without setup.sh's nginx" \
  bash -c '[[ $1 == *rc=3* ]] && grep -qx pgo=skipped:nonginx "$2/root/8.4/build.info"' _ "$out" "$O/nonginx"
out=$(orch disk 8.4 'export FAKE_FAIL=disk')
check "pgo disk: skipped:disk when the cache filesystem is full" \
  bash -c '[[ $1 == *rc=3* ]] && grep -qx pgo=skipped:disk "$2/root/8.4/build.info"' _ "$out" "$O/disk"

# (h) not the active version
d=$O/inactive; rm -rf "$d"; mk_sandbox "$d" 8.5 8.4
snap=$(live_snap "$d" 8.4)
out=$(T "$d" '( pgo_locked 8.4 ); echo "rc=$?"')
check "pgo: an inactive version is skipped (status 3) and left as it is" \
  bash -c '[[ $1 == *rc=3* && $2 == "$3" ]] && ! grep -q "^pgo-build" "$4/calls"' _ "$out" "$snap" "$(live_snap "$d" 8.4)" "$d"

# ---------------------------------------------------------------------------
# 9. cmd_build wiring (static)
# ---------------------------------------------------------------------------
cb=$(sed -n '/^cmd_build() {/,/^}/p' "$ROOT/tools/php-build.sh")
check "cmd_build: the PGO builds use the fixed pgo_work_dir; the plain build keeps mktemp" \
  bash -c '[[ $1 == *"work=\$(pgo_work_dir \"\$ver\")"* && $1 == *"work=\$(mktemp -d \"\$SRC_CACHE/build-\$ver.XXXXXX\")"* ]]' _ "$cb"
check "cmd_build gen: -fprofile-generate in CFLAGS and LDFLAGS, LLVM_PROFILE_FILE exported into the work tree" \
  bash -c '[[ $1 == *"gen) pgo_cf=-fprofile-generate; pgo_ld=-fprofile-generate"* && $1 == *"export LLVM_PROFILE_FILE=\$work/junk/%p.profraw"* ]]' _ "$cb"
check "cmd_build use: -fprofile-use= with both -Wno-profile-instr-* flags" \
  bash -c '[[ $1 == *"-fprofile-use=\$PHP_BUILD_PGO_PROFILE -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date"* ]]' _ "$cb"
check "cmd_build: the PGO flags reach CFLAGS, CXXFLAGS and LDFLAGS" \
  bash -c '[[ $1 == *"CFLAGS=\"\$BASE_FLAGS -flto=thin \$pgo_cf"* && $1 == *"CXXFLAGS=\"\$BASE_FLAGS -flto=thin \$pgo_cf"* && $1 == *"\$GC_LD \$pgo_ld"* ]]' _ "$cb"
check "cmd_build gen: staged under pgo_dir/instr, never ROOT/X.Y/staging" \
  bash -c '[[ $1 == *"gen) stage=\$(pgo_dir \"\$ver\")/instr ;;"* ]]' _ "$cb"
check "cmd_build use: staged in staging-pgo without bin/php, verified with the live CLI" \
  bash -c '[[ $1 == *"use) stage=\$dir/staging-pgo ;;"* && $1 == *"[[ \$pgo_mode == use ]] || install_stripped sapi/cli/php"* && $1 == *"[[ \$pgo_mode == use ]] && cli=\$dir/bin/php"* ]]' _ "$cb"
check "cmd_build gen: an instrumented php-fpm without profile counters is refused" \
  bash -c '[[ $1 == *"elf_has_prf \"\$stage.new/sbin/php-fpm\""*"carries no profile counters"* ]]' _ "$cb"
check "cmd_build gen: the instrumented opcache.so must carry counters and its own profile runtime" \
  bash -c '[[ $1 == *"elf_has_prf \"\$oc\""*"opcache.so carries no profile counters"* && $1 == *"elf_prf_undefined \"\$oc\""*"linked without the profile runtime"* ]]' _ "$cb"
check "cmd_build use: the pair check runs before anything is staged" \
  bash -c '[[ $1 == *"pgo_pair_check \"\$ver\" \"\$stage.new\""* ]]' _ "$cb"
check "cmd_build: a plain build records pgo=0 (or off)" \
  bash -c '[[ $1 == *"printf '"'"'pgo=%s\\n'"'"' \"\$(pgo_enabled && echo 0 || echo off)\""* ]]' _ "$cb"
check "cmd_build: the library cache key is not touched by PGO (deps reused)" \
  bash -c '! sed -n "/^lib_cache_key() {/,/^}/p" "$1" | grep -q pgo' _ "$ROOT/tools/php-build.sh"
check "pgo-build: the exact recorded versions and set (cmd_build X.Y 1)" \
  bash -c 'sed -n "/^    pgo-build)/,/;;/p" "$1" | grep -q "PHP_BUILD_EXTS=\$(info_get \"\$ver\" exts)" && sed -n "/^    pgo-build)/,/;;/p" "$1" | grep -q "cmd_build \"\$ver\" 1"' _ "$ROOT/tools/php-build.sh"
for c in pgo-run pgo-build activate-pgo; do
  check "$c: refused without the build lock (internal)" \
    bash -c 'out=$(env -u SETUP_BUILD_LOCK_HELD PHP_BUILD_ROOT=$2 bash "$1" '"$c"' 8.4 2>&1); [[ $? != 0 && $out == *"internal: run pgo"* ]]' _ "$ROOT/tools/php-build.sh" "$TMP/none"
done

# ---------------------------------------------------------------------------
# 10. The pair check and the plain activate
# ---------------------------------------------------------------------------
pc() { # stage-version stage-tag -> output
  local d=$O/pc-$RANDOM
  mk_sandbox "$d" 8.4
  mkdir -p "$d/st/sbin"
  mk_fake "$d/st/sbin/php-fpm" "$2" "$1"
  mk_fake "$d/st/sbin/php-fpm.lto" X "$1"
  T "$d" 'pgo_pair_check 8.4 "$SB/st" && echo pair-ok || echo pair-refused'
}
check "pair check: the same X.Y.Z as the live CLI and build.info passes" has "$(pc 8.4.3 PGO)" pair-ok
check "pair check: a PGO php-fpm 8.4.2 with the CLI 8.4.3 is refused" bash -c '[[ $1 == *pair-refused* && $1 == *"not one release"* ]]' _ "$(pc 8.4.2 PGO)"
check "pair check: an instrumented php-fpm (__llvm_prf_cnts) is refused" bash -c '[[ $1 == *pair-refused* && $1 == *"profile counters"* ]]' _ "$(pc 8.4.3 INSTRUMENTED)"
d=$O/act; rm -rf "$d"; mk_sandbox "$d" 8.4
mkdir -p "$d/root/8.4/staging/sbin" "$d/root/8.4/staging/bin"
mk_fake "$d/root/8.4/staging/sbin/php-fpm" INSTRUMENTED 8.4.3; mk_fake "$d/root/8.4/staging/bin/php" X 8.4.3
cp "$d/root/8.4/build.info" "$d/root/8.4/staging/build.info"
out=$(T "$d" '( cmd_activate 8.4 ); echo "rc=$?"')
check "activate: an instrumented staged php-fpm is refused" \
  bash -c '[[ $1 == *rc=1* && $1 == *"instrumented"* ]] && grep -q PLAIN-FPM "$2/root/8.4/sbin/php-fpm"' _ "$out" "$d"
d=$O/act2; rm -rf "$d"; PGO_STATE=1 mk_sandbox "$d" 8.4
st=$d/root/8.4/staging; mkdir -p "$st/sbin" "$st/bin" "$st/lib"
mk_fake "$st/sbin/php-fpm" NEW-FPM 8.4.4; mk_fake "$st/sbin/php-fpm.lto" NEW-LTO 8.4.4; mk_fake "$st/bin/php" NEW-CLI 8.4.4
printf 'NEW-OPCACHE\n' > "$st/lib/opcache.so"; sed 's/^pgo=.*/pgo=0/' "$d/root/8.4/build.info" > "$st/build.info"
printf 'profile\n' > "$d/root/8.4/pgo.profdata"
out=$(T "$d" '( cmd_activate 8.4 ); echo "rc=$?"')
check "activate: a plain build removes the PGO profile of the build it replaces" \
  bash -c '[[ $1 == *rc=0* ]] && grep -q NEW-FPM "$2/sbin/php-fpm" && [[ ! -e $2/pgo.profdata ]]' _ "$out" "$d/root/8.4"

# ---------------------------------------------------------------------------
# 11. The chains
# ---------------------------------------------------------------------------
d=$O/chain; rm -rf "$d"; mk_sandbox "$d" 8.4
out=$(T "$d" 'build_lock_run() { "$@"; }; cmd_build_activate() { echo "build_activate $1" >> "$CALLS"; }; sleep() { echo "sleep" >> "$CALLS"; }
  : > "$CALLS"; cmd_rebuild 8.4; echo "rc=$?"; cat "$CALLS"')
check "rebuild: build+activate, PGO, the BOLT delay, BOLT, in that order" \
  bash -c '[[ $(grep -vE "^(rc=|PHP )" <<<"$1" | tr "\n" " ") == "build_activate 8.4 pgo 8.4 sleep bolt 8.4 " ]]' _ "$out"
out=$(T "$d" 'build_lock_run() { "$@"; }; cmd_build_activate() { :; }; sleep() { :; }
  : > "$CALLS"; FAKE_PGO_RC=1 cmd_rebuild 8.4; echo "rc=$?"; cat "$CALLS"')
check "rebuild: a PGO failure still runs BOLT and the unit succeeds" \
  bash -c '[[ $1 == *rc=0* && $1 == *"bolt 8.4"* && $1 == *"PGO not applied (status 1)"* ]]' _ "$out"
out=$(T "$d" 'build_lock_run() { "$@"; }; cmd_build_activate() { :; }; sleep() { :; }
  : > "$CALLS"; PHP_BUILD_UNIT_SECONDS=3600 cmd_rebuild 8.4; echo "rc=$?"; cat "$CALLS"')
check "rebuild: PGO is deferred when its cap no longer fits the unit's TimeoutStartSec; BOLT still runs" \
  bash -c '[[ $1 == *rc=0* && $1 == *"PGO deferred"* && $1 != *"pgo 8.4"* && $1 == *"bolt 8.4"* ]]' _ "$out"
check "rebuild: the PGO lock wait is bounded by what is left of the unit's time" \
  bash -c 'sed -n "/^cmd_rebuild() {/,/^}/p" "$1" | grep -qF "SETUP_BUILD_LOCK_TIMEOUT=\$left bash \"\$SELF\" pgo"' _ "$ROOT/tools/php-build.sh"
check "rebuild-cpu: no PGO in the CPU chain (the unit is down until the plain build serves)" \
  bash -c '! sed -n "/^cmd_rebuild_cpu() {/,/^}/p" "$1" | grep -qE "pgo|SELF"' _ "$ROOT/tools/php-build.sh"
# `retune` (queued by --upgrade-php; 1.22.73: no daily refresh runs it).
retune() { # pgo-state bolt-state [PHP_BUILD_PGO] -> the calls
  local d=$O/retune-$RANDOM
  rm -rf "$d"; PGO_STATE=$1 BOLT=$2 mk_sandbox "$d" 8.4
  T "$d" 'setup_run_active() { return 1; }; cpu_fingerprint_matches() { return 0; }; unit_runs_build() { return 0; }
    : > "$CALLS"; cmd_retune; cat "$CALLS"' "${3:+export PHP_BUILD_PGO=$3}"
}
check "retune: a PGO pass that applied leaves BOLT for the next retune or --optimize (cold workers)" \
  bash -c '[[ $(grep -E "^(pgo|bolt) " <<<"$1" | tr "\n" " ") == "pgo 8.4 " ]]' _ "$(retune 0 0)"
check "retune: a due PGO pass that did not apply runs before the BOLT retry" \
  bash -c '[[ $(grep -E "^(pgo|bolt) " <<<"$1" | tr "\n" " ") == "pgo 8.4 bolt 8.4 " ]]' _ "$(FAKE_PGO_RC=3 retune 0 0)"
check "retune: a training no site answered waits for --optimize (no instrumented build here)" \
  bash -c '[[ $(grep -E "^(pgo|bolt) " <<<"$1" | tr "\n" " ") == "bolt 8.4 " ]]' _ "$(retune skipped:noanswer 0)"
check "retune: pgo=1 runs only the BOLT retry" bash -c '[[ $(grep -E "^(pgo|bolt) " <<<"$1" | tr "\n" " ") == "bolt 8.4 " ]]' _ "$(retune 1 0)"
check "retune: pgo=1 and bolt=1 run nothing" bash -c '! grep -qE "^(pgo|bolt) " <<<"$1"' _ "$(retune 1 1)"
check "retune: PGO off runs no pass and no rebuild" bash -c '! grep -qE "^(pgo|systemctl start)" <<<"$1"' _ "$(retune off 1 0)"
check "retune: a failure at the retry cap is not retried" bash -c '[[ $(grep -E "^(pgo|bolt) " <<<"$1" | tr "\n" " ") == "bolt 8.4 " ]]' \
  _ "$(PGO_TRIES=2 retune failed:train 0)"

# ---------------------------------------------------------------------------
# 12. status
# ---------------------------------------------------------------------------
d=$O/status; rm -rf "$d"; PGO_STATE=failed:train mk_sandbox "$d" 8.4
out=$(T "$d" 'cpu_fingerprint_matches() { return 0; }; cmd_status')
check "status: pgo= before bolt=" has "$out" "pgo=failed:train, bolt=0,"

# ---------------------------------------------------------------------------
# 1.22.50: live traffic (guest cache keys, vhost access logs)
# ---------------------------------------------------------------------------
LV=$TMP/live
mkdir -p "$LV/etc/nginx/http.d" "$LV/etc/nginx/conf.d" "$LV/cache-a/1/ab" "$LV/www/a" "$LV/www/b" "$LV/logs"
printf 'fastcgi_cache_path %s/cache-a levels=1:2 keys_zone=x:1m;\nfastcgi_cache_path %s/missing levels=1:2 keys_zone=y:1m;\n' "$LV" "$LV" > "$LV/etc/nginx/http.d/cache.conf"
printf 'server {\n  server_name site-a.example;\n  root %s/www/a;\n  access_log %s/logs/a.log main;\n}\n' "$LV" "$LV" > "$LV/etc/nginx/conf.d/a.conf"
printf 'server {\n  server_name site-b.example;\n  root %s/www/b;\n  access_log off;\n}\n' "$LV" > "$LV/etc/nginx/conf.d/b.conf"
ck=0
cache_entry() { ck=$((ck + 1)); printf '\001\002binary\000junk\nKEY: %s\nHTTP/1.1 200 OK\n' "$1" > "$LV/cache-a/1/ab/k$ck"; }
cache_entry 'https|site-a.example|443|/threads/hot.1/|0|1|1|gzip'
cache_entry 'https|site-a.example|443|/threads/hot.1/|0|2|1|gzip'
cache_entry 'https|SITE-A.example|443|/forums/x.2/|0|1|1|'
cache_entry 'https|site-a.example|443|/login/|0|1|1|gzip'
cache_entry 'https|GET|site-b.example|443|/2026/post/|gzip'
cache_entry 'GET|https|site-c.example|443|/c/|gzip|en'
{
  printf '%s\n' '192.0.2.1 - - [08/Dec/2026:10:00:00 +0000] "GET /threads/hot.1/ HTTP/2.0" 200 512 "-" "UA"' \
    '192.0.2.1 - - [08/Dec/2026:10:00:01 +0000] "GET /threads/hot.1/ HTTP/2.0" 200 512 "-" "UA"' \
    '192.0.2.1 - - [08/Dec/2026:10:00:02 +0000] "GET /members/x.3/ HTTP/1.1" 200 512 "-" "UA"' \
    '192.0.2.1 - - [08/Dec/2026:10:00:03 +0000] "POST /threads/hot.1/add-reply HTTP/2.0" 200 5 "-" "UA"' \
    '192.0.2.1 - - [08/Dec/2026:10:00:04 +0000] "GET /gone/ HTTP/2.0" 404 5 "-" "UA"' \
    '192.0.2.1 - - [08/Dec/2026:10:00:05 +0000] "GET /x?_xfToken=1 HTTP/2.0" 200 5 "-" "UA"'
} > "$LV/logs/a.log"
L() { T "$LV" "$1" "export PHP_BUILD_NGINX=$LV/etc/nginx${2:+; $2}"; }
out=$(L 'pgo_live_cache_dirs')
check "live: the cache directories of the nginx tree (a missing one skipped)" test "$out" = "$LV/cache-a"
out=$(L 'pgo_live_cache_paths site-a.example | sort | paste -sd" " -')
check "live: cache keys of the host (any case, every variant counted)" test "$out" = "/forums/x.2/ /login/ /threads/hot.1/ /threads/hot.1/"
out=$(L 'pgo_live_cache_paths site-b.example; pgo_live_cache_paths site-c.example' | paste -sd' ' -)
check "live: WordPress and Chevereto key layouts (method before or after the scheme)" test "$out" = "/2026/post/ /c/"
out=$(L 'pgo_live_log_paths '"$LV"'/www/a | sort | paste -sd" " -')
check "live: 2xx GETs of the vhost's own access log" test "$out" = "/members/x.3/ /threads/hot.1/ /threads/hot.1/ /x?_xfToken=1"
check "live: access_log off is never read" test -z "$(L "pgo_live_log_paths $LV/www/b")"
out=$(L 'h=$(pgo_live_urls '"$LV"'/www/a site-a.example,alias.site-a.example '"$LV"'/out); printf "%s|" "$h"; paste -sd" " '"$LV"'/out')
check "live: counted, hottest first, the denied and token URLs dropped" \
  test "$out" = $'6|4\t/threads/hot.1/ 1\t/forums/x.2/ 1\t/members/x.3/'
out=$(L 'pgo_live_urls '"$LV"'/www/a site-a.example '"$LV"'/out' 'export PHP_BUILD_PGO_LIVE=0')
check "live: PHP_BUILD_PGO_LIVE=0 reads nothing" test "$out" = 0
printf '4\t/hot/\n1\t/cold/\n' > "$LV/live"; printf '/\n/cold/\n/new/\n' > "$LV/crawl"
out=$(L 'pgo_live_merge '"$LV"'/live '"$LV"'/crawl | sort | uniq -c | awk "{print \$1 \$2}" | paste -sd" " -')
check "live: the hottest URL repeats 10 times, the rest by share, crawled URLs once" test "$out" = "1/ 3/cold/ 10/hot/ 1/new/"
train_src=$(sed -n '/^pgo_train() {/,/^}/p' "$ROOT/tools/php-pgo.sh")
check "live: the time split follows the live hits only when every site has some" \
  bash -c '[[ $1 == *"(( lv > 0 )) || live_all=0"* && $1 == *"share=\$(( PGO_TRAIN_SECONDS * T_LIVE[i] / livew ))"* ]]' _ "$train_src"
check "live: the summary records how many sites trained on live URLs" has "$train_src" "printf 'live=%s/%s\n'"
check "live: the harness only reads the live tree (no write, no reload)" \
  bash -c '! sed -n "/live traffic (1.22.50)/,/^pgo_why()/p" "$1" | grep -qE "nginx -s|systemctl|install |mv -f|rm -"' _ "$ROOT/tools/php-pgo.sh"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
