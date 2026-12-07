#!/usr/bin/env bash
# Return a disposable audit host to the state recorded in a baseline manifest
# (host-manifest.sh) taken before the run.  Destructive by design: it purges
# every package the run added and deletes the web roots, databases, service
# configuration and setup.sh state.
#
# Usage: restore-baseline.sh BASELINE_MANIFEST [SETUP_SH]
#   SETUP_SH   path to setup.sh; when given, `--purge all` runs first so the
#              recorded original settings (sysctl, limits, governor, hostname,
#              timezone, crontab) are put back before the packages go.
# The script prints a compare-manifest.sh summary at the end; an empty package
# delta and no changed /etc files means the host is back at the baseline.
set -Euo pipefail
export LC_ALL=C DEBIAN_FRONTEND=noninteractive
BASE=${1:?baseline manifest}
SETUP=${2:-}
# Absolute: the purge below runs from $WORK.
[[ -n $SETUP && $SETUP != /* ]] && SETUP=$PWD/$SETUP
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
WORK=$(mktemp -d /tmp/restore-baseline.XXXXXX)
[[ -r $BASE ]] || { echo "baseline manifest not readable: $BASE" >&2; exit 1; }

# The audit tooling's own /etc/hosts line goes first: --purge restores the
# recorded original byte for byte only when nothing but the 127.0.1.1 (and
# blank) lines changed, and a line still present here sent it down the merge
# path, which kept cloud-init's extra blank line (one byte of drift per cycle).
sed -i '/# audit$/d' /etc/hosts

if [[ -n $SETUP && -r $SETUP ]]; then
  echo "== setup.sh --purge all"
  # From $WORK: setup.sh writes its setup_<stamp>.log run log to the current
  # directory, and the caller's home kept one per restore.
  # Stop when the purge fails: the steps below delete setup.sh's state, and
  # with it the originals (hostname, sysctl, ufw) a later purge restores.
  # 1.22.4: a purge refused on Ubuntu 24.04 was ignored and the host kept
  # the run's hostname and settings.  RESTORE_IGNORE_PURGE=1 goes on anyway.
  if ! ( cd "$WORK" && bash "$SETUP" --purge all ) > "$WORK/purge.log" 2>&1; then
    echo "purge failed (see $WORK/purge.log):"
    grep -E '\[(FAIL|ERROR)\]' "$WORK/purge.log" | tail -n 3
    [[ ${RESTORE_IGNORE_PURGE:-0} == 1 ]] || { echo "stopping before anything else is removed (RESTORE_IGNORE_PURGE=1 continues)"; exit 1; }
  fi
fi

echo "== packages"
bash "$HERE/host-manifest.sh" > "$WORK/current.txt" 2>&1
bash "$HERE/compare-manifest.sh" "$BASE" "$WORK/current.txt" > "$WORK/delta.md" 2>&1
ADDED=$(sed -n 's/^- Added: //p' "$WORK/delta.md" | head -n1 | tr ' ' '\n' | sed '/^$/d; /^none$/d')
# A package the baseline already had but the run upgraded (libc6, locales)
# shows up in the delta as added and removed.  Purging it would make apt
# refuse the whole transaction, so only names absent from the baseline go.
BASE_NAMES=$(awk -F'\t' '/^== packages ==/{p=1; next} /^== /{p=0} p && NF {print $1}' "$BASE")
ADDED=$(printf '%s\n' "$ADDED" | grep -vxFf <(printf '%s\n' "$BASE_NAMES") || true)
# Kernel packages are never purged: a kernel that unattended-upgrades added
# during the run carries the linux-generic metapackages with it, and purging
# it left the host without them (1.21.68).  A newer kernel is upstream drift.
KERNEL_RE='^linux-(image|modules|modules-extra|main-modules|headers|generic|image-generic|headers-generic)(-|$)'
ADDED=$(printf '%s\n' "$ADDED" | grep -vE "$KERNEL_RE" || true)
echo "added packages: $(printf '%s\n' "$ADDED" | sed '/^$/d' | wc -l)"
for unit in nginx mariadb valkey-server elasticsearch 'php*-fpm' sysstat smartmontools; do
  systemctl stop "$unit" >/dev/null 2>&1 || true
done
if [[ -n $ADDED ]]; then
  # shellcheck disable=SC2086
  apt-get purge -y $ADDED > "$WORK/apt-purge.log" 2>&1 || echo "apt purge reported an error (see $WORK/apt-purge.log)"
fi
# Dependencies the purge orphaned, but only names the baseline never had: a
# blanket autoremove also purged baseline packages that were auto-installed
# and merely unused on the pristine host.  Repeat while purging orphans more.
for _ in 1 2 3 4 5; do
  orphans=$(apt-get -s autoremove 2>/dev/null | awk '$1 == "Remv" { print $2 }' \
            | grep -vxFf <(printf '%s\n' "$BASE_NAMES") | grep -vE "$KERNEL_RE" || true)
  [[ -n $orphans ]] || break
  # shellcheck disable=SC2086
  apt-get purge -y $orphans >> "$WORK/apt-purge.log" 2>&1 || break
done

echo "== repositories and keys"
rm -f /etc/apt/sources.list.d/nginx.list /etc/apt/sources.list.d/nginx.sources \
      /etc/apt/sources.list.d/elastic-*.list /etc/apt/sources.list.d/elastic-*.sources \
      /etc/apt/sources.list.d/nodesource.sources /etc/apt/sources.list.d/nodesource.list \
      /etc/apt/sources.list.d/mariadb.list /etc/apt/sources.list.d/mariadb.sources \
      /etc/apt/sources.list.d/valkey.list \
      /etc/apt/sources.list.d/lst_debian_repo.list
rm -f /usr/share/keyrings/nginx-signing.gpg /usr/share/keyrings/elasticsearch-keyring.gpg \
      /usr/share/keyrings/nodesource.gpg /etc/apt/keyrings/nginx* /etc/apt/keyrings/elastic* \
      /etc/apt/keyrings/nodesource* /etc/apt/preferences.d/nginx* \
      /etc/apt/preferences.d/nodejs* /etc/apt/preferences.d/nodesource* \
      /usr/share/keyrings/lst-debian.gpg
apt-get update > "$WORK/apt-update.log" 2>&1 || true
apt-get clean

echo "== service trees, data and state"
# In case --purge did not run or failed: the PHP builds, their source and
# library cache and the apt.llvm.org source.
rm -f /etc/apt/sources.list.d/setup-llvm.sources /etc/apt/preferences.d/setup-llvm.pref /etc/apt/keyrings/setup-llvm.asc
rm -rf /usr/local/lib/setup-php /var/cache/setup-php-build /opt/setup-llvm
# The nginx build and the nginx A/B arms.
rm -f /run/systemd/system/nginx.service.d/zz-bench-nginx.conf /etc/nginx/nginx-bench-src.conf
rm -rf /usr/local/lib/setup-nginx /var/cache/setup-nginx-build /opt/nginx-*
# Our own units (same names as the packages' units, in /etc), the shared
# build units, links outside dpkg, the apt pin, the build backups.
for u in nginx.service valkey-server.service valkey.service setup-build-refresh.timer \
         setup-build-refresh.service setup-build-cpu.service setup-nginx-build.service \
         setup-valkey-build.service; do
  systemctl disable --now "$u" >/dev/null 2>&1 || true
done
for u in /etc/systemd/system/php*-fpm.service; do
  [[ -f $u ]] || continue
  systemctl disable --now "${u##*/}" >/dev/null 2>&1 || true
done
systemctl stop 'setup-php-build@*.service' >/dev/null 2>&1 || true
rm -f /etc/systemd/system/nginx.service /etc/systemd/system/valkey-server.service \
      /etc/systemd/system/valkey.service /etc/systemd/system/php*-fpm.service \
      /etc/systemd/system/setup-build-*.service /etc/systemd/system/setup-build-*.timer \
      /etc/systemd/system/setup-php-build@.service /etc/systemd/system/setup-nginx-build.service \
      /etc/systemd/system/setup-valkey-build.service \
      /etc/systemd/system/multi-user.target.wants/{nginx,valkey-server}.service \
      /etc/systemd/system/multi-user.target.wants/php*-fpm.service \
      /etc/systemd/system/timers.target.wants/setup-build-refresh.timer \
      /etc/apt/preferences.d/setup-source-builds /usr/sbin/policy-rc.d.setup \
      /usr/local/sbin/nginx /usr/local/sbin/php-fpm* /usr/local/bin/php* \
      /usr/local/bin/valkey-* /run/setup-build.lock \
      /run/setup-build-cpu.attempts
for l in /usr/bin/php /usr/bin/php[0-9]*; do
  [[ -L $l ]] && ! dpkg -S "$l" >/dev/null 2>&1 && rm -f "$l"
done
rm -rf /usr/local/lib/setup-php /usr/local/lib/setup-valkey /var/backups/setup-1.22 \
       /var/lib/php /var/cache/nginx
# The Valkey build, the Valkey/nginx/Elasticsearch A/B arms and their
# sources.
rm -f /run/systemd/system/valkey-server.service.d/zz-bench-valkey.conf \
      /run/systemd/system/elasticsearch.service.d/zz-lean.conf
# Centrifugo (1.22.48): --purge centrifugo keeps /etc/centrifugo (the
# secrets), the credentials file, the user and the download cache on
# purpose so a reinstall serves with the same secrets; an audit host goes
# back to the baseline, so all of it goes here, with the bench arms
# (tests/bench-centrifugo: the Go toolchain, the source builds, the
# runtime arm drop-in) and the PGO training leftovers.
systemctl disable --now centrifugo.service >/dev/null 2>&1 || true
rm -rf /run/systemd/system/centrifugo.service.d
rm -f /etc/systemd/system/centrifugo.service /etc/systemd/system/multi-user.target.wants/centrifugo.service \
      /usr/local/bin/centrifugo /etc/default/centrifugo /root/centrifugo-credentials.txt
rm -rf /usr/local/lib/setup-centrifugo /var/cache/setup-centrifugo /etc/centrifugo \
       /opt/centrifugo-arms /opt/go-bench /run/setup-php-pgo-*
# Anubis (1.22.51), in case --purge did not run: the unit, build, key, run
# directory, verdict cache and the system user and group.
systemctl disable --now anubis.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/anubis.service /etc/systemd/system/multi-user.target.wants/anubis.service
rm -rf /usr/local/lib/setup-anubis /var/cache/setup-anubis /etc/anubis /run/anubis /home/anubis_cache \
       /root/anubis-dev
id anubis >/dev/null 2>&1 && userdel anubis >/dev/null 2>&1 || true
getent group anubis >/dev/null && groupdel anubis >/dev/null 2>&1 || true
rm -rf /usr/local/lib/setup-valkey /var/cache/setup-valkey-build /opt/valkey-* /opt/nginx-* /opt/es-lean \
       /etc/elasticsearch-lean /var/lib/es-lean /var/tmp/es-exp \
       /etc/nginx-ng \
       /root/vk-proto /root/ng-proto /root/nginx-proto /root/es-dl /root/ng-test.conf
id lsadm >/dev/null 2>&1 && userdel lsadm >/dev/null 2>&1 || true
rm -rf /var/www /etc/nginx /etc/php /etc/mysql /etc/valkey /etc/redis /etc/elasticsearch \
       /var/lib/setup.sh /var/lib/mysql /var/lib/mariadb /var/lib/valkey /var/lib/redis /var/lib/elasticsearch \
       /var/lib/php /var/cache/php /var/cache/nginx /var/log/nginx /var/log/mysql /var/log/valkey \
       /var/log/elasticsearch /var/log/php* /var/log/setup-*.md /var/log/sysstat \
       /home/nginx_cache /home/nginx_cache_chev /home/proxy_cache /home/proxy_cdn /home/xf_proxy_cache \
       /run/php /usr/share/elasticsearch /opt/stress-node /var/lib/stress-site /var/lib/tls-arms-bench \
       /etc/stress-site-config.json /etc/systemd/system/stress-node.service
rm -rf /etc/systemd/system/nginx.service.d /etc/systemd/system/mariadb.service.d \
       /etc/systemd/system/valkey-server.service.d /etc/systemd/system/elasticsearch.service.d \
       /etc/systemd/system/php*-fpm.service.d /etc/systemd/system/setup-cpu-governor.service \
       /etc/systemd/system/multi-user.target.wants/setup-cpu-governor.service \
       /etc/systemd/system/setup-*.service /etc/systemd/system/setup-*.timer \
       /etc/systemd/system/*.wants/setup-*
rm -f /usr/local/bin/wp /usr/local/bin/mysqlbkup.sh /usr/local/bin/setup-*.sh \
      /etc/sysctl.d/99-elasticsearch.conf /etc/sysctl.d/90-setup-*.conf /etc/sysctl.d/99-setup-*.conf \
      /etc/modules-load.d/setup-*.conf /etc/security/limits.d/*setup*.conf \
      /etc/default/setup-tuning /etc/default/cpufrequtils /etc/logrotate.d/setup-* \
      /etc/apparmor.d/local/usr.sbin.mariadbd /etc/udev/rules.d/*setup*.rules \
      /etc/tmpfiles.d/setup-*.conf /etc/cron.d/setup-*
rm -f /etc/mysqlbkup.cnf /etc/mysqlbkup.config
# Written by the nginx package's maintainer script (needrestart override),
# not owned by the package, so a purge leaves it.
rm -f /etc/needrestart/conf.d/nginx.conf
rm -rf /root/mysqltuner.pl /root/tools/mysqlbackup-master
rmdir /root/tools 2>/dev/null || true
# Audit-only leftovers: perf(1) symbol cache and the load generator the
# benchmark scripts install.
rm -rf /root/.debug /usr/local/bin/oha /usr/local/bin/wrk
# top(1) creates ~/.config/procps; MariaDB's postinst creates
# /var/lib/mysql-files (secure_file_priv), which the package purge leaves.
for h in /root /home/*; do rmdir "$h/.config/procps" "$h/.config" 2>/dev/null || true; done
rm -rf /var/lib/mysql-files
rm -rf /tmp/php-config.* /tmp/php-install.* /tmp/hsperfdata_root /tmp/node-compile-cache
find /tmp -maxdepth 1 \( -name 'sess_*' -o -name 'setup-optimize*' -o -name 'nginx-*' -o-name 'php-upgrade*' \) \
  -exec rm -rf {} + 2>/dev/null || true
sed -i '/# audit$/d' /etc/hosts
# `--basic swap=` creates /swapfile and `--purge` keeps it on purpose (turning
# swap off can OOM a live host).  The disposable audit host gets it removed
# when the baseline host had no /swapfile: swapoff, the fstab line, the file.
if [[ -f /swapfile ]] && ! awk '/^== swap/{f=1; next} /^== /{f=0} f' "$BASE" | grep -q '/swapfile'; then
  swapoff /swapfile 2>/dev/null || true
  sed -i '\#^/swapfile[[:space:]]#d' /etc/fstab
  rm -f /swapfile
  echo "removed /swapfile and its fstab line (absent from the baseline)"
fi
# Drop root's crontab when only the managed block (or nothing) is left in it.
if crontab -l >/dev/null 2>&1 \
   && ! crontab -l 2>/dev/null | sed '/# BEGIN setup.sh managed cron/,/# END setup.sh managed cron/d' | grep -q '[^[:space:]]'; then
  crontab -r 2>/dev/null || true
fi

echo "== firewall"
# A baseline with ufw active (a provider image with "22/tcp ALLOW") keeps it:
# --purge already removed the rules setup.sh added, and resetting/disabling
# left the EPYC test host without a firewall (1.22.4).  The baseline's rule
# lines are put back if anything else is missing.
BASE_UFW_ACTIVE=0
awk '/^== firewall ==/{f=1; next} /^== /{f=0} f' "$BASE" | grep -q '^Status: active' && BASE_UFW_ACTIVE=1
if command -v ufw >/dev/null 2>&1 && (( BASE_UFW_ACTIVE )); then
  awk '/^== firewall ==/{f=1; next} /^== /{f=0} f' "$BASE" \
    | sed -nE 's/^([0-9]+(:[0-9]+)?\/(tcp|udp))[[:space:]]+ALLOW IN[[:space:]]+Anywhere[[:space:]]*$/\1/p' \
    | while read -r rule; do ufw allow "$rule" >/dev/null 2>&1 || true; done
  ufw --force enable >/dev/null 2>&1 || true
  rm -f /etc/ufw/*.rules.[0-9]* /etc/ufw/*.[0-9]*_[0-9]* 2>/dev/null || true
elif command -v ufw >/dev/null 2>&1; then
  ufw --force reset >/dev/null 2>&1 || true
  ufw --force disable >/dev/null 2>&1 || true
  rm -f /etc/ufw/*.rules.[0-9]* /etc/ufw/*.[0-9]*_[0-9]* 2>/dev/null || true
  # ufw leaves its (empty) chains loaded after a reset; only drop them when
  # nothing but ufw chains is left, so a host with its own rules is untouched.
  for ipt in iptables ip6tables; do
    command -v "$ipt" >/dev/null 2>&1 || continue
    if ! "$ipt" -S 2>/dev/null | grep -vE '^-P (INPUT|FORWARD|OUTPUT) ACCEPT$|ufw-' | grep -q .; then
      "$ipt" -F 2>/dev/null || true
      "$ipt" -X 2>/dev/null || true
    fi
  done
fi

echo "== accounts created by the removed packages"
for u in nginx elasticsearch valkey redis mysql centrifugo; do
  id "$u" >/dev/null 2>&1 && userdel "$u" >/dev/null 2>&1 || true
done
for g in nginx elasticsearch valkey redis mysql centrifugo; do
  getent group "$g" >/dev/null 2>&1 && groupdel "$g" >/dev/null 2>&1 || true
done

# Kernel modules the profile loaded (BBR, fq, conntrack for ufw); unloading
# fails harmlessly while one is still in use.
for m in tcp_bbr sch_fq xt_recent xt_conntrack xt_LOG xt_limit xt_hl xt_addrtype nf_conntrack; do
  modprobe -r "$m" >/dev/null 2>&1 || true
done
systemctl daemon-reload
# Units the baseline had enabled that the run disabled: a package the
# baseline already carried (sysstat) that --others adopted is disabled by
# --purge with the services it installed (1.22.3 restore).
base_enabled=$(awk 'index($0, "== enabled unit files") == 1 { f = 1; next } /^== / { f = 0 } f && NF { print $1 }' "$BASE" | sort -u)
now_enabled=$(systemctl list-unit-files --state=enabled --no-legend --no-pager 2>/dev/null | awk '{ print $1 }' | sort -u)
for u in $(comm -23 <(printf '%s\n' "$base_enabled") <(printf '%s\n' "$now_enabled")); do
  [[ -n $(systemctl list-unit-files --no-legend "$u" 2>/dev/null) ]] && systemctl enable "$u" >/dev/null 2>&1 && echo "re-enabled $u"
done
systemctl reset-failed >/dev/null 2>&1 || true
sysctl --system >/dev/null 2>&1 || true
ldconfig

echo "== result"
bash "$HERE/host-manifest.sh" > "$WORK/after.txt" 2>&1
bash "$HERE/compare-manifest.sh" "$BASE" "$WORK/after.txt" | tee "$WORK/after-delta.md" | sed -n '1,/^## Managed trees/p'
echo "work files: $WORK"
