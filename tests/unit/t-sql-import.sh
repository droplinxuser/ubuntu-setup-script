#!/usr/bin/env bash
# Unit tests for the --domain sql=FILE import (1.22.83):
#   SI1  domain_provision_database never sends a statement MariaDB refuses
#        (ERROR 1621 for SET SESSION max_allowed_packet stopped every import
#        at line 1), and puts the global packet limit back.
#   SI2  readers: .sql .gz .xz .zst .bz2 .lz4; a missing tool is installed.
#   SI3  tools/sql-import.pl: tables split over connections, secondary
#        indexes after the rows, foreign keys after every table, triggers and
#        views last, rows kept in order where the order could matter.
#   SI4  a truncated archive, a dump cut short, a refused statement and a
#        dump that switches database all fail the run.
#   SI5  number of connections from CPUs and RAM.
# No root, no services: `mariadb` is a stub that logs every connection and
# refuses what the real server refuses.
# Usage: bash tests/unit/t-sql-import.sh
# shellcheck disable=SC2034,SC2317,SC2329
set -Eeuo pipefail

if [[ -n ${SCRIPT_VERSION:-} ]]; then
  exec bash "${BASH_SOURCE[0]}"
fi

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
PASS=0
FAIL=0
TMP=$(mktemp -d /tmp/setup-test-sqlimport.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

export SETUP_TEST_SOURCE_ONLY=1
export SETUP_STATE_DIR="$TMP/state"
unset SETUP_DB_IMPORT_JOBS
# shellcheck disable=SC1090,SC1091
source "$ROOT/setup.sh"
trap - ERR
trap 'rm -rf "$TMP"' EXIT
set +e
mkdir -p "$SETUP_STATE_DIR" "$TMP/bin" "$TMP/log"

t_pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$*"; }
t_fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL  %s\n' "$*"
  printf '::error file=tests/unit/t-sql-import.sh,title=sql-import test failed::%s\n' "$*"
}
check() {
  local desc=$1
  shift
  if "$@"; then t_pass "$desc"; else t_fail "$desc"; fi
}
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }
eq() { [[ $1 == "$2" ]]; }
# before A B: the first line of the statement log with A comes before that with B
before() {
  local a b
  a=$(grep -nF -m1 -- "$1" "$TMP/log/all" | cut -d: -f1)
  b=$(grep -nF -m1 -- "$2" "$TMP/log/all" | cut -d: -f1)
  [[ -n $a && -n $b ]] && (( a < b ))
}

