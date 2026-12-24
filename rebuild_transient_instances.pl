#!/usr/bin/env perl

# This program is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with Koha; if not, see <http://www.gnu.org/licenses>.

use Modern::Perl;

use Cwd            qw( chdir getcwd );
use File::Basename qw( basename );
use File::Find;
use File::Temp qw( tempdir );
use Getopt::Long;
use IO::Socket::INET qw( INADDR_LOOPBACK inet_ntoa );
use IPC::Cmd         qw( run );
use Parallel::ForkManager;
use Pod::Usage;
use Sys::CPU        qw( cpu_count );
use Term::ANSIColor qw(:constants);

use Koha::SearchEngine::Elasticsearch;

=head1 NAME

rebuild_transient_instances.pl – Create or destroy temporary Koha instances for test harness

=head1 SYNOPSIS

rebuild_transient_instances.pl --op=create|destroy|recreate [--count=5] [--mysql-defaults-file=/etc/mysql/koha-common.cnf]

 Options:
   --help                   Brief help message
   --op                     One of: create, recreate, destroy
                                create:   builds new transient instances, up to the count only
                                destroy:  destroys all existing transient instances
                                recreate: runs destroy and then create
   --count                  Specifies how many instances to create. Defaults to CPU count.
   --mysql-defaults-file    Specifies the MySQL defaults-file flag, where we get credentials. Defaults to /etc/mysql/koha-common.cnf.
   --verbose                Enables more screen logging (command-line output). Defaults to false.

=head1 OPTIONS

=over 8

=item B<--help>

Prints a brief help message and exits.

=item B<--op>

Mandatory flag which specifies to the script what to do:
   create:   builds new transient instances, up to but not exceeding count
             for example, if count is 4, and we already have 2 instances, only 2 more will be created
   destroy:  destroys all existing transient instances
   recreate: runs destroy and then create

=item B<--count>

Specifies how many instances to create. The default is the same as CPU count.
This ensures each CPU has its own instance, so we do not spend time waiting for a lock to free up.

=item B<--mysql-defaults-file>

Specifies the MySQL --defaults-file flag.
This needs to be a file that contains root MySQL user credentials, or at least, a user that can create and destroy DBs.
The default is /etc/mysql/koha-common.cnf

=item B<--starts>

Tells IPC::Run to log everything to screen, showing what system calls are being made. The default is false.

=back

=cut

my $help;
my $op;
my $count         = cpu_count();
my $defaults_file = '/etc/mysql/koha-common.cnf';
my $verbose;

GetOptions(
    'help|?'                => \$help,
    'op=s'                  => \$op,
    'count=i'               => \$count,
    'mysql-defaults-file=s' => \$defaults_file,
    'verbose'               => \$verbose,
) or pod2usage;

if ($help) {
    pod2usage && exit 0;
}

unless ( defined $op && ( $op eq "create" || $op eq "destroy" || $op eq "recreate" ) ) {
    speak( "op not passed or invalid option specified", 'ERROR' );
    pod2usage && exit 1;
}

srand;
my $cmd;

speak( "rebuild_transient_instances.pl – Create or destroy temporary Koha instances for test harness", 'HEAD' );

if ( $op eq 'create' ) {
    my @instances = list_transient_instances();
    my $instances = @instances;

    $count = ( $count - $instances );
}

if ( $count < 1 ) {
    speak( "There is no work to do. Exiting now.", 'INFO' );
    exit(0);
}

speak( "Stopping apache2", 'INFO' );
$cmd = q{service apache2 stop};
run_cmd( $cmd, { sudo => 1, ignore_errors => 1 } );

