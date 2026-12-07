# Copyright (c) 2026 MariaDB plc
# Use is subject to license terms.
#
# This program is free software; you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation; version 2 of the License.
#
# This program is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
# General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program; if not, write to the Free Software
# Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA 02110-1301
# USA

package GenTest_e::Reporter::Mariabackup3_linux;

# The reporter is a derivate of Mariabackup_linux.pm.
# Mariabackup3_linux.pm uses the server-side backup functionality introduced by MDEV-14992.

require Exporter;
@ISA = qw(GenTest_e::Reporter);

use strict;
use Auxiliary;
use Batch;
use Runtime;
use DBI;
use GenTest_e;
use GenTest_e::Constants;
use GenTest_e::Reporter;
use GenTest_e::Executor::MySQL;
use Data::Dumper;
use IPC::Open2;
use IPC::Open3;
use DBServer_e::MySQL::MySQLd;
use POSIX;
use File::Find;
use Time::HiRes;

# Warning:
# --------
# There might be frictions with the timeouts used in App/GenTest.pm after the loop OUTER.
# BACKUP SERVER does not check for a kill while copying. Hence the reporter watches the growth
# of the backup target instead of using a fixed timeout: no growth within BACKUP_TIMEOUT
# seconds counts as hang.
use constant BACKUP_TIMEOUT  => 300;
use constant PREPARE_TIMEOUT => 200;
# Upper limit for the time BACKUP SERVER waits for a lock.
# sql/sql_backup.cc acquires MDL_BACKUP_START and upgrades it four times up to
# MDL_BACKUP_WAIT_COMMIT, and it calls flush_tables twice. Every one of these waits is bounded
# by the session lock_wait_timeout and during none of them the backup target grows. Hence the
# sum of these waits must stay below BACKUP_TIMEOUT. Otherwise a pure lock conflict would end
# with the progress check reporting a hang instead of with a tolerated error.
use constant LOCK_WAIT_TIMEOUT => 30;
# Interval in seconds between two measurements of the backup target size.
use constant PROGRESS_INTERVAL => 10;
# A backup which keeps growing gets nevertheless aborted after PROGRESS_FACTOR * BACKUP_TIMEOUT.
use constant PROGRESS_FACTOR   => 3;
# END phase: seconds to wait till the sessions of finished worker threads have completed their
# statements, and seconds to wait after killing the sessions which were still busy.
use constant QUIESCENCE_TIMEOUT => 60;
use constant KILL_TIMEOUT       => 30;

# BACKUP SERVER WITH '<command>' makes the server run 'mariadb-backup-<command>' <thread number>
# per backup thread through popen and write one tar archive into the stdin of every such process.
# The command must not contain a path separator. Hence the helper program has to be found via PATH.
use constant STREAM_COMMAND  => 'rqg';
# The helper program writes into this directory which is relative to its working directory.
# That working directory is inherited from the server and is the data directory of that server.
use constant STREAM_DIR_NAME => 'backup_stream';
# Further helper programs for the BACKUP SERVER WITH statements which the worker threads run
# via conf/mariadb/redefine_backup_server_worker.yy. That grammar uses the names as literals.
# STREAM_COMMAND_NULL discards the stream. STREAM_COMMAND_FAIL discards it and exits with 1.
use constant STREAM_COMMAND_NULL => 'rqg_null';
use constant STREAM_COMMAND_FAIL => 'rqg_fail';
# STREAM_COMMAND_SLOW_NULL discards the stream at most 20 MiB/s per backup thread.
# STREAM_COMMAND_EXITNOW exits without reading. STREAM_COMMAND_DIEMID exits with 1 after 2 MB.
use constant STREAM_COMMAND_SLOW_NULL => 'rqg_slow_null';
use constant STREAM_COMMAND_EXITNOW   => 'rqg_exitnow';
use constant STREAM_COMMAND_DIEMID    => 'rqg_diemid';
# Used by the reporter itself: writes like STREAM_COMMAND but at most 20 MiB/s per backup thread.
use constant STREAM_COMMAND_SLOW      => 'rqg_slow';

# ALTER TABLE ... DISCARD TABLESPACE and ALTER TABLE ... IMPORT TABLESPACE of this InnoDB table
# run on a connection of their own while about every IMPORT_EVERY'th streamed backup outside of
# the END phase is in flight. The import replaces the file of a tablespace which the backup
# collected at its start. If the DEBUG_SYNC facility of the source server is active (server
# started with --debug-sync-timeout) the backup waits at the sync point which follows that
# collection till the import finished. Otherwise the import starts as soon as the backup streams
# and races its copy of that file. IMPORT_EVERY 0 disables the import.
use constant IMPORT_SCHEMA => 'test';
use constant IMPORT_TABLE  => 'rqg_backup_import';
use constant IMPORT_EVERY  => 0;
# The debug_sync signals: the backup sends the first one at the sync point and waits for the second.
use constant IMPORT_SIGNAL_PAUSED => 'rqg_backup_paused';
use constant IMPORT_SIGNAL_DONE   => 'rqg_import_done';

# The END phase lets my_popen() fail part-way through starting the helper programs of a streamed
# backup with POPEN_FAIL_THREADS threads. The soft limit of open files of the source server leaves
# room for POPEN_FAIL_HEADROOM more file descriptors only.
use constant POPEN_FAIL_THREADS  => 64;
use constant POPEN_FAIL_HEADROOM => 20;

# The END phase backs the server up once more while the InnoDB table REMOTE_TABLE has its
# tablespace in a DATA DIRECTORY, and streams it with REMOTE_STREAM_THREADS threads, the maximum,
# so that some of them are likely to get nothing to copy.
use constant REMOTE_TABLE          => 'rqg_backup_remote';
use constant REMOTE_STREAM_THREADS => 256;

# Schema of the tables of conf/mariadb/redefine_backup_invariant.yy. See check_invariants.
use constant INVARIANT_SCHEMA => 'backup_inv';

# Schema of the table t1 of the binlog marker writer, see binlog_writer_start and check_binlog.
use constant BINLOG_SCHEMA => 'rqg_backup_binlog';
# The marker writer waits that long after each UPDATE and gives up on an UPDATE which takes
# longer than BINLOG_WRITER_STALL s, so that backup_execute keeps watching the backup.
use constant BINLOG_WRITER_PAUSE => 0.001;
use constant BINLOG_WRITER_STALL => 10;

my $first_reporter;
my $client_basedir;
my $backup_binary;

# The backup variants to be cycled through, one per call of the reporter.
# 'TO'   lets the server write the backup into a directory.
# 'WITH' lets the server stream one tar archive per backup thread into a helper program.
# The thread count 0 means that OPTIONS CONCURRENT=<n> gets omitted which implies one thread.
# An optional third element is the helper program for 'WITH'. The default is STREAM_COMMAND.
# Both forms alternate because every test starts the cycle at its begin. Grouping them would
# give the streamed form no chance in tests which end before the sixth call of the reporter.
# For the same reason the cycle starts with 'TO' and more than one thread. Only such a backup
# copies the redo log while it gets written (log tracking).
my @backup_variants = ( [ 'TO',   2 ] , [ 'WITH', 0 ] , [ 'TO',   0 ] , [ 'WITH', 1 ] ,
                        [ 'TO',   4 ] , [ 'WITH', 2 ] , [ 'TO',   1 ] , [ 'WITH', 4 ] ,
                        [ 'TO',   8 ] , [ 'WITH', 8 ] , [ 'TO',  16 ] ,
                        [ 'WITH', 4, STREAM_COMMAND_SLOW ] , [ 'TO', 256 ] , [ 'WITH', 256 ] );
my $variant_index   = 0;
# Count of the backups in the form TO. Every second one goes to $exdev_root.
# The random start sends the first one, the one with log tracking, there in half of the tests.
my $to_count        = int(rand(2));
# Root of a directory on a file system of another type than the vardir. undef if not available.
my $exdev_root;
# The alternate backup target of the current call. Defined only while it might exist.
my $exdev_dir;
# 1 while the backup statement of the reporter runs. The server keeps executing it after a
# disconnect of the reporter.
my $backup_in_flight = 0;
# 1 if running as REPORTER_TYPE_SUCCESS after all worker threads finished.
my $end_phase       = 0;
# 1 after the statements which BACKUP SERVER must reject were checked.
my $negative_checks_done = 0;
# Thread counts of the second BACKUP SERVER which about every second call outside of the END
# phase starts on a connection of its own right before its own backup. Both statements queue on
# the backup lock and one of them starts while the other finishes after releasing that lock.
# With 2 threads that overlap was too short to matter.
my @companion_threads = (16, 64);
# 1 after import_setup ran, and 1 if it succeeded so that the import can accompany a backup.
my $import_setup_done = 0;
my $import_ready      = 0;
# 1 if the DEBUG_SYNC facility of the source server is active.
my $debug_sync_active = 0;
# The connection which runs the import while a backup is in flight. Defined only then.
my $import_dbh;
# 1 from the preparation of an import till it ran.
my $import_pending    = 0;
# 1 while the table has no tablespace: between its DISCARD and its IMPORT or DROP.
my $import_discarded  = 0;
# Innodb_lsn_current before the DISCARD and after the IMPORT or DROP of the import which
# accompanied the last backup. Empty if no DISCARD passed. A backup whose snapshot lies in between
# restores the table without tablespace, as the source had it at that time.
my @import_lsn_window;
# Offset up to which the source server error log was already scanned for backup errors.
my $source_err_pos = 0;
# Messages which the backup code writes to the error log with MYF(ME_ERROR_LOG).
my @backup_err_patterns = ('Out of memory\.', 'IO Write error: ', 'Error on rename of ',
                           'Error on delete of ', 'Can\'t create file ', 'File .* not found ');
# Key messages of the END phase. They get printed into the RQG log if the END phase passes.
my @end_summary;
# GTIDs '<domain>-<server_id>-<seq_no>' of the UPDATEs of the binlog marker writer, by the value
# of BINLOG_SCHEMA.t1.n which they set. See binlog_writer_start.
my %marker_gtid;
# The value of n which the next UPDATE of the binlog marker writer sets. Never set twice.
my $marker_next = 1;

my $script_debug = 0;
my $last_call    = time() - 16;
$|=1;

my $who_am_i =                "Reporter 'Mariabackup3':";
my $reporter_prt =            tmpdir() . "reporter_tmp.prt";
my $backup_timeout;
my $prepare_timeout;
my $connect_timeout;
# my $backup_prt;
my $rr;
my $backup_backup_prefix;
my $backup_prepare_prefix;
my $source_server;
my $clone_vardir;
my $clone_server;
my @mysqld_options;
my $source_port;
my $clone_port;
my $clone_err;
my $backup_backup_cmd;
my $backup_prepare_cmd;

my $datadir;
my $clone_datadir;
my $reporter;
# Assigned in monitor and used by the subroutines called from there.
our $dsn;
our $executor;


sub init {
    $reporter = shift;
    my $status = STATUS_OK;

    if (not defined $reporter->testEnd()) {
        $status = STATUS_INTERNAL_ERROR;
        say("ERROR: $who_am_i testEnd is not defined. " . Basics::exit_status_text($status));
        exit $status;
    }
    $backup_timeout     = Runtime::get_runtime_factor() * BACKUP_TIMEOUT;
#   $prepare_timeout    = Runtime::get_runtime_factor() * PREPARE_TIMEOUT;
    $connect_timeout    = Runtime::get_connect_timeout();
    say("INFO: $who_am_i Effective timeouts, connect: $connect_timeout" .
        " backup: $backup_timeout");
    # Basics::direct_to_stdout();

    my $dbdir = Local::get_dbdir();

    $rr =       Runtime::get_rr();

    # Access data about the first server
    $source_server = $reporter->properties->servers->[0];

    $clone_vardir  = $source_server->vardir()  . "_clone";

    $source_port =  $reporter->serverVariable('port');
    $clone_port  =  $source_port + 4;
    $datadir =      $reporter->serverVariable('datadir');
    $datadir =~ s{[\\/]$}{}sgio;

    $clone_datadir = $clone_vardir . "/data";

    stream_helper_setup();

    # A backup target on a file system of another type exercises the cross device code paths
    # of the server. The two RQG directories are the only candidates.
    my $vardir_fs = Auxiliary::get_fs_type($source_server->vardir());
    foreach my $root (Local::get_rqg_fast_dir(), Local::get_rqg_slow_dir()) {
        next if not defined $root or not -d $root;
        if (Auxiliary::get_fs_type($root) ne $vardir_fs) {
            $exdev_root = $root;
            last;
        }
    }
    say("INFO: $who_am_i The vardir is on $vardir_fs. Alternate backup target root: " .
        (defined $exdev_root ? $exdev_root : '<none>'));
}

