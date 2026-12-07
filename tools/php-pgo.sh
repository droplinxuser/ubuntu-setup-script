# shellcheck shell=bash
# PGO training harness of tools/php-build.sh (setup.sh 1.22.48), sourced by
# the tool (installed as /usr/local/lib/setup-php/php-pgo.sh next to it).
#
# `php-build.sh pgo X.Y` builds an instrumented php-fpm (-fprofile-generate)
# and hands it to pgo_train here, which records a profile of THIS host's own
# PHP sites on a temporary stack and never touches the live one:
#   - one temporary php-fpm master per live pool that serves a trained
#     docroot, running the instrumented binary with the live php.ini and
#     conf.d (copies; before PHP 8.5 the copy loads the instrumented
#     opcache.so), as that pool's user, with ONE static worker;
#   - one temporary nginx (setup.sh's own binary) on 127.0.0.1, plain
#     HTTP, no cache, one server block per trained docroot, each on its own
#     port (<random base> + its index), so a request reaches its docroot
#     whatever Host it carries;
#   - a bounded guest crawl (GET only, no cookies, no forms; login, admin,
#     account, install, search and token URLs never requested) of the pages
#     the sites link from their home pages, led since 1.22.50 by the URLs
#     live visitors requested (guest cache keys, an operator's vhost access
#     log; read-only), with the time split by each site's live hits.
# Everything lives in one run directory under /run (tmpfs, gone at boot)
# that is deleted afterwards; the masters and nginx are stopped by PID and
# process group, and a leftover of a killed run is cleaned at the next one.
#
# Profile lessons from the two experiments (tests/stress-site/RESULTS.md):
#   - LLVM_PROFILE_FILE=<dir>/fpm-%m.profraw for the master; %p would expand
#     once, in the master, and every forked worker would share (and
#     corrupt) one file.  One worker only: a %m file shared by 12 workers
#     was corrupted.  The master's own early file is deleted once the worker
#     runs, so the worker creates its own.
#   - process_control_timeout > 0: with 0 a graceful stop SIGTERMs the
#     worker before it writes its profile.
#   - no fastcgi_keep_conn / upstream keepalive: keepalive to a single
#     worker stalls.
#
# What this file must never do (tests/test-tuning.sh checks it): call
# systemctl, write under /etc/php, /etc/nginx or /run/php, or include the
# live pool.d.
#
# Needs from the tool: say, PHP_ETC, NGINX_BIN.

PGO_TRAIN_SECONDS=${PHP_BUILD_PGO_TRAIN_SECONDS:-180}
PGO_MAX_URLS=${PHP_BUILD_PGO_MAX_URLS:-300}
PGO_DISCOVER_PAGES=${PHP_BUILD_PGO_DISCOVER_PAGES:-60}
PGO_DISCOVER_SECONDS=${PHP_BUILD_PGO_DISCOVER_SECONDS:-45}
PGO_MIN_OK=${PHP_BUILD_PGO_MIN_OK:-200}
PGO_REQ_TIMEOUT=${PHP_BUILD_PGO_REQ_TIMEOUT:-20}
PGO_RUN_BASE=${PHP_BUILD_PGO_RUN_BASE:-/run}
# The smallest crawl share of one target, seconds (the unit tests lower it).
PGO_MIN_SHARE=${PHP_BUILD_PGO_MIN_SHARE:-20}
PGO_NGINX_DIR=${PHP_BUILD_NGINX:-/etc/nginx}
PGO_UA='Mozilla/5.0 (compatible; setup.sh-pgo-training)'
# A target is given up after this many requests when more than half failed
# (5xx or no answer), or after this many failed or 4xx answers in a row.
PGO_ABORT_AFTER=40
PGO_ABORT_STREAK=20
# Paths a guest crawl never requests (matched on the lower-cased path):
# sign-in, accounts, administration, installers, uploads, search, APIs, the
# WordPress internals, XenForo's contact/style choosers and image proxy, a
# shop's cart, checkout and wishlist (a cookie-less GET there creates a
# session and a cart row in the live database), in the friendly /route/ form
# and XenForo's default index.php?route/ form.
PGO_DENY_RE='(^|/|\?)(login|logout|log-out|register|signup|sign-up|lost-password|password|account|my-account|account-confirmation|admin|admin\.php|wp-admin|wp-login\.php|xmlrpc\.php|wp-json|wp-cron\.php|wp-comments-post\.php|wp-trackback\.php|wp-content|wp-includes|install|setup|upgrade|dashboard|settings|upload|conversations|search|attachments/upload|misc/(contact|style|language|cookies|style-variation)|api|auth|json|proxy\.php|job\.php|cart|basket|checkout|wishlist)(/|\?|&|$)'
# Query keys of GET links with side effects: tokens and actions, WooCommerce
# (add-to-cart, wc-ajax, cart item removal, downloads) and the generic
# delete/remove/do/op/cmd switches of small PHP tools.
PGO_TOKEN_RE='[?&](_xftoken|_wpnonce|nonce|token|redirect_to|action|replytocom|share|preview|s|add-to-cart|add_to_wishlist|wc-ajax|remove_item|undo_item|download_file|delete|remove|do|op|cmd)='
PGO_ACTION_RE='/(edit|delete|react|like|report|approve|watch|bookmark|follow|ignore)(/|\?|$)'
PGO_STATIC_RE='\.(css|js|mjs|map|png|jpe?g|gif|webp|avif|svg|ico|woff2?|ttf|eot|mp4|webm|mp3|zip|gz|pdf)(\?|$)'

# Set by pgo_train (the cleanup trap reads them).  PGO_PORT is the base
# port, PGO_TPORT the port of the target being trained (PGO_PORT + index).
PGO_RUN=""
PGO_PORT=""
PGO_TPORT=""
PGO_OK=0
PGO_TOTAL=0
PGO_APPS=""
PGO_LIVE_SITES=0

# Crawl time weight of an application (at least PGO_MIN_SHARE, 20 s, per
# target).
pgo_weight() { # app
  case $1 in
    xenforo) printf '3' ;;
    wordpress|chevereto) printf '2' ;;
    *) printf '1' ;;
  esac
}