if ( $op eq 'destroy' || $op eq 'recreate' ) {
    my @instances = list_transient_instances();

    for my $instance (@instances) {
        speak( "Destroying instance $instance", 'INFO' );

        speak( "Disabling Koha instance", 'INFO2' );
        $cmd = qq{koha-disable $instance};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{a2dissite $instance.conf};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Stopping memcached", 'INFO2' );
        $cmd = qq{pkill --pidfile /run/koha/$instance/memcached.pid};
        run_cmd( $cmd, { sudo => 1, ignore_errors => 1 } );
        $cmd = qq{pidwait --pidfile /run/koha/$instance/memcached.pid};
        run_cmd( $cmd, { sudo => 1, ignore_errors => 1 } );

        speak( "Removing Koha instance", 'INFO2' );
        $cmd = qq{koha-remove $instance};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Dropping DB schema and user", 'INFO2' );
        execute_sql_statement(qq{DROP DATABASE IF EXISTS `koha_$instance`});
        execute_sql_statement(qq{DROP USER IF EXISTS `koha_$instance`});

        speak( "Removing Koha instance directories", 'INFO2' );
        my $etc_directories = join ' ', glob "/etc/koha/**/$instance/";
        my $var_directories = join ' ', glob "/var/**/koha/$instance/";
        my $run_directories = join ' ', glob "/run/koha/$instance/";
        $cmd =
            qq{rm -r -f -v $etc_directories $var_directories $run_directories /etc/apache2/sites-available/$instance.conf*};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Destroyed instance $instance", 'SUCCESS' );
    }
}