sub monitor {
    $reporter = shift;

    my $status = STATUS_OK;

    # Rules of thumb:
    # When meeting a
    # - fatal problem (>= 110)
    #   exit
    # - serious but non fatal problem (< 110)
    #   return
    # - simple problem
    #   write a message to STDOUT and return or exit
    # - complex problem
    #   write message to reporter_tmp.prt
    #   write reporter_tmp.prt to STDOUT and return or exit

    # In case of several servers, we get called or might be called for any of them.
    # We perform only
    #   backup first server, make a clone based on that backup, check clone and destroy clone
    $first_reporter = $reporter if not defined $first_reporter;
    return STATUS_OK if $reporter ne $first_reporter;
    # This is the index of the first server == source server!
    my $server_id = 0;

    $reporter->init if not defined $backup_timeout;
    # say("DEBUG: $who_am_i Endtime: " . $reporter->testEnd()) if $script_debug;
    #

    # Ensure some minimum distance between two runs of the Reporter Mariabackup should be 15s.
    return STATUS_OK if $last_call + 15 > time();
    $last_call = time();

    # mariabckup --backup is ahead
    if (not $end_phase and $reporter->testEnd() <= time() + 10) {
        $status = STATUS_OK;
        say("INFO: $who_am_i Endtime is nearly exceeded. " . Basics::return_status_text($status));
        return $status;
    }

    our $dsn =      $reporter->dsn();
    our $executor = GenTest_e::Executor->newFromDSN($dsn);
    $executor->setId(1);
    $executor->setRole("Mariabackup3");
    $executor->setTask(GenTest_e::Executor::EXECUTOR_TASK_REPORTER);
    # This will perform the connect and set max_statement_time = 0.
    $status = $executor->init();
    if (STATUS_OK != $status) {
        Basics::direct_to_stdout();
        say("ERROR: $who_am_i The initialization of the Executor failed with status $status.");
        return $status;
    } else {
        say("INFO: $who_am_i The Executor was initialized.");
    }

    my $basedir = $source_server->basedir();

    unlink($reporter_prt);
    if (STATUS_OK != Basics::make_file($reporter_prt, undef)) {
        $status = STATUS_FAILURE;
        $executor->disconnect();
        say("ERROR: $who_am_i Will return STATUS_ALARM because of previous failure.");
        return $status;
    }
    Basics::direct_to_file($reporter_prt);

    # Take over the settings for the first server and modify them if needed.
    @mysqld_options = @{$reporter->properties->servers->[0]->getServerOptions};
    if($script_debug) {
        Basics::direct_to_stdout();
        say("DEBUG: $who_am_i source server mysqld_options\n" . join("\n", @mysqld_options));
        Basics::direct_to_file($reporter_prt);
    }
    # Reuse data for the clone if possible or adjust it.
    our $clone_basedir =    $basedir;
    my $clone_user =        $source_server->user();
    # Use the standard layout like in MySQLd.pm.
    # FIXME: Standardization without duplicate code would be better.
    my $clone_tmpdir =  $clone_vardir . "/tmp";
    my $clone_rrdir =   $clone_vardir . '/rr';

    # The END phase compares the data of the source and the clone. Hence the source must not
    # change any more. Events and statements of already finished worker threads which are still
    # running in the server are the remaining sources of changes. A backup statement of the
    # periodic reporter survives its SIGTERM and writes into '$clone_datadir' or into a leftover
    # below $exdev_root. Hence the END phase removes these directories only after that wait.
    my $compare_data = 0;
    if ($end_phase) {
        # A session inherits the global values at connect. Hence a 'system_versioning_asof' set
        # by some worker thread would let the dump of the source show the data of some point of
        # time in the past whereas the clone (fresh server, default value) shows the current one.
        foreach my $prep_query ("SET GLOBAL event_scheduler = OFF",
                                "SET GLOBAL system_versioning_asof = DEFAULT") {
            my $prep_status = $executor->execute($prep_query)->status;
            say("WARN: $who_am_i ->$prep_query<- failed with status $prep_status.")
                if STATUS_OK != $prep_status;
        }
        $compare_data = wait_for_quiescence();
        # Remove the leftovers of reporter processes which were killed during a backup. Without
        # quiescence the backup statement of such a process might still write into them.
        if ($compare_data and defined $exdev_root) {
            foreach my $dir (glob($exdev_root . '/backup_exdev_*')) {
                my ($pid) = $dir =~ m{/backup_exdev_(\d+)$};
                next if not defined $pid or kill(0, $pid);
                say("INFO: $who_am_i Removing the leftover '$dir'.");
                Basics::conditional_remove_dir($dir);
            }
        }
    }

    ## Create clone database server directory structure including clean up at begin.
    if (STATUS_OK != Auxiliary::make_dbs_dirs($clone_vardir)) {
        Basics::direct_to_stdout();
        $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i Preparing the storage structure for the server '1_clone' failed. " .
            Basics::exit_status_text($status));
        $executor->disconnect();
        exit $status;
    }
    # make_dbs_dirs generates $clone_datadir ($clone_vardir/data).
    # But "BACKUP SERVER TO '$clone_datadir'" fails if $clone_vardir/data already exists.
    # Hence we remove '$clone_datadir'".
    if (STATUS_OK != Basics::conditional_remove_dir($clone_datadir)) {
        Basics::direct_to_stdout();
        $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i Preparing the storage structure for the server '1_clone' failed. " .
            Basics::exit_status_text($status));
        $executor->disconnect();
        exit $status;
    }

    # FIXME: Do we really need all this?

    my $lc_messages_dir = $reporter->serverVariable('lc_messages_dir');
    # 2020-02-27 The start of the server on the backupped data failed because this data
    # goes with a different InnoDB page size than the server default of 16K.
    my $innodb_page_size        = $reporter->serverVariable('innodb_page_size');
    # Undefined if InnoDB is not loaded, e.g. --skip-innodb. BACKUP SERVER writes then no
    # backup.cnf and the InnoDB specific steps below get omitted.
    my $have_innodb             = defined $innodb_page_size;
    # 1 if the binlog is in InnoDB (binlog_storage_engine=innodb, files binlog-<n>.ibb). Only
    # then BACKUP SERVER copies the binlog and accepts OPTIONS BINLOG=FULL or MINIMAL.
    my $log_bin                 = $reporter->serverVariable('log_bin');
    my $binlog_storage_engine   = $reporter->serverVariable('binlog_storage_engine');
    my $binlog_engine           = (defined $log_bin and $log_bin =~ m{^(?:ON|1)$}i and
                                   defined $binlog_storage_engine and
                                   'innodb' eq lc($binlog_storage_engine)) ? 1 : 0;
    # Useful because we should not go below the minimal innodb_buffer_pool_size.
    my $innodb_buffer_pool_size = $reporter->serverVariable('innodb_buffer_pool_size');

    # We will make a backup of $clone_datadir within $rqg_backup_dir later because in case
    # of failure we need these files not modified by start attempt.
    our $rqg_backup_dir = $clone_vardir . '/fbackup';
    # We let the copy operation create the directory $rqg_backup_dir later.
    my $source_port    = $reporter->serverVariable('port');
    # FIXME:
    # This port computation is unsafe. There might be some already running server there.
    my $clone_port    =         $source_port + 4;
    # my $log_output    =         $reporter->serverVariable('log_output');
    my $plugin_dir    =         $reporter->serverVariable('plugin_dir');
    my $fkm_file      =         $reporter->serverVariable('file_key_management_filename');
    my $innodb_use_native_aio = $reporter->serverVariable('innodb_use_native_aio');
    my $plugins       =         $reporter->serverPlugins();
    my ($version)     =         ($reporter->serverVariable('version') =~ /^(\d+\.\d+)\./);

    our $clone_server_running = 0;
    sub TERM_handler {
        # Thinkable scenario:
        # 1. TERM_handler is activated.
        # 2. mariabackup --prepare or <wrapper> --prepare or <start server on backupped data>
        #    was called.
        # 3. SIGTERM arrives
        # 4. The process of the program called in 2. has not yet written its pid into
        #    $backup_prt (mariabackup/<wrapper> --prepare) or mysql.err(server start)
        # 5. TERM_handler does not find the pid of the process for killing.
        #    Solution: Let TERM_handler wait a bit.
        # 6. In case the process survives than it might be an obstacle for the current or new
        #    started tests till it gives up or gets killed by other RQG components.
        sleep 1;
        my $status = STATUS_OK;
        say("INFO: $who_am_i SIGTERM caught. Will return later STATUS_OK.");
        $executor->disconnect() if defined $executor;
        # A table without tablespace would fail the checks of the END phase. A backup waiting at
        # the sync point for the import must not wait till its timeout.
        if (defined $import_dbh) {
            $import_dbh->do("DROP TABLE IF EXISTS " . IMPORT_SCHEMA . '.' . IMPORT_TABLE)
                if $import_discarded;
            $import_dbh->do("SET DEBUG_SYNC = 'now SIGNAL " . IMPORT_SIGNAL_DONE . "'")
                if $debug_sync_active;
            $import_dbh->disconnect();
        }
        # The server keeps executing a backup statement after the disconnect above and writes
        # into its target till it ends. The END phase removes such a target after that.
        if (defined $exdev_dir and not $backup_in_flight) {
            Basics::conditional_remove_dir($exdev_dir);
            $exdev_dir = undef;
        }
        if ($clone_server_running != 0) {
            # Use the fastest method which is SIGKILL and SIGTERM which leads to
            # some regular shutdown.
            say("INFO: $who_am_i Will kill the server running on backupped data.");
            $clone_server->killServer();
            $clone_server_running = 0;
        }
        # The clone vardir exists as soon as the backup was written into it. Removing it only
        # in case the clone server was running would leak it and the storage behind it.
        # It is intentional that the protocol of the reporter gets not deleted.
        remove_clone_dbs_dirs($clone_vardir)
            if not $backup_in_flight and defined $clone_vardir and -d $clone_vardir;
        # return $status;
        exit $status;
    }

    sub get_METADATA_LOCK_INFO {
        # The connection of $executor is blocked inside of the running BACKUP SERVER.
        # Hence asking who holds the backup lock requires a connection of its own.
        my $aux_query = "SELECT THREAD_ID FROM information_schema.METADATA_LOCK_INFO " .
                        "WHERE LOCK_TYPE = 'Backup lock'";
        my $aux_dbh = DBI->connect($dsn, undef, undef, {
            mysql_connect_timeout  => $connect_timeout,
            PrintError             => 0,
            RaiseError             => 0,
            AutoCommit             => 1,
            mysql_multi_statements => 0,
            mysql_auto_reconnect   => 0
        });
        if (not defined $aux_dbh) {
            my $aux_status = STATUS_CRITICAL_FAILURE;
            say("ERROR: $who_am_i Connect to the source server failed. " . $DBI::errstr .
                " " . Basics::return_status_text($aux_status));
            return $aux_status;
        }
        my $key_aux_ref = $aux_dbh->selectcol_arrayref($aux_query);
        if (not defined $key_aux_ref) {
            my $aux_err =    $aux_dbh->err;
            $aux_err =       "<undef>" if not defined $aux_err;
            my $aux_errstr = $aux_dbh->errstr;
            $aux_errstr =    "<undef>" if not defined $aux_errstr;
            my $aux_status = STATUS_CRITICAL_FAILURE;
            $aux_dbh->disconnect();
            say("ERROR: $who_am_i Helper Query ->" . $aux_query . "<- failed with " .
                "$aux_err : $aux_errstr . " . Basics::return_status_text($aux_status));
            return $aux_status;
        }
        if (0 == scalar(@$key_aux_ref)) {
            my $aux_status = STATUS_BACKUP_FAILURE;
            $aux_dbh->disconnect();
            say("ERROR: $who_am_i No thread holds a backup lock. " .
                Basics::return_status_text($aux_status));
            return $aux_status;
        }
        foreach my $r_thread_id (@$key_aux_ref) {
            say("INFO: $who_am_i The thread_id $r_thread_id holds a backup lock. " .
                "Killing soft its connection.");
            $aux_dbh->do("KILL SOFT CONNECTION $r_thread_id");
        }
        $aux_dbh->disconnect();
        return STATUS_OK;
    }

    if (not $end_phase and $reporter->testEnd() <= time() + 5) {
        $status = STATUS_OK;
        Basics::direct_to_stdout();
        remove_clone_dbs_dirs($clone_vardir);
        say("INFO: $who_am_i Endtime is nearly exceeded. " . Basics::return_status_text($status));
        return $status;
    }

    # A worker thread might hold a BACKUP STAGE lock which is mutually exclusive with
    # BACKUP SERVER. Parts of the test battery run with a huge global lock_wait_timeout.
    # Hence BACKUP SERVER could wait far beyond BACKUP_TIMEOUT and the progress check would
    # report a hang even though the situation is expected. Bounding the wait for the own
    # session makes such a conflict end with the tolerated error 1205 instead.
    my $set_query =  "SET SESSION lock_wait_timeout = " . LOCK_WAIT_TIMEOUT;
    my $set_result = $executor->execute($set_query);
    my $set_status = $set_result->status;
    $set_status =    STATUS_CRITICAL_FAILURE if not defined $set_status;
    if (STATUS_OK != $set_status) {
        my $set_err =    $set_result->err;
        $set_err =       "<undef>" if not defined $set_err;
        my $set_errstr = $set_result->errstr;
        $set_errstr =    "<undef>" if not defined $set_errstr;
        Basics::direct_to_stdout();
        $executor->disconnect();
        say("ERROR: $who_am_i Helper Query ->" . $set_query . "<- on source server failed " .
            "with $set_err : $set_errstr . " . Basics::return_status_text($set_status));
        return $set_status;
    }

    if (IMPORT_EVERY and $have_innodb and not $import_setup_done and not $end_phase) {
        $import_setup_done = 1;
        import_setup();
    }

    if (not $negative_checks_done and not $end_phase) {
        $status = negative_checks($have_innodb, $binlog_engine);
        if (STATUS_OK != $status) {
            Basics::direct_to_stdout();
            sayFile($reporter_prt);
            $executor->disconnect();
            say("ERROR: $who_am_i " . Basics::exit_status_text($status));
            exit $status;
        }
        $status = check_source_errorlog('the negative checks');
        if (STATUS_OK != $status) {
            Basics::direct_to_stdout();
            sayFile($reporter_prt);
            $executor->disconnect();
            say("ERROR: $who_am_i " . Basics::exit_status_text($status));
            exit $status;
        }
        $negative_checks_done = 1;
        Basics::direct_to_stdout();
        say("INFO: $who_am_i BACKUP SERVER rejected the invalid statements as expected.");
        Basics::direct_to_file($reporter_prt);
    }

    my $source_dump =  $clone_vardir . '/source_data.dump';
    my @source_objects;
    # Value of innodb_log_archive before the backup. Defined in the END phase only, see the
    # check after the backup.
    my $archive_before;
    # Read the value only if no session of a worker thread survived. Such a session could
    # toggle innodb_log_archive between the two reads which would let the check after the
    # backup report a failure which the backup did not cause.
    if ($compare_data) {
        ($archive_before) = $executor->dbh()->selectrow_array(
                                'SELECT @@GLOBAL.innodb_log_archive') if $have_innodb;
        say("WARN: $who_am_i Reading innodb_log_archive before the backup failed. The " .
            "check after the backup gets omitted.")
            if $have_innodb and not defined $archive_before;
        $status = data_snapshot($executor->dbh(), $source_port, $source_dump, 'source',
                                \@source_objects);
        if (STATUS_OK != $status) {
            Basics::direct_to_stdout();
            sayFile($reporter_prt);
            $executor->disconnect();
            say("ERROR: $who_am_i " . Basics::exit_status_text($status));
            exit $status;
        }
    }

    my ($backup_form, $threads, $command) = @{$backup_variants[$variant_index]};
    $command = STREAM_COMMAND if not defined $command;
    $variant_index =  ($variant_index + 1) % scalar(@backup_variants);
    # The END phase runs once per test. Both forms should get their share of data comparisons.
    # A draw and not the clock because tests of a batch run end frequently within the same second.
    ($backup_form, $threads, $command) = (int(rand(2)) ? 'TO' : 'WITH', 2, STREAM_COMMAND)
        if $end_phase;
    # '' omits BINLOG, which means FULL. FULL and MINIMAL need the binlog engine.
    my @binlog_values = $binlog_engine ? ('', 'FULL', 'MINIMAL', 'NONE') : ('', 'NONE');
    my $binlog =        $binlog_values[int(rand(scalar(@binlog_values)))];
    my @options;
    push @options, "CONCURRENT=$threads" if $threads;
    push @options, "BINLOG=$binlog"      if '' ne $binlog;
    @options =          reverse @options if int(rand(2));
    my $options =       @options ? ' OPTIONS ' . join(', ', @options) : '';
    # Defined for the streamed variant only.
    my $stream_dir;
    my $aux_query;
    # The directory whose growth shows that the backup makes progress.
    my $progress_dir;
    if ('TO' eq $backup_form) {
        my $backup_target = $clone_datadir;
        $to_count++;
        if (defined $exdev_root and 0 == $to_count % 2) {
            $exdev_dir = $exdev_root . '/backup_exdev_' . $$;
            # BACKUP SERVER TO fails if the target exists.
            if (STATUS_OK != Basics::conditional_remove_dir($exdev_dir)) {
                Basics::direct_to_stdout();
                $status = STATUS_ENVIRONMENT_FAILURE;
                say("ERROR: $who_am_i Preparing the alternate backup target '$exdev_dir' " .
                    "failed. " . Basics::exit_status_text($status));
                $executor->disconnect();
                exit $status;
            }
            $backup_target = $exdev_dir;
            say("INFO: $who_am_i The backup target is on a filesystem different from the one " .
                "of the source datadir.");
        }
        $aux_query =    "BACKUP SERVER TO '$backup_target'" . $options;
        $progress_dir = $backup_target;
    } else {
        $stream_dir =   stream_dir_prepare();
        $aux_query =    "BACKUP SERVER WITH '" . $command . "'" . $options;
        $progress_dir = $stream_dir;
    }
    # 1 if the import of a tablespace accompanies this backup.
    my $with_import = 0;
    $with_import = 1 if $import_ready and not $end_phase and defined $stream_dir and
                        0 == int(rand(IMPORT_EVERY));

    say("INFO: $who_am_i Executing backup statement: ->$aux_query<-");

    my ($companion_dbh, $companion_query);
    # Binlog engine only: the marker writer of this backup and the gtid_binlog_pos and first
    # binlog file of the source before and after the backup. See check_binlog.
    my ($binlog_writer, $gtid_before, $first_binlog_before, $gtid_after, $first_binlog_after);
    {
        local $SIG{TERM} =  \&TERM_handler;

        # For testing
        #============
        if (0) {
            say("INFO: $who_am_i Testing the impact of SIGTERM");
            my $my_pid = $$;
            system("(set -x; sleep 3; kill -15 $my_pid; sleep 1) 2>/tmp/out &");
            # system("kill -15 $$");
            say("INFO: $who_am_i Sent SIGTERM to own process.");
            sleep 2;
        }
        #----------
        if (0) {
            say("INFO: $who_am_i Testing the impact of no more running source server");
            my $server = $reporter->properties->servers->[0];
            $server->crashServer();
            say("INFO: $who_am_i After SIGKILL the source server");
            sleep 2;
        }

        # The END phase goes without because a lock conflict would cost the data comparison.
        # A backup accompanied by the import goes without so that a failure has one cause.
        ($companion_dbh, $companion_query) = companion_start()
            if not $end_phase and not $with_import and int(rand(2));
        my $import_hook = $with_import ? import_start($stream_dir) : undef;

        # The END phase compares the data of source and clone. Hence no writer there.
        if ($binlog_engine) {
            $binlog_writer = binlog_writer_start() if not $end_phase and 'NONE' ne $binlog;
            ($gtid_before, $first_binlog_before) = binlog_source_state();
        }

        $backup_in_flight = 1;
        my ($aux_failed, $aux_err, $aux_errstr) = backup_execute($aux_query, $progress_dir,
                                                                 $import_hook, $binlog_writer);
        $backup_in_flight = 0;

        if (defined $binlog_writer) {
            # An UPDATE still running might commit later. Hence its value must not get used again.
            $marker_next++ if defined $binlog_writer->{sent} and not $binlog_writer->{stopped};
            $binlog_writer->{dbh}->disconnect();
            say("INFO: $who_am_i The binlog marker writer committed " .
                scalar(grep { $_ >= $binlog_writer->{first} } keys %marker_gtid) .
                " UPDATEs during the backup.");
        }
        ($gtid_after, $first_binlog_after) = binlog_source_state() if $binlog_engine;

        import_finish() if defined $import_dbh;

        if (defined $companion_dbh) {
            my $companion_status = companion_finish($companion_dbh, $companion_query);
            if (STATUS_OK != $companion_status) {
                $executor->disconnect();
                if ($aux_failed) {
                    say("INFO: $who_am_i ->$aux_query<- failed with " .
                        (defined $aux_err ? $aux_err : '<undef>') . " : " .
                        (defined $aux_errstr ? $aux_errstr : '<undef>'));
                }
                Basics::direct_to_stdout();
                sayFile($reporter_prt);
                say("ERROR: $who_am_i " . Basics::exit_status_text($companion_status));
                exit $companion_status;
            }
        }

        # errorType is a plain function. A method call would pass the executor object as
        # error number and by that return STATUS_UNKNOWN_ERROR for every error.
        my $aux_status =    $aux_failed ?
                            GenTest_e::Executor::MySQL::errorType($aux_err) : STATUS_OK;

        $aux_status = STATUS_CRITICAL_FAILURE if not defined $aux_status;
        if (STATUS_OK != $aux_status) {
            $aux_err    =       "<undef>" if not defined $aux_err;
            $aux_errstr =       "<undef>" if not defined $aux_errstr;
            if ($aux_status < STATUS_CRITICAL_FAILURE and
                STATUS_OK != check_backup_lock_released($executor->dbh(), $aux_query,
                                                        "$aux_err : $aux_errstr")) {
                Basics::direct_to_stdout();
                sayFile($reporter_prt);
                say("ERROR: $who_am_i " . Basics::exit_status_text(STATUS_BACKUP_FAILURE));
                exit STATUS_BACKUP_FAILURE;
            }
            $executor->disconnect();
            my $message = "ERROR: $who_am_i Helper Query ->" . $aux_query . "<- on source server failed " .
                "with $aux_err : $aux_errstr . status : $aux_status";
            say($message);
            Basics::direct_to_stdout();
            say("INFO: $who_am_i Backup returned a failure. The command output is around end of " .
                "'$reporter_prt'.");
            sayFile($reporter_prt);
            if ($aux_status >= STATUS_CRITICAL_FAILURE) {
                say("ERROR: The status is too bad. " . Basics::exit_status_text($aux_status));
                exit $aux_status;
            } else {
                # Messsage written by wrapper to STDOUT
                # ERROR 1221 (HY000) at line 1: SET GLOBAL innodb_log_file_size is in progress
                # Message composed here
                # ERROR: ..... failed with 1221 : SET GLOBAL innodb_log_file_size is in progress . status : 22
                my @tolerated_patterns = (
                    '1969.{1,50}: Query was interrupted: execution time limit \d+\.\d+ sec exceeded',
                    '1205.{1,50}: Lock wait timeout exceeded; try restarting transaction',
                    '1213.{1,50}: Deadlock found when trying to get lock; try restarting transaction',
                    '1221.{1,50}: SET GLOBAL innodb_log_file_size is in progress',
                    # 4145 is raised only if the session running BACKUP SERVER holds a
                    # BACKUP STAGE itself. A BACKUP STAGE held by some other session lets
                    # BACKUP SERVER wait and finally hit the 1205 above. The reporter never
                    # runs BACKUP STAGE on its own session. Hence this pattern is a safety
                    # net for future grammar or reporter changes only.
                    '4145.{1,50}: Can\'t execute the command as you have a BACKUP STAGE active',
                );
                foreach my $pattern (@tolerated_patterns) {
                    my $found = 0;
                    $found = 1 if $message =~ /$pattern/;
                    if (not defined $found) {
                        # Technical problems!
                        $status = STATUS_ENVIRONMENT_FAILURE;
                        say("FATAL ERROR: $who_am_i \$found is undef. " .
                            Basics::exit_status_text($status));
                        $executor->disconnect();
                        exit $status;
                    } elsif ($found) {
                        $status = STATUS_OK;
                        say("INFO: $who_am_i BACKUP SERVER failed with perl pattern '$pattern'. " .
                            "Not a bug. " . Basics::return_status_text($status) . " later.");
                        say("WARN: $who_am_i This was the backup of the END phase. Hence the " .
                            "comparison of the data of source and clone was skipped.")
                            if $end_phase;
                        sayFile($reporter_prt);
                        stream_dir_remove($stream_dir) if defined $stream_dir;
                        remove_clone_dbs_dirs($clone_vardir);
                        $executor->disconnect();
                        # No immediate retry of backing up the server because the other reporters should
                        # get a chance to do their tasks too.
                        return $status;
                    } else {
                        # Nothing to do
                    }
                }
                $aux_status = STATUS_BACKUP_FAILURE;
                say("ERROR: The error harvested is too bad. " . Basics::exit_status_text($aux_status));
                exit $aux_status;
            }
        }
    }

    $status = check_source_errorlog("->$aux_query<-" .
                  (defined $companion_query ? " and ->$companion_query<-" : ''));
    if (STATUS_OK != $status) {
        Basics::direct_to_stdout();
        sayFile($reporter_prt);
        $executor->disconnect();
        say("ERROR: $who_am_i " . Basics::exit_status_text($status));
        exit $status;
    }

    # BACKUP SERVER switches innodb_log_archive on for its duration and has to restore the
    # previous value at its end (MDEV-40791). Checking that makes sense in the END phase only
    # because outside of it the worker threads might toggle the variable themselves.
    if (defined $archive_before) {
        my ($archive_after) = $executor->dbh()->selectrow_array(
                                  'SELECT @@GLOBAL.innodb_log_archive');
        if (not defined $archive_after) {
            # The source server is gone or the connection broke. That is not a defect of the
            # backup. The checks which follow will meet the same problem and classify it.
            say("WARN: $who_am_i Reading innodb_log_archive after the backup failed. The " .
                "comparison with the value before the backup gets omitted.");
        } elsif ($archive_after ne $archive_before) {
            Basics::direct_to_stdout();
            sayFile($reporter_prt);
            $executor->disconnect();
            $status = STATUS_BACKUP_FAILURE;
            say("ERROR: $who_am_i The backup left innodb_log_archive = $archive_after behind " .
                "though it was $archive_before before. " . Basics::exit_status_text($status));
            exit $status;
        } else {
            end_note("INFO: $who_am_i innodb_log_archive was $archive_before before and after " .
                     "the backup.");
        }
    }

    # The streamed variant has to be materialized as directory so that all checks below can
    # run on it like on a backup written by 'BACKUP SERVER TO'.
    if (defined $stream_dir) {
        $status = stream_unpack($stream_dir, $clone_datadir, $threads ? $threads : 1);
        if (STATUS_OK != $status) {
            Basics::direct_to_stdout();
            sayFile($reporter_prt);
            say("ERROR: $who_am_i Unpacking the backup streams of ->$aux_query<- failed. " .
                Basics::exit_status_text($status));
            exit $status;
        }
        say("INFO: $who_am_i The backup streams in '$stream_dir' were unpacked into " .
            "'$clone_datadir'.");
    }

    # A backup written to the alternate target has to be moved to where the clone expects it.
    if (defined $exdev_dir) {
        my $copy_status =   Basics::copy_dir_to_newdir($exdev_dir, $clone_datadir);
        # The removal has to run even if the copy failed. Combining both with 'or' would skip
        # it and leave the backup on the alternate filesystem.
        my $remove_status = Basics::conditional_remove_dir($exdev_dir);
        if (STATUS_OK != $copy_status or STATUS_OK != $remove_status) {
            Basics::direct_to_stdout();
            sayFile($reporter_prt);
            $status = STATUS_INTERNAL_ERROR;
            say("ERROR: $who_am_i Moving the backup from '$exdev_dir' to '$clone_datadir' " .
                "failed. " . Basics::exit_status_text($status));
            exit $status;
        }
        say("INFO: $who_am_i The backup was copied from '$exdev_dir' to '$clone_datadir' " .
            "and the alternate target was removed.");
        $exdev_dir = undef;
    }

    # A successful BACKUP SERVER must have written a backup.cnf into the target directory.
    # It carries the two InnoDB settings without which the restore below would start recovery
    # from some later checkpoint and by that silently corrupt the data.
    my $backup_cnf = $clone_datadir . "/backup.cnf";
    my ($recovery_start, $recovery_target);
    ($recovery_start, $recovery_target) = read_backup_cnf($backup_cnf) if $have_innodb;
    if ($have_innodb and (not defined $recovery_start or not defined $recovery_target)) {
        Basics::direct_to_stdout();
        sayFile($reporter_prt);
        sayFile($backup_cnf) if -f $backup_cnf;
        $status = STATUS_BACKUP_FAILURE;
        say("ERROR: $who_am_i '$backup_cnf' is missing or does not provide both " .
            "innodb_log_recovery_start and innodb_log_recovery_target. " .
            Basics::exit_status_text($status));
        exit $status;
    }
    if ($have_innodb) {
        say("INFO: $who_am_i The backup was made with ->$aux_query<- and reports " .
            "innodb_log_recovery_start=$recovery_start innodb_log_recovery_target=$recovery_target.");
    } else {
        say("INFO: $who_am_i The backup was made with ->$aux_query<- on a server without InnoDB.");
    }

    if (STATUS_OK != Basics::copy_dir_to_newdir($clone_datadir, $rqg_backup_dir . "/data")) {
        Basics::direct_to_stdout();
        $status = STATUS_INTERNAL_ERROR;
        say("ERROR: $who_am_i Copying '$clone_datadir' to '$rqg_backup_dir' failed. " .
            Basics::exit_status_text($status));
        exit $status;
    };
    say("INFO: $who_am_i A copy of the backup for post mortem analysis is in " .
        "'$rqg_backup_dir/data'.");

    my @binlog_messages = binlog_files_check($clone_datadir, $binlog_engine, $binlog,
                                             $first_binlog_before, $first_binlog_after);
    if (@binlog_messages) {
        Basics::direct_to_stdout();
        sayFile($reporter_prt);
        say($_) foreach @binlog_messages;
        $executor->disconnect();
        $status = STATUS_BACKUP_FAILURE;
        say("ERROR: $who_am_i " . Basics::exit_status_text($status));
        exit $status;
    }
    # say("DEBUG: $who_am_i abspath to FBackup stuff ->" . Cwd::abs_path($rqg_backup_dir . "/data") . "<-");

