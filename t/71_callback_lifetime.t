use strict;
use warnings;
use lib "t/lib";
use SQLiteTest qw/connect_ok @CALL_FUNCS requires_sqlite/;
use Test::More;
use if -d ".git", "Test::FailWarnings";
use DBD::SQLite::Constants qw/SQLITE_BUSY/;

# A callback registered with sqlite_create_function,
# sqlite_create_aggregate or sqlite_create_collation should be freed
# when it is replaced or removed (GH#77).

BEGIN { requires_sqlite('3.7.3') }

# The objects below record in %freed when they are destroyed.
my %freed;

{
    package Guard;
    sub new { my ($class, $name) = @_; bless {name => $name}, $class }
    sub DESTROY { $freed{$_[0]{name}}++ }
}

{
    # an aggregator object; its new() makes a TestAggr::Instance
    # for each aggregation, which doesn't record anything
    package TestAggr;
    our @ISA = ('Guard');
    sub new { bless {name => $_[0]{name}}, 'TestAggr::Instance' }

    package TestAggr::Instance;
    sub step {}
    sub finalize { $_[0]{name} }
}

sub function_named {
    my $guard = Guard->new(shift);
    return sub { $guard->{name} };
}

sub aggregator_named {
    return Guard::new('TestAggr', shift);
}

sub collation_named {
    my ($name, $dir) = @_;
    my $guard = Guard->new($name);
    return sub { $guard && $dir * ($_[0] cmp $_[1]) };
}

for my $call_func (@CALL_FUNCS) {
    note "functions";
    {
        %freed = ();
        my $dbh = connect_ok(RaiseError => 1, PrintError => 0);

        ok $dbh->$call_func('f', 0, function_named('f1'), 'create_function');
        is $dbh->selectrow_array('select f()') => 'f1', 'f1 is called';
        ok !$freed{f1}, 'f1 is alive while registered';

        ok $dbh->$call_func('f', 0, function_named('f2'), 'create_function');
        is $dbh->selectrow_array('select f()') => 'f2', 'f2 replaces f1';
        ok $freed{f1}, 'f1 is freed when replaced';
        ok !$freed{f2}, 'f2 is alive';

        ok $dbh->$call_func('f', 1, function_named('f3'), 'create_function');
        is $dbh->selectrow_array('select f(), f(1)') => 'f2', 'f with another argc does not replace f2';
        ok !$freed{f2}, 'f2 is still alive';

        ok $dbh->$call_func('f', 0, undef, 'create_function');
        ok $freed{f2}, 'f2 is freed when removed';
        ok !eval { $dbh->selectrow_array('select f()'); 1 }, 'f() is gone';

        ok $dbh->$call_func('f', 0, function_named('f4'), 'create_function');
        my $sth = $dbh->prepare('select f() union all select f()');
        $sth->execute;
        is $sth->fetchrow_array => 'f4', 'f4 is called';
        ok !eval { $dbh->$call_func('f', 0, function_named('f5'), 'create_function'); 1 },
            'cannot replace f while a statement is active';
        is $dbh->err => SQLITE_BUSY, 'and gets SQLITE_BUSY';
        ok $freed{f5}, 'f5 is freed when registration fails';
        is $sth->fetchrow_array => 'f4', 'f4 is still called';
        $sth->finish;
        ok !$freed{f4}, 'f4 is still alive';

        $dbh->disconnect;
        ok $freed{f3} && $freed{f4}, 'f3 and f4 are freed at disconnect';
    }

    note "aggregates";
    {
        %freed = ();
        my $dbh = connect_ok(RaiseError => 1, PrintError => 0);
        $dbh->do('create table t (x)');
        $dbh->do('insert into t values (1)');

        ok $dbh->$call_func('a', 1, aggregator_named('a1'), 'create_aggregate');
        is $dbh->selectrow_array('select a(x) from t') => 'a1', 'a1 is called';
        ok !$freed{a1}, 'a1 is alive while registered';

        ok $dbh->$call_func('a', 1, aggregator_named('a2'), 'create_aggregate');
        is $dbh->selectrow_array('select a(x) from t') => 'a2', 'a2 replaces a1';
        ok $freed{a1}, 'a1 is freed when replaced';
        ok !$freed{a2}, 'a2 is alive';

        $dbh->disconnect;
        ok $freed{a2}, 'a2 is freed at disconnect';
    }

    note "collations";
    {
        %freed = ();
        my $dbh = connect_ok(RaiseError => 1, PrintError => 0);
        $dbh->do('create table t (x)');
        $dbh->do("insert into t values ('$_')") for qw/a b/;
        my $sql = 'select x from t order by x collate c';

        ok $dbh->$call_func('c', collation_named('asc', 1), 'create_collation');
        is_deeply $dbh->selectcol_arrayref($sql) => [qw/a b/], 'asc is used';
        ok !$freed{asc}, 'asc is alive while registered';

        ok $dbh->$call_func('c', collation_named('desc', -1), 'create_collation');
        is_deeply $dbh->selectcol_arrayref($sql) => [qw/b a/], 'desc replaces asc';
        ok $freed{asc}, 'asc is freed when replaced';
        ok !$freed{desc}, 'desc is alive';

        my $sth = $dbh->prepare($sql);
        $sth->execute;
        is $sth->fetchrow_array => 'b', 'desc is used';
        ok !eval { $dbh->$call_func('c', collation_named('asc2', 1), 'create_collation'); 1 },
            'cannot replace c while a statement is active';
        is $dbh->err => SQLITE_BUSY, 'and gets SQLITE_BUSY';
        ok $freed{asc2}, 'asc2 is freed when registration fails';
        $sth->finish;
        ok !$freed{desc}, 'desc is still alive';

        $dbh->disconnect;
        ok $freed{desc}, 'desc is freed at disconnect';
    }
}

done_testing;