if ( $op eq 'create' || $op eq 'recreate' ) {
    my %OLDENV = %ENV;
    my $env    = filtered_env();

    my $build_dir       = $env->{BUILD_DIR};
    my $db_hostname     = $env->{DB_HOSTNAME};
    my $source_instance = $env->{KOHA_INSTANCE};
    my $source_db_name  = $env->{DB_NAME};

    speak( "Stopping indexer for $source_instance", 'INFO' );
    $cmd = qq{koha-indexer --stop $source_instance};
    run_cmd( $cmd, { sudo => 1, ignore_errors => 1 } );

    my $request_dir = tempdir( CLEANUP => 1 );
    symlink '/bin/true', "$request_dir/koha-disable"
        or die speak( "Cannot create the koha-disable stub: $!", 'ERROR' );
    my @created_instances;
    my @reserved_sockets;
    my $failures = 0;
    my $pm       = Parallel::ForkManager->new( cpu_count() );
    $pm->set_waitpid_blocking_sleep(0);
    $pm->run_on_finish(
        sub {
            my ( $pid, $exit_code, $ident, $signal ) = @_;
            $failures++ if $exit_code || $signal;
        }
    );
    for ( my $i = 0 ; $i < $count ; $i++ ) {
        $ENV{KOHA_INSTANCE} = sprintf 'transientdev_%x', int( rand(268435455) );
        my $instance = $ENV{KOHA_INSTANCE};

        $ENV{KOHA_CONF} = "/etc/koha/sites/$instance/koha-conf.xml";
        my $koha_conf = $ENV{KOHA_CONF};

        speak( "Creating transient instance $instance", 'INFO' );

        my $home     = "/var/lib/koha/$instance";
        my $path     = $env->{PATH};
        my $perl5lib = $env->{PERL5LIB};

        my $db_name     = "koha_$instance";
        my $db_user     = "koha_$instance";
        my $db_password = 'password';

        speak( "Generating credentials", 'INFO2' );
        $cmd = qq{echo "$instance:$db_user:$db_password:$db_name" >> /etc/koha/passwd_$instance};
        run_cmd( $cmd, { cmd_prefix => q{/bin/sh -c '}, cmd_suffix => q{'}, sudo => 1 } );

        speak( "Creating instance", 'INFO2' );
        my $elasticsearch_server = $env->{ELASTIC_SERVER};
        my $memcached_port       = free_local_socket()->sockport();
        my $memcached_server     = "127.0.0.1:$memcached_port";

        $cmd = qq{cp -v /kohadevbox/templates/koha-conf-site.xml.in /etc/koha/koha-conf-site.xml.in};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd =
            qq{env PATH=$request_dir:$ENV{PATH} koha-create --request-db $instance --passwdfile /etc/koha/passwd_$instance --memcached-servers $memcached_server --elasticsearch-server $elasticsearch_server};
        my $old_pwd = getcwd();
        chdir $request_dir;
        run_cmd( $cmd, { sudo => 1 } );
        chdir $old_pwd;

        speak( "Starting memcached", 'INFO2' );
        $cmd =
            qq{memcached -d -l 127.0.0.1 -p $memcached_port -m 64 -t 1 -u $instance-koha -P /run/koha/$instance/memcached.pid};
        run_cmd( $cmd, { sudo => 1 } );

        my ( $intranet_sock, $opac_sock ) = ( free_local_socket(), free_local_socket() );
        my ( $intranet_port, $opac_port ) = ( $intranet_sock->sockport(), $opac_sock->sockport() );
        push @reserved_sockets, $intranet_sock, $opac_sock;
        push @created_instances, $instance;

        $pm->start and next;

        speak( "Creating empty schema and user", 'INFO2' );
        execute_sql_statement(qq{CREATE DATABASE IF NOT EXISTS `$db_name`});
        execute_sql_statement(qq{CREATE USER IF NOT EXISTS `$db_user`\@'%' IDENTIFIED BY '$db_password'});
        execute_sql_statement(qq{GRANT ALL PRIVILEGES ON `$db_name`.* TO `$db_user`\@'%'});
        execute_sql_statement(q{FLUSH PRIVILEGES});

        speak( "Cloning DB from $source_instance", 'INFO2' );
        $cmd =
            qq{mysqldump --defaults-file="$defaults_file" --single-transaction $source_db_name | mysql --defaults-file="$defaults_file" $db_name};
        run_cmd($cmd);

        speak( "Configuring apache2", 'INFO2' );
        $cmd = qq{sed -i '1iListen $intranet_port' /etc/apache2/sites-available/$instance.conf};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{sed -i '1iListen $opac_port' /etc/apache2/sites-available/$instance.conf};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{sed -i -z 's/:80/:$intranet_port/2' /etc/apache2/sites-available/$instance.conf};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{sed -i -z 's/:80/:$opac_port/1' /etc/apache2/sites-available/$instance.conf};
        run_cmd( $cmd, { sudo => 1 } );

        my $koha_intranet_url = "http://koha:$intranet_port";
        my $koha_opac_url     = "http://koha:$opac_port";

        speak( "Populating .bashrc file", 'INFO2' );
        $env->{DB_HOSTNAME}       = $db_hostname;
        $env->{DB_NAME}           = $db_name;
        $env->{DB_PASSWORD}       = $db_password;
        $env->{DB_USER}           = $db_user;
        $env->{HOME}              = $home;
        $env->{KOHA_CONF}         = $koha_conf;
        $env->{KOHA_INSTANCE}     = $instance;
        $env->{KOHA_INTRANET_URL} = $koha_intranet_url;
        $env->{KOHA_OPAC_URL}     = $koha_opac_url;
        $env->{MEMCACHED_SERVER}  = $memcached_server;
        $env->{PATH}              = $path;
        $env->{PERL5LIB}          = $perl5lib;

        $cmd = qq{install -m 0644 /dev/null /var/lib/koha/$instance/.bashrc};

        for my $envv ( sort keys %$env ) {
            $cmd = qq{echo export $envv=$env->{$envv} >> /var/lib/koha/$instance/.bashrc};
            run_cmd( $cmd, { cmd_prefix => q{/bin/sh -c '}, cmd_suffix => q{'}, sudo => 1 } );
        }

        speak( "Allowing git to read the Koha repository", 'INFO2' );
        $cmd = qq{git config --file /var/lib/koha/$instance/.gitconfig safe.directory "*"};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Running koha-gitify over koha-conf.xml", 'INFO2' );
        chdir( $build_dir . '/gitify' );

        $cmd = qq{./koha-gitify $instance "$build_dir/koha"};
        run_cmd( $cmd, { sudo => 1 } );

        chdir $old_pwd;

        speak( "Cloning Zebra files from $source_instance", 'INFO2' );
        $cmd = qq{rm -r -f -v /var/lib/koha/$instance/authorities};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{rm -r -f -v /var/lib/koha/$instance/biblios};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{cp -r -v /var/lib/koha/$source_instance/authorities /var/lib/koha/$instance/authorities};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{cp -r -v /var/lib/koha/$source_instance/biblios /var/lib/koha/$instance/biblios};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Creating DB lockfile", 'INFO2' );
        $cmd = qq{mkdir -p -v /var/lib/koha/$instance/lock/};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{install -m 0666 /dev/null /var/lib/koha/$instance/lock/db};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Create log directories and files", 'INFO2' );
        $cmd = qq{mkdir -p -v /var/log/koha/$instance/};
        run_cmd( $cmd, { sudo => 1 } );

        my @logfiles = log4perl_files($instance);
        for my $logfile (@logfiles) {
            $cmd = qq{install -m 0644 /dev/null $logfile};
            run_cmd( $cmd, { sudo => 1 } );
        }

        speak( "Configuring SIP2", 'INFO2' );
        $cmd = qq{koha-sip --enable $instance};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{koha-sip --disable $instance};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Configuring Z39.50", 'INFO2' );
        $cmd = qq{koha-z3950-responder --enable $instance};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{koha-z3950-responder --disable $instance};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Configuring Plack", 'INFO2' );
        $cmd = qq{sed -i 's/\${PLACK_WORKERS}/2/; s/\${PLACK_MAX_REQUESTS}/50/' /etc/koha/sites/$instance/koha-conf.xml};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{koha-plack --enable $instance};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Enable site", 'INFO2' );
        $cmd = qq{a2ensite $instance.conf};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Changing mode of files", 'INFO2' );
        my $chmod_directories_a_plus_rx = join ' ', (
            "/etc/koha/sites/$instance/",
            "/var/lib/koha/$instance/",
            "/var/lib/koha/$instance/lock/",
        );
        my $chmod_files_a_plus_r = join ' ', (
            "/etc/apache2/sites-available/$instance.conf",
            "/etc/koha/sites/$instance/koha-conf.xml",
            "/etc/koha/sites/$instance/log4perl.conf",
        );
        $cmd = qq{chmod -v a+rx $chmod_directories_a_plus_rx};
        run_cmd( $cmd, { sudo => 1 } );
        $cmd = qq{chmod -v a+r $chmod_files_a_plus_r};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Changing ownership of files", 'INFO2' );
        my $etc_directories = join ' ', glob "/etc/koha/**/$instance/";
        my $var_directories = join ' ', glob "/var/**/koha/$instance/";
        my $run_directories = join ' ', glob "/run/koha/$instance/";
        $cmd = qq{chown -R -v $instance-koha:$instance-koha $etc_directories $var_directories $run_directories};
        run_cmd( $cmd, { sudo => 1 } );

        speak( "Performing DB update", 'INFO2' );
        $cmd = qq{perl $build_dir/koha/installer/data/mysql/updatedatabase.pl};
        run_cmd( $cmd, { sudo => 1 } );

        my $use_elasticsearch = $env->{KOHA_ELASTICSEARCH};
        if ( $use_elasticsearch eq 'yes' ) {
            speak( "Rebuilding Elasticsearch", 'INFO2' );
            Koha::SearchEngine::Elasticsearch->reset_elasticsearch_mappings;

            $cmd = qq{koha-shell $instance -p -c "perl $build_dir/koha/misc/search_tools/rebuild_elasticsearch.pl -v"};
            run_cmd( $cmd, { sudo => 1 } );

            execute_sql_statement(
                qq{USE `$db_name` ; UPDATE systempreferences SET value = "Elasticsearch" WHERE variable = "SearchEngine"}
            );
        } else {
            speak( "Configuring Zebra", 'INFO2' );
            execute_sql_statement(
                qq{USE `$db_name` ; UPDATE systempreferences SET value = "Zebra" WHERE variable = "SearchEngine"});
        }

        speak( "Configuring systempreferences", 'INFO2' );
        execute_sql_statement(
            qq{
            USE `$db_name` ; UPDATE systempreferences SET value = "1" WHERE variable = "RESTBasicAuth"
            }
        );
        execute_sql_statement(
            qq{
            USE `$db_name` ; UPDATE systempreferences SET value = "$koha_intranet_url" WHERE variable = "staffClientBaseURL"
            }
        );
        execute_sql_statement(
            qq{
            USE `$db_name` ; UPDATE systempreferences SET value = "$koha_opac_url" WHERE variable = "OPACBaseURL"
            }
        );

        speak( "Created transient instance $instance", 'SUCCESS' );
        $pm->finish;
    }
    $pm->wait_all_children;
    close $_ for @reserved_sockets;
    die speak( "$failures instance(s) could not be created", 'ERROR' ) if $failures;

    speak( "Starting Zebra for instances", 'INFO' );
    $cmd = join ' ', 'koha-zebra --start', @created_instances;
    run_cmd( $cmd, { sudo => 1 } );

    speak( "Starting indexer for $source_instance", 'INFO' );
    $cmd = qq{koha-indexer --start $source_instance};
    run_cmd( $cmd, { sudo => 1, ignore_errors => 1 } );

    speak( "Tidying up after creating instances", 'INFO' );
    my $passwd_files = join ' ', glob "/etc/koha/passwd_transientdev*";
    $cmd = qq{rm -r -f -v $passwd_files};
    run_cmd( $cmd, { sudo => 1 } );

    my %ENV = %OLDENV;
}

