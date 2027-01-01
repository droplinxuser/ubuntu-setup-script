# shellcheck shell=bash
# Sourced by setup.sh (not executed directly).
# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------
# --optimize tunes service configuration and rebuilds the source builds, so
# it runs on every LTS that still has the build toolchain: apt.llvm.org
# publishes clang/lld/BOLT for 22.04, 24.04 and 26.04, and the MariaDB and
# Elasticsearch packages share one service layout there.  22.04 is
# supported until 2027.
optimize_os_supported() {
  case "${1%%.*}" in
    22|24|26) return 0 ;;
    *) return 1 ;;
  esac
}

validate_timezone() {
  local tz=$1 f="/usr/share/zoneinfo/$1"
  [[ $tz =~ ^[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+)*$ ]] || return 1
  # A compiled zone only: Asia is a directory and leapseconds a text file
  # there, and timedatectl would refuse both in the middle of --basic.
  [[ -f $f && $(head -c4 "$f" 2>/dev/null) == TZif ]]
}

validate_hostname() {
  local h=$1
  # systemd/hostnamectl accept a DNS name of up to 64 characters; every
  # label must be 1-63 characters, start and end alphanumeric, and not be
  # empty ("a..b", "a-.b" and a 100-character name all fail later inside
  # --basic, after the hostname but before the firewall and cron steps).
  (( ${#h} >= 1 && ${#h} <= 64 )) || return 1
  [[ $h =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

validate_ipv4() {
  local ip=$1 o
  [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS=.
  for o in $ip; do
    [[ -n $o ]] || return 1
    if (( 10#$o > 255 )); then
      return 1
    fi
  done
  return 0
}

# ---------------------------------------------------------------------------
# MariaDB bind-address helpers
# ---------------------------------------------------------------------------
detect_local_ipv4() {
  local ip=""
  if command -v ip >/dev/null 2>&1; then
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null \
      | awk '{for (i=1; i<=NF; i++) if ($i == "src") { print $(i+1); exit }}' || true)
    if [[ -z $ip ]]; then
      ip=$(ip -4 -o addr show scope global 2>/dev/null \
        | awk '{split($4, a, "/"); print a[1]; exit}' || true)
    fi
  fi
  if [[ -z $ip ]]; then
    ip=$(hostname -I 2>/dev/null \
      | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true)
  fi
  if [[ -n $ip ]] && validate_ipv4 "$ip"; then
    printf '%s' "$ip"
    return 0
  fi
  return 1
}

detect_public_ipv4() {
  command -v curl >/dev/null 2>&1 || return 1
  local url ip
  for url in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
    ip=$(curl -4 -fsS --connect-timeout 2 --max-time 4 "$url" 2>/dev/null \
      | tr -d '[:space:]' || true)
    if validate_ipv4 "$ip"; then
      printf '%s' "$ip"
      return 0
    fi
  done
  return 1
}

is_local_ipv4() {
  local ip=$1
  if command -v ip >/dev/null 2>&1; then
    ip -4 -o addr show 2>/dev/null \
      | awk -v ip="$ip" '{split($4, a, "/"); if (a[1] == ip) found = 1} END {exit !found}'
  else
    hostname -I 2>/dev/null | tr ' ' '\n' | grep -qxF -- "$ip"
  fi
}

# Effective sshd TCP ports, one per line.  `sshd -T` respects Include files,
# drop-ins and package defaults; the sshd_config scan is a fallback for a
# non-root caller.  Always returns at least port 22.
sshd_listen_ports() {
  local ports=""
  if command -v sshd >/dev/null 2>&1; then
    # sshd -T fails as a normal user on some hosts; `|| true` keeps pipefail
    # from aborting the function before the port-22 fallback.
    ports=$(sshd -T 2>/dev/null | awk 'tolower($1) == "port" {print $2}' || true)
  fi
  if [[ -z $ports && -r /etc/ssh/sshd_config ]]; then
    ports=$(awk 'tolower($1) == "port" {print $2}' /etc/ssh/sshd_config || true)
  fi
  # An empty sshd output is normal in a container/CI runner: grep exits 1.
  # Without `|| true`, pipefail + set -e would abort the process substitution
  # before the port-22 fallback and the caller would see no ports at all.
  ports=$(printf '%s\n' "$ports" | grep -E '^[0-9]+$' | sort -nu || true)
  [[ -n $ports ]] || ports=22
  printf '%s\n' "$ports"
}

# Resolve the IPV4 keyword to a usable local address.  Sets REPLY.
resolve_ipv4_token() {
  local public localip
  if [[ -n ${RESOLVED_IPV4_TOKEN:-} ]]; then
    REPLY=$RESOLVED_IPV4_TOKEN
    return 0
  fi

  public=$(detect_public_ipv4 || true)
  if [[ -n $public ]]; then
    if is_local_ipv4 "$public"; then
      REPLY=$public
      RESOLVED_IPV4_TOKEN=$public
      return 0
    fi
    warn "Public IPv4 ${public} is not assigned to this host (NAT/proxy?)"
    localip=$(detect_local_ipv4 || true)
    if [[ -n $localip ]]; then
      warn "bind=IPV4 will use the local outbound IPv4 ${localip}"
      REPLY=$localip
      RESOLVED_IPV4_TOKEN=$localip
      return 0
    fi
    return 1
  fi

  localip=$(detect_local_ipv4 || true)
  if [[ -n $localip ]]; then
    warn "Could not detect the public IPv4; bind=IPV4 will use local IPv4 ${localip}"
    REPLY=$localip
    RESOLVED_IPV4_TOKEN=$localip
    return 0
  fi
  return 1
}

# Validate and normalise a comma-separated bind list.  IPV4 is kept as a token
# here and resolved later, after --basic has installed curl.  Sets REPLY.
normalize_mariadb_bind() {
  local raw token normalized="" seen=" "
  local -a tokens
  BIND_BAD_TOKEN=""
  raw=$(printf '%s' "$1" | tr -d '[:space:]')
  [[ -n $raw ]] || { BIND_BAD_TOKEN="empty address"; return 1; }

  IFS=',' read -r -a tokens <<< "$raw"
  for token in "${tokens[@]}"; do
    [[ -n $token ]] || continue
    if [[ ${token^^} == IPV4 ]]; then
      token=IPV4
    elif [[ $token == "::1" ]]; then
      :
    elif ! validate_ipv4 "$token"; then
      BIND_BAD_TOKEN=$token
      return 1
    fi
    [[ $seen == *" ${token} "* ]] && continue
    seen+="${token} "
    normalized+="${normalized:+,}${token}"
  done

  [[ -n $normalized ]] || { BIND_BAD_TOKEN="empty address"; return 1; }
  REPLY=$normalized
  return 0
}

# Replace every IPV4 token with the detected address.  Sets REPLY.
resolve_mariadb_bind() {
  local token normalized="" seen=" "
  local -a tokens
  BIND_BAD_TOKEN=""
  IFS=',' read -r -a tokens <<< "$1"
  for token in "${tokens[@]}"; do
    if [[ ${token^^} == IPV4 ]]; then
      if ! resolve_ipv4_token; then
        BIND_BAD_TOKEN="could not detect an IPv4 address for IPV4"
        return 1
      fi
      token=$REPLY
    fi
    [[ $seen == *" ${token} "* ]] && continue
    seen+="${token} "
    normalized+="${normalized:+,}${token}"
  done
  [[ -n $normalized ]] || { BIND_BAD_TOKEN="empty address"; return 1; }
  REPLY=$normalized
  return 0
}

validate_domain() {
  local d=${1,,}
  d=${d%.}
  (( ${#d} >= 3 && ${#d} <= 253 )) || return 1
  [[ $d =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]
}

normalize_app() {
  local a=${1,,}
  case "$a" in
    ""|basic|blank|none|plain|static) printf 'basic' ;;
    xf|xenforo)          printf 'xf' ;;
    wp|wordpress)        printf 'wordpress' ;;
    flarum)              printf 'flarum' ;;
    pingvin)             printf 'pingvin' ;;
    chev|chevereto)      printf 'chevereto' ;;
    polr)                printf 'polr' ;;
    lychee)              printf 'lychee' ;;
    shlink)              printf 'shlink' ;;
    sfs)                 printf 'sfs' ;;
    node|nodejs)         printf 'node' ;;
    php|generic)         printf 'php' ;;
    *) return 1 ;;
  esac
}

