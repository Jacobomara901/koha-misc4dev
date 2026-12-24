#!/usr/bin/perl

# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
# This program comes with ABSOLUTELY NO WARRANTY;

use Modern::Perl;
use File::Basename qw( dirname );
use File::Temp     qw( tempfile );
use File::chdir;
use IPC::Cmd qw( run );
use Sys::CPU qw( cpu_count );

use Getopt::Long;
use Pod::Usage;

our ( $instance, $db_password );
my ( $EXIT_FAILURE, $EXIT_ABORT ) = ( 1, 2 );
my (
    $help,                         $koha_dir,
    $intranet_base_url,            $opac_base_url,
    $koha_user,                    $koha_pass,
    $env_path,                     $node_path,
    $selenium_addr,                $selenium_port,
    $prove_cpus,                   $prove_exec,
    $with_coverage,                $run_all_tests,
    $run_all_perl_tests,           $run_light_test_suite,
    $run_elastic_tests_only,       $run_selenium_tests_only,
    $run_cypress_tests_only,       $run_db_upgrade_only,
    $run_db_compare_only,          $compare_with,
    $run_only,                     $ci_incremental_runs,
    $ci_incremental_runs_token,    $ci_incremental_runs_report,
    $ci_incremental_runs_repo_url, $dont_use_transient_dbs,
    $cypress_cpus,
);
GetOptions(
    'h|help'                  => \$help,
    'instance=s'              => \$instance,
    'db-password=s'           => \$db_password,
    'koha-dir=s'              => \$koha_dir,
    'intranet-base-url=s'     => \$intranet_base_url,
    'opac-base-url=s'         => \$opac_base_url,
    'koha-user=s'             => \$koha_user,
    'koha-pass=s'             => \$koha_pass,
    'node-path=s'             => \$node_path,
    'env-path=s'              => \$env_path,
    'selenium-addr=s'         => \$selenium_addr,
    'selenium-port=s'         => \$selenium_port,
    'prove-cpus=s'            => \$prove_cpus,
    'prove-exec=s'            => \$prove_exec,
    'cypress-cpus=s'          => \$cypress_cpus,
    'with-coverage'           => \$with_coverage,
    'run-all-tests'           => \$run_all_tests,
    'run-all-perl-tests'      => \$run_all_perl_tests,
    'run-light-test-suite'    => \$run_light_test_suite,
    'run-elastic-tests-only'  => \$run_elastic_tests_only,
    'run-cypress-tests-only'  => \$run_cypress_tests_only,
    'run-selenium-tests-only' => \$run_selenium_tests_only,
    'run-db-upgrade-only'     => \$run_db_upgrade_only,
    'run-db-compare-only'     => \$run_db_compare_only,
    'compare-with=s'          => \$compare_with,
    'run-only=s'              => \$run_only,
) || pod2usage(1);

pod2usage( -verbose => 2 ) if $help;

pod2usage("One and only one run-* parameters must be provided")
    unless $run_all_tests xor $run_light_test_suite xor $run_all_perl_tests xor $run_elastic_tests_only
    xor $run_selenium_tests_only xor $run_cypress_tests_only xor $run_db_upgrade_only xor $run_db_compare_only
    xor $run_only;

pod2usage("Coverage can only be generated if --run-all-tests is passed")
    if $with_coverage && !$run_all_tests && !$run_all_perl_tests;

pod2usage("Pass a commit id to compare with (--compare-with)")
    if $run_db_compare_only && !$compare_with;