speak( "Starting apache2", 'INFO' );
$cmd = q{service apache2 restart};
run_cmd( $cmd, { sudo => 1, ignore_errors => 1 } );

sub execute_sql_statement {
    my ($query) = @_;

    $query =~ s/"/\\"/g;
    $query =~ s/`/\\`/g;

    my $cmd = qq{mysql --defaults-file="$defaults_file" -e"$query"};
    return run_cmd($cmd);
}

sub filtered_env {
    return {
        BUILD_DIR              => $ENV{BUILD_DIR}              || '/kohadevbox',
        DB_HOSTNAME            => $ENV{DB_HOSTNAME}            || 'db',
        DB_NAME                => $ENV{DB_NAME}                || 'koha_kohadev',
        DB_PASSWORD            => $ENV{DB_PASSWORD}            || 'password',
        DB_USER                => $ENV{DB_USER}                || 'koha_kohadev',
        DONT_USE_TRANSIENT_DBS => $ENV{DONT_USE_TRANSIENT_DBS} || '',
        HOME                   => $ENV{HOME}                   || '/var/lib/koha/kohadev',
        ELASTIC_SERVER         => $ENV{ELASTIC_SERVER}         || 'es:9200',
        KOHA_CONF              => $ENV{KOHA_CONF}              || '/etc/koha/sites/kohadev/koha-conf.xml',
        KOHA_DOMAIN            => $ENV{KOHA_DOMAIN}            || '.myDNSname.org',
        KOHA_ELASTICSEARCH     => $ENV{KOHA_ELASTICSEARCH}     || '',
        KOHA_INSTANCE          => $ENV{KOHA_INSTANCE}          || 'kohadev',
        KOHA_INTRANET_URL      => $ENV{KOHA_INTRANET_URL}      || 'http://kohadev-intra.myDNSname.org:8081',
        KOHA_MARC_FLAVOUR      => $ENV{KOHA_MARC_FLAVOUR}      || 'marc21',
        KOHA_OPAC_URL          => $ENV{KOHA_OPAC_URL}          || 'http://kohadev.myDNSname.org:8080',
        KOHA_SOURCE_DIR        => $ENV{KOHA_SOURCE_DIR}        || '/kohadevbox/koha',
        MEMCACHED_SERVER       => $ENV{MEMCACHED_SERVER}       || 'memcached:11211',
        PATH                   => $ENV{PATH}
            || '/usr/bin:/bin:/usr/sbin:/sbin:/kohadevbox/bin:/kohadevbox/koha/node_modules/.bin/:/kohadevbox/node_modules/.bin/:/var/lib/koha/kohadev/.local/bin:/kohadevbox/bin:/kohadevbox/koha/node_modules/.bin/:/kohadevbox/node_modules/.bin',
        PERL5LIB        => $ENV{PERL5LIB}        || '/kohadevbox/koha:/kohadevbox/koha/lib:/kohadevbox/qa-test-tools',
        USE_EXISTING_DB => $ENV{USE_EXISTING_DB} || '',
    };
}