detect_server_type() {
  # Prefer systemd's virtualization probe: exit 0 means a VM/container.
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    if systemd-detect-virt --quiet; then
      printf 'vps'
    else
      printf 'dedi'
    fi
    return 0
  fi

  local dmi=""
  if [[ -r /sys/class/dmi/id/product_name ]]; then
    dmi=$(< /sys/class/dmi/id/product_name)
    case "${dmi,,}" in
      *kvm*|*vmware*|*virtualbox*|*qemu*|*xen*|*hyper-v*|*amazon*|*google*|*digitalocean*|*openstack*|*bochs*|*parallels*)
        printf 'vps'; return 0 ;;
    esac
  fi
  if grep -qaE 'docker|lxc|kubepods|containerd' /proc/1/cgroup 2>/dev/null; then
    printf 'vps'; return 0
  fi
  printf 'dedi'
}

# CPUs available to this host, honouring a cgroup quota.  nproc reports the
# host's logical CPUs inside a container or a vCPU-capped cloud guest, which
# would otherwise size 144 PHP workers and 16 nginx/MariaDB threads for a
# 2-vCPU quota.
# CPUs granted by a cgroup CPU quota: ceil(quota / period), 0 when there is no
# numeric quota ("max").  A fractional quota (cpu.max "50000 100000") rounds
# up to one CPU; truncating it to 0 would discard the limit and fall back to
# the host core count.
cgroup_quota_cpus() {
  local quota=${1:-} period=${2:-}
  if [[ $quota =~ ^[0-9]+$ && $period =~ ^[0-9]+$ ]] && (( period > 0 )); then
    printf '%s' $(( (quota + period - 1) / period ))
  else
    printf 0
  fi
}

effective_cpus() {
  local n quota period cpus=0
  if [[ -r /sys/fs/cgroup/cpu.max ]]; then
    read -r quota period < /sys/fs/cgroup/cpu.max 2>/dev/null || true
    cpus=$(cgroup_quota_cpus "$quota" "$period")
  elif [[ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us \
          && -r /sys/fs/cgroup/cpu/cpu.cfs_period_us ]]; then
    quota=$(< /sys/fs/cgroup/cpu/cpu.cfs_quota_us)
    period=$(< /sys/fs/cgroup/cpu/cpu.cfs_period_us)
    cpus=$(cgroup_quota_cpus "$quota" "$period")
  fi
  # nproc honours OMP_NUM_THREADS/OMP_THREAD_LIMIT: a root shell exporting
  # them would size the whole host for that many CPUs.  Unsetting them keeps
  # the affinity mask, which getconf would ignore.
  n=$(unset OMP_NUM_THREADS OMP_THREAD_LIMIT; nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
  [[ $n =~ ^[0-9]+$ ]] && (( n > 0 )) || n=1
  if (( cpus >= 1 && cpus < n )); then
    n=$cpus
  fi
  printf '%s' "$n"
}

detect_storage() {
  local total=0
  total=$(lsblk -b -d -n -o SIZE,TYPE 2>/dev/null | awk '$2=="disk"{sum+=$1} END{print sum+0}')
  if (( total <= 0 )); then
    total=$(df -B1 --output=size / 2>/dev/null | awk 'NR==2{print $1}')
  fi
  if (( total >= 1000000000000 )); then
    printf '%dT' $(( total / 1000000000000 ))
  elif (( total >= 1000000000 )); then
    printf '%dG' $(( total / 1000000000 ))
  else
    printf '%dM' $(( total / 1000000 ))
  fi
}

generate_hostname() {
  # effective_cpus/mem_total_mb, not nproc/dmidecode: on a vCPU- or RAM-capped
  # guest the name has to describe the resources the plan sizes (the same
  # probes every tuner uses), or it advertises 16c-32g to a 2 vCPU guest.
  printf '%sc-%sg-%s' "$(effective_cpus)" "$(( $(mem_total_mb) / 1024 ))" "$(detect_storage)"
}

is_nvme_storage() {
  local dev
  for dev in /sys/block/nvme*; do
    [[ -e $dev ]] || continue
    return 0
  done
  if command -v lsblk >/dev/null 2>&1; then
    lsblk -d -n -o TRAN 2>/dev/null | grep -qx nvme && return 0
  fi
  return 1
}

# Storage class shared by the MariaDB I/O-capacity and nginx cache tuners so
# install and --optimize classify the same disk the same way.
#
# Classify the device that actually backs the data path, not merely any block
# device on the host.  A SATA boot disk plus an NVMe scratch disk used to be
# classified as "nvme" (and a cloud volume as "hdd"); following the mount's
# parent devices fixes both cases.
storage_backing_class() {
  local target=${1:-/var/www} src dev name rota tran class=hdd
  # Operator pin (environment or STORAGE_CLASS= in /etc/default/setup-tuning)
  # for a volume whose medium the kernel can not see.
  case ${SETUP_STORAGE_CLASS:-${STORAGE_CLASS:-}} in
    nvme|ssd|hdd) printf '%s' "${SETUP_STORAGE_CLASS:-$STORAGE_CLASS}"; return 0 ;;
  esac
  command -v findmnt >/dev/null 2>&1 || return 1
  src=$(findmnt -n -o SOURCE -T "$target" 2>/dev/null | head -n1)
  [[ -n $src ]] || src=$(findmnt -n -o SOURCE -T / 2>/dev/null | head -n1)
  [[ -n $src ]] || return 1
  dev=${src%%[*}
  [[ -e $dev ]] || return 1
  local -a names=()
  # List output (-l), not the tree: in the tree a nested member line reads
  # "│ └─nvme0n1 disk", so awk sees three fields and every RAID member but
  # the last was dropped (a mixed NVMe+HDD array was classified by one disk).
  mapfile -t names < <(lsblk -s -n -l -o NAME,TYPE "$dev" 2>/dev/null \
    | awk '$2 == "disk" { print $1 }' | sort -u)
  (( ${#names[@]} > 0 )) || return 1
  for name in "${names[@]}"; do
    case "$(classify_block_device "$name")" in
      nvme) printf 'nvme'; return 0 ;;
      ssd) class=ssd ;;
    esac
  done
  printf '%s' "$class"
}

# One disk's class (nvme/ssd/hdd) from its name: NVMe by name, flash by the
# rotational flag, and paravirtual (virtio/Xen) volumes count as flash since
# the hypervisor hides the medium.  Shared by the data-path and the
# whole-host classification so both paths agree on every device.
block_device_is_virtual() {
  local name=$1 id
  id="$(cat "${SETUP_SYS_BLOCK:-/sys/block}/${name}/device/vendor" 2>/dev/null || true) $(cat "${SETUP_SYS_BLOCK:-/sys/block}/${name}/device/model" 2>/dev/null || true)"
  [[ $id =~ (QEMU|VMware|Virtual|Msft|Google|VBOX|Amazon|Linode|HC\ Volume|DO\ Volume|BlockVolume) ]]
}

classify_block_device() {
  local name=$1 rota tran
  case "$name" in nvme*) printf 'nvme'; return 0 ;; esac
  rota=$(cat "${SETUP_SYS_BLOCK:-/sys/block}/${name}/queue/rotational" 2>/dev/null || echo 1)
  tran=$(lsblk -d -n -o TRAN "/dev/${name}" 2>/dev/null | tr -d '[:space:]')
  if [[ $rota == 0 || $tran == virtio || $tran == pv ]] || block_device_is_virtual "$name"; then
    printf 'ssd'
  else
    printf 'hdd'
  fi
}

storage_class() {
  local backing name type class best=hdd
  case ${SETUP_STORAGE_CLASS:-${STORAGE_CLASS:-}} in
    nvme|ssd|hdd) printf '%s' "${SETUP_STORAGE_CLASS:-$STORAGE_CLASS}"; return 0 ;;
  esac
  backing=$(storage_backing_class /var/www 2>/dev/null || true)
  [[ -n $backing ]] && { printf '%s' "$backing"; return 0; }

  # No mount information: take the best class among the host's whole disks.
  if is_nvme_storage; then
    printf 'nvme'
    return 0
  fi
  if command -v lsblk >/dev/null 2>&1; then
    while read -r name type; do
      [[ $type == disk && -n $name ]] || continue
      class=$(classify_block_device "$name")
      case $class in
        nvme) best=nvme; break ;;
        ssd) best=ssd ;;
      esac
    done < <(lsblk -d -n -o NAME,TYPE 2>/dev/null)
  fi
  printf '%s' "$best"
}

