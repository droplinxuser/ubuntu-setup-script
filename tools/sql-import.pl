#!/usr/bin/perl
# Load one SQL dump into an empty MariaDB database over several connections.
# Called by domain_provision_database (lib/services.sh) for --domain sql=FILE.
#
#   perl sql-import.pl --db=NAME --file=DUMP [--jobs=N] [--chunk-mb=N]
#                      [--index-dir=DIR] [--client=mariadb] -- READER [ARGS]
#
# READER decompresses standard input to standard output (cat, gzip -dc, ...).
#
# A dump written by mariadb-dump/mysqldump (recognised by its "-- MariaDB
# dump" / "-- MySQL dump" header) is split while it is read; nothing is
# spooled to disk:
#   * a table that fits one chunk is created and filled by one connection;
#   * a larger InnoDB table is created without its secondary indexes, its
#     INSERTs are spread over all connections in transactions of one chunk,
#     and the indexes are built in one ALTER TABLE once its rows are in.
#     (Keeping them during the load was a third faster with the whole
#     database in the buffer pool, but left it 20 % larger on disk, and
#     random inserts stall when the pool is small, as on a new server);
#   * foreign keys are added when every table is complete;
#   * triggers, views, routines and events run last, in dump order.
# These keep their rows on one connection in dump order: engines other than
# InnoDB, and tables that keep a UNIQUE, SPATIAL or VECTOR key while loading.
# A statement the splitter does not know waits for everything before it and
# then runs alone, so order is never changed where it could matter.
# Any other SQL file (phpMyAdmin, hand-written) is passed byte for byte to
# one connection in one transaction.
#
# Exit status 0 only when the reader succeeded, the dump is complete (its
# "-- Dump completed" line included) and MariaDB confirmed every statement.
# On failure the database holds a partial load.
#
# Only modules of perl-base (always present on Ubuntu) are used.
use strict;
use warnings;
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK SEEK_CUR);
use POSIX qw(WNOHANG);
use Errno qw(EAGAIN EINTR EWOULDBLOCK);
use Time::HiRes qw(time);

my %o = (jobs => 1, 'chunk-mb' => 8, client => 'mariadb', 'index-dir' => '',
         db => '', file => '', progress => 60);
while (@ARGV) {
  my $a = shift @ARGV;
  last if $a eq '--';
  die "sql-import: unknown argument '$a'\n"
    unless $a =~ /\A--([a-z-]+)=(.*)\z/s && exists $o{$1};
  $o{$1} = $2;
}
my @reader = @ARGV;
die "sql-import: --db= and --file= and a reader are required\n"
  unless $o{db} =~ /\A[A-Za-z0-9_]+\z/ && length $o{file} && @reader;