#   # mariabckup --prepare is ahead
#   if ($reporter->testEnd() <= time() + 10) {
#       $status = STATUS_OK;
#       Basics::direct_to_stdout();
#       remove_clone_dbs_dirs($clone_vardir);
#       say("INFO: $who_am_i Endtime is nearly exceeded. " . Basics::exit_status_text($status));
#       return $status;
#   }

    # Probably not needed because the checker might set that too.
    push @mysqld_options, '--loose-max-statement-time=0';
    # Probably not needed but maybe safer
    push @mysqld_options, '--loose_innodb_use_native_aio=0';
    # The main setup could be with some too short timeout.
    push @mysqld_options, '--connect_timeout=60';
    # We do not run Crashrecovery tests on the server running on backupped data.
    # Hence we can pick the fastest setting which is less safe.
    push @mysqld_options, '--sync_binlog=0';
    # A non transactional table has to come out of the backup without repair. The default
    # BACKUP,QUICK would repair a damaged MyISAM or Aria table which the clone opens before the
    # CHECK TABLE below, e.g. at startup, and hide that. CHECK TABLE itself does not repair.
    push @mysqld_options, '--loose-myisam-recover-options=OFF';
    push @mysqld_options, '--loose-aria-recover-options=OFF';
    # Restore per the procedure documented in MDEV-14992: recovery must start at the checkpoint
    # which was the latest one when the backup started and must end where the backup ended.
    # Starting from some later checkpoint gives a corrupted database.
    # Assigning both settings here has the same effect as the
    #     --defaults-file=<backup directory>/backup.cnf
    # of mysql-test/suite/backup/backup_innodb.test because RQG appends the server options
    # after all other settings to the server start command.
    if ($have_innodb) {
        push @mysqld_options, '--innodb-log-recovery-start='  . $recovery_start;
        push @mysqld_options, '--innodb-log-recovery-target=' . $recovery_target;
    }
    # The restore of a backup without binlog files with the binlog engine and
    # innodb_log_recovery_target hits the assertion !recv_sys.rpo in binlog_sync_initial().
    # Hence such a clone starts without the binlog engine.
    @mysqld_options = grep { not m{^--(?:loose[-_])?binlog[-_]storage[-_]engine=}i }
                      @mysqld_options if $binlog_engine and 'NONE' eq $binlog;

    $|=1;

    # For experimenting:
    # The server start will fail because of unknown parameter.
    # And $clone_server->startServer should generate a backtrace.
    # push @mysqld_options, "--crap";

    local $SIG{TERM} =  \&TERM_handler;

    # Let routines from lib/DBServer_e/MySQL/MySQLd.pm do as much of the job as possible.
    # I hope that this will work on WIN.
    # Warning:
    # Do not set the names of the server general log or error log like older code did.
    # This cannot work well when using DBServer_e::MySQL::MySQLd because that assumes some
    # standard layout with standard names below $clone_vardir.
    my $name =  'backup';
    $clone_server =  DBServer_e::MySQL::MySQLd->new(
                            basedir            => $clone_basedir,
                            vardir             => $clone_vardir,
                            port               => $clone_port,
                            start_dirty        => 1,
                            valgrind           => undef,
                            valgrind_options   => undef,
                            rr                 => $rr,
                            server_options     => \@mysqld_options,
                            general_log        => 1,
                            config             => undef,
                            id                 => $name,
                            user               => $source_server->user());

    my $server_name =   "server[$name]";
    $clone_err =     $clone_server->errorlog();

    if ($end_phase and $have_innodb) {
        $status = negative_clone_starts($recovery_start, $recovery_target,
                      [ '--basedir=' . $clone_basedir, '--lc-messages-dir=' . $lc_messages_dir,
                        '--plugin-dir=' . $plugin_dir, '--tmpdir=' . $clone_tmpdir ]);
        if (STATUS_OK != $status) {
            Basics::direct_to_stdout();
            sayFile($reporter_prt);
            say("ERROR: $who_am_i " . Basics::exit_status_text($status));
            exit $status;
        }
    }

    # Start on backupped data is ahead
    # Sum of timespans for start + kill
    if (not $end_phase and $reporter->testEnd() <= time() + 10) {
        $status = STATUS_OK;
        Basics::direct_to_stdout();
        remove_clone_dbs_dirs($clone_vardir);
        say("INFO: $who_am_i Endtime is nearly exceeded. " . Basics::return_status_text($status));
        return $status;
    }

    say("INFO: Attempt to start a DB server on the cloned data.");
    # Set before the start: a SIGTERM during the start must kill that server too. Otherwise it
    # outlives the reporter and occupies the port of the clone server of the END phase.
    $clone_server_running = 1;
    $status = $clone_server->startServer();
    if ($status != STATUS_OK) {
        Basics::direct_to_stdout();
        # It is intentional to exit with STATUS_BACKUP_FAILURE.
        $status = STATUS_BACKUP_FAILURE;
        say("ERROR: $who_am_i Starting a DB server on the cloned data failed.");
        log_files_report($rqg_backup_dir . "/data");
        sayFile($clone_err);
        sayFile($reporter_prt);
        say("ERROR: $who_am_i " . Basics::exit_status_text($status));
        exit $status;
    }
    say("INFO: Server start on the cloned data passed.");

    # Certain consistency checks are ahead
    # Sum of timespans for consistency check + kill
    if (not $end_phase and $reporter->testEnd() <= time() + 17) {
        $status = STATUS_OK;
        Basics::direct_to_stdout();
        $clone_server->killServer();
        remove_clone_dbs_dirs($clone_vardir);
        say("INFO: $who_am_i Endtime is nearly exceeded. " . Basics::return_status_text($status));
        return $status;
    }

    Batch::append_string_to_file($reporter_prt, Basics::dash_line(length('')));

    # For experimenting:
    # The server gets killed with SIGABRT. Caused by that the connect attempt will fail.
    # $clone_server->crashServer();

    my $clone_dsn = "dbi:mysql:user=root:host=127.0.0.1:port=$clone_port";
    my $clone_dbh = DBI->connect($clone_dsn, undef, undef, {
        mysql_connect_timeout  => $connect_timeout,
        PrintError             => 0,
        RaiseError             => 0,
        AutoCommit             => 0,
        mysql_multi_statements => 0,
        mysql_auto_reconnect   => 0
    });
    if (not defined $clone_dbh) {
        Basics::direct_to_stdout();
        # It is intentional to exit with STATUS_BACKUP_FAILURE.
        $status = STATUS_BACKUP_FAILURE;
        sayFile($clone_err);
        sayFile($reporter_prt);
        say("ERROR: $who_am_i Connect to the clone $server_name on port $clone_port failed. " .
            $DBI::errstr . " " . Basics::exit_status_text($status));
        $clone_server->make_backtrace;
        exit $status;
    }

    say("INFO: The clone $server_name has pid " . $clone_server->serverpid() .
        " and is connectable.");

    # Read before anything else could change it. See check_binlog.
    my $clone_gtid;
    if ($binlog_engine and 'NONE' ne $binlog) {
        my $sql = 'SELECT @@GLOBAL.gtid_binlog_pos';
        ($clone_gtid) = $clone_dbh->selectrow_array($sql);
        clone_query_failed($clone_dbh, $sql) if not defined $clone_gtid;
    }

    if ($have_innodb) {
        # Without this check all checks which follow could run on data which was recovered
        # from some wrong checkpoint.
        my ($target_seen) = $clone_dbh->selectrow_array(
                                'SELECT @@GLOBAL.innodb_log_recovery_target');
        $target_seen = '<undef>' if not defined $target_seen;
        if ($target_seen ne $recovery_target) {
            Basics::direct_to_stdout();
            $clone_dbh->disconnect();
            sayFile($clone_err);
            sayFile($reporter_prt);
            $status = STATUS_BACKUP_FAILURE;
            say("ERROR: $who_am_i The clone $server_name runs with " .
                "innodb_log_recovery_target=$target_seen but the backup requires " .
                "$recovery_target. " . Basics::exit_status_text($status));
            $clone_server->killServer();
            exit $status;
        }

        # A nonzero innodb_log_recovery_target makes InnoDB read only. A clone which accepts
        # writes was either not restored that way or the server ignores the setting.
        my $probe_sql = "CREATE TABLE test.rqg_backup_readonly_probe (a INT) ENGINE=InnoDB";
        $clone_dbh->do($probe_sql);
        my $probe_err = $clone_dbh->err;
        if (not defined $probe_err) {
            Basics::direct_to_stdout();
            $clone_dbh->do("DROP TABLE test.rqg_backup_readonly_probe");
            $clone_dbh->disconnect();
            sayFile($clone_err);
            sayFile($reporter_prt);
            $status = STATUS_BACKUP_FAILURE;
            say("ERROR: $who_am_i InnoDB in the clone $server_name accepted '$probe_sql' " .
                "even though innodb_log_recovery_target=$recovery_target. " .
                Basics::exit_status_text($status));
            $clone_server->killServer();
            exit $status;
        # 1005 ER_CANT_CREATE_TABLE (errno 165), 1036 ER_OPEN_AS_READONLY, 1874 ER_INNODB_READ_ONLY
        } elsif (1005 != $probe_err and 1036 != $probe_err and 1874 != $probe_err) {
            my $probe_errstr = $clone_dbh->errstr;
            $probe_errstr = '<undef>' if not defined $probe_errstr;
            say("WARN: $who_am_i '$probe_sql' failed with $probe_err : $probe_errstr . " .
                "The read only state of InnoDB could not be checked.");
        }
    }

    # Sum of timespans for consistency check + kill
    if (not $end_phase and $reporter->testEnd() <= time() + 22) {
        $clone_dbh->disconnect();
        $status =   STATUS_OK;
        Basics::direct_to_stdout();
        $clone_server->killServer();
        remove_clone_dbs_dirs($clone_vardir);
        say("INFO: $who_am_i Endtime is nearly exceeded. " . Basics::return_status_text($status));
        return $status;
    }

    Batch::append_string_to_file($reporter_prt, Basics::dash_line(length('')));

    # Code taken from lib/GenTest_e/Reporter/RestartConsistency.pm
    say("INFO: $who_am_i Testing database consistency");

    my $databases = $clone_dbh->selectcol_arrayref("SHOW DATABASES");
    clone_query_failed($clone_dbh, "SHOW DATABASES") if not defined $databases;
    foreach my $database (@$databases) {
        if (not $end_phase and $reporter->testEnd() <= time() + 5) {
            $clone_dbh->disconnect();
            $status =   STATUS_OK;
            Basics::direct_to_stdout();
            $clone_server->killServer();
            remove_clone_dbs_dirs($clone_vardir);
            say("INFO: $who_am_i Endtime is nearly exceeded. " . Basics::return_status_text($status));
            return $status;
        }
        # next if $database =~ m{^(mysql|information_schema|performance_schema)$}sio;
        next if $database =~ m{^(rqg|information_schema|performance_schema)$}sio;
        $clone_dbh->do("USE $database");
        my $tabl_ref = $clone_dbh->selectcol_arrayref("SHOW FULL TABLES", { Columns=>[1,2] });
        clone_query_failed($clone_dbh, "SHOW FULL TABLES in `$database`")
            if not defined $tabl_ref;
        my %tables = @$tabl_ref;
        foreach my $table (keys %tables) {
            # For testing
            # $clone_server->crashServer();

            # Should not do CHECK etc., and especially ALTER, on a view
            next if $tables{$table} eq 'VIEW';
            if (not $end_phase and $reporter->testEnd() <= time() + 6) {
                $clone_dbh->disconnect();
                $status =   STATUS_OK;
                Basics::direct_to_stdout();
                $clone_server->killServer();
                remove_clone_dbs_dirs($clone_vardir);
                say("INFO: $who_am_i Endtime is nearly exceeded. " . Basics::return_status_text($status));
                return $status;
            }
            my $sql = "CHECK TABLE `$database`.`$table` EXTENDED";
            # A damage is reported in the result set with the Msg_type 'error' and not as error
            # of the statement.
            my $check_rows = $clone_dbh->selectall_arrayref($sql);
            # 1178 is ER_CHECK_NOT_IMPLEMENTED
            # Experimental: Don't ignore error 1178
            # return STATUS_DATABASE_CORRUPTION if $clone_dbh->err() > 0 && $clone_dbh->err() != 1178;
            my $err = $clone_dbh->err;
            my $damaged = grep { defined $_->[2] and 'error' eq lc($_->[2]) } @{$check_rows or []};
            # The import which accompanied this backup left the table without tablespace from
            # its DISCARD till its IMPORT or DROP. A snapshot in between restores it that way.
            if ($damaged and not $err and $with_import and @import_lsn_window and
                IMPORT_SCHEMA eq $database and IMPORT_TABLE eq $table and
                $import_lsn_window[0] < $recovery_target and
                $recovery_target < $import_lsn_window[1] and
                join("\n", map { defined $_->[3] ? $_->[3] : 'NULL' } @$check_rows) eq
                "Tablespace has been discarded for table `$table`\nCorrupt") {
                log_note("INFO: $who_am_i $database.$table has no tablespace in the clone. " .
                         "Correct, because innodb_log_recovery_target=$recovery_target lies " .
                         "between Innodb_lsn_current=$import_lsn_window[0] before the DISCARD " .
                         "and $import_lsn_window[1] after the IMPORT or DROP.");
                next;
            }
            if ((defined $err and $err > 0) or $damaged) {
                Basics::direct_to_stdout();
                if (defined $err and $err > 0) {
                    say("ERROR: $who_am_i '$sql' failed with : " . $err);
                } else {
                    say("ERROR: $who_am_i '$sql' reported a damage:");
                    foreach my $row (@$check_rows) {
                        say("ERROR: $who_am_i     " .
                            join(' | ', map { defined $_ ? $_ : 'NULL' } @$row));
                    }
                }
                $clone_dbh->disconnect();
                sayFile($reporter_prt);
                my $snip = "the server running on cloned data.";
                if (defined $err and ($err == 2013 or $err == 2006)) {
                    say("ERROR: $who_am_i Will call make_backtrace for " . $snip);
                    $clone_server->make_backtrace;
                } else {
                    sayFile($clone_err);
                    # It should be possible to replay what happened based on
                    # - the data backup copy and starting+checking
                    # - some rr trace if enabled
                    # Hence running some killServer now will not destroy valuable information or
                    # prevent to generate it later.
                    say("ERROR: $who_am_i Will kill " . $snip);
                    my $throw_away_status = $clone_server->killServer();
                }
                # The damage is some corruption.
                # Based on the fact that this is found in the server running on the backuped data
                # I prefer to return STATUS_BACKUP_FAILURE and not STATUS_DATABASE_CORRUPTION.
                $status =   STATUS_BACKUP_FAILURE;
                say("ERROR: $who_am_i " . Basics::exit_status_text($status));
                exit $status;
            }
        }
    }
    say("INFO: $who_am_i The tables in the schemas (except information_schema, " .
        "performance_schema) of the cloned server did not look corrupt.");

    check_invariants($clone_dbh);
    check_binlog($clone_dbh, $clone_gtid, $gtid_before, $gtid_after) if defined $clone_gtid;

    if ($end_phase and $compare_data) {
        my $clone_dump = $clone_vardir . '/clone_data.dump';
        my @clone_objects;
        $status = data_snapshot($clone_dbh, $clone_port, $clone_dump, 'clone', \@clone_objects);
        $status = compare_snapshots(\@source_objects, $source_dump, \@clone_objects, $clone_dump)
            if STATUS_OK == $status;
        if (STATUS_OK != $status) {
            $clone_dbh->disconnect();
            Basics::direct_to_stdout();
            sayFile($clone_err);
            sayFile($reporter_prt);
            $clone_server->killServer();
            say("ERROR: $who_am_i " . Basics::exit_status_text($status));
            exit $status;
        }
    }

    $clone_dbh->disconnect();

    # timespan for shutdown
    if (not $end_phase and $reporter->testEnd() <= time() + 10) {
        $status =   STATUS_OK;
        Basics::direct_to_stdout();
        $clone_server->killServer();
        remove_clone_dbs_dirs($clone_vardir);
        say("INFO: $who_am_i Endtime is nearly exceeded. " . Basics::return_status_text($status));
        return $status;
    }

    # FIXME:
    # Add dumping (mysqldump) all object definitions.
    # If that fails
    # - (likely) something with the data content in the cloned server is "ill"
    # - (rare)   mysqldump is ill

    # Going with stopServer (first shutdown attempt, SIGKILL maybe later) is intentional.
    # I can at least imagine that some server on backupped data can be started, passes checks
    # but is otherwise somehow damaged.
    if($clone_server_running != 0) {
        $status = $clone_server->stopServer();
        # stopServer tries regular shutdown first. If that fails it escalates to SIGKILL.
        if (STATUS_OK != $status) {
            Basics::direct_to_stdout();
            $status = STATUS_BACKUP_FAILURE;
            say("ERROR: $who_am_i Shutdown of DB server on cloned data made trouble.");
            sayFile($clone_err);
            sayFile($reporter_prt);
            say("ERROR: $who_am_i " . Basics::return_status_text($status));
            $clone_server_running = 0;
            return $status;
        } else {
            remove_clone_dbs_dirs($clone_vardir);
            system("find $clone_vardir -follow") if $script_debug;
            Basics::direct_to_stdout();
            # Even if the backup operation was successful the protocol should be rather not deleted.
            # Maybe it contains warnings or error messages RQG currently does not care about.
            # unlink ($reporter_prt);
            if ($end_phase) {
                say($_) for @end_summary;
            }
            say("INFO: $who_am_i Pass. ->$aux_query<-");
            return STATUS_OK if not ($end_phase and $compare_data);
            # First, so that the check below cannot change what a server with its defect reports.
            # Such a server does not survive it.
            $status = popen_failure_check();
            return $status if STATUS_OK != $status;
            return remote_stream_check($have_innodb);
        }
    } else {
        Basics::direct_to_stdout();
        say("INFO: $who_am_i Pass till SIGTERM arrival.");
        return STATUS_OK;
    }
}