$instance                     ||= $ENV{KOHA_INSTANCE}    || 'kohadev';
$db_password                  ||= $ENV{KOHA_DB_PASSWORD} || 'password';
$koha_dir                     ||= '.';
$intranet_base_url            ||= $ENV{KOHA_INTRANET_URL} || 'http://koha:8081';
$opac_base_url                ||= $ENV{KOHA_OPAC_URL}     || 'http://koha:8080';
$koha_user                    ||= $ENV{KOHA_USER}         || 'koha';
$koha_pass                    ||= $ENV{KOHA_PASS}         || 'koha';
$env_path                     ||= $ENV{PATH};
$node_path                    ||= $ENV{NODE_PATH}                        || '/kohadevbox/node_modules';
$selenium_addr                ||= $ENV{SELENIUM_ADDR}                    || 'selenium';
$selenium_port                ||= $ENV{SELENIUM_PORT}                    || 4444;
$prove_cpus                   ||= $ENV{KOHA_PROVE_CPUS}                  || ( cpu_count() - 1 );
$prove_exec                   ||= $ENV{KOHA_PROVE_EXEC}                  || '/kohadevbox/misc4dev/prove_exec.pl';
$cypress_cpus                 ||= $ENV{KOHA_CYPRESS_CPUS}                || 2;
$with_coverage                ||= $ENV{COVERAGE}                         || 0;
$ci_incremental_runs          ||= $ENV{KOHA_CI_INCREMENTAL_RUNS}         || '';
$ci_incremental_runs_token    ||= $ENV{KOHA_CI_INCREMENTAL_RUNS_TOKEN}   || '';
$ci_incremental_runs_report   ||= $ENV{KOHA_CI_INCREMENTAL_RUNS_REPORT}  || '';
$ci_incremental_runs_repo_url ||= $ENV{KOHA_CI_INCREMENTAL_RUN_REPO_URL} || '';
$dont_use_transient_dbs       ||= $ENV{DONT_USE_TRANSIENT_DBS}           || '';

$prove_cpus   = 1 if $prove_cpus < 1;
$cypress_cpus = 1 if $cypress_cpus < 1;

pod2usage("Cannot run tests, koha-dir does not seem to be a Koha src directory")
    unless -f "$koha_dir/Koha.pm";

my $env = {
    KOHA_TESTING                     => 1,
    KOHA_CI_INCREMENTAL_RUNS         => $ci_incremental_runs,
    KOHA_CI_INCREMENTAL_RUNS_TOKEN   => $ci_incremental_runs_token,
    KOHA_CI_INCREMENTAL_RUNS_REPORT  => $ci_incremental_runs_report,
    KOHA_CI_INCREMENTAL_RUN_REPO_URL => $ci_incremental_runs_repo_url,
    KOHA_PROVE_CPUS                  => $prove_cpus,
    KOHA_NO_TABLE_LOCKS              => 1,
    KOHA_INTRANET_URL                => $intranet_base_url,
    KOHA_OPAC_URL                    => $opac_base_url,
    KOHA_USER                        => $koha_user,
    KOHA_PASS                        => $koha_pass,
    PATH                             => $env_path,
    NODE_PATH                        => $node_path,
    SELENIUM_ADDR                    => $selenium_addr,
    SELENIUM_PORT                    => $selenium_port,
    JUNIT_OUTPUT_FILE                => q{junit_main.xml},
    DISABLE_V8_COMPILE_CACHE         => 1,
    DONT_USE_TRANSIENT_DBS           => $dont_use_transient_dbs,
};

$CWD = $koha_dir;

my ( @commands, @main_instance_commands );

my $db_parallelism_rule = 'seq';
unless ( $dont_use_transient_dbs eq 'yes' ) {
    $db_parallelism_rule = 'par';
    push @commands, get_commands_to_rebuild_transient_instances();
}

if ($with_coverage) {
    push @commands, q{rm -rf cover_db};
}

if ( $run_all_tests || $run_all_perl_tests || $run_selenium_tests_only ) {
    push @main_instance_commands, get_commands_to_reset_db();

    push @main_instance_commands,
        build_prove_command(
        {
            env         => $env,
            prove_files => ['t/db_dependent/selenium/00-onboarding.t'],
        }
        );

    push @main_instance_commands, get_commands_to_reset_db();
}

if ( $run_all_tests || $run_all_perl_tests ) {
    push @main_instance_commands, get_commands_to_upgrade_db();
    push @main_instance_commands, get_commands_to_reset_db();
}

my ( @prove_rules, @prove_opts, @prove_files, @cypress_files );

if ($run_db_upgrade_only) {
    push @commands, get_commands_to_reset_db();
    push @commands, get_commands_to_upgrade_db();
} elsif ($run_db_compare_only) {
    push @commands, get_commands_to_reset_db();
    push @commands,
        map { { command => $_, abort_on_failure => 1 } } get_commands_to_compare_db();
} else {
    @prove_rules = ( 'par=t/db_dependent/00-strict.t', 'par=xt/tt_tidy.t', "$db_parallelism_rule=t/db_dependent/**.t" );
    push @prove_rules, 'par=t/**.t', 'par=xt/**.t' if $db_parallelism_rule eq 'par';
    unshift @prove_rules, 'par=t/00-testcritic.t' if $db_parallelism_rule eq 'par';
    @prove_opts = ( '--timer', '--harness=TAP::Harness::JUnit', '--recurse' );
}