for my $k (qw(jobs chunk-mb)) {
  die "sql-import: --$k= must be a whole number above 0\n" unless $o{$k} =~ /\A[1-9][0-9]{0,3}\z/;
}
die "sql-import: invalid --index-dir=\n" if $o{'index-dir'} =~ /['\\\n]/;

$| = 1;                     # progress lines reach the run log at once
my $CHUNK  = $o{'chunk-mb'} * 1048576;
my $PACKET = 1073741824;
my $NAME   = qr/`((?:[^`]|``)+)`/;
my $owner  = $$;

my ($reader_pid, $rd, $dump_fh);
my @lanes;                  # data connections
my $ctl;                    # connection for DDL, barriers and the tail
my $old_packet;             # global max_allowed_packet to put back
my $token = 0;
my ($bytes_out, $tables_done, $last_note, $now_table) = (0, 0, time, '');

$SIG{PIPE} = 'IGNORE';
for my $s (qw(INT TERM HUP)) {
  next if defined $SIG{$s} && $SIG{$s} eq 'IGNORE';
  $SIG{$s} = sub { fail("interrupted (SIG$s)") };
}

sub restore_packet {
  return unless defined $old_packet;
  my $v = $old_packet;
  undef $old_packet;
  system($o{client}, '-e', "SET GLOBAL max_allowed_packet=$v") == 0
    or print STDERR "sql-import: could not set max_allowed_packet back to $v; it stays at $PACKET until MariaDB restarts\n";
}

sub fail {
  my ($msg) = @_;
  $SIG{$_} = 'IGNORE' for qw(INT TERM HUP);
  kill 'TERM', grep { defined } $reader_pid, map { $_->{pid} } grep { defined } $ctl, @lanes;
  restore_packet();
  print STDERR "sql-import: $msg\n";
  exit 1;
}
# A Perl error must not skip the clean-up above.
$SIG{__DIE__} = sub {
  return if $^S || !defined $^S || $$ != $owner;
  my $m = "$_[0]";
  chomp $m;
  fail("internal error: $m");
};

# --- connections ------------------------------------------------------------

sub set_nonblock {
  my ($fh) = @_;
  my $f = fcntl($fh, F_GETFL, 0);
  fcntl($fh, F_SETFL, $f | O_NONBLOCK) or die "fcntl: $!";
  # F_SETPIPE_SZ: fewer wake-ups per statement.  Linux only; best effort.
  fcntl($fh, 1031, 1048576) if $^O eq 'linux';
}

sub connect_lane {
  my ($label) = @_;
  pipe(my $cr, my $pw) or die "pipe: $!";
  pipe(my $pr, my $cw) or die "pipe: $!";
  open(my $err, '+>', undef) or die "temporary file: $!";
  my $pid = fork();
  die "fork: $!" unless defined $pid;
  if (!$pid) {
    $SIG{$_} = 'DEFAULT' for qw(PIPE __DIE__);
    open(STDIN,  '<&', $cr) or POSIX::_exit(127);
    open(STDOUT, '>&', $cw) or POSIX::_exit(127);
    open(STDERR, '>&', $err) or POSIX::_exit(127);
    # --skip-reconnect: a reconnected session would have lost its settings.
    # --skip-ssl: MariaDB 11.4+ encrypts the local socket too.  Besides the
    # CPU, a TLS connection that was cut off leaves its error behind on the
    # server's pooled thread, and the next large statement read there failed
    # with "Server has gone away" (11.8.6, thread_handling=pool-of-threads).
    no warnings 'exec';
    exec { $o{client} } $o{client}, '--batch', '--skip-column-names', '--unbuffered',
      '--skip-reconnect', '--skip-ssl', "--max-allowed-packet=$PACKET", $o{db};
    POSIX::_exit(127);
  }
  close $cr; close $cw;
  binmode $pw; binmode $pr;
  set_nonblock($pw); set_nonblock($pr);
  return { pid => $pid, in => $pw, out => $pr, err => $err, q => [], off => 0, rbuf => '',
           wait => undef, done => undef, label => $label, what => 'connecting' };
}

# Queue SQL on an idle lane; $done runs when MariaDB has confirmed all of it.
sub send_job {
  my ($l, $what, $sql, $done) = @_;
  $l->{wait} = 'sql-import-done-' . ++$token;
  $l->{what} = $what;
  $l->{done} = $done;
  $l->{q}    = [ref $sql ? @$sql : $sql, "SELECT '$l->{wait}';\n"];
  $l->{off}  = 0;
}

# One round of I/O with every connection; $wait is the longest pause.
sub pump {
  my ($wait) = @_;
  my ($r, $w) = ('', '');
  for my $l (grep { defined && defined $_->{out} } $ctl, @lanes) {
    vec($r, fileno $l->{out}, 1) = 1;
    vec($w, fileno $l->{in}, 1) = 1 if @{ $l->{q} };
  }
  my $n = select($r, $w, undef, $wait);
  return if $n <= 0;
  for my $l (grep { defined && defined $_->{out} } $ctl, @lanes) {
    if (@{ $l->{q} } && vec($w, fileno $l->{in}, 1)) {
      while (@{ $l->{q} }) {
        my $k = syswrite($l->{in}, $l->{q}[0], 1048576, $l->{off});
        if (!defined $k) {
          last if $! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR;
          lane_died($l);
        }
        $l->{off} += $k;
        if ($l->{off} >= length $l->{q}[0]) { shift @{ $l->{q} }; $l->{off} = 0; }
      }
    }
    if (vec($r, fileno $l->{out}, 1)) {
      my $k = sysread($l->{out}, $l->{rbuf}, 65536, length $l->{rbuf});
      if (!defined $k) {
        next if $! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR;
        lane_died($l);
      }
      lane_died($l) if $k == 0;
      # Anything but the token is the result of a SELECT in the dump.
      while ($l->{rbuf} =~ s/\A([^\n]*)\n//) {
        next unless defined $l->{wait} && $1 eq $l->{wait};
        my $done = $l->{done};
        @$l{qw(wait done what)} = (undef, undef, 'idle');
        $done->() if $done;
      }
    }
  }
}

# The client prints the refused statement in front of the error: up to a
# megabyte of the site's rows, which must not reach the run log.
sub client_error {
  my ($l) = @_;
  my $last = '';
  seek($l->{err}, 0, 0);
  while (my $line = readline $l->{err}) { $last = $line if $line =~ /\AERROR \d+/; }
  chomp $last;
  print STDERR substr($last, 0, 400), "\n" if length $last;
}

sub lane_died {
  my ($l) = @_;
  waitpid($l->{pid}, 0);
  my $st = $? >> 8;
  undef $l->{pid};
  client_error($l);
  fail("the MariaDB client ended (exit $st) at: $l->{what}");
}

sub note_progress {
  return if !$o{progress} || time - $last_note < $o{progress};
  $last_note = time;
  my $size = -s $dump_fh;
  my $pos  = sysseek($dump_fh, 0, SEEK_CUR);   # shared with the reader
  my $pct  = $size && $pos ? sprintf('%d%% of the file read', 100 * $pos / $size) : 'reading';
  my $busy = join ', ', map { $_->{what} } grep { defined $_->{wait} && $_->{what} =~ /\Aindexes/ } @lanes;
  printf STDOUT "    %s, %d MB of SQL, %d table(s) complete%s%s\n", $pct, $bytes_out / 1048576,
    $tables_done, length $now_table ? ", reading $now_table" : '', length $busy ? "; building $busy" : '';
}

sub wait_for {
  my ($cond) = @_;
  until ($cond->()) { pump(5); note_progress(); }
}

sub run_ctl {
  my ($what, $sql) = @_;
  my $ok = 0;
  send_job($ctl, $what, $sql, sub { $ok = 1 });
  wait_for(sub { $ok });
}

# --- scheduling -------------------------------------------------------------
# @ready holds index builds; they go before new rows so that a finished table
# is indexed while the next ones load.
my @ready;

sub dispatch_ready {
  for my $l (@lanes) {
    last unless @ready;
    next if defined $l->{wait};
    my $j = shift @ready;
    send_job($l, @$j);
  }
}

# Hand rows to a connection: the given one, or whichever is idle first.
sub send_rows {
  my ($pin, $what, $sql, $done) = @_;
  my $lane;
  wait_for(sub {
    dispatch_ready();
    for my $l ($pin ? $pin : @lanes) {
      next if defined $l->{wait};
      $lane = $l;
      return 1;
    }
    return 0;
  });
  send_job($lane, $what, $sql, $done);
  pump(0);
  return $lane;
}

sub wait_idle {
  wait_for(sub { dispatch_ready(); !@ready && !grep { defined $_->{wait} } @lanes });
}

# --- tables -----------------------------------------------------------------

my %tables;        # name -> state
my $cur;           # table being read
my @fks;           # [table, definitions]
my @preamble;      # session settings of the dump header
my $tail = '';     # triggers, views, routines, events, footer
my $in_delim = 0;
my $in_head = 1;   # still in the dump header
my ($headers, $complete) = (0, 0);

# Split the CREATE TABLE of a SHOW CREATE TABLE listing.  Returns undef when a
# line is not understood; the table is then created exactly as dumped.
sub plan_table {
  my ($sql) = @_;
  my ($name, $body, $opts) = $sql =~ /\ACREATE (?:OR REPLACE )?TABLE (?:IF NOT EXISTS )?$NAME \(\n(.*)\n(\).*)\z/s
    or return undef;
  my $head = substr($sql, 0, index($sql, "\n") + 1);
  my %t = (name => $name, create => $sql, rows => [], size => 0, open => 0,
           ended => 0, spread => 0, created => 0, defer => [], slim => $sql);
  my ($engine) = $opts =~ /\A\)[^\n]*?\bENGINE=(\w+)/;
  $t{innodb} = defined $engine && lc $engine eq 'innodb';
  my (@keep, @keys, @fk, $pk, $ai, $pinned);
  for my $line (split /,\n/, $body) {
    if ($line =~ /\n/ || $line !~ /\A  (?:`|PRIMARY KEY|UNIQUE KEY|KEY|FULLTEXT KEY|SPATIAL KEY|VECTOR KEY|CONSTRAINT|CHECK|PERIOD)/) {
      return \%t;
    }
    if ($line =~ /\A  CONSTRAINT $NAME FOREIGN KEY /) { push @fk, $line; next; }
    if ($line =~ /\A  (?:UNIQUE )?KEY /) { push @keys, $line; next; }
    $pk = $1 if $line =~ /\A  PRIMARY KEY \($NAME/;
    $ai = $1 if $line =~ /\A  $NAME .*\bAUTO_INCREMENT\b/;
    $pinned = 1 if $line =~ /\A  (?:SPATIAL|VECTOR|PERIOD)/;
    push @keep, $line;
  }
  $pinned = 1 if $opts =~ /SYSTEM VERSIONING/;
  # Foreign keys of every engine's table wait for the parent tables.
  my $whole = join ",\n", @keep, @keys;
  $t{create} = "$head$whole\n$opts" if @fk;
  $t{slim}   = $t{create};
  $t{fk}     = \@fk;
  return \%t unless $t{innodb};
  # The clustered index and the AUTO_INCREMENT column must not depend on a key
  # that is added later; generated columns and partitions keep their keys.
  if (@keys && defined $pk && (!defined $ai || $ai eq $pk) && !$pinned
      && $body !~ / AS \(/ && $opts !~ /PARTITION BY/) {
    $t{defer} = [map { s/\A  //r } @keys];
    $t{slim}  = $head . join(",\n", @keep) . "\n$opts";
    $t{spread} = 1;
  } elsif (!$pinned && !grep { /\A  UNIQUE/ } @keys) {
    $t{spread} = 1;
  }
  return \%t;
}

# SHOW CREATE TABLE text is UTF-8 whatever character set the rows use; the
# dump switches around it and so do the statements made from it.
sub utf8_ddl {
  return "SET \@sql_import_cs=\@\@character_set_client, character_set_client=utf8mb4;\n$_[0]SET character_set_client=\@sql_import_cs;\n";
}

sub flush_rows {
  my ($t) = @_;
  return unless @{ $t->{rows} };
  my $rows = $t->{rows};
  $t->{rows} = [];
  $t->{size} = 0;
  $t->{open}++;
  my $lane = send_rows($t->{spread} ? undef : $t->{pin}, "rows of table $t->{name}",
    [@$rows, "COMMIT;\n"], sub { $t->{open}--; table_rows_done($t) });
  $t->{pin} = $lane unless $t->{spread};
}

sub create_now {
  my ($t, $sql) = @_;
  return if $t->{created}++;
  run_ctl("CREATE TABLE $t->{name}", utf8_ddl($sql));
}

sub table_rows_done {
  my ($t) = @_;
  return if $t->{open} || !$t->{ended} || $t->{finished}++;
  if ($t->{deferred}) {
    (my $n = $t->{name}) =~ s/^|$/`/g;
    push @ready, ["indexes of table $t->{name}",
      utf8_ddl("ALTER TABLE $n\n" . join(",\n", map { "  ADD $_" } @{ $t->{defer} }) . ";\n"),
      sub { $tables_done++ }];
  } else {
    $tables_done++;
  }
}

sub add_rows {
  my ($t, $rec) = @_;
  push @{ $t->{rows} }, $rec;
  $t->{size} += length $rec;
  return if $t->{size} < $CHUNK;
  if (!$t->{created}) {
    $t->{deferred} = 1 if @{ $t->{defer} };
    create_now($t, $t->{slim});
  }
  flush_rows($t);
}

sub end_table {
  my $t = $cur or return;
  undef $cur;
  $now_table = '';
  push @fks, [$t->{name}, $t->{fk}] if $t->{fk} && @{ $t->{fk} };
  if (!$t->{created}) {
    # Small (or empty): one connection creates and fills it.
    $t->{created} = $t->{ended} = 1;
    my $rows = $t->{rows};
    $t->{rows} = [];
    $t->{open}++;
    send_rows(undef, "table $t->{name}", [utf8_ddl($t->{create}), @$rows, "COMMIT;\n"],
      sub { $t->{open}--; table_rows_done($t) });
    return;
  }
  flush_rows($t);
  $t->{ended} = 1;
  table_rows_done($t);
}

# Everything read so far is loaded, indexed and (with $all) linked and
# followed by its triggers, views and routines.
sub barrier {
  my ($all) = @_;
  end_table();
  wait_idle();
  my @add = splice @fks;
  for my $f (@add) {
    (my $n = $f->[0]) =~ s/^|$/`/g;
    run_ctl("foreign keys of table $f->[0]",
      utf8_ddl("ALTER TABLE $n\n" . join(",\n", map { s/\A  /  ADD /r } @{ $f->[1] }) . ";\n"));
  }
  if ($all && length $tail) {
    my $sql = $tail;
    $tail = '';
    run_ctl('triggers, views, routines and events', $sql);
  }
}

my $session = "SET SESSION sql_log_bin=0;\nSET SESSION wait_timeout=604800, net_read_timeout=3600, net_write_timeout=3600, max_statement_time=0;\n";
if (length $o{'index-dir'}) { $session .= "SET SESSION innodb_tmpdir='$o{'index-dir'}';\n"; }

# Give every data connection the session settings of the dump header.
# unique_checks=1: with 0, InnoDB's bulk load locks an empty table for one
# connection, and the others would queue behind it.
sub start_rows {
  $in_head = 0;
  my $n = @lanes;
  for my $l (@lanes) {
    send_job($l, 'the session settings of the dump header',
      [@preamble, "SET foreign_key_checks=0, unique_checks=1, autocommit=0;\n"], sub { $n-- });
  }
  run_ctl('the session settings', "SET foreign_key_checks=0;\n");
  wait_for(sub { !$n });
}

sub other_database {
  my ($db) = @_;
  fail("the dump switches to database '$db' (CREATE DATABASE/USE); dump without --databases or pass db=$db")
    if $db ne $o{db};
}

# One statement of a mariadb-dump stream, with the comments in front of it.
sub statement {
  my ($rec) = @_;
  if ($in_delim) {
    $tail .= $rec;
    $in_delim = 0 if $rec =~ /^DELIMITER ;\n\z/m;
    return;
  }
  # Rows first: nearly all of a dump.
  if ($cur && $rec =~ /\A(?:INSERT|REPLACE) (?:[A-Z_]+ )*INTO $NAME /) {
    if ($1 eq $cur->{name}) { add_rows($cur, $rec); return; }
  }
  my $sql = $rec;
  while ($sql =~ s/\A(--[^\n]*\n|\s+|\/\*M?!999999\\-[^\n]*\n)//) {
    my $c = $1;
    if ($c =~ /\A-- (?:MariaDB|MySQL) dump /) {
      # A second dump in the same file starts with its own settings.
      barrier(1) if $headers++;
      fail('a dump in this file has no "-- Dump completed" line: it was cut short') if $headers > 1 && !$complete;
      ($complete, $in_head, @preamble) = (0, 1);
    } elsif ($c =~ /\A-- Dump completed/) {
      $complete = 1;
    } elsif ($c =~ /\A\/\*M?!/) {
      push @preamble, $c;       # the client's sandbox mode (no shell commands)
      run_ctl('the sandbox mode', $c);
    }
  }
  return unless length $sql;

  if ($sql =~ /\A(?:INSERT|REPLACE) (?:[A-Z_]+ )*INTO $NAME /) {
    my $name = $1;
    end_table();
    start_rows() if $in_head;
    # Rows apart from their CREATE TABLE: after everything else, in order.
    barrier(0);
    $cur = { name => $name, rows => [], size => 0, open => 0, ended => 0, created => 1, defer => [] };
    add_rows($cur, $sql);
    return;
  }
  if ($sql =~ /\A\/\*!40000 ALTER TABLE $NAME (?:DISABLE|ENABLE) KEYS \*\/;\n\z/) {
    # A no-op for InnoDB; MyISAM and Aria build their indexes in one pass.
    if ($cur && $cur->{name} eq $1 && defined $cur->{innodb} && !$cur->{innodb}) {
      add_rows($cur, $sql);
    }
    return;
  }
  # The splitter makes its own transactions, and its own switch to UTF-8 around
  # table definitions (utf8_ddl).
  return if $sql =~ /\A(?:LOCK TABLES |UNLOCK TABLES;|COMMIT;|START TRANSACTION;|BEGIN;)/i;
  return if $sql =~ /\ASET (?:\@OLD_AUTOCOMMIT ?= ?\@\@AUTOCOMMIT, ?)?(?:\@\@)?AUTOCOMMIT ?= ?(?:[01]|\@OLD_AUTOCOMMIT);\n\z/i;
  return if $sql =~ /\A(?:\/\*!40101 )?SET (?:\@saved_cs_client\s*=\s*\@\@character_set_client|character_set_client\s*=\s*(?:utf8(?:mb[34])?|\@saved_cs_client))\s*(?:\*\/\s*)?;\n\z/;
  end_table();

  if ($sql =~ /\ADELIMITER /) {
    $tail .= $sql;
    $in_delim = 1 unless $sql =~ /\ADELIMITER ;\n\z/;
    return;
  }
  # Views (50001), triggers and routines (50003), events (50106).
  if ($sql =~ /\A\/\*!50001 CREATE (?:VIEW|TABLE) /) { $tail .= utf8_ddl($sql); return; }
  if ($sql =~ /\A\/\*!5\d{4} /) { $tail .= $sql; return; }

  if ($sql =~ /\A(?:\/\*M?!\d+ )?SET (?!GLOBAL\b|PASSWORD\b)/i) {
    if ($in_head) { push @preamble, $sql; run_ctl('a session setting', $sql); return; }
    if ($sql =~ /=\s*\@OLD_/i) { $tail .= $sql; return; }
    # A new setting between tables applies to everything after it.
    barrier(1);
    push @preamble, $sql;
    run_ctl('a session setting', $sql);
    start_rows();
    return;
  }
  if ($sql =~ /\A(?:\/\*!\d+ )?(CREATE|DROP) DATABASE (?:\/\*!32312 )?(?:IF (?:NOT )?EXISTS)?(?:\s*\*\/)?\s*$NAME/i) {
    other_database($2);
    return;                     # db= exists already, with its grants
  }
  if ($sql =~ /\AUSE `?([^`;\s]+)`?/i) { other_database($1); return; }

  start_rows() if $in_head;
  if ($sql =~ /\ADROP TABLE IF EXISTS $NAME;\n\z/) {
    barrier(0) if $tables{$1};
    delete $tables{$1};
    run_ctl("DROP TABLE $1", utf8_ddl($sql));
    return;
  }
  if ($sql =~ /\ACREATE (?:OR REPLACE )?TABLE / and my $t = plan_table($sql)) {
    barrier(0) if $tables{ $t->{name} };
    $cur = $tables{ $t->{name} } = $t;
    $now_table = $t->{name};
    return;
  }
  if ($sql =~ /\A(?:CREATE SEQUENCE|DROP SEQUENCE|DO SETVAL|SELECT SETVAL)/i) {
    run_ctl('a sequence', utf8_ddl($sql));
    return;
  }
  (my $first = substr $sql, 0, 60) =~ s/\s+/ /g;
  barrier(1);
  run_ctl("statement: $first", $sql);
}

# --- reading ----------------------------------------------------------------

open($dump_fh, '<', $o{file}) or die "cannot read $o{file}: $!\n";
pipe($rd, my $rw) or die "pipe: $!";
$reader_pid = fork();
die "fork: $!" unless defined $reader_pid;
if (!$reader_pid) {
  $SIG{$_} = 'DEFAULT' for qw(PIPE __DIE__);
  open(STDIN,  '<&', $dump_fh) or POSIX::_exit(127);
  open(STDOUT, '>&', $rw) or POSIX::_exit(127);
  no warnings 'exec';
  exec { $reader[0] } @reader;
  POSIX::_exit(127);
}
close $rw;
binmode $rd;
fcntl($rd, 1031, 1048576) if $^O eq 'linux';

sub reader_ok {
  waitpid($reader_pid, 0);
  my $st = $?;
  undef $reader_pid;
  fail("$reader[0] could not read the whole file (exit " . ($st >> 8) . '): truncated or corrupt archive') if $st;
}

my $buf = '';
my $eof = 0;
sub fill {
  return 0 if $eof;
  while (1) {
    my $k = sysread($rd, $buf, 1048576, length $buf);
    return 1 if $k;
    next if !defined $k && $! == EINTR;
    fail("reading from $reader[0]: $!") unless defined $k;
    $eof = 1;
    return 0;
  }
}

# Packets over the server's limit: the session value is read-only and copied
# from the global one when a connection opens, so the global is raised only
# while the connections open (a running site never notices) and put back.
my $have = `$o{client} --batch --skip-column-names -e 'SELECT \@\@GLOBAL.max_allowed_packet'`;
fail('MariaDB does not answer') if $? || $have !~ /\A(\d+)\s*\z/;
if ($1 < $PACKET) {
  $old_packet = $1;
  system($o{client}, '-e', "SET GLOBAL max_allowed_packet=$PACKET") == 0
    or fail('could not raise max_allowed_packet for the import');
}

fill() while length $buf < 65536 && !$eof;
my $is_dump = substr($buf, 0, 4096) =~ /^-- (?:MariaDB|MySQL) dump /m && $buf !~ /\r\n/;

$ctl = connect_lane('control');
@lanes = map { connect_lane("data $_") } 1 .. ($is_dump ? $o{jobs} : 0);
{
  my $n = 1 + @lanes;
  send_job($_, 'opening the session', $session, sub { $n-- }) for $ctl, @lanes;
  wait_for(sub { !$n });
}
restore_packet();

if (!$is_dump) {
  print STDOUT "    not a mariadb-dump/mysqldump file: one connection, one transaction\n";
  run_ctl('the session settings', "SET autocommit=0, unique_checks=0, foreign_key_checks=0;\n");
  while (length $buf || fill()) {
    my $ok = 0;
    $bytes_out += length $buf;
    # No token between blocks: one may end inside a statement.
    $ctl->{q} = [$buf];
    $ctl->{off} = 0;
    $ctl->{what} = 'the SQL file';
    $buf = '';
    wait_for(sub { !@{ $ctl->{q} } });
  }
  reader_ok();
  # An open quote or comment at the end swallows these lines; the client then
  # ends without the token, which lane_died reports.
  send_job($ctl, 'the end of the SQL file (unfinished statement?)', "\nDELIMITER ;\nCOMMIT;\n", undef);
  wait_for(sub { !@{ $ctl->{q} } });
  close $ctl->{in};
  open($ctl->{in}, '<', '/dev/null') or die "/dev/null: $!";
  wait_for(sub { !defined $ctl->{wait} });
} else {
  my $pos = 0;
  while (1) {
    my $end = index($buf, ";\n", $pos);
    if ($end < 0) {
      $pos = length($buf) ? length($buf) - 1 : 0;
      fill() ? next : last;
    }
    # Walk the complete statements in the buffer, then drop them at once.
    my $at = 0;
    while ($end >= 0) {
      my $rec = substr($buf, $at, $end + 2 - $at);
      $bytes_out += length $rec;
      statement($rec);
      $at = $end + 2;
      $end = index($buf, ";\n", $at);
    }
    substr($buf, 0, $at) = '';
    $pos = length($buf) ? length($buf) - 1 : 0;
    pump(0);
    note_progress();
    last if !fill();
  }
  # A reader that failed must stop the run before anything is finished.
  reader_ok();
  $buf .= "\n" if length $buf && $buf !~ /\n\z/;
  if ($buf =~ /;\n\z/) { statement($buf); $buf = ''; }
  $complete = 1 if $buf =~ /^-- Dump completed/m;
  (my $rest = $buf) =~ s/^--[^\n]*\n|^\s*\n//mg;
  fail('the dump ends inside a statement: it was cut short')
    if $rest =~ /\S/ || $in_delim;
  fail('the dump has no "-- Dump completed" line at its end: mysqldump was cut short')
    unless $complete;
  barrier(1);
}

# Close every session and take its exit status.
for my $l ($ctl, @lanes) {
  close $l->{in};
  waitpid($l->{pid}, 0);
  my $st = $?;
  undef $l->{pid};
  client_error($l) if $st;
  fail("a MariaDB client failed at the end (exit " . ($st >> 8) . ')') if $st;
}
printf STDOUT "    %d MB of SQL over %d connection(s)\n", $bytes_out / 1048576, scalar(@lanes) || 1;
exit 0;