# Called by the RQG runner after all worker threads finished and only if the test passed so far.
# The source cannot change any more. Hence one more backup whose clone must have the same data
# as the source. monitor exits the process on failure. Hence it runs in a child.
sub report {
    $reporter = shift;
    $first_reporter = $reporter if not defined $first_reporter;
    return STATUS_OK if $reporter ne $first_reporter;

    my $pid = fork();
    if (not defined $pid) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i fork failed : $!. " . Basics::return_status_text($status));
        return $status;
    }
    if (0 == $pid) {
        $end_phase = 1;
        my $status = $reporter->monitor();
        safe_exit($status);
    }
    waitpid($pid, 0);
    my $status = ($? & 127) ? STATUS_ENVIRONMENT_FAILURE : ($? >> 8);
    say("INFO: $who_am_i The END phase finished. " . Basics::return_status_text($status));
    return $status;
}

sub type {
    return REPORTER_TYPE_PERIODIC | REPORTER_TYPE_SUCCESS;
}

# Give up after a query against the server running on the backupped data failed. Just using
# the result of such a query would kill the reporter with some Perl runtime error and by that
# hide what happened.
sub clone_query_failed {
    my ($clone_dbh, $sql) = @_;
    my $err = $clone_dbh->err;
    $err =    '<undef>' if not defined $err;
    Basics::direct_to_stdout();
    say("ERROR: $who_am_i '$sql' on the cloned data failed with : " . $err);
    $clone_dbh->disconnect();
    sayFile($reporter_prt);
    my $snip = "the server running on cloned data.";
    if ('2013' eq $err or '2006' eq $err) {
        say("ERROR: $who_am_i Will call make_backtrace for " . $snip);
        $clone_server->make_backtrace;
    } else {
        sayFile($clone_err);
        say("ERROR: $who_am_i Will kill " . $snip);
        my $throw_away_status = $clone_server->killServer();
    }
    # Like for a failing CHECK TABLE: the problem showed up on the backupped data.
    my $status = STATUS_BACKUP_FAILURE;
    say("ERROR: $who_am_i " . Basics::exit_status_text($status));
    exit $status;
}

# The tables of INVARIANT_SCHEMA consist of groups of rows whose sgn and whose val sum up to 0.
# Every statement of conf/mariadb/redefine_backup_invariant.yy keeps that, so it holds for every
# statement consistent state. A group violating it in the clone but not in the source shows a
# backup which contains only a part of some statement.
# A violation in the source too is no backup failure. Outside of the END phase it is a server
# failure. In the END phase wait_for_quiescence might have killed a statement half-way.
# Exits on a failure.
sub check_invariants {
    my ($clone_dbh) = @_;
    my $query = "SELECT table_name FROM information_schema.tables WHERE table_schema = '" .
                INVARIANT_SCHEMA . "' AND table_type = 'BASE TABLE' ORDER BY 1";
    my $tables = $clone_dbh->selectcol_arrayref($query);
    clone_query_failed($clone_dbh, $query) if not defined $tables;
    return if not @$tables;
    my @messages;
    my $clone_only = 0;
    foreach my $table (@$tables) {
        my $sql = "SELECT grp, COUNT(*), SUM(sgn), SUM(val) FROM " . INVARIANT_SCHEMA .
                  ".`$table` GROUP BY grp HAVING SUM(sgn) <> 0 OR SUM(val) <> 0 ORDER BY grp " .
                  "LIMIT 10";
        my $rows = $clone_dbh->selectall_arrayref($sql);
        clone_query_failed($clone_dbh, $sql) if not defined $rows;
        next if not @$rows;
        push @messages, "ERROR: $who_am_i Groups of " . INVARIANT_SCHEMA . ".$table in the " .
                        "clone whose sgn or val do not sum up to 0 (grp, COUNT(*), SUM(sgn), " .
                        "SUM(val)):";
        push @messages, map { "ERROR: $who_am_i     " . join(', ', @$_) } @$rows;
        my $source_rows = $executor->dbh()->selectall_arrayref($sql);
        if (not defined $source_rows) {
            push @messages, "ERROR: $who_am_i ->$sql<- on the source failed : " .
                            $executor->dbh()->errstr;
            $clone_only++;
        } elsif (@$source_rows) {
            push @messages, "ERROR: $who_am_i The source has such groups in that table too:";
            push @messages, map { "ERROR: $who_am_i     " . join(', ', @$_) } @$source_rows;
        } else {
            push @messages, "ERROR: $who_am_i The source has no such group in that table.";
            $clone_only++;
        }
    }
    if (not @messages) {
        my $note = "INFO: $who_am_i The invariant holds in the " . scalar(@$tables) .
                   " tables of the schema " . INVARIANT_SCHEMA . " of the cloned server.";
        if ($end_phase) {
            end_note($note);
        } else {
            say($note);
        }
        return;
    }
    if (not $clone_only and $end_phase) {
        log_note($_) foreach @messages;
        log_note("WARN: $who_am_i The source shows the same violations. Not a backup failure.");
        return;
    }
    Basics::direct_to_stdout();
    say($_) foreach @messages;
    $clone_dbh->disconnect();
    sayFile($clone_err);
    sayFile($reporter_prt);
    $clone_server->killServer();
    my $status = $clone_only ? STATUS_BACKUP_FAILURE : STATUS_DATABASE_CORRUPTION;
    say("ERROR: $who_am_i " . Basics::exit_status_text($status));
    exit $status;
}

# Check the binlog files *.ibb of the backup in $dir. Without the binlog engine and with
# BINLOG=NONE there must be none. Otherwise they have to be files binlog-<n>.ibb with gapless
# numbers in the top directory. Without BINLOG=MINIMAL they have to start with the first binlog
# file of the source if that was the same before and after the backup.
# Returns the messages describing a violation.
sub binlog_files_check {
    my ($dir, $binlog_engine, $binlog, $first_before, $first_after) = @_;
    my @files = sort map { substr($_, length($dir) + 1) } grep { m{\.ibb$} } files_below($dir);
    if (not $binlog_engine or 'NONE' eq $binlog) {
        return () if not @files;
        return ("ERROR: $who_am_i The backup contains binlog files though " .
                ($binlog_engine ? "it was made with BINLOG=NONE" :
                                  "the source runs without binlog_storage_engine=innodb") .
                ": " . join(' ', @files));
    }
    return ("ERROR: $who_am_i The backup contains no binlog file.") if not @files;
    my @numbers;
    foreach my $file (@files) {
        return ("ERROR: $who_am_i The backup contains the unexpected binlog file '$file'.")
            if $file !~ m{^binlog-(\d+)\.ibb$};
        push @numbers, $1;
    }
    @numbers = sort { $a <=> $b } @numbers;
    foreach my $i (1 .. $#numbers) {
        return ("ERROR: $who_am_i The binlog files of the backup have a gap: " . join(' ', @files))
            if $numbers[$i] != $numbers[0] + $i;
    }
    if ('MINIMAL' ne $binlog and defined $first_before and defined $first_after and
        $first_before eq $first_after and $first_before =~ m{^binlog-(\d+)\.ibb$}) {
        my $source_first = $1;
        return ("ERROR: $who_am_i The binlog files of the backup are " . join(' ', @files) .
                " but the first binlog file of the source is $first_before.")
            if $source_first != $numbers[0];
    }
    say("INFO: $who_am_i The backup contains the binlog files " . join(' ', @files) . ".");
    return ();
}

# Return a reference to a hash of the seq_no per domain of the GTID position $pos, a list
# '<domain>-<server_id>-<seq_no>,...', or undef if $pos is undef or malformed.
sub gtid_seq {
    my ($pos) = @_;
    return undef if not defined $pos;
    my %seq;
    foreach my $gtid (split(/,/, $pos)) {
        next if $gtid !~ m{\S};
        return undef if $gtid !~ m{^\s*(\d+)-\d+-(\d+)\s*$};
        $seq{$1} = $2;
    }
    return \%seq;
}