# ------------------------------------------------------------ URL helpers
# Same-site links of an HTML page (stdin) as paths: href="..." and
# href='...', &amp; / &#038; decoded, the #fragment dropped; "/path" kept,
# "http(s)://HOST/path" and "//HOST/path" mapped to the path when HOST is
# this site (any case, any port), everything else (another host, mailto:,
# javascript:, tel:, relative links) dropped.
pgo_links() { # host
  local h=${1,,}
  { grep -oiE "href=(\"[^\"]*\"|'[^']*')" || true; } \
    | sed -E "s/^[hH][rR][eE][fF]=[\"']//; s/[\"']\$//; s/&amp;/\\&/g; s/&#0*38;/\\&/g; s/#.*\$//" \
    | awk -v h="$h" '
        function hostpath(rest,   i, hp) {
          i = index(rest, "/")
          if (i == 0) { hp = rest; rest = "/" } else { hp = substr(rest, 1, i - 1); rest = substr(rest, i) }
          sub(/:[0-9]+$/, "", hp)
          if (tolower(hp) == h) print rest
        }
        /^[Hh][Tt][Tt][Pp][Ss]?:\/\// { r = $0; sub(/^[A-Za-z]+:\/\//, "", r); hostpath(r); next }
        /^\/\// { r = substr($0, 3); hostpath(r); next }
        /^\// { print; next }'
}