if ($run_light_test_suite) {
    @prove_files = map { chomp; $_ } qx{find t xt -name '*.t' \\
                    -not -path "t/db_dependent/www/*" \\
                    -not -path "t/db_dependent/selenium/*" \\
                    -not -path "t/db_dependent/Koha/SearchEngine/Elasticsearch/*" \\
                    -not -path "t/db_dependent/Koha/SearchEngine/*" \\
                    -not -path "xt/vue_tidy.t" \\
                    -not -path "xt/perltidy.t" \\
                    -not -path "xt/js_tidy.t" \\
                    -not -path "xt/author/codespell.t" \\
                    -not -path "xt/pl_valid.t" };
    push @prove_opts, '--shuffle';
} elsif ($run_selenium_tests_only) {
    @prove_files = map { chomp; $_ } qx{find t/db_dependent/selenium -name '*.t' -not -name '00-onboarding.t' | sort};
} elsif ($run_elastic_tests_only) {

    # FIXME This list needs to be improved
    @prove_files = qw(
        t/Koha/Config.t
        t/Koha/SearchEngine
        t/db_dependent/Biblio.t
        t/db_dependent/Search.t
        t/db_dependent/Koha/Authorities.t
        t/db_dependent/Koha/Z3950Responder/GenericSession.t
        t/db_dependent/Koha/SearchEngine
        t/db_dependent/Koha_Elasticsearch.t
        t/db_dependent/SuggestionEngine_ExplodedTerms.t
        t/SuggestionEngine.t
        t/SuggestionEngine_AuthorityFile.t
        t/Koha_SearchEngine_Elasticsearch_Browse.t
    );

    @prove_rules = ('par=**');
} elsif ( $run_all_tests || $run_all_perl_tests ) {
    @prove_files = map { chomp; $_ }
        qx{ ( find t/db_dependent/selenium -name '*.t' -not -name '00-onboarding.t' | sort ) ; ( find t xt -name '*.t' -not -path "t/db_dependent/selenium/*" | shuf ) };
} elsif ($run_only) {
    push @main_instance_commands, get_commands_to_reset_db();
    @prove_files = ('t/db_dependent/selenium/01-installation.t');
    if ( $run_only =~ m{\.ts$} ) {

        # It is a cypress test
        push @cypress_files, $run_only;
    } else {

        # Assuming it is a perl test
        push @prove_files, $run_only;
    }
}

if ($with_coverage) {
    $env->{PERL5OPT} = q{-MDevel::Cover=-db,/cover_db};
}

if (@prove_files) {
    my $found = 0;
    for ( my $i = 0 ; $i < @prove_files ; $i++ ) {
        if ( $prove_files[$i] eq 't/db_dependent/selenium/01-installation.t' ) {
            splice( @prove_files, $i, 1 );
            $found = 1;
            last;
        }
    }
    if ($found) {
        push @main_instance_commands,
            {
            command => build_prove_command(
                {
                    env         => { %$env, JUNIT_OUTPUT_FILE => 'junit_installation.xml' },
                    prove_cpus  => $prove_cpus,
                    prove_rules => \@prove_rules,
                    prove_opts  => \@prove_opts,
                    prove_files => ['t/db_dependent/selenium/01-installation.t'],
                }
            ),
            abort_on_failure => 1
            };
    }
}

my @tests_commands;
if (@prove_files) {    # If there are remaining files, ie. if not only running one cypress test
    push @tests_commands, build_prove_command(
        {
            env         => $env,
            prove_cpus  => $prove_cpus,
            prove_exec  => $prove_exec,
            prove_rules => \@prove_rules,
            prove_opts  => \@prove_opts,
            prove_files => \@prove_files,
        }
    );
}

if ( @main_instance_commands && @tests_commands && $dont_use_transient_dbs ne 'yes' ) {
    push @commands, { main_instance => \@main_instance_commands, tests => \@tests_commands };
} else {
    push @commands, @main_instance_commands, @tests_commands;
}