# The binlog of the clone has to fit to its data.
# 1. Per GTID domain, the gtid_binlog_pos of the clone has to lie between the ones of the source
#    before and after the backup. Domains whose position went backwards in the source get omitted.
# 2. n of BINLOG_SCHEMA.t1 in the clone tells which UPDATE of the binlog marker writer was the last
#    one in the backup. The binlog of the clone has to contain its GTID but not the GTID of the
#    UPDATE which set n + 1.
# Exits on a violation.
sub check_binlog {
    my ($clone_dbh, $clone_pos, $before_pos, $after_pos) = @_;
    my $clone =  gtid_seq($clone_pos);
    my $before = gtid_seq($before_pos);
    my $after =  gtid_seq($after_pos);
    my @messages;
    my %skip;
    my $marker_note = '';
    if (not defined $clone) {
        push @messages, "ERROR: $who_am_i The gtid_binlog_pos of the clone is malformed.";
    } else {
        if (defined $before and defined $after) {
            foreach my $domain (keys %$before) {
                $skip{$domain} = 1 if not exists $after->{$domain} or
                                      $after->{$domain} < $before->{$domain};
            }
        }
        foreach my $domain (sort { $a <=> $b } keys %$before) {
            next if $skip{$domain} or
                    (exists $clone->{$domain} and $clone->{$domain} >= $before->{$domain});
            push @messages, "ERROR: $who_am_i The binlog of the clone ends in the GTID domain " .
                            "$domain before the position of the source before the backup.";
        }
        foreach my $domain (sort { $a <=> $b } keys %$clone) {
            next if not defined $after or $skip{$domain} or
                    (exists $after->{$domain} and $clone->{$domain} <= $after->{$domain});
            push @messages, "ERROR: $who_am_i The binlog of the clone ends in the GTID domain " .
                            "$domain behind the position of the source after the backup.";
        }

        my $sql = "SELECT n FROM " . BINLOG_SCHEMA . ".t1 WHERE id = 1";
        my ($n) = $clone_dbh->selectrow_array($sql);
        # 1049 ER_BAD_DB_ERROR, 1146 ER_NO_SUCH_TABLE: the marker writer never ran.
        my $err = $clone_dbh->err;
        clone_query_failed($clone_dbh, $sql)
            if not defined $n and defined $err and 1049 != $err and 1146 != $err;
        my $gtid =      defined $n ? $marker_gtid{$n}     : undef;
        my $next_gtid = defined $n ? $marker_gtid{$n + 1} : undef;
        my ($domain, $seq) =
            (defined $gtid and $gtid =~ m{^(\d+)-\d+-(\d+)$}) ? ($1, $2) : ();
        my ($next_domain, $next_seq) =
            (defined $next_gtid and $next_gtid =~ m{^(\d+)-\d+-(\d+)$}) ? ($1, $2) : ();
        if (defined $domain and defined $next_domain and
            ($domain != $next_domain or $next_seq <= $seq)) {
            say("WARN: $who_am_i The GTIDs $gtid and $next_gtid of the UPDATEs of the binlog " .
                "marker writer setting n = $n and n = " . ($n + 1) . " do not ascend in one " .
                "domain. The marker check gets omitted.");
        } else {
            if (defined $domain and not $skip{$domain}) {
                $marker_note .= " The clone has n = $n and its binlog contains the GTID $gtid " .
                                "of the UPDATE which set it.";
                push @messages, "ERROR: $who_am_i The clone has n = $n in " . BINLOG_SCHEMA .
                                ".t1 but its binlog lacks the GTID $gtid of the UPDATE setting it."
                    if not exists $clone->{$domain} or $clone->{$domain} < $seq;
            }
            if (defined $next_domain and not $skip{$next_domain}) {
                $marker_note .= " Its binlog lacks the GTID $next_gtid of the UPDATE which " .
                                "set n = " . ($n + 1) . ".";
                push @messages, "ERROR: $who_am_i The clone has n = $n in " . BINLOG_SCHEMA .
                                ".t1 but its binlog contains the GTID $next_gtid of the UPDATE " .
                                "setting n = " . ($n + 1) . "."
                    if exists $clone->{$next_domain} and $clone->{$next_domain} >= $next_seq;
            }
        }
    }
    my $positions = "gtid_binlog_pos of the clone: '$clone_pos', of the source before the " .
                    "backup: '" . (defined $before_pos ? $before_pos : '<undef>') . "', after " .
                    "it: '" . (defined $after_pos ? $after_pos : '<undef>') . "'.";
    if (not @messages) {
        my $note = "INFO: $who_am_i The binlog of the clone fits to the source. $positions" .
                   $marker_note;
        if ($end_phase) {
            end_note($note);
        } else {
            say($note);
        }
        return;
    }
    Basics::direct_to_stdout();
    say($_) foreach @messages;
    say("ERROR: $who_am_i $positions");
    $clone_dbh->disconnect();
    sayFile($clone_err);
    sayFile($reporter_prt);
    $clone_server->killServer();
    my $status = STATUS_BACKUP_FAILURE;
    say("ERROR: $who_am_i " . Basics::exit_status_text($status));
    exit $status;
}

# Report the archived redo log files of a backup.
# Their name is the LSN where they start and their first eight bytes must be a big endian value
# >= 12288 (log_t::START_OFFSET). Otherwise the restore rejects them as 'in unrecognized format'.
sub log_files_report {
    my ($backup_dir) = @_;
    my @files = glob("$backup_dir/ib_*.log");
    if (0 == scalar @files) {
        say("INFO: $who_am_i The backup in '$backup_dir' contains no archived redo log file.");
        return;
    }
    foreach my $file (@files) {
        my $header = '';
        if (open(my $fh, '<', $file)) {
            binmode($fh);
            read($fh, $header, 8);
            close($fh);
        }
        my ($name) = $file =~ m{([^/]+)$};
        say("INFO: $who_am_i Backup redo log file '$name', size " . (-s $file) .
            ", first 8 bytes 0x" . unpack('H*', $header) . ".");
    }
}

# Extract innodb_log_recovery_start and innodb_log_recovery_target from the backup.cnf
# which BACKUP SERVER writes into the backup. Both are undef if the file is unusable.
sub read_backup_cnf {
    my ($file) = @_;
    if (not -f $file) {
        say("ERROR: $who_am_i The file '$file' does not exist.");
        return (undef, undef);
    }
    if (not open(CNF, '<', $file)) {
        say("ERROR: $who_am_i Opening '$file' for reading failed: $!");
        return (undef, undef);
    }
    my ($start, $target);
    while (my $line = <CNF>) {
        $start  = $1 if $line =~ m{^\s*innodb_log_recovery_start\s*=\s*(\d+)};
        $target = $1 if $line =~ m{^\s*innodb_log_recovery_target\s*=\s*(\d+)};
    }
    close(CNF);
    return ($start, $target);
}

# Run the backup statement asynchronously and watch the growth of $progress_dir meanwhile.
# $hook, if defined, gets called once per second while the statement runs till it returns 1.
# $writer, if defined, is the binlog marker writer. It works instead of the sleep of 1 s.
# Returns (0) on success and (1, err, errstr) on failure. Exits if the backup hangs.
sub backup_execute {
    my ($aux_query, $progress_dir, $hook, $writer) = @_;
    my $dbh = $executor->dbh();
    if (not defined $dbh->do($aux_query, { async => 1 })) {
        return (1, $dbh->err, $dbh->errstr);
    }
    my $start_time =  time();
    my $last_growth = $start_time;
    my $last_check =  $start_time;
    my $last_size =   -1;
    while (1) {
        my $ready = $dbh->mysql_async_ready();
        # undef means that the connection is broken. mysql_async_result reports the details.
        last if not defined $ready or $ready;
        $hook = undef if defined $hook and $hook->();
        if (defined $writer) {
            binlog_writer_run($writer);
        } else {
            sleep 1;
        }
        next if time() < $last_check + PROGRESS_INTERVAL;
        $last_check = time();
        my $size = `du -sb '$progress_dir' 2>/dev/null`;
        $size = (defined $size and $size =~ m{^(\d+)}) ? $1 : 0;
        if ($size > $last_size) {
            $last_size =   $size;
            $last_growth = $last_check;
        }
        my $hang_msg;
        if ($last_check - $last_growth >= $backup_timeout) {
            $hang_msg = "'$progress_dir' did not grow within the last $backup_timeout s. " .
                        "Size $size bytes.";
        } elsif ($last_check - $start_time >= PROGRESS_FACTOR * $backup_timeout) {
            $hang_msg = "The backup did not finish within " . PROGRESS_FACTOR * $backup_timeout .
                        " s though '$progress_dir' kept growing. Size $size bytes.";
        }
        next if not defined $hang_msg;
        say("ERROR: $who_am_i ->$aux_query<- : $hang_msg");
        my $return = get_METADATA_LOCK_INFO;
        Basics::direct_to_stdout();
        sayFile($reporter_prt);
        my $status = STATUS_BACKUP_FAILURE;
        say("INFO: $who_am_i " . Basics::exit_status_text($status));
        exit $status;
    }
    if (not defined $dbh->mysql_async_result()) {
        return (1, $dbh->err, $dbh->errstr);
    }
    return (0);
}

# Start the binlog marker writer for one backup. It sets n of the single row of BINLOG_SCHEMA.t1
# to $marker_next, $marker_next + 1, ... in autocommit UPDATEs while the backup runs, see
# binlog_writer_run, and keeps the GTID of each in %marker_gtid. check_binlog compares the value
# of n in the clone with the gtid_binlog_pos of the clone.
# Returns the writer or undef if the start failed. That is no backup failure.
sub binlog_writer_start {
    my $table = BINLOG_SCHEMA . '.t1';
    my $dbh = DBI->connect($dsn, undef, undef, {
        mysql_connect_timeout  => $connect_timeout,
        PrintError             => 0,
        RaiseError             => 0,
        AutoCommit             => 1,
        mysql_multi_statements => 0,
        mysql_auto_reconnect   => 0
    });
    if (not defined $dbh) {
        say("WARN: $who_am_i Connect of the binlog marker writer failed : " . $DBI::errstr .
            " The backup goes without it.");
        return undef;
    }
    my $select = "SELECT n FROM $table WHERE id = 1";
    my $n;
    # Short lock waits because worker threads might run BACKUP SERVER or DDL.
    my $failed = "SET SESSION lock_wait_timeout = 2, innodb_lock_wait_timeout = 2";
    if (defined $dbh->do($failed)) {
        $failed = undef;
        ($n) = $dbh->selectrow_array($select);
    }
    # Each of these statements does nothing if its object exists already.
    if (not defined $failed and not defined $n) {
        foreach my $query ("CREATE SCHEMA IF NOT EXISTS " . BINLOG_SCHEMA,
                           "CREATE TABLE IF NOT EXISTS $table (id INT PRIMARY KEY, " .
                           "n BIGINT NOT NULL) ENGINE=InnoDB",
                           "INSERT IGNORE INTO $table VALUES (1, 0)") {
            next if defined $dbh->do($query);
            $failed = $query;
            last;
        }
        if (not defined $failed) {
            ($n) = $dbh->selectrow_array($select);
            $failed = $select if not defined $n;
        }
    }
    if (defined $failed) {
        say("WARN: $who_am_i ->$failed<- of the binlog marker writer failed : " .
            (defined $dbh->errstr ? $dbh->errstr : 'no row') .
            ". The backup goes without the writer.");
        $dbh->disconnect();
        return undef;
    }
    $marker_next = $n + 1 if $marker_next <= $n;
    delete @marker_gtid{grep { $_ < $n } keys %marker_gtid};
    return { dbh => $dbh, table => $table, first => $marker_next, sent => undef, stopped => 0 };
}

# Let the binlog marker writer work for about 1 s. Each UPDATE runs asynchronously because it can
# wait long for locks, which must not stop backup_execute from detecting a hanging backup.
sub binlog_writer_run {
    my ($writer) = @_;
    my $dbh = $writer->{dbh};
    my $end = Time::HiRes::time() + 1;
    while ((my $now = Time::HiRes::time()) < $end) {
        if ($writer->{stopped}) {
            Time::HiRes::sleep($end - $now);
            last;
        }
        if (not defined $writer->{sent}) {
            if (not defined $dbh->do("UPDATE $writer->{table} SET n = $marker_next WHERE id = 1",
                                     { async => 1 })) {
                binlog_writer_stop($writer, "Sending an UPDATE failed : " . $dbh->errstr);
                next;
            }
            $writer->{sent} = $now;
        }
        my $ready = $dbh->mysql_async_ready();
        if (defined $ready and not $ready) {
            if ($now - $writer->{sent} > BINLOG_WRITER_STALL) {
                binlog_writer_stop($writer, "The UPDATE setting n = $marker_next did not " .
                                   "finish within " . BINLOG_WRITER_STALL . " s.");
            } else {
                Time::HiRes::sleep(BINLOG_WRITER_PAUSE);
            }
            next;
        }
        $writer->{sent} = undef;
        my $rows = $dbh->mysql_async_result();
        my $err =  $dbh->err;
        # 1205 ER_LOCK_WAIT_TIMEOUT, 1213 ER_LOCK_DEADLOCK and 1969 ER_STATEMENT_TIMEOUT roll the
        # UPDATE back. Hence it can be repeated.
        if (not defined $rows and defined $err and
            (1205 == $err or 1213 == $err or 1969 == $err)) {
            Time::HiRes::sleep(BINLOG_WRITER_PAUSE);
            next;
        }
        if (not defined $rows or 1 != $rows) {
            binlog_writer_stop($writer, "The UPDATE setting n = $marker_next " .
                               (defined $rows ? "changed " . ($rows + 0) . " rows." :
                                                 "failed : " . $dbh->errstr));
            next;
        }
        my ($gtid) = $dbh->selectrow_array('SELECT @@SESSION.last_gtid');
        if (not defined $gtid or $gtid !~ m{^\d+-\d+-\d+$}) {
            binlog_writer_stop($writer, "Reading the GTID of the UPDATE setting n = " .
                               "$marker_next failed : " .
                               (defined $gtid ? "'$gtid'" : $dbh->errstr));
            next;
        }
        $marker_gtid{$marker_next++} = $gtid;
        Time::HiRes::sleep(BINLOG_WRITER_PAUSE);
    }
}

# Stop the binlog marker writer for the rest of the backup. The value of n of its last UPDATE gets
# never used again because that UPDATE might have committed.
sub binlog_writer_stop {
    my ($writer, $reason) = @_;
    $writer->{stopped} = 1;
    $marker_next++;
    say("WARN: $who_am_i The binlog marker writer stopped. $reason");
}

# Return the gtid_binlog_pos and the name of the first binlog file of the source. Each is undef
# if its query failed.
sub binlog_source_state {
    my $dbh =    $executor->dbh();
    my ($pos) =  $dbh->selectrow_array('SELECT @@GLOBAL.gtid_binlog_pos');
    my $logs =   $dbh->selectall_arrayref('SHOW BINARY LOGS');
    my $first =  (defined $logs and @$logs) ? $logs->[0]->[0] : undef;
    return ($pos, $first);
}

# Start BACKUP SERVER WITH 'rqg_null' OPTIONS CONCURRENT=<n> asynchronously on its own connection.
# Returns (dbh, statement) or nothing if the start failed. That is no backup failure because a
# server which is gone gets detected by the backup of the reporter.
sub companion_start {
    my $threads = $companion_threads[int(rand(scalar(@companion_threads)))];
    my $query =   "BACKUP SERVER WITH '" . STREAM_COMMAND_NULL . "' OPTIONS CONCURRENT=$threads";
    my $dbh = DBI->connect($dsn, undef, undef, {
        mysql_connect_timeout  => $connect_timeout,
        PrintError             => 0,
        RaiseError             => 0,
        AutoCommit             => 1,
        mysql_multi_statements => 0,
        mysql_auto_reconnect   => 0
    });
    if (not defined $dbh) {
        say("WARN: $who_am_i Connect for ->$query<- failed : " . $DBI::errstr .
            " The concurrent backup was skipped.");
        return;
    }
    # Same bound of the lock waits as for the backup of the reporter.
    if (not defined $dbh->do("SET SESSION lock_wait_timeout = " . LOCK_WAIT_TIMEOUT) or
        not defined $dbh->do($query, { async => 1 })) {
        say("WARN: $who_am_i Starting ->$query<- failed : " . $dbh->errstr .
            " The concurrent backup was skipped.");
        $dbh->disconnect();
        return;
    }
    say("INFO: $who_am_i Executing concurrent backup statement: ->$query<-");
    return ($dbh, $query);
}

# Wait for the statement started by companion_start. Returns STATUS_OK if it passed or ended with
# a lock conflict, otherwise the status to exit with.
sub companion_finish {
    my ($dbh, $query) = @_;
    my $limit =    PROGRESS_FACTOR * $backup_timeout;
    my $deadline = time() + $limit;
    my $ready;
    while (1) {
        $ready = $dbh->mysql_async_ready();
        # undef means that the connection is broken. mysql_async_result reports the details.
        last if not defined $ready or $ready or time() >= $deadline;
        sleep 1;
    }
    if (defined $ready and not $ready) {
        say("ERROR: $who_am_i ->$query<- did not finish within $limit s.");
        my $return = get_METADATA_LOCK_INFO;
        return STATUS_BACKUP_FAILURE;
    }
    my $result = $dbh->mysql_async_result();
    my $err =    $dbh->err;
    my $errstr = $dbh->errstr;
    $dbh->disconnect();
    my $message;
    if (defined $result) {
        $message = "INFO: $who_am_i The concurrent ->$query<- passed.";
    } elsif (defined $err and ($err == 1205 or $err == 1213 or $err == 1969 or $err == 4145 or
             (1221 == $err and defined $errstr and
              $errstr =~ /innodb_log_file_size is in progress/))) {
        $message = "INFO: $who_am_i The concurrent ->$query<- ended with the lock conflict " .
                   "$err : $errstr. Not a bug.";
    } else {
        my $status = GenTest_e::Executor::MySQL::errorType($err);
        $status =    STATUS_BACKUP_FAILURE if not defined $status or
                                              $status < STATUS_CRITICAL_FAILURE;
        $err =       '<undef>' if not defined $err;
        $errstr =    '<undef>' if not defined $errstr;
        say("ERROR: $who_am_i The concurrent ->$query<- failed with $err : $errstr. " .
            Basics::return_status_text($status));
        return $status;
    }
    Basics::direct_to_stdout();
    say($message);
    Basics::direct_to_file($reporter_prt);
    return STATUS_OK;
}

# Print a message into the RQG log while the output of the reporter goes to its protocol file.
sub log_note {
    my ($message) = @_;
    Basics::direct_to_stdout();
    say($message);
    Basics::direct_to_file($reporter_prt);
}