# ---------------------------------------------------------------------------
# Memory class (small hosts run nginx only)
# ---------------------------------------------------------------------------
# A source build of PHP or Valkey (clang + ThinLTO links, the LLVM toolchain)
# and the services themselves do not fit beside MariaDB on a 1-2 GB host, and
# the CPU-change rule keeps a service down until its native rebuild finishes,
# so an OOM during that rebuild would leave the site down.  The "4 GB class"
# starts at 3500 MB: a 4 GB VM reports about 3.7-3.9 GiB in MemTotal once the
# kernel and firmware reservations are taken out.
MEM_GATE_MIN_MB=3500

# SETUP_MEM_TOTAL_MB stands in for the host's RAM only in a dry run and in
# the unit tests.  Read anywhere else it would let an exported variable (a
# runbook, a fleet shell) start LLVM, PHP and Valkey builds on a 1-2 GB host
# (R39); validate_all warns that it is ignored.
mem_override_allowed() {
  (( ${DRY_RUN:-0} )) || [[ ${SETUP_TEST_SOURCE_ONLY:-0} == 1 ]]
}

# RAM class of this host in MB: mem_total_mb (MemTotal, capped by a cgroup
# memory limit, like every other sizing decision of this script).  Prints 0
# when /proc/meminfo cannot be read (mem_total_mb would guess 1024 MB, and a
# guess must not refuse a working host).  lib/optimize.sh defines a fallback
# copy only when this one is not loaded.
mem_class_mb() {
  if [[ -n ${SETUP_MEM_TOTAL_MB:-} ]] && mem_override_allowed \
     && [[ $SETUP_MEM_TOTAL_MB =~ ^[1-9][0-9]*$ ]]; then
    printf '%s' "$SETUP_MEM_TOTAL_MB"
    return 0
  fi
  if ! grep -qE '^MemTotal:[[:space:]]+[1-9]' /proc/meminfo 2>/dev/null; then
    printf '0'
    return 0
  fi
  mem_total_mb
}

# 0 when SERVICE may be built, installed or migrated on this host.  Below
# the 4 GB class only nginx (and the services that need no PHP or memory of
# their own: --basic, --others, a static or Node --domain) are allowed.  An
# unknown name is judged by the class, so a new service fails safe; an
# unknown class (0: no /proc/meminfo) allows, like the fallback copy.
mem_gate_allows() {
  local mb
  case ${1:-} in
    nginx|basic|others|domain|domain-proxy|centrifugo) return 0 ;;
  esac
  mb=$(mem_class_mb)
  [[ $mb =~ ^[0-9]+$ ]] && (( mb > 0 )) || return 0
  (( mb >= MEM_GATE_MIN_MB ))
}

# 0 when a --domain app type runs on PHP (and so needs the PHP build and the
# 4 GB class).  basic serves static files; node and pingvin are reverse
# proxies to a Node.js process.
domain_app_needs_php() {
  case ${1:-basic} in
    basic|node|pingvin) return 1 ;;
  esac
  return 0
}

# One line for refusals: the measured class and the rule.
mem_gate_reason() {
  printf 'this host has %s MB RAM, below the 4 GB class (%s MB): only nginx is built here' \
    "$(mem_class_mb)" "$MEM_GATE_MIN_MB"
}

