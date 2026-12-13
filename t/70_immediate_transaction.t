use strict;
use warnings;
use lib "t/lib";
use SQLiteTest qw/connect_ok dbfile @CALL_FUNCS/;
use Test::More;
use if -d ".git", "Test::FailWarnings";
use DBD::SQLite::Constants qw/
    :allowed_return_values_from_sqlite3_txn_state
    SQLITE_BUSY
/;

# begin_work and turning off AutoCommit don't issue BEGIN by themselves;
# DBD::SQLite issues BEGIN IMMEDIATE (or BEGIN if
# sqlite_use_immediate_transaction is off) right before the next
# statement is executed. An immediate transaction holds the write lock
# (SQLITE_TXN_WRITE) even if the statement only reads; a deferred one
# only holds the read lock (SQLITE_TXN_READ).

my $dbfile = dbfile('foo');

my @cases = (
    ['default', [],                                       SQLITE_TXN_WRITE],
    ['on',      [sqlite_use_immediate_transaction => 1], SQLITE_TXN_WRITE],
    ['off',     [sqlite_use_immediate_transaction => 0], SQLITE_TXN_READ],
);

for my $func (@CALL_FUNCS) {
    for my $case (@cases) {
        my ($name, $attr, $expected) = @$case;
        note "sqlite_use_immediate_transaction: $name";

        my $dbh = connect_ok(
            dbfile     => 'foo',
            RaiseError => 1,
            PrintError => 0,
            @$attr,
        );
        $dbh->do('create table if not exists foo (id)');

        my $state = sub {
            my $txn_state  = $dbh->$func('txn_state');
            my $autocommit = $dbh->$func('get_autocommit');
            return ($txn_state, $autocommit);
        };

        my $no_txn = sub {
            my $msg = shift;
            my ($txn_state, $autocommit) = $state->();
            is $txn_state => SQLITE_TXN_NONE, "$msg: no transaction";
            ok $autocommit, "$msg: internal autocommit is true";
        };
        my $in_txn = sub {
            my $msg = shift;
            my ($txn_state, $autocommit) = $state->();
            is $txn_state => $expected, "$msg: transaction state is $expected";
            ok !$autocommit, "$msg: internal autocommit is false";
        };

        # begin_work, then do
        $dbh->begin_work;
        $no_txn->('begin_work');
        $dbh->do('select * from foo');
        $in_txn->('begin_work + do');
        $dbh->rollback;
        $no_txn->('begin_work + rollback');

        # begin_work, then prepare/execute
        my $sth = $dbh->prepare('select * from foo');
        $dbh->begin_work;
        $no_txn->('begin_work');
        $sth->execute;
        $sth->finish;
        $in_txn->('begin_work + execute');
        $dbh->commit;
        $no_txn->('begin_work + commit');

        # turning off AutoCommit, then a new transaction after each commit
        $dbh->{AutoCommit} = 0;
        $no_txn->('AutoCommit off');
        $sth->execute;
        $sth->finish;
        $in_txn->('AutoCommit off + execute');
        $dbh->commit;
        $no_txn->('AutoCommit off + commit');
        $dbh->do('select * from foo');
        $in_txn->('AutoCommit off + commit + do');
        $dbh->rollback;
        $no_txn->('AutoCommit off + rollback');
        $dbh->{AutoCommit} = 1;

        # an immediate transaction keeps another connection from
        # beginning a write transaction; a deferred one doesn't
        my $other = DBI->connect("dbi:SQLite:dbname=$dbfile", '', '', {
            RaiseError => 0,
            PrintError => 0,
            sqlite_use_immediate_transaction => 0,
        });
        $other->sqlite_busy_timeout(0);

        $dbh->begin_work;
        $dbh->do('select * from foo');
        my $ok = $other->do('begin immediate transaction');
        if ($expected == SQLITE_TXN_WRITE) {
            ok !$ok, "other connection cannot begin a write transaction";
            is $other->err => SQLITE_BUSY, "and gets SQLITE_BUSY";
        }
        else {
            ok $ok, "other connection can begin a write transaction";
            $other->rollback;
        }
        $dbh->rollback;

        $other->disconnect;
        $dbh->disconnect;
    }
}

done_testing;