# Create the table for the import which accompanies backups, keep a copy of its exported
# tablespace and probe the DEBUG_SYNC facility. Runs once per test and as early as possible: the
# backup collects at its start the tablespaces which are older than its start checkpoint only,
# and it copies the youngest of them first. A failure is no backup failure. It disables the import.
sub import_setup {
    my $dbh =   $executor->dbh();
    my $table = IMPORT_SCHEMA . '.' . IMPORT_TABLE;
    my $file =  $datadir . '/' . IMPORT_SCHEMA . '/' . IMPORT_TABLE;
    my $copy =  tmpdir() . IMPORT_TABLE;
    my $message;
    # FLUSH TABLES ... FOR EXPORT writes the .cfg beside the .ibd and keeps both till UNLOCK TABLES.
    foreach my $query ("CREATE OR REPLACE TABLE $table (a INT PRIMARY KEY) ENGINE = InnoDB",
                       "INSERT INTO $table VALUES (1), (2), (3), (4), (5)",
                       "FLUSH TABLES $table FOR EXPORT") {
        next if defined $dbh->do($query);
        $message = "->$query<- failed : " . $dbh->errstr;
        last;
    }
    if (not defined $message) {
        $message = "Copying the exported tablespace of $table to '$copy.ibd' failed."
            if STATUS_OK != Basics::copy_file("$file.ibd", "$copy.ibd") or
               STATUS_OK != Basics::copy_file("$file.cfg", "$copy.cfg");
        $dbh->do("UNLOCK TABLES");
    }
    if (defined $message) {
        log_note("WARN: $who_am_i $message No import will accompany a backup.");
        return;
    }
    # 'ON - current signals: ...' if the facility is active, 'OFF' if the server was started
    # without --debug-sync-timeout, an error on a build without the facility.
    my ($debug_sync) = $dbh->selectrow_array('SELECT @@debug_sync');
    $debug_sync_active = 1 if defined $debug_sync and $debug_sync =~ m{^ON};
    $import_ready = 1;
    log_note("INFO: $who_am_i About one in " . IMPORT_EVERY . " streamed backups gets " .
             "accompanied by an import of the tablespace of $table. The DEBUG_SYNC facility is " .
             ($debug_sync_active ? "active. Hence such a backup waits at innodb_backup_start " .
              "till the import finished." : "not active. Hence the import races the backup."));
}

# Prepare the import which accompanies the backup that follows: connect and, if the DEBUG_SYNC
# facility is active, let that backup wait at innodb_backup_start till the import finished.
# Returns the routine which backup_execute calls once per second while the backup runs, or undef
# if the import cannot run.
sub import_start {
    my ($stream_dir) = @_;
    @import_lsn_window = ();
    $import_dbh = DBI->connect($dsn, undef, undef, {
        mysql_connect_timeout  => $connect_timeout,
        PrintError             => 0,
        RaiseError             => 0,
        AutoCommit             => 1,
        mysql_multi_statements => 0,
        mysql_auto_reconnect   => 0
    });
    if (not defined $import_dbh) {
        log_note("WARN: $who_am_i Connect for the import during the backup failed : " .
                 $DBI::errstr . " The import was skipped.");
        return undef;
    }
    # [ connection, statement ]. The two ALTER TABLE of the import wait at most LOCK_WAIT_TIMEOUT
    # each for their metadata lock. The timeout of the backup at the sync point leaves room for
    # that and ends the wait if the reporter dies meanwhile.
    my @preparation = ([ $import_dbh, "SET SESSION lock_wait_timeout = " . LOCK_WAIT_TIMEOUT ]);
    push @preparation, [ $import_dbh, "SET DEBUG_SYNC = 'RESET'" ],
                       [ $executor->dbh(), "SET DEBUG_SYNC = 'innodb_backup_start SIGNAL " .
                         IMPORT_SIGNAL_PAUSED . " WAIT_FOR " . IMPORT_SIGNAL_DONE . " TIMEOUT " .
                         (3 * LOCK_WAIT_TIMEOUT) . "'" ] if $debug_sync_active;
    foreach my $step (@preparation) {
        my ($dbh, $query) = @$step;
        next if defined $dbh->do($query);
        log_note("WARN: $who_am_i ->$query<- failed : " . $dbh->errstr .
                 " The import was skipped.");
        $import_dbh->disconnect();
        $import_dbh = undef;
        return undef;
    }
    $import_pending = 1;
    return sub {
        if ($debug_sync_active) {
            # The signal shows up in the variable once the backup waits at the sync point.
            my ($value) = $import_dbh->selectrow_array('SELECT @@debug_sync');
            return 0 if not defined $value or index($value, IMPORT_SIGNAL_PAUSED) < 0;
        } else {
            my $bytes = 0;
            $bytes += -s $_ foreach glob("$stream_dir/*.tar");
            return 0 if not $bytes;
        }
        import_run();
        return 1;
    };
}

# Discard the tablespace of the table, put the exported copy into place and import it. A table
# without tablespace would let the CHECK TABLE on the clone fail even though the backup is fine.
# Hence a table whose import failed gets dropped and no further import runs. A backup which waits
# at the sync point gets resumed in every case.
sub import_run {
    my $table = IMPORT_SCHEMA . '.' . IMPORT_TABLE;
    my $file =  $datadir . '/' . IMPORT_SCHEMA . '/' . IMPORT_TABLE;
    my $copy =  tmpdir() . IMPORT_TABLE;
    my $lsn_query = "SHOW GLOBAL STATUS LIKE 'Innodb_lsn_current'";
    $import_pending = 0;
    my $query =    "ALTER TABLE $table DISCARD TABLESPACE";
    my $imported = 0;
    my (undef, $lsn_before) = $import_dbh->selectrow_array($lsn_query);
    # The duration of the DISCARD does not tell whether the snapshot of the backup comes before
    # or after the import. A DISCARD which waits for InnoDB locks of concurrent DDL holds its
    # backup lock meanwhile, the snapshot waits for the DISCARD and the IMPORT for the snapshot.
    my $discard_start = time();
    $import_discarded = defined $import_dbh->do($query);
    my $discard_time  = time() - $discard_start;
    my $discarded =     $import_discarded;
    if (not $import_discarded) {
        log_note("WARN: $who_am_i ->$query<- failed : " . $import_dbh->errstr .
                 " The import was skipped.");
    } elsif (STATUS_OK != Basics::copy_file("$copy.ibd", "$file.ibd") or
             STATUS_OK != Basics::copy_file("$copy.cfg", "$file.cfg")) {
        log_note("WARN: $who_am_i Copying the exported tablespace of $table into place failed.");
    } else {
        $query =    "ALTER TABLE $table IMPORT TABLESPACE";
        $imported = defined $import_dbh->do($query);
        $import_discarded = 0 if $imported;
        log_note("WARN: $who_am_i ->$query<- failed : " . $import_dbh->errstr) if not $imported;
    }
    if ($import_discarded and not $imported) {
        $query = "DROP TABLE $table";
        log_note("WARN: $who_am_i ->$query<- failed : " . $import_dbh->errstr)
            if not defined $import_dbh->do($query);
        $import_ready = 0;
        log_note("WARN: $who_am_i No further import will accompany a backup.");
    }
    if ($discarded) {
        my (undef, $lsn_after) = $import_dbh->selectrow_array($lsn_query);
        @import_lsn_window = ($lsn_before, $lsn_after)
            if defined $lsn_before and defined $lsn_after;
    }
    $import_discarded = 0;
    $import_dbh->do("SET DEBUG_SYNC = 'now SIGNAL " . IMPORT_SIGNAL_DONE . "'")
        if $debug_sync_active;
    log_note("INFO: $who_am_i The tablespace of $table was discarded and imported again " .
             ($debug_sync_active ? "while the backup waited at innodb_backup_start." :
              "after the backup had started streaming. The DISCARD took ${discard_time}s."))
        if $imported;
}

# Clean up after the backup which the import accompanied.
sub import_finish {
    log_note("INFO: $who_am_i The backup ended before the import could run.") if $import_pending;
    $import_pending = 0;
    # RESET clears the signals and the actions of the own session. The action is on the session
    # which ran the backup, and it stays if that backup never reached the sync point.
    $executor->dbh()->do("SET DEBUG_SYNC = 'RESET'") if $debug_sync_active;
    $import_dbh->disconnect();
    $import_dbh = undef;
}

# Return STATUS_OK if the statement failed with the expected error. Otherwise report the
# outcome and return STATUS_BACKUP_FAILURE.
sub check_error {
    my ($statement, $expected, $err, $errstr) = @_;
    if (defined $err and $err == $expected) {
        say("INFO: $who_am_i ->$statement<- failed with $expected as expected.");
        return STATUS_OK;
    }
    $err =    '<undef>' if not defined $err;
    $errstr = '<undef>' if not defined $errstr;
    say("ERROR: $who_am_i ->$statement<- should fail with $expected but got $err : $errstr");
    return STATUS_BACKUP_FAILURE;
}

# A BACKUP SERVER which ended must not leave a backup lock in its session. A debug build notices
# a leak only at the disconnect (assert in THD::cleanup). A release build keeps the lock, and every
# later BACKUP SERVER of another session ends with the tolerated 1205.
# Return STATUS_OK or STATUS_BACKUP_FAILURE.
sub check_backup_lock_released {
    my ($dbh, $statement, $err) = @_;
    my $query = "SELECT COUNT(*) FROM information_schema.METADATA_LOCK_INFO " .
                "WHERE THREAD_ID = CONNECTION_ID() AND LOCK_TYPE = 'Backup lock'";
    my ($held) = $dbh->selectrow_array($query);
    if (not defined $held) {
        my $errstr = $dbh->errstr;
        $errstr =    '<undef>' if not defined $errstr;
        say("WARN: $who_am_i ->$query<- failed : $errstr. The check for a leaked backup lock " .
            "after ->$statement<- was skipped.");
        return STATUS_OK;
    }
    return STATUS_OK if 0 == $held;
    $err = '<undef>' if not defined $err;
    say("ERROR: $who_am_i The session still holds $held backup lock(s) after ->$statement<- " .
        "ended with $err.");
    return STATUS_BACKUP_FAILURE;
}

# Scan the part of the source server error log appended since the previous call for errors which
# the backup code writes with MYF(ME_ERROR_LOG). Such an error means that a backup step failed even
# if the statement itself reported success, so it must not be ignored.
# Return STATUS_OK or STATUS_BACKUP_FAILURE.
sub check_source_errorlog {
    my ($context) = @_;
    my $error_log = $source_server->errorlog();
    my $fh;
    if (not open($fh, '<', $error_log)) {
        say("WARN: $who_am_i Opening the source server error log '$error_log' failed with $!. " .
            "The scan for backup errors gets omitted.");
        return STATUS_OK;
    }
    # A restart of the source server truncates the log. Scan it from the begin in that case.
    $source_err_pos = 0 if -s $error_log < $source_err_pos;
    seek($fh, $source_err_pos, 0);
    my @hits;
    while (my $line = <$fh>) {
        next if $line !~ /\[ERROR\] \S+: (.+)$/;
        my $message = $1;
        foreach my $pattern (@backup_err_patterns) {
            next if $message !~ /^$pattern/;
            chomp $line;
            push @hits, $line;
            last;
        }
    }
    $source_err_pos = tell($fh);
    close($fh);
    return STATUS_OK if not scalar @hits;
    say("ERROR: $who_am_i The source server error log reports a failed backup step during " .
        "$context. The message text can be misleading, the error itself is real.");
    say("ERROR: $who_am_i     $_") foreach @hits;
    return STATUS_BACKUP_FAILURE;
}

# Statements which BACKUP SERVER has to reject. Runs once per test.
sub negative_checks {
    my ($have_innodb, $binlog_engine) = @_;
    my $status = STATUS_OK;
    # [ statement, expected error ]
    my @checks = (
        [ "BACKUP SERVER TO '$datadir/rqg_backup_neg'",               1210 ],
        [ "BACKUP SERVER WITH 'a/b'",                                 1210 ],
        [ "BACKUP SERVER TO '$clone_datadir' OPTIONS CONCURRENT=0",   1690 ],
        [ "BACKUP SERVER TO '$clone_datadir' OPTIONS CONCURRENT=300", 1690 ],
        [ "BACKUP SERVER TO '$clone_datadir' OPTIONS",                1064 ],
    );
    # 4283 ER_REQUIRES_BINLOG_ENGINE
    push @checks, [ "BACKUP SERVER TO '$clone_datadir' OPTIONS BINLOG=FULL",    4283 ],
                  [ "BACKUP SERVER TO '$clone_datadir' OPTIONS BINLOG=MINIMAL", 4283 ]
        if not $binlog_engine;
    foreach my $check (@checks) {
        my ($query, $expected) = @$check;
        my $result = $executor->execute($query);
        return $result->status if $result->status >= STATUS_CRITICAL_FAILURE;
        $status = check_error($query, $expected, $result->err, $result->errstr);
        return $status if STATUS_OK != $status;
    }

    # The two checks which follow get rejected after BACKUP SERVER has taken the backup lock.
    # Hence a conflict with a BACKUP STAGE or a BACKUP SERVER of some worker thread is possible
    # and must not count as failure.
    # The first check needs a target which already exists. Without that directory the statement
    # would make a real backup into that place.
    my @lock_checks = (
        # The target must not exist. Hence a directory which exists gets rejected with the
        # mysys error EE_CANT_MKDIR which is 21.
        [ "BACKUP SERVER TO '$clone_vardir'",  21 ],
        # stream_helper_setup does intentionally not install 'mariadb-backup-rqg_missing'.
        # The failure shows up when writing to the pipe of the not startable helper program.
        # InnoDB reports it with 1811. Without InnoDB the first write is of some other file which
        # gets reported with 1026 (errno 32).
        [ "BACKUP SERVER WITH 'rqg_missing'", $have_innodb ? 1811 : 1026 ],
    );
    if (not -d $clone_vardir) {
        say("WARN: $who_am_i The directory '$clone_vardir' does not exist. The checks which " .
            "require the backup lock were skipped.");
        @lock_checks = ();
    }
    foreach my $check (@lock_checks) {
        my ($query, $expected) = @$check;
        my $result = $executor->execute($query);
        my $err = $result->err;
        # 1026 maps to STATUS_ENVIRONMENT_FAILURE. Hence the expected error goes to check_error.
        return $result->status if $result->status >= STATUS_CRITICAL_FAILURE and
                                  not (defined $err and $err == $expected);
        $status = check_backup_lock_released($executor->dbh(), $query, $err);
        return $status if STATUS_OK != $status;
        # 1205 lock wait timeout, 1213 deadlock, 1969 statement timeout, 4145 BACKUP STAGE of
        # the own session in case some future change introduces one.
        if (defined $err and ($err == 1205 or $err == 1213 or $err == 1969 or $err == 4145)) {
            say("WARN: $who_am_i ->$query<- ended with the lock conflict $err. The check for " .
                "$expected was skipped.");
            next;
        }
        # BACKUP SERVER is rejected while a SET GLOBAL innodb_log_file_size runs. Confirmed as
        # expected server behaviour, hence no failure.
        if (defined $err and 1221 == $err and defined $result->errstr and
            $result->errstr =~ /innodb_log_file_size is in progress/) {
            say("WARN: $who_am_i ->$query<- met a concurrent log resize ($err). The check for " .
                "$expected was skipped.");
            next;
        }
        $status = check_error($query, $expected, $err, $result->errstr);
        return $status if STATUS_OK != $status;
    }

    # 4145 requires a BACKUP STAGE in the own session.
    my $stage_query =  "BACKUP STAGE START";
    my $stage_result = $executor->execute($stage_query);
    if (STATUS_OK == $stage_result->status) {
        my $query =  "BACKUP SERVER TO '$clone_datadir'";
        my $result = $executor->execute($query);
        $executor->execute("BACKUP STAGE END");
        return $result->status if $result->status >= STATUS_CRITICAL_FAILURE;
        # 4147 where BACKUP SERVER runs BACKUP STAGE START itself.
        my $expected = (defined $result->err and 4147 == $result->err) ? 4147 : 4145;
        $status = check_error($query . " inside " . $stage_query, $expected, $result->err,
                              $result->errstr);
        return $status if STATUS_OK != $status;
    } elsif ($stage_result->status >= STATUS_CRITICAL_FAILURE) {
        return $stage_result->status;
    } else {
        # Some worker thread holds a BACKUP STAGE.
        say("WARN: $who_am_i ->$stage_query<- failed with status " . $stage_result->status .
            ". The check for 4145 was skipped.");
    }

    # 1227 requires a user without the RELOAD privilege.
    my $neg_user = 'rqg_backup_noreload';
    foreach my $query ("CREATE USER IF NOT EXISTS '$neg_user'\@'%'",
                       "GRANT SELECT ON *.* TO '$neg_user'\@'%'") {
        my $result = $executor->execute($query);
        if (STATUS_OK != $result->status) {
            say("WARN: $who_am_i ->$query<- failed with status " . $result->status .
                ". The check for 1227 was skipped.");
            return $result->status >= STATUS_CRITICAL_FAILURE ? $result->status : STATUS_OK;
        }
    }
    my $neg_dsn = $dsn;
    $neg_dsn =~ s{:user=[^:]*}{:user=$neg_user};
    my $neg_dbh = DBI->connect($neg_dsn, undef, undef, {
        mysql_connect_timeout  => $connect_timeout,
        PrintError             => 0,
        RaiseError             => 0,
        AutoCommit             => 1,
        mysql_multi_statements => 0,
        mysql_auto_reconnect   => 0
    });
    if (not defined $neg_dbh) {
        # Most probably the server is overloaded or out of connections. That is no backup
        # failure. Hence the check gets skipped like the ones above.
        say("WARN: $who_am_i Connect as '$neg_user' failed : " . $DBI::errstr .
            " The check for 1227 was skipped.");
    } else {
        my $query = "BACKUP SERVER TO '$clone_datadir'";
        $neg_dbh->do($query);
        $status = check_error($query . " as '$neg_user'", 1227, $neg_dbh->err, $neg_dbh->errstr);
        $neg_dbh->disconnect();
    }
    $executor->execute("DROP USER IF EXISTS '$neg_user'\@'%'");
    return $status;
}