if (   $run_all_tests
    || $run_cypress_tests_only
    || ( $run_only && @cypress_files ) )
{
    push @commands, qq{koha-mysql $instance -e 'UPDATE systempreferences SET value="1" WHERE variable="RESTBasicAuth"'};
    push @commands, q{flush_memcached};
    push @commands,
        build_cypress_commands(
        {
            env        => $env,
            spec_files => \@cypress_files,
        }
        );
}

push @commands, qq{koha-shell $instance -c "touch testing.success"};

sub run_cmd {
    my ($cmd) = @_;

    my ( $success, $error_message, $full_buf, $stdout_buf, $stderr_buf ) = run( command => $cmd, verbose => 1 );
    unless ($with_coverage) {    # We want to generate coverage even if there are failures
        die $error_message unless $success;
    }
    return @$stdout_buf;
}

my $error = run_commands( \@commands );

if ($with_coverage) {
    my @coverage_commands = (
        q{mkdir cover_db},
        q{cp -r /cover_db/* cover_db},
        q{cover -report clover}
    );
    for my $cmd (@coverage_commands) {
        run( command => $cmd, verbose => 1 );
    }
}

$error && die $error;

sub run_commands {
    my ($commands) = @_;

    my $error = 0;
    for my $cmd (@$commands) {
        my $is_parallel = ref($cmd) && $cmd->{main_instance};
        $error = ( $is_parallel ? run_in_parallel($cmd) : run_command($cmd) ) || $error;
    }
    return $error;
}

sub run_command {
    my ($cmd) = @_;

    my $command          = ref($cmd) ? $cmd->{command}          : $cmd;
    my $abort_on_failure = ref($cmd) ? $cmd->{abort_on_failure} : 0;

    my ( $success, $error_message ) = run( command => $command, verbose => 1 );
    return 0 if $success;

    die $error_message if $abort_on_failure;

    warn "Previous command in error: $error_message";
    return $error_message;
}

sub run_in_parallel {
    my ($params) = @_;

    my ( $log_fh, $log_file ) = tempfile( UNLINK => 1 );
    say "Running the commands of the main instance in parallel with the tests, their output is shown at the end";

    my $main_instance_pid = start_commands( $params->{main_instance}, $log_fh );
    my $tests_pid         = start_commands( $params->{tests} );

    my %exit_code;
    while ( keys %exit_code < 2 ) {
        my $pid = wait;
        $exit_code{$pid} = $? >> 8 || ( $? ? $EXIT_ABORT : 0 );
        last if $pid == $main_instance_pid && $exit_code{$pid} == $EXIT_ABORT;
    }

    my $abort = $exit_code{$main_instance_pid} == $EXIT_ABORT;
    if ( $abort && !defined $exit_code{$tests_pid} ) {
        kill_process_tree($tests_pid);
        waitpid $tests_pid, 0;
    }

    say "Output of the commands of the main instance:";
    open my $fh, '<', $log_file or die "Cannot read $log_file: $!";
    print while <$fh>;
    close $fh;

    die "The commands of the main instance failed, the other tests were stopped\n" if $abort;

    return "The commands of the main instance failed\n" if $exit_code{$main_instance_pid};
    return "The tests failed\n"                         if $exit_code{$tests_pid};
    return 0;
}

sub start_commands {
    my ( $commands, $output_fh ) = @_;

    STDOUT->flush;
    my $pid = fork;
    die "Cannot fork: $!" unless defined $pid;
    return $pid if $pid;

    if ($output_fh) {
        open STDOUT, '>&', $output_fh or die "Cannot redirect STDOUT: $!";
        open STDERR, '>&', $output_fh or die "Cannot redirect STDERR: $!";
        STDOUT->autoflush;
    }

    my $error = eval { run_commands($commands) };
    if ($@) {
        warn $@;
        exit $EXIT_ABORT;
    }
    exit( $error ? $EXIT_FAILURE : 0 );
}

sub kill_process_tree {
    my ($root_pid) = @_;

    my %children;
    for my $line (qx{ps -eo pid=,ppid=}) {
        my ( $pid, $ppid ) = split ' ', $line;
        push @{ $children{$ppid} }, $pid;
    }

    my @pids = ($root_pid);
    for my $pid (@pids) {
        push @pids, @{ $children{$pid} || [] };
    }
    kill 'KILL', @pids;
    return;
}

sub build_prove_command {
    my ($params)    = @_;
    my $env         = $params->{env};
    my $prove_cpus  = $params->{prove_cpus};
    my $prove_exec  = $params->{prove_exec};
    my $prove_rules = $params->{prove_rules} || [];
    my $prove_opts  = $params->{prove_opts}  || [];
    my $prove_files = $params->{prove_files};
    return
          qq{koha-shell $instance -c "}
        . join( ' ', map { $_ . '=' . ( defined $env->{$_} ? $env->{$_} : q{} ) } keys %$env )
        . ' prove '
        . ( $prove_cpus ? "-j $prove_cpus "     : "" )
        . ( $prove_exec ? "--exec $prove_exec " : "" )
        . join( ' ', map { qq{--rules='$_'} } @$prove_rules ) . ' '
        . join( ' ', @$prove_opts ) . ' '
        . join( ' ', @$prove_files ) . ' ' . q{"};
}

sub generate_junit_failure {
    my $date = qx{date --iso-8601=seconds};
    chomp $date;
    return
        qq{ echo '<?xml version="1.0" encoding="UTF-8"?><testsuites name="Cypress run" time="0.0000" tests="1" failures="1"><testsuite name="Root Suite" timestamp="$date" tests="0" file="" time="0.0000" failures="1"><testcase name="Executable not found"><failure message="Cypress executable not found." type="AssertionError">Cypress executable not found!</failure></testcase></testsuite></testsuites>' > junit-cypress-exec.xml;};
}

sub build_cypress_commands {
    my ($params)   = @_;
    my $env        = $params->{env};
    my $spec_files = $params->{spec_files} || [];

    my ( @e2e_tests, @component_tests );
    if (@$spec_files) {
        @e2e_tests = grep { $_ =~ m{^t/cypress/integration} } @$spec_files;
    } else {
        @component_tests = grep { $_ =~ m{^t/cypress/component} } @$spec_files;
    }

    my @commands;

    my $start_cmd = qq{koha-shell $instance -c "} . join(
        "\n",
        map {
            sprintf "export %s=%s;", $_,
                ( defined $env->{$_} ? $env->{$_} =~ s|"|\\"|gr : q{} )
            }
            keys %$env
    ) . "\n";

    my $cypress_options = sprintf q{\
        --config video=false,screenshotOnRunFailure=false \
        --env KOHA_USER=%s,KOHA_PASS=%s \
        --reporter junit \
        --reporter-options 'mochaFile=junit-cypress-[hash].xml,toConsole=true'},
        $env->{KOHA_USER}, $env->{KOHA_PASS};

    my $end_cmd =
          sprintf q{"; err=$?; if [ $err -eq 0 ]; then echo all good; elif [ $err -eq 127 ]; then }
        . generate_junit_failure()
        . q{ else echo "Cypress returned error code '$err'"; fi; exit $err; };

    if ( !@$spec_files || @e2e_tests ) {
        my $e2e_cmd = $dont_use_transient_dbs eq 'yes'
            ? sprintf(
            q{yarn cypress run %s %s},
            $cypress_options,
            (
                @e2e_tests
                ? sprintf( q{--spec } . join( q{ --spec }, @e2e_tests ) )
                : q{}
            )
            )
            : build_transient_cypress_command( $cypress_options, @e2e_tests );
        push @commands, qq{$start_cmd $e2e_cmd;$end_cmd};
    }
    if ( -d 't/cypress/component' && ( !@$spec_files || @component_tests ) ) {
        my $component_cmd = sprintf(
            qq{%s yarn cypress run --component %s %s;%s},
            $start_cmd,
            $cypress_options,
            (
                @component_tests
                ? sprintf( q{--spec } . join( q{ --spec }, @component_tests ) )
                : q{}
            ),
            $end_cmd,
        );
        push @commands, $component_cmd;
    }

    return @commands;
}

sub build_transient_cypress_command {
    my ( $cypress_options, @specs ) = @_;

    @specs = map { chomp; $_ } qx{find t/cypress/integration -type f} unless @specs;

    my ( $i, @groups ) = (0);
    push @{ $groups[ $i++ % $cypress_cpus ] }, $_ for sort { -s $b <=> -s $a } @specs;

    return sprintf(
        q{echo %s | xargs -P %s -n 1 %s --cypress %s --spec},
        join( ' ', map { join ',', @$_ } @groups ),
        $cypress_cpus, $prove_exec, $cypress_options
    );
}

sub get_commands_to_rebuild_transient_instances {
    my $misc4dev_dir = dirname(__FILE__);
    my $count        = $prove_cpus + 1;
    $count = $cypress_cpus if $cypress_cpus > $count;
    return (qq{perl $misc4dev_dir/rebuild_transient_instances.pl --op create --count $count});
}

sub get_commands_to_reset_db {
    return (
        qq{koha-mysql $instance -e "DROP DATABASE koha_$instance" || true},    # Don't fail if the DB does not exist
        qq{mysql -h db -u koha_$instance -p$db_password -e"CREATE DATABASE koha_$instance"},
        q{flush_memcached},
        qq{sudo koha-plack --reload --quiet $instance},
        qq{sudo koha-worker --restart --quiet --all-queues $instance},
        qq{sudo koha-indexer --restart --quiet $instance},
    );
}

sub get_commands_to_upgrade_db {
    my $misc4dev_dir = dirname(__FILE__);
    return (
        qq{koha-mysql $instance < ${misc4dev_dir}/data/sql/marc21/dump_kohadev_v19.11.00.sql},
        qq{sudo koha-shell $instance -p -c 'perl ${koha_dir}/installer/data/mysql/updatedatabase.pl'},
        qq{koha-mysql $instance -e 'UPDATE systempreferences SET value="21.1100000" WHERE variable="version"'},
        qq{sudo koha-shell $instance -p -c 'perl ${koha_dir}/installer/data/mysql/updatedatabase.pl'},
    );
}

sub get_commands_to_compare_db {
    my $misc4dev_dir = dirname(__FILE__);

    # Retrieve and set the syspref version
    # Cannot be in the list of commands because of the complexity of the command
    run_cmd qq{wget https://gitlab.com/koha-community/Koha/-/raw/$compare_with/Koha.pm -O /tmp/Koha.pm};
    my ($version) = run_cmd qq{perl -I/tmp -MKoha -e 'print \$Koha::VERSION' | sed -E 's/\\.//2g'};

    my $date = qx{date --iso-8601=seconds};
    chomp $date;

    return (
        # We fetch the kohastructure.sql remotely. We could eventually store one file per major version in misc4dev.
        qq{wget https://gitlab.com/koha-community/Koha/-/raw/$compare_with/installer/data/mysql/kohastructure.sql -O /tmp/kohastructure.sql},

        # Insert the old dump
        qq{koha-mysql $instance < /tmp/kohastructure.sql},

        # Set the version
        qq{koha-mysql $instance -e 'INSERT INTO systempreferences(variable, value) VALUES ("version", "$version");'},

        # Update the DB
        qq{sudo koha-shell $instance -p -c 'perl ${koha_dir}/installer/data/mysql/updatedatabase.pl'},

        # Generate schema files from the updated DB
        qq{perl misc/devel/update_dbix_class_files.pl --koha-conf \$KOHA_CONF},

        # show the diff or the output will be empty on error
        qq{sudo koha-shell $instance -p -c 'git diff && git diff --quiet || { echo "ERROR - There is a diff in DBIC schema files" && exit 1; }'},

        # Generate schema files from kohastructure.sql
        qq{dbic},
        qq{sudo koha-shell $instance -p -c 'git diff && git diff --quiet || { echo "ERROR - There is a diff in DBIC schema files" && exit 1; }'},

        # Dump the updated DB
        qq{sudo koha-dump --schema-only $instance},

        # Clean unecessary lines for comparison
        qq[sed -n '/-- Table structure/,/-- Dump completed/{//!p;}' /var/spool/koha/$instance/kohadev-schema-\$(date '+%Y-%m-%d').sql > /tmp/upgraded_db.sql],
        qq[sed -n '/-- Table structure/,/-- Dump completed/{//!p;}' installer/data/mysql/kohastructure.sql > /tmp/current_db.sql],
        qq[diff /tmp/current_db.sql /tmp/upgraded_db.sql && diff -q /tmp/current_db.sql /tmp/upgraded_db.sql || { echo "ERROR - DB structures are not identical" && exit 1; }],

        # We are good! If we have not reached this line, CI should have failed
        qq{echo '<?xml version="1.0" encoding="UTF-8"?><testsuites name="Compare DB run" time="0.0000" tests="1" failures="0"><testsuite name="Root Suite" timestamp="$date" tests="1" file="" time="0.0000" failures="0"><testcase name="All tests passed"/></testsuite></testsuites>' > junit-db-compare.xml;},

    );
}

=head1 NAME

run_tests.pl - Script to run Koha test files

=head1 SYNOPSIS

./run_tests.pl --instance=kohadev --db-password=password --koha-dir=/kohadevbox/koha --intranet-base-url=http://koha:8081 --opac-base-url=http://koha:8080 --koha-user=koha --koha-pass=koha --node-path=/kohadevbox/node_modules --selenium-addr=selenium --selenium-port=4444 [--prove-cpus=4] [--prove-exec=/kohadevbox/misc4dev/prove_exec.pl] [--cypress-cpus=2] [--run-all-tests --run-all-perl-tests --run-light-test-suite --run-elastic-tests-only --run-selenium-tests-only --run-only] [--with-coverage]

=head1 DESCRIPTION

This script will be used by koha-testing-docker:files/run.sh to run the necessary test files on Jenkins.

However it could also be used by Koha developers to simulate easy what's happening on Jenkins.

At least one --run-* options must be provided.

=head1 OPTIONS

=over

=item B<--instance>

Provide the koha instance name, default to 'kohadev'.
Can be set using KOHA_INSTANCE.

=item B<--db-password>

The password for the koha_$instance user, default to 'password'.
Can be set using KOHA_DB_PASSWORD.

=item B<--koha-dir>

Root of the Koha source directory, default to '/kohadevbox/koha'.

=item B<--intranet-base-url>

The intranet base URL, default to 'http://koha:8081'.
Can be set using KOHA_INTRANET_URL.

=item B<--opac-base-url>

The OPAC base URL, default to 'http://koha:8080'.
Can be set using KOHA_OPAC_URL.

=item B<--koha-user>

The Koha superlibrarian user to use for some tests, default to 'koha'.
Can be set using KOHA_USER.

=item B<--koha-pass>

The password of the superlibrarian user, default to 'koha'.
Can be set using KOHA_PASS.

=item B<--node-path>

The path to the node modules directory, default to 'kohadevbox/node_modules'.
Can be set using NODE_PATH.

=item B<--selenium-addr>

The address of the selenium server, default to 'selenium'.
Can be set using SELENIUM_ADDR.

=item B<--selenium-port>

The port of the selenium server, default to '4444'.
Can be set using SELENIUM_PORT.

=item B<--prove-cpus>

Number of CPUs to use when running the prove command.
Can be set using KOHA_INSTANCE.

=item B<--prove-exec>

The script to use to wrap any prove job, if you don't want to use prove_exec.pl
prove passes the present test file in as $ARGV[0], so your script should eventually execute that variable

=item B<--cypress-cpus>

Number of Cypress processes to run in parallel, each on its own transient instance. Default to 2.
Can be set using KOHA_CYPRESS_CPUS.
Not used if DONT_USE_TRANSIENT_DBS is set to "yes", Cypress then runs once on the main instance.

=item B<--run-all-tests>

Run all the tests!

=item B<--run-all-perl-tests>

Run all the Perl tests (including Selenium)!

Cypress tests will not be run.

=item B<--run-light-test-suite>

Run all the tests but www, selenium, and elastic tests.

=item B<--run-elastic-tests-only>

Only run the elastic tests.

=item B<--run-selenium-tests-only>

Only run the selenium tests.

=item B<--run-cypress-tests-only>

Only run the cypress tests.

=item B<--run-db-upgrade-only>

Only run DB upgrade process.
It will inject a dump from v19.11.00, updatedatabase, then rerun it from 21.11.00.

=item B<--run-db-compare-only>

Must be passed with --compare-with.
Pull the DB structure for the version passed with --compare-with, inject it into the DB, update the DB, generate the DBIC schema files for this DB.
Generate the DBIC schema files for the DB structure present on the current branch.
Dump the update DB and compare with the DB structure from the current branch.

If a diff is found during one of these steps, the script will exit with an error.

=item B<--compare-with>

To pass with --run-db-compare-only. Must be a commit id, branch or tag.
Example: v24.05.00

=item B<--run-only>

Run only one (Perl) test file, like if you were Jenkins.
It will drop and recreate the DB, run t/db_dependent/selenium/01-installation.t and your beloved tests.

=item B<--with-coverage>

Run all tests and generate a cover_db directory with code coverage metrics.
Can be set using COVERAGE.

=back

=cut
