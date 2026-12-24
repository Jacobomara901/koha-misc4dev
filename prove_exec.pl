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

use IPC::Cmd       qw( run );
use Fcntl          qw(:flock);
use File::Basename qw( basename );
use Time::HiRes    qw(usleep);

## we do not load Pod::Usage to keep execution fast

die "ERROR: no test file provided"
    unless scalar @ARGV;
my $test_file   = $ARGV[0];
my $run_cypress = $test_file eq '--cypress';

my $rc;
my $dont_use_transient_dbs = $ENV{DONT_USE_TRANSIENT_DBS} || '';

if ( $dont_use_transient_dbs ne 'yes' ) {
    my @instances = list_transient_instances();
    my $locked_instance;
    my $locked_fh;

ACQUIRE:
    while (1) {
        for my $instance (@instances) {
            open my $fh, '>>', "/var/lib/koha/$instance/lock/db"
                or die "ERROR cannot open lockfile: $!";

            if ( flock( $fh, LOCK_EX | LOCK_NB ) ) {
                $locked_instance = $instance;
                $locked_fh       = $fh;
                last ACQUIRE;
            }

            close $fh;
        }

        usleep(10_000);
    }

    my $home = $ENV{HOME};
    source("/var/lib/koha/$locked_instance/.bashrc");
    $ENV{HOME} = $home if $run_cypress;
    my $envk = join ',', keys %ENV;

    my $needs_services = $run_cypress || opens_koha_pages($test_file);
    control_services( 'start', $locked_instance ) if $needs_services;

    my @cmd = (
        '/usr/bin/sudo',
        "--preserve-env=$envk",
        "--user=$locked_instance-koha",
        '/usr/bin/perl', $test_file,
    );
    if ($run_cypress) {
        my ($index) = grep { $instances[$_] eq $locked_instance } 0 .. $#instances;
        @cmd = ( 'xvfb-run', '--server-num', 100 + $index, 'yarn', 'cypress', 'run', @ARGV[ 1 .. $#ARGV ] );
    }
    $rc = system(@cmd);

    control_services( 'stop', $locked_instance ) if $needs_services;

    flock( $locked_fh, LOCK_UN ) if $locked_fh;
    close $locked_fh             if $locked_fh;
} else {
    my @cmd = ( '/usr/bin/perl', $test_file );
    $rc = system(@cmd);
}

if ( $rc == -1 ) {
    say STDERR "Failed to execute $test_file: $!\n";
    exit(1);
} elsif ( $rc & 127 ) {
    my $signal = $rc & 127;
    exit( 128 + $signal );
} else {
    exit( $rc >> 8 );
}

sub control_services {
    my ( $action, $instance ) = @_;

    system("/usr/bin/sudo koha-indexer --$action $instance >/dev/null 2>&1");
    system("/usr/bin/sudo koha-worker --all-queues --$action $instance >/dev/null 2>&1");
    system("/usr/bin/sudo koha-plack --$action $instance >/dev/null 2>&1");
    return;
}

sub list_transient_instances {
    return map { basename($_) } grep { -d } glob('/etc/koha/sites/transientdev*');
}

sub opens_koha_pages {
    my ($file) = @_;

    open my $fh, '<', $file
        or return 0;

    while ( my $line = <$fh> ) {
        return 1 if $line =~ /KOHA_(?:INTRANET|OPAC)_URL|t::lib::Selenium/;
    }

    return 0;
}

sub source {
    my ($env_file) = @_;

    open my $fh, '<', $env_file
        or die "ERROR: could not open env_file: $!";

    while ( my $line = <$fh> ) {
        chomp $line;

        next
            if $line =~ /^\s*(?:#|$)/;

        if ( $line =~ s/^\s*(?:export\s+)?// ) {
            my ( $key, $val ) = split /\s*=\s*/, $line, 2;

            $val =~ s/^(['"])(.*)\1$/$2/;
            $ENV{$key} = $val;
        }
    }

    close $fh;

    return %ENV;
}

1;