# ---------------------------------------------------------------------------
# --php ext=LIST
# ---------------------------------------------------------------------------
# Check the list before anything changes: names (letters, digits, _), -NAME
# to drop one added earlier, or the single word none.  A name the source
# build cannot compile is refused here with the buildable list
# (php_build_ext_buildable, lib/php-build.sh), so --basic never runs for a
# request the PHP step would refuse later.
php_ext_validate() {
  local list=${1,,} name
  [[ -n $list ]] || die "--php ext= requires a list (e.g. ext=intl,gmp) or none"
  if [[ $list == none ]]; then
    return 0
  fi
  for name in ${list//,/ }; do
    [[ $name == none ]] && die "--php ext=none clears the list and cannot be combined with other names"
    [[ $name == minimal ]] && continue
    [[ ${name#-} =~ ^[a-z0-9_]+(-[a-z0-9_]+)?$ ]] \
      || die "--php ext: '${name}' is not an extension name (use e.g. ext=intl,gmp, -NAME to drop one, or none)"
    [[ $name == -* ]] && continue
    if ! php_build_ext_buildable "$name"; then
      die "--php ext=${name}: the PHP source build cannot compile this extension (buildable: ${PHP_BUILDABLE_EXTS[*]:-see lib/php-build.sh})"
    fi
  done
  return 0
}

# Record --php ext= (PHP_EXT_EXTRA in /etc/default/setup-tuning and the
# PHP_BUILD_EXT_RESET export that lets a removal shrink the next build)
# through lib/php-build.sh.  Called by the PHP install step right before the
# build, after the run lock is held; a dry run never records anything, and a
# second call in the same run is a no-op.
PHP_EXT_REQUEST_APPLIED=0
php_ext_request_apply() {
  [[ -n ${OPT[php.ext]:-} ]] || return 0
  (( ${DRY_RUN:-0} )) && return 0
  (( PHP_EXT_REQUEST_APPLIED )) && return 0
  php_build_ext_option "${OPT[php.ext]}" \
    || die "--php ext=${OPT[php.ext]} could not be applied (see above); nothing was built"
  PHP_EXT_REQUEST_APPLIED=1
  return 0
}

# 0 when X.Y is a PHP series the source build supports (8.1 and newer; a
# future 9.x passes).  php.net availability is checked separately.
php_series_supported() {
  local v=$1 floor=${PHP_UPGRADE_MIN_SERIES:-8.1}
  [[ $v =~ ^[0-9]+\.[0-9]+$ ]] || return 1
  [[ $(printf '%s\n%s\n' "$floor" "$v" | sort -V | head -n 1) == "$floor" ]]
}

# Accounts and schemas the server itself depends on.  Re-keying root replaces
# its unix_socket authentication (every later passwordless `mariadb` call of
# this script then fails), and a grant on the mysql schema hands out the grant
# tables.  The comparison ignores case: a name that differs only in case is
# either the same object or a look-alike nobody should create.
mariadb_reserved_user() {
  case ${1,,} in
    root|mysql|mariadb.sys|mariadb|debian-sys-maint) return 0 ;;
  esac
  return 1
}

mariadb_reserved_db() {
  case ${1,,} in
    mysql|sys|information_schema|performance_schema) return 0 ;;
  esac
  return 1
}

# The PHP-FPM version an existing host serves from: the pool that owns the
# socket nginx uses when that version has a source build, otherwise the
# newest build.  Versions come from the build layout
# (php_upgrade_installed_versions reads /usr/local/lib/setup-php and never
# runs a binary), so no dpkg is involved.  Prints nothing on a host without
# a PHP build; a host still on Sury packages is refused earlier
# (legacy_121_reason).
php_installed_version() {
  local primary=""
  local -a versions=()
  mapfile -t versions < <(php_upgrade_installed_versions || true)
  (( ${#versions[@]} > 0 )) || return 0
  primary=$(php_primary_version 2>/dev/null || true)
  if [[ -n $primary && " ${versions[*]} " == *" ${primary} "* ]]; then
    printf '%s' "$primary"
  else
    printf '%s' "${versions[-1]}"
  fi
  return 0
}

# A host that is still in a setup.sh 1.21 state must not be changed by this
# release: v1.22.35 carries the one-time 1.22 migration and is
# the release that finishes it.  Sets REPLY to the first reason found,
# cheapest check first (no subshell: the ERR trap would fire on the status),
# and returns
#   0  the host is in a 1.21 state (an unfinished migration, its policy-rc.d,
#      a 1.21 build trigger, Angie still serving, or a package php-fpm,
#      valkey-server or redis-server that serves on a host with no finished
#      migration and real 1.21 evidence: a Sury package version, the Sury
#      apt source or keyring, or /etc/angie);
#   2  a host setup.sh never managed serves through a packaged Angie
#      (REPLY is the whole refusal; validate_all applies it to --nginx and
#      --domain only);
#   1  the host is clean.
# A finished migration (complete=1) can leave a package serving on purpose
# (refused-mem below the 4 GB class, refused:*, a deferred removal): that
# host passes with one warning, as v1.22.35 cannot change it either.
# Packages left installed but inert pass with one warning.  The trigger
# files and the warnings apply to setup-managed hosts
# (/etc/default/setup-tuning or STATE_DIR exists).  Every run creates
# STATE_DIR, so "managed" alone is no 1.21 evidence: a packaged php-fpm,
# valkey-server or redis-server serving on an unmanaged host, or on a
# managed one with no migration state file and no 1.21 evidence (a fresh
# 1.22 install), is left to the installers (services_legacy_block,
# install_valkey), with one "not tuned" warning on a managed host.
# Read-only and no root, so --dry-run shows the same refusal, except an
# unfinished migration (its state file is root-only).  Test hooks: SETUP_LEGACY_121_CHECK=0
# skips every check (a CI runner image may serve php-fpm),
# SETUP_LEGACY_121_DPKG and SETUP_LEGACY_121_SYSTEMCTL name stand-ins for
# dpkg-query and systemctl, SETUP_LEGACY_121_ROOT prefixes the host paths.
legacy_121_reason() {
  local r=${SETUP_LEGACY_121_ROOT:-} state="${STATE_DIR}/migrate-1.22"
  local dpkg=${SETUP_LEGACY_121_DPKG:-dpkg-query} sctl=${SETUP_LEGACY_121_SYSTEMCTL:-systemctl}
  local f managed=0 finished=0 angie=0 sury=0 out st pkg ver line act="" frag="" seen=0 i=0
  local -a pkgs=() units=() serving=() inert=()
  REPLY=""
  [[ ${SETUP_LEGACY_121_CHECK:-1} == 0 ]] && return 1
  # The state file is root-only (0600): an unprivileged dry run cannot read
  # it and leaves the check to the real run.
  if [[ -f $state ]]; then
    finished=1
    if [[ -r $state ]] && { ! grep -qx 'complete=1' "$state" 2>/dev/null || grep -qE '^inflight=.' "$state" 2>/dev/null; }; then
      REPLY="unfinished 1.22 migration (${state})"
      return 0
    fi
  fi
  f="${r}/usr/sbin/policy-rc.d"
  if [[ -f $f ]] && grep -qF '# setup.sh-1.22 migrate policy-rc.d' "$f" 2>/dev/null; then
    REPLY="migration policy-rc.d left in place"
    return 0
  fi
  [[ -e ${r}/etc/default/setup-tuning || -d $STATE_DIR ]] && managed=1
  if (( managed )); then
    # An unmatched glob stays literal and fails the -e test.
    for f in "$r"/etc/apt/apt.conf.d/99setup-{php-fpm,angie,valkey}-build \
             "$r"/etc/systemd/system/setup-{angie-build,angie-build-refresh,php-fpm-build-refresh,valkey-build-refresh}.{service,timer} \
             "$r"/etc/systemd/system/setup-php-fpm-build@*.service \
             "$r"/etc/systemd/system/{nginx,valkey-server}.service.d/zz-setup-build.conf \
             "$r"/etc/systemd/system/php*-fpm.service.d/zz-setup-build.conf \
             "$r"/usr/bin/php*.sury; do
      if [[ -e $f ]]; then
        REPLY="1.21 build trigger ${f#"$r"}"
        return 0
      fi
    done
    for f in "$r"/usr/local/lib/setup-php/*/build.info; do
      if [[ -f $f ]] && grep -qx 'mode=clang' "$f" 2>/dev/null; then
        REPLY="1.21 build trigger ${f#"$r"}"
        return 0
      fi
    done
  fi
  # Installed package services; rc (config files only) is ignored.
  # php-common and the Sury keyring package are 1.21 evidence only (a Sury
  # version, or the keyring installed), never units.
  # shellcheck disable=SC2016  # dpkg-query expands the field names
  out=$("$dpkg" -W -f='${db:Status-Abbrev} ${binary:Package} ${Version}\n' \
    angie valkey-server redis-server 'php[0-9]*-fpm' 'php[0-9]*-common' \
    debsuryorg-archive-keyring 2>/dev/null || true)
  while read -r st pkg ver; do
    case ${st:0:2} in ii|hi|iU|iF|hU|hF) ;; *) continue ;; esac
    pkg=${pkg%%:*}
    [[ -n $pkg ]] || continue
    [[ $ver == *sury* ]] && sury=1
    case $pkg in
      debsuryorg-archive-keyring) sury=1; continue ;;
      php*-common) continue ;;
    esac
    pkgs+=("$pkg")
    units+=("${pkg}.service")
  done <<<"$out"
  (( ${#pkgs[@]} > 0 )) || return 1
  # One block per unit, in argument order, separated by a blank line.  A
  # package unit that is up serves; our own phpX.Y-fpm and valkey-server
  # units live in /etc/systemd/system, and a masked unit's FragmentPath is
  # /dev/null.
  out=$("$sctl" show -p Id,ActiveState,FragmentPath "${units[@]}" 2>/dev/null || true)
  while IFS= read -r line; do
    case $line in
      ActiveState=*) act=${line#ActiveState=}; seen=1 ;;
      FragmentPath=*) frag=${line#FragmentPath=}; seen=1 ;;
      Id=*) seen=1 ;;
      '')
        if (( seen )); then
          pkg=${pkgs[i]:-}
          if [[ -n $pkg ]] && [[ $act == active || $act == activating ]] \
             && { [[ $frag == /lib/systemd/system/* || $frag == /usr/lib/systemd/system/* ]] \
                  || [[ $pkg == angie && -f ${r}/etc/angie/angie.conf ]]; }; then
            if [[ $pkg == angie ]]; then angie=1; else serving+=("$pkg"); fi
          elif [[ -n $pkg ]]; then
            inert+=("$pkg")
          fi
          i=$(( i + 1 ))
        fi
        act="" frag="" seen=0 ;;
    esac
  done <<<"${out}"$'\n'
  if (( ! managed )); then
    (( angie )) || return 1
    REPLY="a packaged angie is serving; this script installs its own nginx build, remove the package first"
    return 2
  fi
  # No release after v1.22.35 runs next to Angie.
  if (( angie )); then
    REPLY="angie package is serving"
    return 0
  fi
  if (( ${#serving[@]} )) && (( ! finished )); then
    # 1.21 evidence beyond the triggers above: Sury (1.21 installed PHP
    # from it: a version, the keyring or the apt source) or Angie's tree.
    if [[ -e ${r}/usr/share/keyrings/debsuryorg-archive-keyring.gpg ]] \
       || grep -rqsF 'packages.sury.org' "$r"/etc/apt/sources.list "$r"/etc/apt/sources.list.d 2>/dev/null; then
      sury=1
    fi
    if (( sury )) || [[ -d ${r}/etc/angie ]]; then
      REPLY="${serving[0]} package is serving"
      return 0
    fi
    warn "package(s) ${serving[*]} serve on a host with no 1.21 state; setup.sh leaves them to its installers and does not tune them"
    serving=()
  fi
  if (( ${#serving[@]} )); then
    warn "package(s) ${serving[*]} still serve, as the finished 1.22 migration left them (refused or deferred; see /var/log/setup-migrate-1.22.log); they are not tuned"
  fi
  if (( ${#inert[@]} )); then
    warn "package(s) ${inert[*]} stay installed but do not serve (a deferred 1.22 removal); setup.sh leaves them in place: an apt-get purge would delete configuration and data the source builds still use"
  fi
  return 1
}

validate_all() {
  local svc

  # Recorded while setup.sh was sourced (mariadb_query_cache_opts_load).
  if [[ -n ${MARIADB_QUERY_CACHE_INVALID:-} ]]; then
    die "SETUP_MARIADB_QUERY_CACHE='${MARIADB_QUERY_CACHE_INVALID}' is invalid (use 0/off/no/false or 1/on/yes/true)"
  fi
  # The same for SETUP_PHP_PGO (php_build_pgo_opts_load, 1.22.48).
  if [[ -n ${PHP_PGO_INVALID:-} ]]; then
    die "SETUP_PHP_PGO='${PHP_PGO_INVALID}' is invalid (use 0/off/no/false or 1/on/yes/true)"
  fi

  # The Anubis challenge (1.22.51): SETUP_ANUBIS was read while setup.sh was
  # sourced (anubis_opts_load); anubis= of --nginx or --optimize wins.
  if [[ -n ${ANUBIS_INVALID:-} ]]; then
    die "SETUP_ANUBIS='${ANUBIS_INVALID}' is invalid (use 0/off/no/false or 1/on/yes/true)"
  fi
  if (( ${ANUBIS_LOOSE:-0} )) && (( ! OPTIMIZE )) && (( ${ENABLED[nginx]:-0} != 1 )); then
    die "anubis= is only valid with --nginx or --optimize"
  fi
  if (( ${EXT_LOOSE:-0} )) && (( ! OPTIMIZE )) && (( ${ENABLED[php]:-0} != 1 )); then
    die "ext= is only valid with --php or --optimize"
  fi
  anubis_cli_apply

  # SETUP_MEM_TOTAL_MB is a dry-run/test stand-in for the host's RAM only.
  if [[ -n ${SETUP_MEM_TOTAL_MB+x} ]] && ! mem_override_allowed; then
    warn "SETUP_MEM_TOTAL_MB is ignored outside --dry-run; the memory class comes from the host (${MEM_GATE_MIN_MB} MB = 4 GB class)"
  fi

  # mitigations=off on every --basic and --optimize (no option since 1.22.41).
  # shellcheck disable=SC2034  # read by the plan and report (runner.sh, service-optimizers.sh)
  CPU_MITIGATIONS=off

  # A host still in a setup.sh 1.21 state stops here, before any mode
  # (--optimize and --upgrade-php included) can change it.  --purge and
  # --diagnostics still run there.
  if (( ! PURGE && ! DIAGNOSTICS )); then
    local legacy_rc=0
    legacy_121_reason || legacy_rc=$?
    case $legacy_rc in
      0) die "This host is still in a setup.sh 1.21 state (${REPLY}). Run setup.sh v1.22.35 --optimize first (git checkout v1.22.35); that release carries the one-time migration. Nothing was changed." ;;
      2) if (( ${ENABLED[nginx]:-0} )) || (( ${#DOMAINS[@]} > 0 )); then die "$REPLY"; fi ;;
    esac
  fi

  # --upgrade-php is a standalone mode like --optimize: it works on an
  # installed host, builds the target series from source and must not be
  # mixed with install/purge/diagnostics flags that change the same files.
  #
  # Branch on the flag having been given, not on its value: an empty value
  # (--upgrade-php="$VER" with VER unset) used to fall through into whatever
  # mode the remaining flags selected, so `--upgrade-php= --purge` ran a full
  # purge.
  if (( ${UPGRADE_PHP_SEEN:-0} )) || [[ -n ${UPGRADE_PHP:-} ]]; then
    [[ -n ${UPGRADE_PHP:-} ]] \
      || die "--upgrade-php requires a version, e.g. --upgrade-php=8.6 (the value is empty)"
    [[ $UPGRADE_PHP =~ ^[0-9]+\.[0-9]+$ ]] \
      || die "--upgrade-php='${UPGRADE_PHP}' is invalid (use e.g. --upgrade-php=8.6)"
    # Any series php.net publishes from 8.1 on (9.x included); whether the
    # series has a release is the build's question (it fails with the
    # current version still serving).
    php_series_supported "$UPGRADE_PHP" \
      || die "--upgrade-php supports PHP ${PHP_UPGRADE_MIN_SERIES:-8.1} and newer (found ${UPGRADE_PHP})"
    (( OPTIMIZE )) && die "--upgrade-php cannot be combined with --optimize (the upgrade runs the PHP tuner itself)"
    (( PURGE )) && die "--upgrade-php cannot be combined with --purge"
    (( DIAGNOSTICS )) && die "--upgrade-php cannot be combined with --diagnostics"
    (( RESTART_ALL )) && die "--upgrade-php cannot be combined with --restart-all"
    [[ ${#DOMAINS[@]} -eq 0 ]] \
      || die "--upgrade-php cannot be combined with --domain"
    [[ ${#ENABLED[@]} -eq 0 ]] \
      || die "--upgrade-php is standalone and cannot be combined with install flags"
    # The 4 GB class applies here too (R39): on a small host whose nginx
    # migration finished, nothing else would stop a PHP source build.  The
    # dry run is refused the same way, so a preview cannot promise a switch
    # the real run refuses.
    mem_gate_allows php || die "--upgrade-php: $(mem_gate_reason)"
    # One version-independent pool template (configs/php/www.conf) serves
    # every series; a checkout without it cannot lay out /etc/php/X.Y.
    if (( ! DRY_RUN )) && [[ ! -f "${SCRIPT_DIR}/configs/php/www.conf" ]]; then
      die "The FPM pool template ${SCRIPT_DIR}/configs/php/www.conf is missing from this checkout"
    fi
    return 0
  fi

  if (( OPTIMIZE )); then
    (( DIAGNOSTICS )) && die "--optimize cannot be combined with --diagnostics"
    (( RESTART_ALL )) && die "--optimize cannot be combined with --restart-all"
    (( PURGE )) && die "--optimize cannot be combined with --purge"
    [[ ${#DOMAINS[@]} -eq 0 ]] || die "--optimize cannot be combined with --domain"
    [[ ${#ENABLED[@]} -eq 0 ]] || die "--optimize scans installed services and cannot be combined with install flags"
    # --optimize ext=LIST (1.22.13): checked like --php ext= before anything
    # changes; recorded by run_optimize, then the PHP build follows it.
    [[ -z ${OPT[php.ext]+set} ]] || php_ext_validate "${OPT[php.ext]}"
    return 0
  fi

  if (( DIAGNOSTICS )); then
    (( PURGE )) && die "--diagnostics cannot be combined with --purge"
    (( RESTART_ALL )) && die "--diagnostics cannot be combined with --restart-all"
    [[ ${#DOMAINS[@]} -eq 0 ]] || die "--diagnostics cannot be combined with --domain"
    [[ ${#ENABLED[@]} -eq 0 ]] || die "--diagnostics only reads the host and cannot be combined with install flags"
    return 0
  fi

  if (( RESTART_ALL )); then
    (( PURGE )) && die "--restart-all cannot be combined with --purge"
    (( OPTIMIZE )) && die "--restart-all cannot be combined with --optimize"
    [[ ${#DOMAINS[@]} -eq 0 ]] || die "--restart-all cannot be combined with --domain"
    [[ ${#ENABLED[@]} -eq 0 ]] || die "--restart-all only restarts installed services and cannot be combined with install flags"
    return 0
  fi

  for svc in "${!ENABLED[@]}"; do
    case "$svc" in
      basic|nginx|php|mariadb|valkey|centrifugo|elastic|others|domain) ;;
      *) die "Internal error: bad service '${svc}'" ;;
    esac
  done

  if [[ ${PURGE} -eq 1 ]]; then
    if [[ ${#DOMAINS[@]} -gt 0 ]]; then
      die "--domain cannot be combined with --purge (remove domain files/database manually)"
    fi
    local t
    for t in "${PURGE_TARGETS[@]}"; do
      case "$t" in
        all|basic|nginx|php|mariadb|valkey|centrifugo|elastic|others) ;;
        *) die "--purge: unknown target '${t}'" ;;
      esac
    done
    [[ -z ${OPT[php.ext]:-} ]] \
      || die "--purge --php ext= is not a purge option (ext= only applies to an install)"
    # 1.22.52: only --php ver= selects what to purge; an install option
    # (`--purge --mariadb user=x pass=y`) was accepted and silently ignored.
    local k
    for k in "${!OPT[@]}"; do
      [[ $k == php.ver ]] && continue
      die "--purge --${k%%.*} ${k#*.}= is not a purge option (only --php ver= is)"
    done
    [[ -z ${ANUBIS_CLI:-} ]] || die "--purge takes no anubis= option"
    if [[ ${#PURGE_TARGETS[@]} -eq 0 ]] && [[ ${#ENABLED[@]} -eq 0 ]]; then
      PURGE_TARGETS=(all)
    fi
    if [[ -n ${OPT[php.ver]:-} ]]; then
      [[ ${OPT[php.ver]} =~ ^[0-9]+\.[0-9]+$ ]] \
        || die "--purge --php ver='${OPT[php.ver]}' is invalid (use e.g. 8.5)"
    fi
    return 0
  fi

  # --centrifugo attaches to a host that already runs setup.sh's nginx
  # (centrifugo_validate_opts checks it), like --domain needs no --basic.
  if [[ ${ENABLED[basic]:-0} -ne 1 ]]; then
    if [[ ${#DOMAINS[@]} -eq 0 && ${ENABLED[centrifugo]:-0} -ne 1 ]]; then
      die "--basic is required (see --help)"
    fi
    local s other=0
    for s in nginx php mariadb valkey elastic others; do
      [[ ${ENABLED[$s]:-0} -eq 1 ]] && other=1
    done
    (( other == 0 )) || die "--basic is required when installing services other than --domain and --centrifugo"
  fi

  if [[ -n ${OPT[basic.host]:-} ]]; then
    validate_hostname "${OPT[basic.host]}" \
      || die "--basic host='${OPT[basic.host]}' is not a valid hostname"
  fi
  local tz=${OPT[basic.time]:-}
  if [[ -z $tz ]]; then
    # No time=: keep the zone an earlier --basic applied; Asia/Manila is the
    # documented default of a first run only.
    tz=$(basic_applied_value timezone 2>/dev/null) || tz=Asia/Manila
  fi
  validate_timezone "$tz" || die "--basic time='${tz}' is not a valid timezone"
  OPT[basic.time]=$tz

  if [[ ${#DOMAINS[@]} -gt 0 ]]; then
    local d db app seen=" "
    local -a dedup=()
    for d in "${DOMAINS[@]}"; do
      d=${d,,}
      d=${d%.}
      validate_domain "$d" || die "--domain '${d}' is not a valid domain name"
      app=${DOMAIN_APP[$d]:-basic}
      app=$(normalize_app "$app") \
        || die "--domain '${d}': unknown app='${app}' (use basic, xf, wordpress, flarum, pingvin, chevereto, polr, lychee, shlink, sfs, php or node)"
      DOMAIN_APP[$d]=$app
      db=${DOMAIN_DB[$d]:-}
      if [[ -n $db ]]; then
        [[ $db =~ ^[A-Za-z0-9_]{1,64}$ ]] \
          || die "--domain '${d}': db='${db}' is invalid (letters, digits and underscore, at most 64 characters)"
        if mariadb_reserved_db "$db"; then
          die "--domain '${d}': db='${db}' is a MariaDB system schema; choose a database name of your own"
        fi
      fi
      if [[ -n ${DOMAIN_DB_USER[$d]:-} || -n ${DOMAIN_DB_PASS[$d]:-} ]]; then
        [[ -n $db ]] || die "--domain '${d}': user=/pass= require db="
        [[ -n ${DOMAIN_DB_USER[$d]:-} && -n ${DOMAIN_DB_PASS[$d]:-} ]] \
          || die "--domain '${d}': user= and pass= must be given together"
        [[ ${DOMAIN_DB_USER[$d]} =~ ^[A-Za-z0-9_]{1,80}$ ]] \
          || die "--domain '${d}': user= may only contain letters, digits and underscore"
        if mariadb_reserved_user "${DOMAIN_DB_USER[$d]}"; then
          die "--domain '${d}': user='${DOMAIN_DB_USER[$d]}' is a MariaDB system account; choose an account name of your own"
        fi
        [[ ${DOMAIN_DB_PASS[$d]} != *$'\n'* ]] || die "--domain '${d}': pass= must not contain a newline"
      fi
      if [[ -n ${DOMAIN_SQL[$d]:-} ]]; then
        [[ -n $db ]] || die "--domain '${d}': sql= requires db="
        [[ -f ${DOMAIN_SQL[$d]} && -r ${DOMAIN_SQL[$d]} ]] \
          || die "--domain '${d}': sql='${DOMAIN_SQL[$d]}' is not a readable file"
      fi
      [[ $seen == *" $d "* ]] && continue
      seen+="${d} "
      dedup+=("$d")
    done
    DOMAINS=("${dedup[@]}")
    # Every vhost covers DOMAIN and www.DOMAIN, so nginx would ignore a
    # www.DOMAIN vhost beside it.  One account has one password: two
    # different pass= for a user= would lock the first site, or the nightly
    # backup, out.
    local u
    local -A db_pass=()
    if [[ ${ENABLED[mariadb]:-0} -eq 1 && -n ${OPT[mariadb.user]:-} && -n ${OPT[mariadb.pass]:-} ]]; then
      db_pass[${OPT[mariadb.user]}]=${OPT[mariadb.pass]}
    fi
    for d in "${DOMAINS[@]}"; do
      [[ $seen != *" www.${d} "* ]] \
        || die "--domain '${d}' already covers www.${d}; leave 'www.${d}' out of the command"
      u=${DOMAIN_DB_USER[$d]:-}
      [[ -n $u ]] || continue
      [[ ${db_pass[$u]-${DOMAIN_DB_PASS[$d]}} == "${DOMAIN_DB_PASS[$d]}" ]] \
        || die "--domain '${d}': user='${u}' is given twice in this command with different passwords; use one pass= or another user="
      db_pass[$u]=${DOMAIN_DB_PASS[$d]}
    done
  fi

  # Small hosts run nginx only (section 7): every service that needs PHP or
  # memory of its own is refused here, before --basic or anything else has
  # changed the host, and the dry run shows the same refusal.
  local gated
  for gated in php valkey mariadb elastic; do
    (( ${ENABLED[$gated]:-0} )) || continue
    mem_gate_allows "$gated" || die "--${gated}: $(mem_gate_reason)"
  done
  if [[ ${#DOMAINS[@]} -gt 0 ]] && ! mem_gate_allows php; then
    local dd
    for dd in "${DOMAINS[@]}"; do
      if domain_app_needs_php "${DOMAIN_APP[$dd]:-basic}"; then
        die "--domain '${dd}' app=${DOMAIN_APP[$dd]} needs PHP: $(mem_gate_reason) (basic, node and pingvin sites are allowed)"
      fi
    done
  fi

  if [[ ${ENABLED[php]:-0} -eq 1 ]]; then
    if [[ -n ${OPT[php.ver]:-} ]]; then
      [[ ${OPT[php.ver]} =~ ^[0-9]+\.[0-9]+$ ]] \
        || die "--php ver='${OPT[php.ver]}' is invalid (use e.g. 8.5)"
      php_series_supported "${OPT[php.ver]}" \
        || die "--php ver=${OPT[php.ver]}: the source build supports PHP ${PHP_UPGRADE_MIN_SERIES:-8.1} and newer"
    fi
    [[ -z ${OPT[php.ext]+set} ]] || php_ext_validate "${OPT[php.ext]}"
    # --php is a first installation.  On a host that already runs PHP-FPM it
    # only re-applies the managed configuration of that version; changing the
    # version is --upgrade-php's job (it carries the extensions and custom
    # pools over).  Decided here, before --basic or anything else has run, and
    # shown by --dry-run: a request for another version must not get as far
    # as the installer.
    local php_installed
    php_installed=$(php_installed_version)
    if [[ -n $php_installed ]]; then
      if [[ -z ${OPT[php.ver]:-} ]]; then
        OPT[php.ver]=$php_installed
      elif [[ ${OPT[php.ver]} != "$php_installed" ]]; then
        die "PHP ${php_installed} is already installed and --php only performs a first installation; change the version with --upgrade-php=${OPT[php.ver]}"
      fi
    fi
    # One pool template serves every series (configs/php/www.conf).  A
    # requested series that is not installed yet must exist on php.net
    # before --basic changes the host: php_build_release prints the newest
    # X.Y.Z (empty when php.net and GitHub list none, or cannot be reached).
    # A dry run may be offline and skips the lookup; with no ver= the
    # install step builds the newest series.
    if (( ! DRY_RUN )); then
      [[ -f "${SCRIPT_DIR}/configs/php/www.conf" ]] \
        || die "The FPM pool template ${SCRIPT_DIR}/configs/php/www.conf is missing from this checkout"
      if [[ -n ${OPT[php.ver]:-} && ${OPT[php.ver]} != "$php_installed" ]] \
         && [[ -z $(php_build_release "${OPT[php.ver]}") ]]; then
        die "--php ver=${OPT[php.ver]}: php.net lists no stable release of that series (or php.net and GitHub could not be reached)"
      fi
    fi
  fi

  if [[ ${ENABLED[mariadb]:-0} -eq 1 ]]; then
    [[ -n ${OPT[mariadb.user]:-} ]] || die "--mariadb user= is required"
    [[ -n ${OPT[mariadb.pass]:-} ]] || die "--mariadb pass= is required"
    # size= defaults to auto: the shared memory planner sizes the buffer pool
    # from the live data, exactly as --optimize does.
    [[ -n ${OPT[mariadb.size]:-} ]] || OPT[mariadb.size]=auto
    [[ ${OPT[mariadb.user]} =~ ^[A-Za-z0-9_]+$ ]] \
      || die "--mariadb user= may only contain letters, digits and underscore"
    if mariadb_reserved_user "${OPT[mariadb.user]}"; then
      die "--mariadb user='${OPT[mariadb.user]}' is a MariaDB system account (root keeps its unix_socket login); choose an admin account name of your own"
    fi
    [[ ${OPT[mariadb.pass]} != *$'\n'* ]] || die "--mariadb pass= must not contain a newline"
    [[ ${OPT[mariadb.size]} == auto || ${OPT[mariadb.size]} =~ ^[1-9][0-9]*([mM][bB]?|[gG][bB]?)$ ]] \
      || die "--mariadb size='${OPT[mariadb.size]}' is invalid (use auto, 4gb, 512m, ...)"
    # The planner never sizes a pool below 128 MB; an explicit value under
    # that would be written by the installer and then raised by the first
    # --optimize (a restart for nothing).  Clamp it here so both paths agree.
    if [[ ${OPT[mariadb.size]} != auto ]] && (( $(size_to_mb "${OPT[mariadb.size]}") < 128 )); then
      warn "--mariadb size=${OPT[mariadb.size]} is below the 128 MB planner floor; using 128m"
      OPT[mariadb.size]=128m
    fi
    # Nor above the 80% memory budget (1.22.58): size=64g on an 8 GB host
    # was written verbatim and the plan only warned about the overcommit.
    local maria_cap_mb
    maria_cap_mb=$(( $(mem_total_mb) * 80 / 100 ))
    if [[ ${OPT[mariadb.size]} != auto ]] && (( maria_cap_mb >= 128 )) \
       && (( $(size_to_mb "${OPT[mariadb.size]}") > maria_cap_mb )); then
      warn "--mariadb size=${OPT[mariadb.size]} is above 80% of this host's RAM; using ${maria_cap_mb}m"
      OPT[mariadb.size]="${maria_cap_mb}m"
    fi
    local bind=${OPT[mariadb.bind]:-127.0.0.1}
    if ! normalize_mariadb_bind "$bind"; then
      die "--mariadb bind='${bind}' contains an invalid address '${BIND_BAD_TOKEN}'. Use comma-separated IPv4 addresses, ::1, and/or IPV4."
    fi
    OPT[mariadb.bind]=$REPLY
  fi

  if [[ ${ENABLED[valkey]:-0} -eq 1 ]]; then
    if [[ -n ${OPT[valkey.ram]:-} ]]; then
      [[ ${OPT[valkey.ram],,} == auto || ${OPT[valkey.ram]} =~ ^[1-9][0-9]*[gGmM]$ ]] \
        || die "--valkey ram='${OPT[valkey.ram]}' is invalid (use auto, 2g, 512m, ...)"
      OPT[valkey.ram]=${OPT[valkey.ram],,}
      if [[ ${OPT[valkey.ram]} != auto ]] && (( $(size_to_mb "${OPT[valkey.ram]}") < 128 )); then
        warn "--valkey ram=${OPT[valkey.ram]} is below the 128 MB planner floor; using 128m"
        OPT[valkey.ram]=128m
      fi
      # Nor above the 80% memory budget, like --mariadb size=: a maxmemory
      # above the RAM never evicts, and the kernel kills the server instead.
      local valkey_cap_mb
      valkey_cap_mb=$(( $(mem_total_mb) * 80 / 100 ))
      if [[ ${OPT[valkey.ram]} != auto ]] && (( valkey_cap_mb >= 128 )) \
         && (( $(size_to_mb "${OPT[valkey.ram]}") > valkey_cap_mb )); then
        warn "--valkey ram=${OPT[valkey.ram]} is above 80% of this host's RAM; using ${valkey_cap_mb}m"
        OPT[valkey.ram]="${valkey_cap_mb}m"
      fi
    fi
    # Only a value that was given is validated and stored.  An absent
    # policy= stays unset so install_valkey can keep what a previous run
    # wrote (allkeys-lru on a first install); writing the default back here
    # silently reset `policy=allkeys-lfu` on the next `--valkey` run
    # (noeviction, removed in 1.22.5, is not in the list).
    if [[ -n ${OPT[valkey.policy]:-} ]]; then
      case "${OPT[valkey.policy]}" in
        allkeys-lru|allkeys-lfu|volatile-lru|volatile-lfu|volatile-ttl|allkeys-random|volatile-random) ;;
        noeviction) die "--valkey policy=noeviction is invalid: removed in 1.22.5 (a full cache failed every write); keep allkeys-lru and size --valkey ram= for sessions plus cache" ;;
        *) die "--valkey policy='${OPT[valkey.policy]}' is invalid" ;;
      esac
    fi
  fi

  if [[ ${ENABLED[elastic]:-0} -eq 1 ]]; then
    local eram=${OPT[elastic.ram]:-auto}
    [[ ${eram,,} == auto || ${eram} =~ ^[1-9][0-9]*[gGmM]$ ]] \
      || die "--elastic ram='${eram}' is invalid (use auto, 4g, 512m, ...)"
    OPT[elastic.ram]=${eram,,}
    # Half of the RAM at most: Elasticsearch needs as much again outside the
    # heap (direct memory, page cache).
    local elastic_cap_mb
    elastic_cap_mb=$(( $(mem_total_mb) * 50 / 100 ))
    if [[ ${OPT[elastic.ram]} != auto ]] && (( elastic_cap_mb >= 512 )) \
       && (( $(size_to_mb "${OPT[elastic.ram]}") > elastic_cap_mb )); then
      warn "--elastic ram=${OPT[elastic.ram]} is above 50% of this host's RAM; using ${elastic_cap_mb}m"
      OPT[elastic.ram]="${elastic_cap_mb}m"
    fi
    local ehost=${OPT[elastic.host]:-localhost}
    # network.host is an address, never address:port (the HTTP port is a
    # separate key).  A colon here used to install a node that could not bind
    # and fail 180 s later; reject it at parse time.  Bracketed IPv6 is kept.
    if [[ $ehost == \[*\] ]]; then
      [[ ${ehost:1:${#ehost}-2} =~ ^[0-9A-Fa-f:]+$ ]] \
        || die "--elastic host='${ehost}' is not a valid IPv6 literal"
    elif [[ $ehost =~ ^[0-9.]+$ ]]; then
      validate_ipv4 "$ehost" || die "--elastic host='${ehost}' is not a valid IPv4 address"
    else
      [[ $ehost =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
        || die "--elastic host='${ehost}' must be a host name or IP address (no :port)"
    fi
    OPT[elastic.host]=$ehost
  fi

  if (( ${ENABLED[centrifugo]:-0} )); then centrifugo_validate_opts; fi

  if [[ ${ENABLED[others]:-0} -eq 1 ]]; then
    [[ ${#OTHERS[@]} -gt 0 ]] || die "--others requires at least one of: smartmon nvme gif nodejs sysstat"
    local item expanded=()
    for item in "${OTHERS[@]}"; do
      case "$item" in
        all) expanded+=(smartmon nvme gif nodejs sysstat) ;;
        smartmon|nvme|gif|nodejs|sysstat) expanded+=("$item") ;;
        *) die "--others: unknown package '${item}'" ;;
      esac
    done
    # de-duplicate while keeping order
    local seen=" "
    OTHERS=()
    for item in "${expanded[@]}"; do
      [[ $seen == *" ${item} "* ]] && continue
      seen+="${item} "
      OTHERS+=("$item")
    done
  fi
}