# BACKUP SERVER WITH '<cmd>' OPTIONS CONCURRENT=<n> starts a helper per thread via my_popen(). With
# the soft limit of open files of the source server lowered, the streams opened first use up the
# remaining file descriptors and a later my_popen() fails. The statement has to fail with 1041
# ER_OUT_OF_RESOURCES, release the backup lock and close the streams it opened, so that no helper
# program is left as child of the server. Runs only after quiescence because any other session
# would hit the limit too. Not under rr: rr passes a file descriptor into every new task and
# aborts if none is free.
# Return STATUS_OK or the status to exit with.
sub popen_failure_check {
    my $query = "BACKUP SERVER WITH '" . STREAM_COMMAND_NULL . "' OPTIONS CONCURRENT=" .
                POPEN_FAIL_THREADS;
    if (Runtime::get_rr_rules()) {
        say("INFO: $who_am_i ->$query<- with too few file descriptors was skipped because the " .
            "source server runs under rr.");
        return STATUS_OK;
    }
    my $pid = $source_server->serverpid();
    my ($soft, $limit);
    if (defined $pid) {
        ($soft) = `prlimit --pid=$pid --nofile --noheadings --output=SOFT` =~ m{^\s*(\d+)\s*$};
        if (defined $soft and opendir(my $fd_dir, "/proc/$pid/fd")) {
            my %open = map { $_ => 1 } grep { m{^\d+$} } readdir($fd_dir);
            closedir($fd_dir);
            # A new file descriptor gets the lowest free number. Hence the limit has to count
            # the free numbers below it and not the open ones.
            my $free = 0;
            $limit =   0;
            while ($free < POPEN_FAIL_HEADROOM) {
                $free++ if not $open{$limit};
                $limit++;
            }
        }
    }
    # Children which some earlier statement left behind are no failure of this one.
    my %children_before;
    %children_before = server_children($pid) if defined $limit;
    say("WARN: $who_am_i Already running as child of the source server before ->$query<- : " .
        join(', ', map { $children_before{$_} } sort { $a <=> $b } keys %children_before) . ".")
        if scalar keys %children_before;
    if (not defined $limit or 0 != system('prlimit', "--pid=$pid", "--nofile=$limit:")) {
        say("WARN: $who_am_i Lowering the soft limit of open files of the source server failed. " .
            "->$query<- with too few file descriptors was skipped.");
        return STATUS_OK;
    }
    my $result =   $executor->execute($query);
    my $restored = (0 == system('prlimit', "--pid=$pid", "--nofile=$soft:"));
    my $err =      $result->err;
    my $context =  "$query with the soft limit of open files lowered to $limit";
    # 1041 maps to STATUS_ENVIRONMENT_FAILURE. Hence the expected error goes to check_error.
    if ($result->status >= STATUS_CRITICAL_FAILURE and not (defined $err and 1041 == $err)) {
        my $errstr = $result->errstr;
        say("ERROR: $who_am_i ->$context<- failed with " . (defined $err ? $err : '<undef>') .
            " : " . (defined $errstr ? $errstr : '<undef>') . ". " .
            Basics::return_status_text($result->status));
        return $result->status;
    }
    if (not $restored) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i Restoring the soft limit of open files $soft of the source server " .
            "failed. " . Basics::return_status_text($status));
        return $status;
    }
    my $status = check_error($context, 1041, $err, $result->errstr);
    $status = check_backup_lock_released($executor->dbh(), $query, $err) if STATUS_OK == $status;
    return $status if STATUS_OK != $status;
    my %children = server_children($pid);
    my @helpers =  map { $children{$_} } grep { not exists $children_before{$_} }
                   sort { $a <=> $b } keys %children;
    return STATUS_OK if not scalar @helpers;
    $status = STATUS_BACKUP_FAILURE;
    say("ERROR: $who_am_i ->$query<- did not close the streams it had opened. Still running as " .
        "child of the source server: " . join(', ', @helpers) . ". " .
        Basics::return_status_text($status));
    return $status;
}

# Return the processes whose parent is the process $pid as (<pid> => '<pid> (<command name>)').
sub server_children {
    my ($pid) = @_;
    my %children;
    foreach my $stat_file (glob('/proc/[0-9]*/stat')) {
        next if not open(my $stat_fh, '<', $stat_file);
        my $stat = <$stat_fh>;
        close($stat_fh);
        # <pid> (<command name>) <state> <parent pid> ...
        $children{$1} = "$1 ($2)" if defined $stat and $stat =~ m{^(\d+) \((.*)\) \S+ (\d+) }s and
                                     $3 == $pid;
    }
    return %children;
}

# BACKUP SERVER TO and BACKUP SERVER WITH ... OPTIONS CONCURRENT=REMOTE_STREAM_THREADS after
# quiescence while the InnoDB table REMOTE_TABLE has its tablespace in a DATA DIRECTORY.
# - BACKUP SERVER TO has to copy the tablespace below its target or refuse it with 1004 errno 17,
#   because that copy would be the source file itself.
# - BACKUP SERVER WITH has to stream the tablespace, and the .isl file which points to it if the
#   data directory holds one. The tablespace may be streamed under its absolute path, because a
#   restore extracts the streams with 'tar xPf', like the test backup.backup_stream does. No other
#   member may have an absolute path or '..'.
# - Nothing may be written into the DATA DIRECTORY.
# - Every stream which holds data has to be a valid tar archive. The stream of a thread which got
#   nothing to copy is empty. That is intended: a stream ends without an end-of-archive block so
#   that the streams can be concatenated.
# The table needs innodb_log_checkpoint_now because a backup does not copy a tablespace created
# after the checkpoint at its start (MDEV-29208). If the table cannot be set up or without InnoDB
# only the streamed backup runs. These backups are not restored.
# Return STATUS_OK or the status to exit with.
sub remote_stream_check {
    my ($have_innodb) = @_;
    my $remote_dir = $source_server->vardir() . '_remote';
    my $target =     $source_server->vardir() . '_remote_backup';
    my $table =      'test.' . REMOTE_TABLE;
    my $ibd =        REMOTE_TABLE . '.ibd';
    my $isl =        REMOTE_TABLE . '.isl';
    foreach my $dir ($remote_dir, $target) {
        next if STATUS_OK == Basics::conditional_remove_dir($dir);
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i Removing '$dir' failed. " . Basics::return_status_text($status));
        return $status;
    }
    my $remote = $have_innodb;
    if ($remote and STATUS_OK != Basics::make_dir($remote_dir)) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i Creating '$remote_dir' failed. " .
            Basics::return_status_text($status));
        return $status;
    }
    # DATA DIRECTORY needs innodb_file_per_table, which a grammar may have switched off.
    my $file_per_table;
    if ($remote) {
        ($file_per_table) = $executor->dbh()->selectrow_array(
            "SELECT \@\@GLOBAL.innodb_file_per_table");
        foreach my $query ("SET GLOBAL innodb_file_per_table = ON",
                           "CREATE TABLE $table (a INT PRIMARY KEY) ENGINE = InnoDB " .
                           "DATA DIRECTORY = '$remote_dir'",
                           "INSERT INTO $table VALUES (1)",
                           "SET GLOBAL innodb_log_checkpoint_now = ON") {
            my $result = $executor->execute($query);
            next if not defined $result->err;
            return $result->status if $result->status >= STATUS_CRITICAL_FAILURE;
            say("WARN: $who_am_i ->$query<- failed with " . error_text($result) . ". The " .
                "backups run without a table with DATA DIRECTORY.");
            $remote = 0;
            last;
        }
    }
    if ($remote and not -f "$remote_dir/test/$ibd") {
        say("WARN: $who_am_i $table has no tablespace in '$remote_dir'. The backups run " .
            "without a table with DATA DIRECTORY.");
        $remote = 0;
    }
    # InnoDB points to a tablespace in a DATA DIRECTORY with a link file in the data directory.
    my $isl_path =     $source_server->datadir() . "/test/$isl";
    my $isl_expected = ($remote and -f $isl_path);
    my @remote_files = files_below($remote_dir);
    my $status =       STATUS_OK;

    my $to_refused = 0;
    if ($remote) {
        my $query =  "BACKUP SERVER TO '$target'";
        my $result = $executor->execute($query);
        if (defined $result->err) {
            return $result->status if $result->status >= STATUS_CRITICAL_FAILURE;
            my $errstr = $result->errstr;
            $to_refused = (1004 == $result->err and defined $errstr and
                           $errstr =~ m{'\Q$remote_dir/test/$ibd\E' \(errno: 17 });
            if ($to_refused) {
                say("INFO: $who_am_i ->$query<- refused $table as expected: " .
                    error_text($result) . ".");
            } else {
                $status = STATUS_BACKUP_FAILURE;
                say("ERROR: $who_am_i ->$query<- failed with " . error_text($result) . " while " .
                    "$table had its tablespace in '$remote_dir'.");
            }
            my $lock_status = check_backup_lock_released($executor->dbh(), $query, $result->err);
            $status = $lock_status if STATUS_OK != $lock_status;
        } elsif (not grep { m{/\Q$ibd\E$} } files_below($target)) {
            $status = STATUS_BACKUP_FAILURE;
            say("ERROR: $who_am_i The backup of ->$query<- has no copy of " .
                "'$remote_dir/test/$ibd'.");
        }
    }

    my $query =      "BACKUP SERVER WITH '" . STREAM_COMMAND . "' OPTIONS CONCURRENT=" .
                     REMOTE_STREAM_THREADS;
    my $stream_dir = stream_dir_prepare();
    my $result =     $executor->execute($query);
    if (defined $result->err) {
        return $result->status if $result->status >= STATUS_CRITICAL_FAILURE;
        $status = STATUS_BACKUP_FAILURE;
        say("ERROR: $who_am_i ->$query<- failed with " . error_text($result) . ".");
        check_backup_lock_released($executor->dbh(), $query, $result->err);
    } else {
        my (@invalid, $first_error, @outside);
        my $copied = 0;
        my $isl_copied = 0;
        foreach my $number (1 .. REMOTE_STREAM_THREADS) {
            my $tar_file = "$stream_dir/$number.tar";
            my $err_file = "$stream_dir/$number.err";
            # A thread which got nothing to copy leaves its stream empty, which is valid (see above).
            next if -f $tar_file and not -s $tar_file;
            my ($list, $rc);
            if (-f $tar_file) {
                $list = `tar tPf '$tar_file' 2> '$err_file'`;
                $rc =   $?;
            }
            my @members = split(/\n/, defined $list ? $list : '');
            # The tablespace in the DATA DIRECTORY is the one member with an absolute path.
            push @outside, grep { $_ ne "$remote_dir/test/$ibd" and
                                  (m{^/} or m{(^|/)\.\.(/|$)}) } @members;
            $copied = 1 if grep { m{(^|/)\Q$ibd\E$} } @members;
            $isl_copied = 1 if grep { m{(^|/)test/\Q$isl\E$} } @members;
            next if defined $list and 0 == $rc;
            if (not scalar @invalid) {
                my $line;
                if (not -f $tar_file) {
                    $line = 'no such file';
                } elsif (open(my $fh, '<', $err_file)) {
                    $line = <$fh>;
                    close($fh);
                    chomp($line) if defined $line;
                }
                $first_error = "$number.tar : " . (defined $line ? $line : 'no result of tar');
            }
            push @invalid, "$number.tar";
        }
        if (scalar @invalid) {
            $status = STATUS_BACKUP_FAILURE;
            say("ERROR: $who_am_i ->$query<- streamed " . scalar(@invalid) . " of " .
                REMOTE_STREAM_THREADS . " files which tar does not accept as archive: @invalid. " .
                "The first: $first_error");
        }
        if (scalar @outside) {
            $status = STATUS_BACKUP_FAILURE;
            say("ERROR: $who_am_i ->$query<- streamed members with an absolute path or '..': " .
                join(', ', @outside) . ".");
        }
        if ($remote and not $copied) {
            $status = STATUS_BACKUP_FAILURE;
            say("ERROR: $who_am_i ->$query<- streamed no copy of '$remote_dir/test/$ibd'.");
        }
        if ($isl_expected and not $isl_copied) {
            $status = STATUS_BACKUP_FAILURE;
            say("ERROR: $who_am_i ->$query<- streamed no copy of '$isl_path'.");
        }
    }
    stream_dir_remove($stream_dir);

    my %known =   map { $_ => 1 } @remote_files;
    my @written = grep { not $known{$_} } files_below($remote_dir);
    if (scalar @written) {
        $status = STATUS_BACKUP_FAILURE;
        say("ERROR: $who_am_i The backups wrote into the DATA DIRECTORY '$remote_dir': " .
            join(', ', @written) . ".");
    }
    if ($have_innodb) {
        my @cleanup = ("DROP TABLE IF EXISTS $table");
        push @cleanup, "SET GLOBAL innodb_file_per_table = OFF"
            if defined $file_per_table and not $file_per_table;
        foreach my $cleanup_query (@cleanup) {
            my $cleanup_result = $executor->execute($cleanup_query);
            next if not defined $cleanup_result->err;
            return $cleanup_result->status
                if $cleanup_result->status >= STATUS_CRITICAL_FAILURE;
            $status = STATUS_BACKUP_FAILURE;
            say("ERROR: $who_am_i ->$cleanup_query<- failed with " . error_text($cleanup_result) .
                ".");
        }
    }
    foreach my $dir ($remote_dir, $target) {
        next if STATUS_OK == Basics::conditional_remove_dir($dir);
        say("ERROR: $who_am_i Removing '$dir' failed.");
        $status = STATUS_ENVIRONMENT_FAILURE if STATUS_OK == $status;
    }
    if (STATUS_OK == $status) {
        my $to_note = $to_refused ? "->BACKUP SERVER TO '$target'<- was refused as expected" :
                                    "so did ->BACKUP SERVER TO '$target'<-";
        say("INFO: $who_am_i ->$query<- passed" . ($remote ? ", and $to_note, while $table " .
            "had its tablespace in '$remote_dir'." : "."));
    } else {
        say("ERROR: $who_am_i " . Basics::return_status_text($status));
    }
    return $status;
}

# Return '<error number> : <error text>' of the failed statement which gave $result.
sub error_text {
    my ($result) = @_;
    my ($err, $errstr) = ($result->err, $result->errstr);
    return (defined $err ? $err : '<undef>') . " : " . (defined $errstr ? $errstr : '<undef>');
}

# Return the paths of the plain files below the directory $dir.
sub files_below {
    my ($dir) = @_;
    my @files;
    find({ wanted => sub { push @files, $_ if -f $_ }, no_chdir => 1 }, $dir) if -d $dir;
    return @files;
}

# Print a key message of the END phase and keep it for the summary in the RQG log.
sub end_note {
    my ($message) = @_;
    say($message);
    push @end_summary, $message;
}

# Wait till no other session executes a statement. Statements of worker threads which finished
# already might be still running in the server. Sessions which are busy for too long get killed.
# Returns 1 if the source became quiescent and 0 if not.
sub wait_for_quiescence {
    my $dbh =   $executor->dbh();
    my $query = "SELECT id, user, command, time, LEFT(info, 80) FROM " .
                "information_schema.processlist WHERE id <> CONNECTION_ID() AND " .
                "command NOT IN ('Sleep', 'Daemon', 'Binlog Dump') AND user <> 'system user'";
    my $killed =   0;
    my $end_time = time() + QUIESCENCE_TIMEOUT;
    while (1) {
        my $busy = $dbh->selectall_arrayref($query);
        if (not defined $busy) {
            end_note("WARN: $who_am_i ->$query<- failed : " . $dbh->errstr .
                     " The data comparison is skipped.");
            return 0;
        }
        if (0 == scalar @$busy) {
            end_note("INFO: $who_am_i No other session executes a statement." .
                     ($killed ? " $killed sessions were killed before." : ''));
            return 1;
        }
        if (time() > $end_time) {
            foreach my $session (@$busy) {
                say("INFO: $who_am_i Busy session: " .
                    join(' -- ', map { defined $_ ? $_ : '<undef>' } @$session));
            }
            if ($killed) {
                end_note("WARN: $who_am_i " . scalar(@$busy) . " sessions are still busy " .
                         KILL_TIMEOUT . "s after KILL. The data comparison is skipped.");
                return 0;
            }
            foreach my $session (@$busy) {
                $dbh->do("KILL " . $session->[0]);
                $killed++;
            }
            say("INFO: $who_am_i Sent KILL to $killed sessions which were busy for more than " .
                QUIESCENCE_TIMEOUT . "s.");
            $end_time = time() + KILL_TIMEOUT;
        }
        sleep 1;
    }
}