sub free_local_socket {
    return IO::Socket::INET->new(
        Proto     => 'tcp',
        LocalAddr => inet_ntoa(INADDR_LOOPBACK),
        LocalPort => 0,
        Listen    => 1,
        ReuseAddr => 1,
    ) || die speak( "Cannot bind: $IO::Socket::errstr", 'ERROR' );
}

sub find_in {
    my ( $search_dir, $filter_sub ) = @_;
    my @list;

    $filter_sub //= sub { -f $_ };

    find(
        sub {
            if ( $filter_sub->($_) ) {
                push @list, $File::Find::name;
            }
        },
        $search_dir
    );

    return @list;
}

sub list_transient_instances {
    return map { basename($_) } grep { -d } glob('/etc/koha/sites/transientdev*');
}

sub log4perl_files {
    my ($instance) = @_;
    my @log4perl_files;

    my $cmd        = qq{cat /etc/koha/sites/$instance/log4perl.conf};
    my @stdout_buf = run_cmd( $cmd, { sudo => 1 } );
    my @lines      = map { split /\R/ } @stdout_buf;

    for my $line (@lines) {
        push @log4perl_files, $1
            if ( $line =~ m{(/var/log/koha.*)$} );
    }

    return @log4perl_files;
}

sub run_cmd {
    my ( $cmd, $params ) = @_;
    my $cmd_prefix = '';
    my $cmd_suffix = '';
    my $env        = filtered_env();

    if ( $> != 0 && $params->{sudo} ) {
        my @envv     = keys %$env;
        my $envv_csv = join ',', @envv;

        $cmd_prefix .= q{sudo };

        $cmd_prefix .= qq{--preserve-env=$envv_csv }
            if (@envv);

        $cmd_prefix .= q{-- };
    }

    $cmd_prefix .= $params->{cmd_prefix}
        if ( $params->{cmd_prefix} );

    $cmd_suffix .= $params->{cmd_suffix}
        if ( $params->{cmd_suffix} );

    my ( $success, $error_message, $full_buf, $stdout_buf, $stderr_buf ) =
        run( command => $cmd_prefix . $cmd . $cmd_suffix, verbose => $verbose );

    die speak( $error_message, 'ERROR' )
        unless $success || $params->{ignore_errors};

    return @$stdout_buf;
}

sub speak {
    my ( $message, $type ) = @_;

    if ( not defined $type ) {
        ## bypass
    } elsif ( $type eq 'HEAD' ) {
        return say STDOUT BOLD WHITE ON_BLUE, qq{$message}, RESET;
    } elsif ( $type eq 'INFO' ) {
        return say STDOUT BLUE, qq{INFO: $message}, RESET;
    } elsif ( $type eq 'INFO2' ) {
        return say STDOUT qq{INFO: --> $message}, RESET;
    } elsif ( $type eq 'SUCCESS' ) {
        return say STDOUT GREEN, qq{SUCCESS: $message}, RESET;
    } elsif ( $type eq 'WARN' ) {
        return say STDERR YELLOW, qq{WARN: $message}, RESET;
    } elsif ( $type eq 'ERROR' ) {
        return say STDERR RED, qq{ERROR: $message}, RESET;
    }

    return say STDOUT $message, RESET;
}