# The stub: -e statements go to $STUB_LOG/cmd, a connection's input to
# $STUB_LOG/conn.PID, the order in which statements complete to
# $STUB_LOG/all.  STUB_REFUSE is a pattern the "server" rejects.
cat > "$TMP/bin/mariadb" <<'STUB'
#!/usr/bin/perl
use strict; use warnings;
$| = 1;
my $log = $ENV{STUB_LOG};
if (!grep { $_ eq '-e' } @ARGV) { open my $f, '>>', "$log/args"; print $f "@ARGV\n" }
sub add { open my $f, '>>', "$log/$_[0]" or die; syswrite $f, $_[1]; close $f }
for my $i (0 .. $#ARGV) {
  next unless $ARGV[$i] eq '-e';
  my $q = $ARGV[$i + 1];
  add('cmd', "$q\n");
  print "67108864\n" if $q =~ /SELECT \@\@GLOBAL\.max_allowed_packet/;
  print "0\n" if $q =~ /COUNT\(\*\)/;
  print "demo\n" if $q =~ /SHOW DATABASES/;
  exit 0;
}
my $st = '';
while (my $l = <STDIN>) {
  add("conn.$$", $l);
  if ($l =~ /\ASELECT '(sql-import-done-\d+)';/) { print "$1\n"; next }
  $st .= $l;
  next unless $l =~ /;\s*\z/;
  add('all', $st);
  if ($st =~ /SET SESSION max_allowed_packet|[,;] *max_allowed_packet/) {
    print STDERR "ERROR 1621 (HY000) at line 1: SESSION variable 'max_allowed_packet' is read-only. Use SET GLOBAL to assign the value\n";
    exit 1;
  }
  if (length($ENV{STUB_REFUSE} // '') && $st =~ /$ENV{STUB_REFUSE}/) {
    print STDERR "--------------\n$st--------------\n\n";
    print STDERR "ERROR 1062 (23000) at line 1: refused\n";
    exit 1;
  }
  $st = '';
}
exit 0;
STUB
chmod +x "$TMP/bin/mariadb"
export PATH="$TMP/bin:$PATH" STUB_LOG="$TMP/log" STUB_REFUSE=""

# A dump in mariadb-dump's layout.  "big" passes the 1 MB chunk used below.
row_block() { # table rows-per-statement statements
  perl -e 'my ($t, $n, $s) = @ARGV; my $id = 0;
    for (1 .. $s) { print "INSERT INTO `$t` VALUES\n", join(",\n", map { $id++; "($id,$id,\x27" . ("x;\\n" x 25) . "\x27)" } 1 .. $n), ";\n" }' "$1" "$2" "$3"
}
table_head() { printf -- '--\n-- Table structure for table `%s`\n--\n\nDROP TABLE IF EXISTS `%s`;\n/*!40101 SET @saved_cs_client     = @@character_set_client */;\n/*!40101 SET character_set_client = utf8mb4 */;\n' "$1" "$1"; }
data_head() { printf -- '/*!40101 SET character_set_client = @saved_cs_client */;\n\n--\n-- Dumping data for table `%s`\n--\n\nSET @OLD_AUTOCOMMIT=@@AUTOCOMMIT, @@AUTOCOMMIT=0;\nLOCK TABLES `%s` WRITE;\n/*!40000 ALTER TABLE `%s` DISABLE KEYS */;\n' "$1" "$1" "$1"; }
data_end() { printf '/*!40000 ALTER TABLE `%s` ENABLE KEYS */;\nUNLOCK TABLES;\nCOMMIT;\nSET AUTOCOMMIT=@OLD_AUTOCOMMIT;\n' "$1"; }
{
  cat <<'SQL'
/*M!999999\- enable the sandbox mode */ 
-- MariaDB dump 10.19-11.8.6-MariaDB, for debian-linux-gnu (x86_64)
--
-- Host: localhost    Database: demo
-- ------------------------------------------------------

/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
/*!40101 SET NAMES utf8mb4 */;
/*!40014 SET @OLD_UNIQUE_CHECKS=@@UNIQUE_CHECKS, UNIQUE_CHECKS=0 */;

SQL
  table_head big
  cat <<'SQL'
CREATE TABLE `big` (
  `id` int(10) unsigned NOT NULL AUTO_INCREMENT,
  `k` int(11) NOT NULL,
  `t` text DEFAULT NULL COMMENT 'a, KEY `z` (`k`)',
  PRIMARY KEY (`id`),
  UNIQUE KEY `uk` (`k`),
  KEY `tk` (`t`(10),`k`),
  FULLTEXT KEY `ft` (`t`),
  CONSTRAINT `fk_small` FOREIGN KEY (`k`) REFERENCES `small` (`id`)
) ENGINE=InnoDB AUTO_INCREMENT=9 DEFAULT CHARSET=utf8mb4;
SQL
  data_head big; row_block big 1000 60; data_end big
  cat <<'SQL'
/*!50003 SET @saved_sql_mode       = @@sql_mode */ ;
DELIMITER ;;
/*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER big_ai AFTER INSERT ON big FOR EACH ROW BEGIN
INSERT INTO `small` VALUES (NEW.id,1,'x');
END */;;
DELIMITER ;
SQL
  table_head nounique
  printf 'CREATE TABLE `nounique` (\n  `id` int(11) NOT NULL,\n  `k` int(11) NOT NULL,\n  `t` text DEFAULT NULL,\n  UNIQUE KEY `id` (`id`),\n  KEY `k` (`k`)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;\n'
  data_head nounique; row_block nounique 1000 30; data_end nounique
  table_head myi
  printf 'CREATE TABLE `myi` (\n  `id` int(11) NOT NULL,\n  `k` int(11) NOT NULL,\n  `t` text DEFAULT NULL,\n  PRIMARY KEY (`id`),\n  KEY `k` (`k`)\n) ENGINE=MyISAM DEFAULT CHARSET=utf8mb4;\n'
  data_head myi; row_block myi 1000 30; data_end myi
  table_head small
  printf 'CREATE TABLE `small` (\n  `id` int(11) NOT NULL,\n  `k` int(11) NOT NULL,\n  `t` text DEFAULT NULL,\n  PRIMARY KEY (`id`),\n  KEY `k` (`k`)\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;\n'
  data_head small; row_block small 3 1; data_end small
  printf '/*!50001 CREATE VIEW `v` AS SELECT\n 1 AS `id` */;\n/*!50001 DROP VIEW IF EXISTS `v`*/;\n/*!50001 CREATE ALGORITHM=UNDEFINED */\n/*!50001 VIEW `v` AS select `small`.`id` AS `id` from `small` */;\n'
  printf '/*!40101 SET CHARACTER_SET_CLIENT=@OLD_CHARACTER_SET_CLIENT */;\n\n-- Dump completed on 2026-01-01  0:00:00\n'
} > "$TMP/dump.sql"

run_pl() { # file jobs reader... -> output; status in $rc
  rm -f "$TMP"/log/*
  local f=$1 j=$2; shift 2
  out=$(perl "$ROOT/tools/sql-import.pl" --db=demo --file="$f" --jobs="$j" --chunk-mb=1 -- "$@" 2>&1); rc=$?
  all=$(grep -v "^([0-9]" "$TMP/log/all" 2>/dev/null)
}
rows_of() { # table -> ids of its rows, in the order one connection got them
  local f
  for f in "$TMP"/log/conn.*; do
    awk -v t="INSERT INTO \`$1\` " 'index($0, "INSERT INTO ") == 1 { on = index($0, t) == 1; next } on && /^\(/ { split(substr($0, 2), a, ","); print a[1] }' "$f"
  done
}
conns_with() { grep -l "^INSERT INTO \`$1\`" "$TMP"/log/conn.* | wc -l | tr -d ' '; }

# ---------------------------------------------------------------------------
# SI3: the split
# ---------------------------------------------------------------------------
run_pl "$TMP/dump.sql" 4 cat
check "split: a complete dump exits 0" eq "$rc" 0
check "split: no connection uses TLS or reconnects" \
  eq "$(grep -c -- '--skip-reconnect --skip-ssl' "$TMP/log/args") $(wc -l < "$TMP/log/args" | tr -d ' ')" "5 5"
check "split: every row of the large table arrives exactly once" \
  eq "$(rows_of big | sort -n | uniq | wc -l | tr -d ' ') $(rows_of big | wc -l | tr -d ' ')" "60000 60000"
check "split: the large table uses several connections" test "$(conns_with big)" -gt 1
check "split: the large table is created without its UNIQUE and plain keys" \
  lacks "$(sed -n '/^CREATE TABLE `big`/,/^)/p' "$TMP/log/all" | sed -n '/COMMENT/!p')" "KEY \`tk\`"
check "split: the primary and full-text keys stay in CREATE TABLE, with no comma left over" \
  has "$all" $'  PRIMARY KEY (`id`),\n  FULLTEXT KEY `ft` (`t`)\n) ENGINE=InnoDB'
check "split: the secondary keys are added in one ALTER" \
  has "$all" $'ALTER TABLE `big`\n  ADD UNIQUE KEY `uk` (`k`),\n  ADD KEY `tk` (`t`(10),`k`);'
check "split: ... after the last row" test "$(grep -n '^INSERT INTO `big`' "$TMP/log/all" | tail -n 1 | cut -d: -f1)" -lt "$(grep -n 'ADD UNIQUE KEY `uk`' "$TMP/log/all" | cut -d: -f1)"
check "split: foreign keys come after the parent table's rows" before 'INSERT INTO `small` VALUES' 'ADD CONSTRAINT `fk_small`'
check "split: the trigger comes after every row and key" before 'ADD CONSTRAINT `fk_small`' 'TRIGGER big_ai'
check "split: a statement inside the trigger is not taken for rows" eq "$(grep -c 'NEW.id,1' "$TMP/log/all")" 1
check "split: the view comes last, placeholder first" before 'CREATE VIEW `v`' 'ALGORITHM=UNDEFINED'
check "split: rows commit per chunk, not once at the end" test "$(grep -c '^COMMIT;' "$TMP/log/all")" -gt 6
for t in nounique myi; do
  check "split: ${t} keeps its rows on one connection" eq "$(conns_with "$t")" 1
  check "split: ${t} keeps its rows in dump order" eq "$(rows_of "$t" | md5sum)" "$(seq 1 30000 | md5sum)"
  check "split: ${t} keeps its keys in CREATE TABLE" has "$(sed -n "/^CREATE TABLE \`$t\`/,/^)/p" "$TMP/log/all")" 'KEY `k` (`k`)'
done
check "split: MyISAM keys are switched off and on around the rows" eq "$(grep -c 'ALTER TABLE `myi` .*ABLE KEYS' "$TMP/log/all")" 2
check "split: every data connection gets the dump's session settings" \
  eq "$(grep -l '^INSERT INTO' "$TMP"/log/conn.* | xargs grep -L 'SET NAMES utf8mb4')" ""
run_pl "$TMP/dump.sql" 1 cat
check "split: one connection loads the same dump" eq "$rc $(rows_of big | wc -l | tr -d ' ')" "0 60000"

printf 'CREATE TABLE a (id int);\nINSERT INTO a VALUES (1);\n' > "$TMP/hand.sql"
run_pl "$TMP/hand.sql" 4 cat
check "other SQL: passed through one connection in one transaction" \
  bash -c '[[ $1 == 0 && $2 == *"autocommit=0"*"INSERT INTO a VALUES (1);"*"COMMIT;"* && $(ls "$3"/conn.* | wc -l) -eq 1 ]]' _ "$rc" "$all" "$TMP/log"

# ---------------------------------------------------------------------------
# SI4: failures
# ---------------------------------------------------------------------------
gzip -c "$TMP/dump.sql" > "$TMP/dump.sql.gz"
head -c "$(( $(wc -c < "$TMP/dump.sql.gz") * 2 / 3 ))" "$TMP/dump.sql.gz" > "$TMP/cut.sql.gz"
run_pl "$TMP/cut.sql.gz" 4 gzip -dc
check "fail: a truncated archive" bash -c '[[ $1 != 0 && $2 == *"truncated or corrupt archive"* ]]' _ "$rc" "$out"
check "fail: ... and no trigger or view is created after it" lacks "$all" "TRIGGER"
gzip -c "$TMP/hand.sql" | head -c 40 > "$TMP/cuth.sql.gz"
run_pl "$TMP/cuth.sql.gz" 4 gzip -dc
check "fail: a truncated archive of other SQL is never committed" bash -c '[[ $1 != 0 && $2 != *COMMIT* ]]' _ "$rc" "$all"
grep -v '^-- Dump completed' "$TMP/dump.sql" > "$TMP/nofoot.sql"
run_pl "$TMP/nofoot.sql" 2 cat
check "fail: a dump without its \"Dump completed\" line" bash -c '[[ $1 != 0 && $2 == *"cut short"* ]]' _ "$rc" "$out"
head -c 3000000 "$TMP/dump.sql" > "$TMP/half.sql"
run_pl "$TMP/half.sql" 2 cat
check "fail: a plain dump that ends inside a statement" bash -c '[[ $1 != 0 && $2 == *"cut short"* ]]' _ "$rc" "$out"
STUB_REFUSE='INSERT INTO `nounique`' run_pl "$TMP/dump.sql" 4 cat
check "fail: a refused statement, naming the table" bash -c '[[ $1 != 0 && $2 == *"ERROR 1062"*"nounique"* ]]' _ "$rc" "$out"
check "fail: the refused rows are not printed" bash -c '[[ ${#1} -lt 1000 && $1 != *"x;"* ]]' _ "$out"
STUB_REFUSE='ADD UNIQUE KEY' run_pl "$TMP/dump.sql" 4 cat
check "fail: a refused index build" bash -c '[[ $1 != 0 && $2 == *"indexes of table big"* ]]' _ "$rc" "$out"
check "fail: the packet limit is back after a failure" eq "$(grep 'SET GLOBAL' "$TMP/log/cmd" | tail -n 1)" "SET GLOBAL max_allowed_packet=67108864"
# Deep in the file, past the 256 KB domain_provision_database looks at.
sed 's/^-- Table structure for table `small`$/USE `other`;/' "$TMP/dump.sql" > "$TMP/use.sql"
run_pl "$TMP/use.sql" 2 cat
check "fail: a dump that switches to another database further down" \
  bash -c '[[ $1 != 0 && $2 == *"switches to database '"'other'"'"* && $3 != *"USE "* ]]' _ "$rc" "$out" "$all"

# ---------------------------------------------------------------------------
# SI1, SI2: through domain_provision_database
# ---------------------------------------------------------------------------
declare -A DOMAIN_DB=([d.example]=demo) DOMAIN_DB_USER=() DOMAIN_DB_PASS=() DOMAIN_SQL=()
provision() { # file -> $out $rc
  rm -f "$TMP"/log/*
  DOMAIN_SQL[d.example]=$1
  out=$( ( set -o pipefail; if domain_provision_database d.example; then echo IMPORTED; fi ) 2>&1 ); rc=$?
  all=$(grep -v "^([0-9]" "$TMP/log/all" 2>/dev/null)
}
provision "$TMP/dump.sql"
check "domain: the import is accepted by a server whose session packet limit is read-only" has "$out" IMPORTED
check "domain: the rows reached MariaDB" has "$all" 'INSERT INTO `small`'
check "domain: the packet limit is raised for the connections only" \
  eq "$(grep 'SET GLOBAL' "$TMP/log/cmd" | paste -sd' ' -)" "SET GLOBAL max_allowed_packet=1073741824 SET GLOBAL max_allowed_packet=67108864"
provision "$TMP/cut.sql.gz"
check "domain: a truncated archive ends the run" bash -c '[[ $1 != 0 && $2 != *IMPORTED* && $2 == *"partially loaded"* ]]' _ "$rc" "$out"
for pair in 'gz gzip' 'xz xz' 'zst zstd' 'bz2 bzip2' 'lz4 lz4'; do
  read -r ext tool <<<"$pair"
  if ! command -v "$tool" >/dev/null 2>&1; then printf 'SKIP  domain: .%s (%s is not installed here)\n' "$ext" "$tool"; continue; fi
  "$tool" -c < "$TMP/dump.sql" > "$TMP/r.sql.$ext"
  provision "$TMP/r.sql.$ext"
  check "domain: .sql.${ext} is read" bash -c '[[ $1 == *IMPORTED* && $2 == *"INSERT INTO \`small\`"* ]]' _ "$out" "$all"
done
check "reader: .lz4 uses lz4" eq "$(domain_sql_reader /root/a.sql.lz4 | paste -sd' ' -)" "lz4 -dc"
(
  command() { [[ $1 == -v && $2 == lz4 && ! -f $TMP/lz4.in ]] && return 1; builtin command "$@"; }
  pkg_record_origin() { :; }
  apt_install() { printf '%s\n' "$*" > "$TMP/lz4.in"; }
  DOMAIN_SQL[d.example]=$TMP/none.sql.lz4; cp "$TMP/dump.sql" "$TMP/none.sql.lz4"
  domain_provision_database d.example
) >/dev/null 2>&1
check "reader: a missing lz4 is installed" eq "$(cat "$TMP/lz4.in" 2>/dev/null)" lz4
check "help: lists .lz4" has "$(cat "$ROOT/lib/cli.sh")" ".lz4"

# ---------------------------------------------------------------------------
# SI5: connections
# ---------------------------------------------------------------------------
jobs_for() { ( c=$1 m=$2; nproc() { echo "$c"; }; mem_total_mb() { echo "$m"; }; domain_sql_import_jobs ); }
while read -r cpus ram want; do
  check "jobs: ${cpus} CPUs and ${ram} MB use ${want}" eq "$(jobs_for "$cpus" "$ram")" "$want"
done <<'CASES'
1 2048 1
2 3900 2
4 3900 2
12 3900 4
12 64000 6
48 128000 8
CASES
check "jobs: SETUP_DB_IMPORT_JOBS overrides" eq "$(SETUP_DB_IMPORT_JOBS=3 jobs_for 12 64000)" 3

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