# Collect the tables, views and sequences of the user schemas and dump their definitions and
# data including triggers, stored routines, events and the history rows of system versioned
# tables. CHECKSUM TABLE is not usable for the comparison because its result is not deterministic
# for InnoDB tables with virtual columns (MDEV-40534). The schema mysql is excluded because the
# clone modifies it at startup. The exception are the rows of the engine independent statistics.
sub data_snapshot {
    my ($dbh, $port, $dump_file, $role, $objects) = @_;
    # A failure on the source makes the test invalid, a failure on the clone is a backup failure.
    my $fail_status = 'source' eq $role ? STATUS_ALARM : STATUS_BACKUP_FAILURE;
    my $query = "SELECT table_schema, table_name, table_type FROM information_schema.tables " .
                "WHERE table_schema NOT IN ('mysql', 'information_schema', " .
                "'performance_schema', 'sys', 'rqg') ORDER BY 1, 2";
    my $rows = $dbh->selectall_arrayref($query);
    if (not defined $rows) {
        say("ERROR: $who_am_i ->$query<- on the $role failed : " . $dbh->errstr);
        return $fail_status;
    }
    @$objects = map { join(' ', @$_) } @$rows;
    my %databases = map { $_->[0] => 1 } @$rows;
    my $dump_err = $dump_file . '_err';
    unlink($dump_file, $dump_err);
    if (not %databases) {
        say("INFO: $who_am_i The $role has no user tables.");
        return STATUS_OK == Basics::make_file($dump_file, undef) ? STATUS_OK : $fail_status;
    }
    # --dump-history is the only way to get the history rows of system versioned tables into
    # the dump but it fails with "Cannot use --dump-history for table ... with transaction-precise
    # history". Only such a table has its ROW START/ROW END columns in information_schema and they
    # are not of the type timestamp.
    my $hist_query = "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema IN (" .
                     join(',', map { $dbh->quote($_) } sort keys %databases) . ") AND " .
                     "generation_expression IN ('ROW START', 'ROW END') AND " .
                     "data_type <> 'timestamp'";
    my ($trx_versioned) = $dbh->selectrow_array($hist_query);
    if (not defined $trx_versioned) {
        say("ERROR: $who_am_i ->$hist_query<- on the $role failed : " . $dbh->errstr);
        return $fail_status;
    }
    my $command = $source_server->dumper() . " --host=127.0.0.1 --port=$port --user=" .
                  $source_server->user() . " --skip-ssl-verify-server-cert --force --compact " .
                  "--triggers --routines --events --order-by-primary --skip-extended-insert " .
                  "--hex-blob --no-tablespaces --single-transaction" .
                  ($trx_versioned ? '' : ' --dump-history') . " --databases " .
                  join(' ', sort keys %databases) . " > $dump_file 2> $dump_err";
    my $rc = system($command) >> 8;
    # With '--force' the dumper continues after an error but exits with 2. A DROP or ALTER of a
    # base table or a DROP of a function makes a view using it invalid (1356). The server allows
    # that and the dump contains the definition of such a view anyway.
    $rc = 0 if 2 == $rc and invalid_views_only($dump_err);
    if (0 == $rc) {
        # These non transactional system tables get flushed and copied by the backup in a step
        # of their own (mysql-test/suite/backup/backup_sys_stats_not_flushed.test).
        $command = $source_server->dumper() . " --host=127.0.0.1 --port=$port --user=" .
                   $source_server->user() . " --skip-ssl-verify-server-cert --compact " .
                   "--no-create-info --order-by-primary --skip-extended-insert --hex-blob " .
                   "mysql table_stats column_stats index_stats >> $dump_file 2>> $dump_err";
        $rc = system($command) >> 8;
    }
    if (0 != $rc) {
        say("ERROR: $who_am_i ->$command<- failed with $rc.");
        sayFile($dump_err);
        return $fail_status;
    }
    # The dumper runs with '--force'. Hence it might have skipped some object and reported
    # that on STDERR only.
    if (-s $dump_err) {
        say("WARN: $who_am_i The dump of the $role wrote the following diagnostics:");
        sayFile($dump_err);
    }
    say("INFO: $who_am_i Dumped the data of " . scalar(@$objects) . " objects of the $role.");
    return STATUS_OK;
}

# Return 1 if all diagnostics of a dump are about views which reference a missing table, column
# or function (1356). Every such view fails in SHOW FIELDS and, with '--order-by-primary', in
# SHOW KEYS. Otherwise return 0.
sub invalid_views_only {
    my ($dump_err) = @_;
    my $invalid = "View '[^']+' references invalid table\\(s\\) or column\\(s\\) or " .
                  "function\\(s\\) or definer/invoker of view lack rights to use them";
    my $fields = qr{^\S+: Couldn't execute 'SHOW FIELDS FROM .+': $invalid \(1356\)$};
    my $keys = qr{^Warning: Couldn't read keys from table .+; records are NOT sorted \($invalid\)$};
    my $fh;
    if (not open($fh, '<', $dump_err)) {
        say("ERROR: $who_am_i Opening '$dump_err' failed : $!");
        return 0;
    }
    my $views = 0;
    while (my $line = <$fh>) {
        chomp $line;
        if ($line =~ $fields) {
            $views++;
        } elsif ($line !~ $keys) {
            close($fh);
            return 0;
        }
    }
    close($fh);
    return $views ? 1 : 0;
}

# Write a copy of a dump without the AUTO_INCREMENT clause of the table options and return its
# name. The original keeps its values because they help when analysing a failure.
# Returns undef if the copy failed.
sub strip_auto_increment {
    my ($dump_file) = @_;
    my $cmp_file = $dump_file . '_cmp';
    my ($in, $out);
    if (not open($in, '<', $dump_file) or not open($out, '>', $cmp_file)) {
        say("ERROR: $who_am_i Preparing '$cmp_file' failed : $!");
        return undef;
    }
    while (my $line = <$in>) {
        $line =~ s{ AUTO_INCREMENT=\d+}{} if $line =~ m{^\) ENGINE=};
        print $out $line;
    }
    close($in);
    close($out);
    return $cmp_file;
}

# Compare the object lists and the data dumps of the source and the clone.
sub compare_snapshots {
    my ($source_objects, $source_dump, $clone_objects, $clone_dump) = @_;
    my $status = STATUS_OK;
    my %source = map { $_ => 1 } @$source_objects;
    my %clone  = map { $_ => 1 } @$clone_objects;
    foreach my $object (@$source_objects) {
        next if $clone{$object};
        say("ERROR: $who_am_i The object '$object' exists in the source but not in the clone.");
        $status = STATUS_BACKUP_FAILURE;
    }
    foreach my $object (@$clone_objects) {
        next if $source{$object};
        say("ERROR: $who_am_i The object '$object' exists in the clone but not in the source.");
        $status = STATUS_BACKUP_FAILURE;
    }
    my $diff_file = $clone_dump . '_diff';
    # The auto increment counter of a table is not stable across a restart. A running server can
    # have reserved values which never reached a page. Hence the clone shows what the source
    # would show after its next restart and comparing the value reports a correct backup as
    # failure. Verified on /data/results/1789502728/000471 where the counters persisted in the
    # tablespaces of source, backup and clone were identical.
    my $source_cmp = strip_auto_increment($source_dump);
    my $clone_cmp  = strip_auto_increment($clone_dump);
    if (not defined $source_cmp or not defined $clone_cmp) {
        $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i Preparing the dumps for the comparison failed. " .
            Basics::return_status_text($status));
        return $status;
    }
    my $rc = system("diff $source_cmp $clone_cmp > $diff_file 2>&1") >> 8;
    if (0 != $rc) {
        $status = STATUS_BACKUP_FAILURE;
        say("ERROR: $who_am_i The data dumps of source and clone differ (diff rc $rc). " .
            "First lines of '$diff_file':");
        if (open(my $fh, '<', $diff_file)) {
            my $lines = 0;
            while (my $line = <$fh>) {
                chomp $line;
                say($line);
                last if ++$lines >= 50;
            }
            close($fh);
        }
    }
    end_note("INFO: $who_am_i The " . scalar(@$source_objects) . " objects and the data of " .
             "source and clone are identical.") if STATUS_OK == $status;
    return $status;
}

# The clone must refuse to start with settings which contradict the backup. Every attempt runs
# on a throwaway copy of the backup so that the data for the real start stays untouched.
sub negative_clone_starts {
    my ($recovery_start, $recovery_target, $std_options) = @_;
    my $neg_datadir = $clone_vardir . '/neg_data';
    my $neg_err     = $clone_vardir . '/neg_start.err';
    # [ option, message which the server has to write into its error log ]
    my @attempts = (
        [ '--innodb-log-recovery-start=' . ($recovery_target + 1),
          'innodb_log_recovery_start=' . ($recovery_target + 1) .
          ' is after innodb_log_recovery_target=' . $recovery_target ],
        [ '--innodb-log-archive-start=' . ($recovery_start + 1),
          'innodb_log_archive_start=' . ($recovery_start + 1) .
          ' is after innodb_log_recovery_start=' . $recovery_start ],
    );
    foreach my $attempt (@attempts) {
        my ($option, $message) = @$attempt;
        if (STATUS_OK != Basics::conditional_remove_dir($neg_datadir) or
            STATUS_OK != Basics::copy_dir_to_newdir($clone_datadir, $neg_datadir)) {
            say("ERROR: $who_am_i Preparing '$neg_datadir' failed.");
            return STATUS_INTERNAL_ERROR;
        }
        unlink($neg_err);
        my $command = $clone_server->generateCommand(
                          ['--no-defaults'], $std_options, \@mysqld_options,
                          ['--datadir=' . $neg_datadir, '--log-error=' . $neg_err,
                           '--skip-networking', '--socket=' . $neg_datadir . '/neg.sock',
                           '--pid-file=' . $neg_datadir . '/neg.pid', $option]);
        say("INFO: $who_am_i Expecting that the clone refuses to start with $option");
        # timeout returns 124 if the server did not exit on its own.
        my $rc = system("timeout $backup_timeout $command > /dev/null 2>&1") >> 8;
        my $found = 0;
        if (open(my $fh, '<', $neg_err)) {
            while (my $line = <$fh>) {
                $found = 1 if index($line, $message) > -1;
            }
            close($fh);
        }
        if (0 == $rc or 124 == $rc or not $found) {
            say("ERROR: $who_am_i The clone start with $option ended with rc $rc" .
                ($found ? '' : " and without the message '$message'") . '.');
            sayFile($neg_err) if -e $neg_err;
            Basics::conditional_remove_dir($neg_datadir);
            return STATUS_BACKUP_FAILURE;
        }
        end_note("INFO: $who_am_i The clone refused to start with $option as expected.");
    }
    return STATUS_INTERNAL_ERROR if STATUS_OK != Basics::conditional_remove_dir($neg_datadir);
    return STATUS_OK;
}

# Make the helper program available which 'BACKUP SERVER WITH' needs.
# All RQG runs on the box can share it because it writes relative to the working directory of
# the calling server which is the data directory of exactly that server.
sub stream_helper_setup {
    my $home = $ENV{'HOME'};
    if (not defined $home or '' eq $home) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i The environment variable HOME is not set. Fix: set HOME to the " .
            "home directory of the user who runs RQG. " . Basics::exit_status_text($status));
        exit $status;
    }
    my $bin_dir = $home . "/bin";
    if (STATUS_OK != Basics::conditional_make_dir($bin_dir)) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i Creating '$bin_dir' for the helper programs of 'BACKUP SERVER " .
            "WITH' failed. Fix: '$bin_dir' must be a directory which the user who runs RQG can " .
            "write, e.g. created with 'mkdir -p $bin_dir'. " . Basics::exit_status_text($status));
        exit $status;
    }
    my $path =    $ENV{'PATH'};
    $path = '' if not defined $path;
    if (not grep { $_ eq $bin_dir } split(/:/, $path)) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i '$bin_dir' is not an element of PATH. Hence the DB server could " .
            "not find the helper program of 'BACKUP SERVER WITH'. Fix: run " .
            "'export PATH=$bin_dir:\$PATH' in the shell which starts RQG, or log in again if " .
            "the shell profile adds '$bin_dir' only when it exists. " .
            Basics::exit_status_text($status));
        exit $status;
    }
    system("tar --version > /dev/null 2>&1");
    if (0 != $?) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i 'tar' is not available but required for unpacking the streams " .
            "of 'BACKUP SERVER WITH'. Fix: install tar or add its directory to PATH. " .
            Basics::exit_status_text($status));
        exit $status;
    }
    # The reporter creates the target directory of STREAM_COMMAND before running the backup.
    stream_helper_install(STREAM_COMMAND,      "exec cat > \"../" . STREAM_DIR_NAME . "/\$1.tar\"");
    stream_helper_install(STREAM_COMMAND_NULL, "exec cat > /dev/null");
    # Consume the stream so that the server fails because of the exit code and not on writing.
    stream_helper_install(STREAM_COMMAND_FAIL, "cat > /dev/null\nexit 1");
    # Throttled by a pause of 0.05 s per MiB.
    my $pause = "select(undef, undef, undef, 0.05)";
    stream_helper_install(STREAM_COMMAND_SLOW,
        "exec perl -e 'binmode(STDIN); open(my \$out, \">\", \$ARGV[0]) or exit 1; " .
        "binmode(\$out); my \$n; while (\$n = read(STDIN, my \$data, 1 << 20)) { " .
        "print \$out \$data or exit 1; $pause } defined \$n or exit 1; " .
        "close(\$out) or exit 1' \"../" . STREAM_DIR_NAME . "/\$1.tar\"");
    stream_helper_install(STREAM_COMMAND_SLOW_NULL,
        "exec perl -e 'binmode(STDIN); while (read(STDIN, my \$data, 1 << 20)) { $pause }'");
    # Consumers which stop reading early. The server has to fail with 1811 ER_IO_WRITE_ERROR.
    # They must not end by a signal. The '/bin/sh -c' of popen would report that in the server
    # error log, e.g. 'Killed', and RQG takes such a line as a crash of the server.
    stream_helper_install(STREAM_COMMAND_EXITNOW, "exit 0");
    stream_helper_install(STREAM_COMMAND_DIEMID,  "head -c 2000000 > /dev/null\nexit 1");
}

# Install one helper program unless the installed one has already the wanted content.
sub stream_helper_install {
    my ($name, $body) = @_;
    my $helper =  $ENV{'HOME'} . "/bin/mariadb-backup-" . $name;
    my $content = "#!/bin/sh\n" .
                  "# Helper program of the RQG reporter Mariabackup3_linux for MDEV-14992.\n" .
                  "# The DB server runs one instance of it per backup thread with the thread\n" .
                  "# number as only argument and writes one tar archive into its stdin.\n" .
                  "# The working directory is the data directory of that DB server.\n" .
                  $body;
    my $current = '';
    if (open(HELPER, '<', $helper)) {
        local $/ = undef;
        my $read = <HELPER>;
        $current = $read if defined $read;
        close(HELPER);
    }
    if ($current ne $content . "\n") {
        # Write and rename because RQG runs starting at the same time share the file.
        my $tmp_helper = $helper . "." . $$;
        if (STATUS_OK != Basics::make_file($tmp_helper, $content)) {
            my $status = STATUS_ENVIRONMENT_FAILURE;
            say("ERROR: $who_am_i Creating the helper program '$tmp_helper' failed. Fix: make " .
                "'$ENV{'HOME'}/bin' writable for the user who runs RQG. " .
                Basics::exit_status_text($status));
            exit $status;
        }
        if (not chmod(0755, $tmp_helper) or not rename($tmp_helper, $helper)) {
            my $status = STATUS_ENVIRONMENT_FAILURE;
            unlink($tmp_helper);
            say("ERROR: $who_am_i Installing the helper program '$helper' failed : $!. Fix: " .
                "remove '$helper' if it is a directory or belongs to another user. " .
                Basics::exit_status_text($status));
            exit $status;
        }
        say("INFO: $who_am_i The helper program '$helper' was created.");
    }
}

# Create the directory into which the helper program of 'BACKUP SERVER WITH' writes.
sub stream_dir_prepare {
    my $server_pid = $source_server->serverpid();
    if (not defined $server_pid) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i The pid of the source server is unknown. " .
            Basics::exit_status_text($status));
        exit $status;
    }
    # The helper program writes relative to the working directory of the DB server. Hence the
    # reporter has to derive the target directory from exactly that working directory.
    my $server_cwd = readlink("/proc/" . $server_pid . "/cwd");
    if (not defined $server_cwd) {
        # Most likely the source server is no more running.
        my $status = STATUS_CRITICAL_FAILURE;
        say("ERROR: $who_am_i Reading the working directory of the source server (pid " .
            "$server_pid) failed : $!. " . Basics::exit_status_text($status));
        exit $status;
    }
    my $stream_dir = $server_cwd;
    $stream_dir =~ s{/[^/]+/?$}{};
    if ('' eq $stream_dir or $stream_dir eq $server_cwd) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i The working directory '$server_cwd' of the source server has no " .
            "usable parent directory. " . Basics::exit_status_text($status));
        exit $status;
    }
    $stream_dir .= "/" . STREAM_DIR_NAME;
    if (STATUS_OK != Basics::conditional_remove__make_dir($stream_dir)) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i Preparing the directory '$stream_dir' for the backup streams " .
            "failed. " . Basics::exit_status_text($status));
        exit $status;
    }
    return $stream_dir;
}

sub stream_dir_remove {
    my ($stream_dir) = @_;
    if (STATUS_OK != Basics::conditional_remove_dir($stream_dir)) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i Removing the directory '$stream_dir' failed. " .
            Basics::exit_status_text($status));
        exit $status;
    }
}

# Unpack the tar archives which 'BACKUP SERVER WITH' has streamed so that the checks can run on
# the result like on a backup written by 'BACKUP SERVER TO'.
sub stream_unpack {
    my ($stream_dir, $target_dir, $threads) = @_;

    my @tar_files = glob("$stream_dir/*.tar");
    if ($threads != scalar @tar_files) {
        say("ERROR: $who_am_i The backup should have streamed $threads tar archives into " .
            "'$stream_dir' but " . scalar(@tar_files) . " were found.");
        return STATUS_BACKUP_FAILURE;
    }
    if (STATUS_OK != Basics::make_dir($target_dir)) {
        return STATUS_ENVIRONMENT_FAILURE;
    }
    foreach my $number (1..$threads) {
        my $tar_file = $stream_dir . "/" . $number . ".tar";
        if (not -f $tar_file) {
            say("ERROR: $who_am_i The tar archive '$tar_file' does not exist.");
            return STATUS_BACKUP_FAILURE;
        }
        # A backup thread which got no work to do writes an empty archive.
        next if not -s $tar_file;
        my $command = "tar xf '$tar_file' -C '$target_dir' 2>&1";
        my $output = `$command`;
        if (0 != $?) {
            $output = '' if not defined $output;
            say("ERROR: $who_am_i ->$command<- failed with " . ($? >> 8) . " : " . $output);
            return STATUS_BACKUP_FAILURE;
        }
    }
    stream_dir_remove($stream_dir);
    return STATUS_OK;
}

sub remove_clone_dbs_dirs {
    my ($clone_vardir) = @_;
    if (defined $exdev_dir) {
        if (STATUS_OK != Basics::conditional_remove_dir($exdev_dir)) {
            my $status = STATUS_ENVIRONMENT_FAILURE;
            say("ERROR: $who_am_i Removing the alternate backup target '$exdev_dir' failed. " .
                Basics::exit_status_text($status));
            exit $status;
        }
        $exdev_dir = undef;
    }
    if (STATUS_OK != Auxiliary::remove_dbs_dirs($clone_vardir)) {
        my $status = STATUS_ENVIRONMENT_FAILURE;
        say("ERROR: $who_am_i Removing the storage structure for the server '1_clone' failed. " .
            Basics::exit_status_text($status));
        exit $status;
    }
}

1;