# 0 when a guest crawl may request PATH.
pgo_url_ok() { # path
  local u=$1 lc re_chars='^/[^[:space:][:cntrl:]"\\]*$'
  (( ${#u} <= 512 )) || return 1
  [[ $u =~ $re_chars ]] || return 1
  lc=${u,,}
  [[ $lc =~ $PGO_STATIC_RE ]] && return 1
  [[ $lc =~ $PGO_DENY_RE ]] && return 1
  [[ $lc =~ $PGO_TOKEN_RE ]] && return 1
  [[ $lc =~ $PGO_ACTION_RE ]] && return 1
  return 0
}

# Paths on stdin -> the crawl list: "/" first, then every allowed path once,
# in order, at most PGO_MAX_URLS in all.
pgo_url_list() {
  local u n=1
  local -A seen=([/]=1)
  printf '/\n'
  while IFS= read -r u; do
    (( n < PGO_MAX_URLS )) || break
    [[ -n $u && -z ${seen[$u]:-} ]] || continue
    pgo_url_ok "$u" || continue
    seen[$u]=1
    printf '%s\n' "$u"
    n=$((n + 1))
  done
  return 0
}

pgo_url_host() { sed -nE 's#^[A-Za-z]+://([^/:?#]+).*#\1#p' <<<"$1"; } # url
pgo_url_path() { # url -> path ("/" when none)
  local p
  p=$(sed -nE 's#^[A-Za-z]+://[^/?#]*##p' <<<"$1")
  [[ $1 == /* ]] && p=$1
  [[ $p == /* ]] || p=/$p
  printf '%s' "${p%%#*}"
}

# --------------------------------------------------------- config texts
# The non-comment "key = value" lines of SECTION in a php-fpm pool file.
pgo_pool_lines() { # file section
  [[ -r $1 ]] || return 0
  awk -v s="$2" '
    /^[[:space:]]*[;#]/ { next }
    /^[[:space:]]*\[[^]]+\]/ { t = $0; gsub(/^[[:space:]]*\[|\].*$/, "", t); ins = (t == s); next }
    ins && /=/ { l = $0; sub(/^[[:space:]]+/, "", l); sub(/[[:space:]]+$/, "", l); print l }' "$1"
}
pgo_pool_get() { # file section key
  pgo_pool_lines "$1" "$2" | awk -v k="$3" '
    { kk = $0; sub(/=.*/, "", kk); gsub(/[[:space:]]/, "", kk)
      if (kk == k) { v = $0; sub(/^[^=]*=/, "", v); gsub(/^[[:space:]"]+|[[:space:]"]+$/, "", v); r = v } }
    END { printf "%s", r }'
}
# "user group" of the pool (www-data when it names none, or a $variable).
pgo_pool_user() { # file section
  local u g
  u=$(pgo_pool_get "$1" "$2" user)
  [[ $u =~ ^[A-Za-z_][A-Za-z0-9._-]*$ ]] || u=www-data
  g=$(pgo_pool_get "$1" "$2" group)
  [[ $g =~ ^[A-Za-z_][A-Za-z0-9._-]*$ ]] || g=$(id -gn "$u" 2>/dev/null || printf '%s' "$u")
  printf '%s %s' "$u" "$g"
}
# nginx's worker user and group (the `user` line of the live nginx.conf,
# read only), www-data by default.
pgo_nginx_user() {
  local u="" g=""
  read -r u g < <(awk '/^[[:space:]]*user[[:space:]]+[^;]+;/ { l = $0; sub(/^[[:space:]]*user[[:space:]]+/, "", l); sub(/;.*/, "", l); print l; exit }' \
    "$PGO_NGINX_DIR/nginx.conf" 2>/dev/null) || true
  [[ $u =~ ^[A-Za-z_][A-Za-z0-9._-]*$ ]] || u=www-data
  [[ $g =~ ^[A-Za-z_][A-Za-z0-9._-]*$ ]] || g=$(id -gn "$u" 2>/dev/null || printf '%s' "$u")
  printf '%s %s' "$u" "$g"
}

# The temporary php-fpm configuration of pool N.  From the live pool only
# its user/group and an allowlist of the lines a site needs to run
# (php_value/php_admin_value/php_flag/php_admin_flag, env, chdir,
# clear_env, security.limit_extensions; not error_log, which the master's
# -d points into the run directory); never its listen*, pm*, slowlog,
# access.*, ping/status paths, rlimit_* or prefix.  The section keeps the
# live name, so a $pool in a copied value expands as it does live.
pgo_fpm_conf_text() { # RUN N POOL-FILE SECTION NGX-USER NGX-GROUP
  local run=$1 n=$2 pf=$3 sect=$4 nu=$5 ng=$6 u g
  [[ $sect =~ ^[A-Za-z0-9_.-]+$ ]] || sect=pgo
  read -r u g <<<"$(pgo_pool_user "$pf" "$4")"
  cat <<EOF
; setup.sh php-build PGO training (temporary; deleted with ${run})
[global]
pid = ${run}/fpm-${n}.pid
error_log = ${run}/fpm-${n}.log
log_level = notice
daemonize = no
; > 0, or a graceful stop SIGTERMs the worker before it writes its profile
process_control_timeout = 60s
systemd_interval = 0
emergency_restart_threshold = 0

[${sect}]
user = ${u}
group = ${g}
listen = ${run}/sock/fpm-${n}.sock
listen.owner = ${nu}
listen.group = ${ng}
listen.mode = 0660
pm = static
pm.max_children = 1
pm.max_requests = 0
request_terminate_timeout = 60s
catch_workers_output = yes
EOF
  [[ -n $pf ]] || return 0
  printf '; copied from the live pool [%s] (%s)\n' "$4" "$pf"
  pgo_pool_lines "$pf" "$4" | awk '
    { k = $0; sub(/=.*/, "", k); gsub(/[[:space:]]/, "", k) }
    k ~ /^php_(admin_)?(value|flag)\[[^]]+\]$/ && k !~ /\[error_log\]$/ { print; next }
    k ~ /^env\[[^]]+\]$/ || k == "chdir" || k == "clear_env" || k == "security.limit_extensions" { print }'
}

# The temporary nginx: 127.0.0.1 only, plain HTTP, no cache, no keepalive
# towards PHP (no fastcgi_keep_conn, no upstream), every path under RUN.
# TARGETS: "N<TAB>app<TAB>root<TAB>host<TAB>aliases" lines; the K-th
# (from 0) listens on PORT+K alone, so it is the only server of its port and
# answers whatever Host a request carries (a home page that redirects to a
# host the vhost does not name, e.g. the public name of a proxied origin, is
# still crawled on its own docroot).
# shellcheck disable=SC2016 # $uri, $args, ... are nginx variables
pgo_nginx_conf_text() { # RUN PORT NGX-USER NGX-GROUP TARGETS
  local run=$1 port=$2 nu=$3 ng=$4 n app root host aliases k=0
  cat <<EOF
# setup.sh php-build PGO training (temporary; deleted with ${run})
user ${nu} ${ng};
worker_processes 1;
pid ${run}/nginx.pid;
lock_file ${run}/nginx.lock;
error_log ${run}/nginx/error.log warn;
events { worker_connections 64; }
http {
  types { text/html html; text/css css; application/javascript js; }
  default_type application/octet-stream;
  access_log ${run}/nginx/access.log;
  client_body_temp_path ${run}/nginx/temp/client;
  fastcgi_temp_path ${run}/nginx/temp/fastcgi;
  proxy_temp_path ${run}/nginx/temp/proxy;
  keepalive_timeout 30s;
  server_names_hash_bucket_size 128;
  server_tokens off;
EOF
  while IFS=$'\t' read -r n app root host aliases; do
    [[ -n $n && -n $root && -n $host ]] || continue
    printf '  # %s\n' "$app"
    printf '  server {\n    listen 127.0.0.1:%s;\n    server_name %s%s;\n' "$(( port + k ))" "$host" "${aliases:+ ${aliases//,/ }}"
    k=$((k + 1))
    printf '    root "%s";\n    index index.php index.html;\n' "$root"
    printf '%s\n' \
      '    location ~ /\.(?!well-known) { deny all; }' \
      '    location ~ ^/(internal_data|library|src|install)/ { deny all; }' \
      '    location / { try_files $uri $uri/ /index.php$is_args$args; }' \
      '    location ~ \.php$ {' \
      '      try_files $uri =404;'
    printf '      fastcgi_pass unix:%s/sock/fpm-%s.sock;\n' "$run" "$n"
    printf '%s\n' \
      '      fastcgi_param QUERY_STRING $query_string;' \
      '      fastcgi_param REQUEST_METHOD $request_method;' \
      '      fastcgi_param CONTENT_TYPE $content_type;' \
      '      fastcgi_param CONTENT_LENGTH $content_length;' \
      '      fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;' \
      '      fastcgi_param SCRIPT_NAME $fastcgi_script_name;' \
      '      fastcgi_param REQUEST_URI $request_uri;' \
      '      fastcgi_param DOCUMENT_URI $document_uri;' \
      '      fastcgi_param DOCUMENT_ROOT $document_root;' \
      '      fastcgi_param SERVER_PROTOCOL $server_protocol;' \
      '      fastcgi_param GATEWAY_INTERFACE CGI/1.1;' \
      '      fastcgi_param SERVER_SOFTWARE nginx;' \
      '      fastcgi_param REMOTE_ADDR $remote_addr;' \
      '      fastcgi_param REMOTE_PORT $remote_port;' \
      '      fastcgi_param SERVER_ADDR $server_addr;' \
      '      fastcgi_param SERVER_NAME $host;' \
      '      fastcgi_param SERVER_PORT 443;' \
      '      fastcgi_param HTTPS on;' \
      '      fastcgi_param REQUEST_SCHEME https;' \
      '      fastcgi_param REDIRECT_STATUS 200;' \
      '      fastcgi_param HTTP_PROXY "";' \
      '      fastcgi_read_timeout 70s;' \
      '      fastcgi_buffers 64 16k;' \
      '      fastcgi_max_temp_file_size 0;' \
      '    }' \
      '  }'
  done <<<"$5"
  printf '}\n'
}

# The live conf.d copied into DST byte for byte (the JIT, the [PATH=...]
# sections, file_override and huge_code_pages as production has them),
# except that before PHP 8.5 the zend_extension= line naming opcache.so
# loads OC (the instrumented build's), or the plain module would serve and
# OPcache would go untrained.
pgo_confd_copy() { # SRC-CONFD DST-CONFD [OC]
  local src=$1 dst=$2 oc=${3:-} f
  install -d -m 755 "$dst"
  for f in "$src"/*.ini; do
    [[ -f $f ]] || continue
    if [[ -n $oc ]] && grep -qE '^[[:space:]]*zend_extension[[:space:]]*=.*opcache\.so' "$f"; then
      sed -E "s|^([[:space:]]*zend_extension[[:space:]]*=[[:space:]]*).*opcache\\.so[\"']?[[:space:]]*\$|\\1${oc}|" "$f" > "$dst/${f##*/}"
    else
      cat "$f" > "$dst/${f##*/}"
    fi
    chmod 644 "$dst/${f##*/}"
  done
  return 0
}

# ------------------------------------------------------- processes
# Close every inherited descriptor above 2 (the build lock's fd 9, a
# setup.sh run lock): a temporary master must never keep a lock alive.
pgo_close_fds() {
  local f n
  for f in /proc/"$BASHPID"/fd/*; do
    n=${f##*/}
    [[ $n =~ ^[0-9]+$ ]] && (( n > 2 )) && eval "exec $n>&-" 2>/dev/null
  done
  return 0
}
# Alive and not a zombie.
pgo_alive() { # pid
  local s
  kill -0 "$1" 2>/dev/null || return 1
  s=$(sed -E 's/^.*\) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f1) || s=""
  [[ $s != Z ]]
}
# PID's command line names DIR (a pid file of a run directory is trusted
# only for a process of that run).
pgo_pid_in() { # pid dir
  local c
  c=$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null) || return 1
  [[ $c == *"$2"* ]]
}
pgo_sock_ready() { [[ -S $1 ]]; } # path
pgo_has_worker() { pgrep -P "$1" >/dev/null 2>&1; } # master-pid
# SIGQUIT (graceful: an FPM worker finishes its request and exits, which
# writes its profile), then the process group with TERM, then KILL.
pgo_stop_pid() { # pid wait-seconds
  local p=$1 w=${2:-10} i
  [[ $p =~ ^[1-9][0-9]*$ ]] || return 0
  if pgo_alive "$p"; then
    kill -QUIT "$p" 2>/dev/null || true
    for (( i = 0; i < w * 5; i++ )); do pgo_alive "$p" || break; sleep 0.2; done
    if pgo_alive "$p"; then
      kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true
      for (( i = 0; i < 25; i++ )); do pgo_alive "$p" || break; sleep 0.2; done
      pgo_alive "$p" && { kill -KILL -- "-$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || true; }
    fi
  fi
  wait "$p" 2>/dev/null || true
  return 0
}
# Stop whatever a run directory's pid files name (nginx, FPM masters).
pgo_stop_run_dir() { # dir
  local d=$1 pf pid
  for pf in "$d"/nginx.pid "$d"/fpm-*.pid; do
    [[ -s $pf ]] || continue
    pid=$(cat "$pf" 2>/dev/null || true)
    [[ $pid =~ ^[1-9][0-9]*$ ]] || continue
    pgo_pid_in "$pid" "$d" || continue
    pgo_stop_pid "$pid" 5
  done
  return 0
}
# The trap of the run (EXIT, INT, TERM): nothing of the temporary stack
# outlives it.
pgo_cleanup() {
  [[ -n ${PGO_RUN:-} && -d $PGO_RUN ]] || { PGO_RUN=""; return 0; }
  pgo_stop_run_dir "$PGO_RUN"
  [[ ${PHP_BUILD_KEEP_WORK:-0} == 1 ]] || rm -rf "${PGO_RUN:?}"
  PGO_RUN=""
  return 0
}
# A run killed with SIGKILL (the pass's timeout) leaves its directory and
# maybe its processes: stopped and removed before the next run (the build
# lock serialises every PGO run, so no other one is live).
pgo_cleanup_stale() {
  local d
  for d in "$PGO_RUN_BASE"/setup-php-pgo-*; do
    [[ -d $d && ! -L $d ]] || continue
    [[ $d != "${PGO_RUN:-}" ]] || continue
    pgo_stop_run_dir "$d"
    rm -rf "${d:?}"
  done
  return 0
}

# A base port in 47000-48999 with COUNT free 127.0.0.1 ports from it (ss's
# listening sockets).
pgo_free_port() { # [count]
  local c=${1:-1} p=47000 i j ok used
  [[ $c =~ ^[1-9][0-9]*$ ]] || c=1
  used=$(ss -Htln 2>/dev/null | awk '{ print $4 }' || true)
  for i in 1 2 3 4 5 6 7 8 9 10; do
    p=$(( 47000 + RANDOM % 2000 )); ok=1
    for (( j = 0; j < c; j++ )); do
      if grep -qE "[:.]$(( p + j ))\$" <<<"$used"; then ok=0; break; fi
    done
    (( ok )) && break
  done
  printf '%s' "$p"
}

pgo_nginx_start() {
  local i pid
  rm -f "$PGO_RUN/nginx.pid"
  ( pgo_close_fds
    exec "$NGINX_BIN" -p "$PGO_RUN/nginx/" -c "$PGO_RUN/etc/nginx.conf" -e "$PGO_RUN/nginx/error.log" ) \
    </dev/null >>"$PGO_RUN/nginx/start.out" 2>&1 || return 1
  for i in $(seq 1 50); do
    pid=$(cat "$PGO_RUN/nginx.pid" 2>/dev/null || true)
    [[ $pid =~ ^[1-9][0-9]*$ ]] && pgo_alive "$pid" && return 0
    sleep 0.2
  done
  return 1
}
pgo_nginx_stop() {
  pgo_stop_pid "$(cat "$PGO_RUN/nginx.pid" 2>/dev/null || true)" 10
}

# Start the instrumented master of pool N and wait (30 s at most) for its
# socket and its one worker; then delete the master's early profile file,
# so the worker writes its own.  PHP's error log goes into the pool's own
# directory (prof/N, the pool user's): the worker cannot create files in
# the root-owned run directory.
pgo_fpm_start() { # N INSTR-DIR
  local n=$1 instr=$2 pf=$PGO_RUN/fpm-$1.pid i pid=""
  rm -f "$pf"
  ( pgo_close_fds
    exec env -u NOTIFY_SOCKET LLVM_PROFILE_FILE="$PGO_RUN/prof/$n/fpm-%m.profraw" PHP_INI_SCAN_DIR="$PGO_RUN/etc/conf.d" \
      setsid "$instr/sbin/php-fpm" -c "$PGO_RUN/etc/php.ini" -y "$PGO_RUN/etc/fpm-$n.conf" \
      -d "error_log=$PGO_RUN/prof/$n/php-error.log" -d "opcache.file_cache=" -d "opcache.file_cache_only=0" \
      </dev/null >>"$PGO_RUN/fpm-$n.out" 2>&1 ) &
  for i in $(seq 1 150); do
    pid=$(cat "$pf" 2>/dev/null || true)
    if [[ $pid =~ ^[1-9][0-9]*$ ]] && pgo_alive "$pid" && pgo_sock_ready "$PGO_RUN/sock/fpm-$n.sock" && pgo_has_worker "$pid"; then
      sleep 1
      rm -f "$PGO_RUN/prof/$n/"*.profraw
      return 0
    fi
    sleep 0.2
  done
  say "PGO training: the temporary php-fpm of pool $n did not start: $(tail -n 3 "$PGO_RUN/fpm-$n.log" "$PGO_RUN/fpm-$n.out" 2>/dev/null | tr '\n' ' ')"
  pgo_stop_pid "$pid" 5
  return 1
}
pgo_fpm_stop() { # N
  pgo_stop_pid "$(cat "$PGO_RUN/fpm-$1.pid" 2>/dev/null || true)" 90
}

# ------------------------------------------------------------ the crawl
pgo_curl() {
  curl -sS --max-time "$PGO_REQ_TIMEOUT" --connect-timeout 2 -A "$PGO_UA" "$@"
}
# One GET for discovery (decoded, so links can be read).  Prints
# "CODE REDIRECT-URL".
pgo_fetch() { # host path out
  pgo_curl --compressed -H "Host: $1" -o "$3" -w '%{http_code} %{redirect_url}' \
    "http://127.0.0.1:${PGO_TPORT:-$PGO_PORT}$2" 2>>"$PGO_RUN/crawl/curl.err" || true
}

# The crawl list of one target in OUT: the home page (after at most two
# redirects; one to another host, such as a server_name alias or the public
# name of a proxied origin, switches the Host header: the target's own port
# still reaches its docroot), its same-site links, and the links of up to
# PGO_DISCOVER_PAGES of those pages, within PGO_DISCOVER_SECONDS.  Prints
# the Host the site answers to.
pgo_discover() { # host out
  local host=$1 out=$2 d=$PGO_RUN/crawl deadline r code loc rh start=/ i=0 p
  local -a l1=()
  deadline=$(( SECONDS + PGO_DISCOVER_SECONDS ))
  r=$(pgo_fetch "$host" / "$d/page.html"); code=${r%% *}; loc=${r#* }
  for i in 1 2; do
    [[ $code == 30[1278] && -n $loc && $loc != "$code" ]] || break
    rh=$(pgo_url_host "$loc")
    if [[ -n $rh && ${rh,,} != "${host,,}" ]]; then
      [[ $rh =~ ^[A-Za-z0-9.-]+$ && ! $rh =~ ^[0-9.]+$ ]] || break
      host=$rh
    fi
    start=$(pgo_url_path "$loc")
    pgo_url_ok "$start" || { start=/; break; }
    r=$(pgo_fetch "$host" "$start" "$d/page.html"); code=${r%% *}; loc=${r#* }
  done
  i=0
  {
    printf '%s\n' "$start"
    if [[ $code == 2* ]]; then pgo_links "$host" < "$d/page.html"; fi
  } > "$d/level1"
  : > "$d/level2"
  if [[ $code == 2* ]]; then
    mapfile -t l1 < <(pgo_url_list < "$d/level1")
    for p in "${l1[@]}"; do
      (( SECONDS < deadline && i < PGO_DISCOVER_PAGES )) || break
      [[ $p == / || $p == "$start" ]] && continue
      i=$((i + 1))
      r=$(pgo_fetch "$host" "$p" "$d/page.html")
      [[ ${r%% *} == 2* ]] && pgo_links "$host" < "$d/page.html" >> "$d/level2"
    done
  fi
  cat "$d/level1" "$d/level2" | pgo_url_list > "$out"
  rm -f "$d/page.html"
  printf '%s' "$host"
}

# "n 2xx 3xx 4xx failed streak" of a curl -w '%{http_code}\n' file
# (failed: 5xx or no answer; streak: failed or 4xx answers in a row,
# continuing STREAK).
pgo_code_stats() { # file streak
  awk -v s="${2:-0}" '
    { n++; c = substr($1, 1, 1)
      if (c == "2") { c2++; s = 0 } else if (c == "3") { c3++; s = 0 }
      else { s++; if (c == "4") c4++; else c5++ } }
    END { printf "%d %d %d %d %d %d\n", n, c2, c3, c4, c5, s }' "$1" 2>/dev/null || printf '0 0 0 0 0 %s\n' "${2:-0}"
}

# Request the target's URLs in shuffled rounds over one keepalive
# connection to nginx (concurrency 1) until SECONDS have passed.  Adds to
# PGO_OK / PGO_TOTAL.  A target that fails (more than half of 40 or more
# requests 5xx, or 20 failed answers in a row) is given up: the app does not
# run in this context; the last PHP errors go to the log.
pgo_crawl() { # host urls-file seconds tag pool-N
  local host=$1 urls=$2 secs=$3 tag=$4 n=$5 end left cfg codes pid
  local tn=0 t2=0 t3=0 t4=0 t5=0 streak=0 bn b2 b3 b4 b5 bs aborted="" u
  end=$(( SECONDS + secs ))
  cfg=$PGO_RUN/crawl/$tag.cfg; codes=$PGO_RUN/crawl/$tag.codes
  while (( SECONDS < end )) && [[ -z $aborted ]]; do
    shuf "$urls" 2>/dev/null | while IFS= read -r u; do
      printf 'url = "http://127.0.0.1:%s%s"\noutput = "/dev/null"\n' "${PGO_TPORT:-$PGO_PORT}" "$u"
    done > "$cfg"
    [[ -s $cfg ]] || break
    left=$(( end - SECONDS )); (( left > 0 )) || break
    : > "$codes"
    timeout "$left" curl -sS --max-time "$PGO_REQ_TIMEOUT" --connect-timeout 2 -A "$PGO_UA" \
      -H "Host: $host" -H 'Accept-Encoding: gzip' -w '%{http_code}\n' -K "$cfg" \
      > "$codes" 2>>"$PGO_RUN/crawl/curl.err" &
    pid=$!
    while pgo_alive "$pid"; do
      sleep 0.2
      read -r bn b2 b3 b4 b5 bs <<<"$(pgo_code_stats "$codes" "$streak")"
      if pgo_crawl_failing $(( tn + bn )) $(( t5 + b5 )) "$bs"; then
        kill "$pid" 2>/dev/null || true
        aborted=1
        break
      fi
    done
    wait "$pid" 2>/dev/null || true
    read -r bn b2 b3 b4 b5 bs <<<"$(pgo_code_stats "$codes" "$streak")"
    tn=$(( tn + bn )); t2=$(( t2 + b2 )); t3=$(( t3 + b3 )); t4=$(( t4 + b4 )); t5=$(( t5 + b5 )); streak=$bs
    pgo_crawl_failing "$tn" "$t5" "$streak" && aborted=1
    (( bn > 0 )) || break
  done
  PGO_OK=$(( PGO_OK + t2 )); PGO_TOTAL=$(( PGO_TOTAL + tn ))
  say "PGO training: ${tag#t*-} $host: $tn requests ($t2 2xx, $t3 3xx, $t4 4xx, $t5 5xx or no answer) in ${secs} s${aborted:+; given up (the site fails in this context)}"
  if [[ -n $aborted ]]; then
    tail -n 5 "$PGO_RUN/prof/$n/php-error.log" 2>/dev/null | sed 's/^/  php: /' >&2 || true
  fi
  return 0
}
pgo_crawl_failing() { # total failed streak
  (( $1 >= PGO_ABORT_AFTER && $2 * 2 > $1 )) && return 0
  (( $3 >= PGO_ABORT_STREAK ))
}

# ------------------------------------------------------- live traffic (1.22.50)
# What real visitors request, read without touching the live stack, so a
# host with several sites (or several applications) trains on its own mix
# instead of an even crawl of each home page's links:
#   - the guest page caches (every fastcgi_cache_path in the nginx tree):
#     each entry's KEY line carries "|host|port|/uri|" (every managed key
#     has that order), written by a visitor's request within the cache's
#     inactive window;
#   - the vhost's own access log, when the operator turned one on
#     (access_log is off in the managed tree): GET requests answered 2xx,
#     counted, so the hottest URLs repeat most.
# The URLs pass the same guest filters as the crawl (pgo_url_ok); the time
# each site trains follows its share of the live hits when every site has
# some, else the application weights.  PHP_BUILD_PGO_LIVE=0 turns it off.
PGO_LIVE=${PHP_BUILD_PGO_LIVE:-1}
# Cache entries read per cache directory (newest first) and access log lines
# read per log (the last ones).
PGO_LIVE_FILES=${PHP_BUILD_PGO_LIVE_FILES:-20000}
PGO_LIVE_LOG_LINES=${PHP_BUILD_PGO_LIVE_LOG_LINES:-200000}
# The most a live URL repeats in the crawl list (the hottest one).
PGO_LIVE_MAX_REPEAT=10

# The fastcgi cache directories of the nginx tree.
pgo_live_cache_dirs() {
  local d
  grep -rhoE '^[[:space:]]*fastcgi_cache_path[[:space:]]+[^[:space:];]+' "$PGO_NGINX_DIR" --include='*.conf' 2>/dev/null \
    | awk '{ print $2 }' | sort -u | while IFS= read -r d; do
      [[ $d == /* && -d $d && ! -L $d ]] && printf '%s\n' "$d"
    done
  return 0
}

# Paths in the cache keys of HOSTS (comma-separated, any case), one per
# cache entry.
pgo_live_cache_paths() { # hosts
  local d
  while IFS= read -r d; do
    find "$d" -xdev -type f -printf '%T@\t%h/%f\n' 2>/dev/null \
      | sort -rn -k1,1 | head -n "$PGO_LIVE_FILES" | cut -f2- \
      | tr '\n' '\0' | xargs -0 -r grep -a -m1 -h '^KEY: ' 2>/dev/null \
      | awk -F'|' -v hs="${1,,}" '
          BEGIN { n = split(hs, a, ","); for (i = 1; i <= n; i++) if (a[i] != "") want[a[i]] = 1 }
          { for (i = 1; i < NF - 1; i++)
              if ((tolower($i) in want) && $(i + 1) ~ /^[0-9]*$/ && substr($(i + 2), 1, 1) == "/") { print $(i + 2); break } }'
  done < <(pgo_live_cache_dirs)
  return 0
}

# The vhost files of a document root.
pgo_live_vhosts() { # root
  local f r
  for f in "$PGO_NGINX_DIR"/conf.d/*.conf; do
    [[ -f $f ]] || continue
    r=$(awk '/^[[:space:]]*root[[:space:]]+/ { sub(/^[[:space:]]*root[[:space:]]+/, ""); sub(/;.*/, ""); sub(/\/+$/, ""); print; exit }' "$f" 2>/dev/null)
    [[ -n $r && $r == "${1%/}" ]] && printf '%s\n' "$f"
  done
  return 0
}

# Paths of the 2xx GET requests in the access logs the vhost files name
# (not off, not syslog:; combined-style "GET /path HTTP/x" STATUS).
pgo_live_log_paths() { # root
  local f l
  while IFS= read -r f; do
    grep -hoE '^[[:space:]]*access_log[[:space:]]+[^[:space:];]+' "$f" 2>/dev/null | awk '{ print $2 }'
  done < <(pgo_live_vhosts "$1") | sort -u | while IFS= read -r l; do
    [[ $l == /* && -f $l && ! -L $l ]] || continue
    tail -n "$PGO_LIVE_LOG_LINES" "$l" 2>/dev/null \
      | awk 'match($0, /"GET [^ "]+ HTTP\/[0-9.]+" 2[0-9][0-9] /) {
               r = substr($0, RSTART + 5, RLENGTH - 5); sub(/ HTTP\/.*/, "", r); print r }'
  done
  return 0
}

# "COUNT<TAB>PATH" of a target's live URLs in OUT, hottest first, at most
# PGO_MAX_URLS, guest-safe only.  Prints the hits they add up to (0: none).
pgo_live_urls() { # root hosts out
  local c p n=0 hits=0
  : > "$3"
  (( PGO_LIVE )) || { printf '0'; return 0; }
  while read -r c p; do
    (( n < PGO_MAX_URLS )) || break
    [[ $c =~ ^[0-9]+$ ]] || continue
    pgo_url_ok "$p" || continue
    printf '%s\t%s\n' "$c" "$p" >> "$3"
    n=$((n + 1)); hits=$((hits + c))
  done < <({ pgo_live_cache_paths "$2"; pgo_live_log_paths "$1"; } | sort | uniq -c | sort -s -rn -k1,1)
  printf '%s' "$hits"
}

# The crawl list from a live file (each URL repeated 1..PGO_LIVE_MAX_REPEAT
# times by its share of the hottest URL's hits) and the discovered URLs the
# live file lacks (once each).
pgo_live_merge() { # live crawl-urls
  local max
  max=$(head -n 1 "$1" 2>/dev/null | cut -f1)
  [[ $max =~ ^[1-9][0-9]*$ ]] || max=1
  awk -F'\t' -v m="$max" -v r="$PGO_LIVE_MAX_REPEAT" '
    NR == FNR { k = 1 + int((r - 1) * $1 / m); for (j = 0; j < k; j++) print $2; seen[$2] = 1; next }
    !($0 in seen) { print }' "$1" "$2"
}

pgo_why() { printf '%s\n' "$*" > "$PGO_OUT/why"; } # line
# The one-line reason of the last pgo_train (status 1 or 2).
pgo_train_why() { # out
  local w=""
  [[ -s $1/why ]] && w=$(head -n 1 "$1/why")
  printf '%s' "${w:-the training stack failed (see the log)}"
}

# Train the instrumented build INSTR (sbin/php-fpm, lib/opcache.so before
# 8.5) on TARGETS (lib/php-build.sh php_build_pgo_targets: "app<TAB>root
# <TAB>host<TAB>pool-file<TAB>pool-section<TAB>aliases" lines).  Raw
# profiles land in OUT/prof/<pool>/, the counts in OUT/summary.
#   0  profiles written and at least PGO_MIN_OK 2xx PHP answers
#   2  too thin (fewer answers)
#   4  no answer: not one 2xx from any site (every home page redirected
#      away or failed: e.g. a WordPress before its installer ran)
#   1  the stack did not work (nginx or every FPM failed, no profile)
pgo_train() { # X.Y INSTR TARGETS OUT
  local ver=$1 instr=$2 targets=$3 out=$4 app root host pf sect aliases key n=0 i k t0 nu ng
  local port tries sumw=0 share oc="" got=0 started=0 tag h list
  local livew=0 live_all=1 lv
  local -a T_LIVE=()
  local -A pool_n=()
  local -a T_APP=() T_ROOT=() T_HOST=() T_POOL=() T_ALIAS=() P_FILE=() P_SECT=()
  PGO_OUT=$out PGO_OK=0 PGO_TOTAL=0 PGO_APPS="" PGO_LIVE_SITES=0
  install -d -m 700 "$out" "$out/prof"
  rm -f "$out/why" "$out/summary"
  t0=$SECONDS
  while IFS=$'\t' read -r app root host pf sect aliases; do
    [[ -n $app && -n $root && -n $host ]] || continue
    if [[ ! $root =~ ^/[A-Za-z0-9._/@+-]*$ || ! -d $root || ! $host =~ ^[A-Za-z0-9.-]+$ ]]; then
      say "PGO training: $app $root ($host) skipped (not a plain path and host name)"
      continue
    fi
    [[ $pf == - ]] && pf=""
    [[ -n $sect ]] || sect=www
    key="$pf|$sect"
    if [[ -z ${pool_n[$key]:-} ]]; then
      n=$((n + 1)); pool_n[$key]=$n; P_FILE[n]=$pf; P_SECT[n]=$sect
    fi
    T_APP+=("$app"); T_ROOT+=("$root"); T_HOST+=("$host"); T_POOL+=("${pool_n[$key]}"); T_ALIAS+=("${aliases:-}")
    sumw=$(( sumw + $(pgo_weight "$app") ))
  done <<<"$targets"
  if (( ${#T_APP[@]} == 0 )); then pgo_why "no trainable PHP site"; return 2; fi
  PGO_RUN=$(mktemp -d "$PGO_RUN_BASE/setup-php-pgo-$ver.XXXXXX" 2>/dev/null) || { PGO_RUN=""; pgo_why "cannot create a run directory in $PGO_RUN_BASE"; return 1; }
  chmod 711 "$PGO_RUN"
  install -d -m 711 "$PGO_RUN/etc" "$PGO_RUN/sock" "$PGO_RUN/prof" "$PGO_RUN/nginx"
  install -d -m 700 "$PGO_RUN/crawl" "$PGO_RUN/nginx/temp"
  if ! install -m 644 "$PHP_ETC/$ver/fpm/php.ini" "$PGO_RUN/etc/php.ini" 2>/dev/null; then
    pgo_why "no $PHP_ETC/$ver/fpm/php.ini to train with"; pgo_cleanup; return 1
  fi
  [[ -f $instr/lib/opcache.so ]] && oc=$instr/lib/opcache.so
  pgo_confd_copy "$PHP_ETC/$ver/fpm/conf.d" "$PGO_RUN/etc/conf.d" "$oc"
  read -r nu ng <<<"$(pgo_nginx_user)"
  for (( i = 1; i <= n; i++ )); do
    read -r k _ <<<"$(pgo_pool_user "${P_FILE[i]}" "${P_SECT[i]}")"
    install -d -m 700 "$PGO_RUN/prof/$i"
    chown "$(pgo_pool_user "${P_FILE[i]}" "${P_SECT[i]}" | tr ' ' ':')" "$PGO_RUN/prof/$i" \
      || say "PGO training: cannot give pool $i's profile directory to $k"
    pgo_fpm_conf_text "$PGO_RUN" "$i" "${P_FILE[i]}" "${P_SECT[i]}" "$nu" "$ng" > "$PGO_RUN/etc/fpm-$i.conf"
    chmod 644 "$PGO_RUN/etc/fpm-$i.conf"
  done
  # Live traffic first (read-only): with hits for every site the time split
  # follows them; otherwise the application weights stand.
  for (( i = 0; i < ${#T_APP[@]}; i++ )); do
    lv=$(pgo_live_urls "${T_ROOT[i]}" "${T_HOST[i]}${T_ALIAS[i]:+,${T_ALIAS[i]}}" "$PGO_RUN/crawl/live-$i")
    [[ $lv =~ ^[0-9]+$ ]] || lv=0
    T_LIVE[i]=$lv
    livew=$(( livew + lv ))
    (( lv > 0 )) || live_all=0
  done
  (( livew > 0 )) || live_all=0
  list=""
  for (( i = 0; i < ${#T_APP[@]}; i++ )); do
    list+="${T_POOL[i]}"$'\t'"${T_APP[i]}"$'\t'"${T_ROOT[i]}"$'\t'"${T_HOST[i]}"$'\t'"${T_ALIAS[i]}"$'\n'
  done
  started=0
  for tries in 1 2 3 4 5; do
    PGO_PORT=$(pgo_free_port "${#T_APP[@]}")
    pgo_nginx_conf_text "$PGO_RUN" "$PGO_PORT" "$nu" "$ng" "$list" > "$PGO_RUN/etc/nginx.conf"
    chmod 644 "$PGO_RUN/etc/nginx.conf"
    if pgo_nginx_start; then started=1; break; fi
    say "PGO training: nginx did not start on 127.0.0.1:$PGO_PORT (try $tries): $(tail -n 1 "$PGO_RUN/nginx/error.log" 2>/dev/null)"
  done
  if (( ! started )); then
    pgo_why "the temporary nginx did not start: $(tail -n 1 "$PGO_RUN/nginx/error.log" 2>/dev/null)"
    pgo_cleanup; return 1
  fi
  say "PGO training: nginx on 127.0.0.1:$PGO_PORT-$(( PGO_PORT + ${#T_APP[@]} - 1 )), $n php-fpm pool(s), ${#T_APP[@]} site(s), ${PGO_TRAIN_SECONDS} s crawl"
  started=0
  for (( k = 1; k <= n; k++ )); do
    if ! pgo_fpm_start "$k" "$instr"; then continue; fi
    started=$((started + 1))
    for (( i = 0; i < ${#T_APP[@]}; i++ )); do
      (( T_POOL[i] == k )) || continue
      if (( live_all )); then
        share=$(( PGO_TRAIN_SECONDS * T_LIVE[i] / livew ))
      else
        share=$(( PGO_TRAIN_SECONDS * $(pgo_weight "${T_APP[i]}") / sumw ))
      fi
      (( share >= PGO_MIN_SHARE )) || share=$PGO_MIN_SHARE
      tag="t$i-${T_APP[i]}"
      PGO_TPORT=$(( PGO_PORT + i ))
      h=$(pgo_discover "${T_HOST[i]}" "$PGO_RUN/crawl/$tag.urls")
      if [[ -s $PGO_RUN/crawl/live-$i ]]; then
        pgo_live_merge "$PGO_RUN/crawl/live-$i" "$PGO_RUN/crawl/$tag.urls" > "$PGO_RUN/crawl/$tag.mix"
        say "PGO training: ${T_APP[i]} $h: $(wc -l < "$PGO_RUN/crawl/live-$i") live URLs (${T_LIVE[i]} hits) + $(wc -l < "$PGO_RUN/crawl/$tag.urls") crawled, ${share} s"
        mv -f "$PGO_RUN/crawl/$tag.mix" "$PGO_RUN/crawl/$tag.urls"
        PGO_LIVE_SITES=$(( PGO_LIVE_SITES + 1 ))
      else
        say "PGO training: ${T_APP[i]} $h: $(wc -l < "$PGO_RUN/crawl/$tag.urls") URLs, ${share} s"
      fi
      pgo_crawl "$h" "$PGO_RUN/crawl/$tag.urls" "$share" "$tag" "$k"
      PGO_APPS+="${PGO_APPS:+,}${T_APP[i]}:$h"
    done
    pgo_fpm_stop "$k"
    install -d -m 700 "$out/prof/$k"
    for pf in "$PGO_RUN/prof/$k"/*.profraw; do
      [[ -s $pf ]] || continue
      cp "$pf" "$out/prof/$k/" && got=$((got + 1))
    done
  done
  pgo_nginx_stop
  {
    printf 'apps=%s\n' "$PGO_APPS"
    printf 'requests=%s/%s\n' "$PGO_OK" "$PGO_TOTAL"
    printf 'seconds=%s\n' "$(( SECONDS - t0 ))"
    printf 'pools=%s\n' "$n"
    printf 'live=%s/%s\n' "$PGO_LIVE_SITES" "${#T_APP[@]}"
    printf 'profiles=%s\n' "$got"
  } > "$out/summary"
  say "PGO training: $PGO_OK of $PGO_TOTAL requests answered 2xx; $got raw profile(s); live traffic for $PGO_LIVE_SITES of ${#T_APP[@]} site(s)"
  pgo_cleanup
  if (( started == 0 )); then pgo_why "no temporary php-fpm started (see the log)"; return 1; fi
  if (( PGO_OK == 0 )); then pgo_why "no site answered a PHP page with 2xx ($PGO_TOTAL requests: redirects or errors only; see the log)"; return 4; fi
  if (( got == 0 )); then pgo_why "no profile written by the instrumented php-fpm"; return 1; fi
  if (( PGO_OK < PGO_MIN_OK )); then pgo_why "only $PGO_OK PHP pages answered 2xx (need $PGO_MIN_OK)"; return 2; fi
  return 0
}

# A key of a pgo_train summary.
pgo_summary_get() { # out key
  awk -F= -v k="$2" '$1 == k { print substr($0, length(k) + 2); exit }' "$1/summary" 2>/dev/null || true
}
