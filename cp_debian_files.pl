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

use Cwd 'abs_path';
use File::Basename qw( dirname );
use Getopt::Long;
use IPC::Cmd qw( run );

my ( $koha_dir, $gitify_dir );
my $instance   = 'kohadev';

GetOptions(
    'koha_dir=s'   => \$koha_dir,
    'gitify_dir=s' => \$gitify_dir,
    'instance=s'   => \$instance,
);

die "Missing mandatory option 'koha_dir'"   unless $koha_dir;
die "Missing mandatory option 'gitify_dir'" unless $gitify_dir;

my $koha_debian_dir = "$koha_dir/debian";

# Bug 40901 renames koha-common to koha-core and splits the init script out into
# koha-sysv, so which file to read depends on the branch. Prefer the old name
# where it is still there, so branches from before the split keep working.
sub debian_file {
    my (@candidates) = @_;
    for my $candidate (@candidates) {
        return $candidate if -f "$koha_debian_dir/$candidate";
    }
    return;
}

my $install_file = debian_file( 'koha-common.install', 'koha-core.install' )
    or die "Neither koha-common.install nor koha-core.install found in $koha_debian_dir\n";

open my $fh, '<', "$koha_debian_dir/$install_file"
    or die "Cannot open $install_file: $!";

while ( my $line = <$fh> ) {
    chomp $line;
    $line =~ s|\s+| |;
    my ( $from, $to ) = split ' ', $line;
    next unless $to; # TODO We could handle that
    next if $from =~ m|/tmp/|;
    next if $from =~ m|/tmp_docbook/|; # Done later
    $to = "/$to";
    my $cmd = "sudo cp $koha_dir/$from $to";
    run( command => $cmd, verbose => 1 );
}

close $fh;

# Same again for the files that are copied into place by name. The destinations
# keep their koha-common names, which is what the packages in the container and
# 'service koha-common restart' expect.
my @system_files = (
    { from => [ 'koha-common.bash-completion', 'koha-core.bash-completion' ], to => '/etc/bash_completion.d/koha-common' },
    { from => [ 'koha-common.cron.d',          'koha-core.cron.d'          ], to => '/etc/cron.d/koha-common' },
    { from => [ 'koha-common.cron.daily',      'koha-core.cron.daily'      ], to => '/etc/cron.daily/koha-common' },
    { from => [ 'koha-common.cron.hourly',     'koha-core.cron.hourly'     ], to => '/etc/cron.hourly/koha-common' },
    { from => [ 'koha-common.cron.monthly',    'koha-core.cron.monthly'    ], to => '/etc/cron.monthly/koha-common' },
    { from => [ 'koha-common.default',         'koha-core.default'         ], to => '/etc/default/koha-common' },
    { from => [ 'koha-common.init',            'koha-sysv.init'            ], to => '/etc/init.d/koha-common' },
    { from => [ 'koha-common.logrotate',       'koha-core.logrotate'       ], to => '/etc/logrotate.d/koha-common' },
);

foreach my $system_file ( @system_files ) {
    my $debian_file = debian_file( @{ $system_file->{from} } );
    unless ($debian_file) {
        say "Skipping $system_file->{to}, none of ( "
            . join( ', ', @{ $system_file->{from} } ) . " ) exist";
        next;
    }
    my $cmd = "sudo cp $koha_debian_dir/$debian_file " . $system_file->{to};
    run( command => $cmd, verbose => 1 );
}

run( command => "sudo xsltproc --output /usr/share/man/man8/ /usr/share/xml/docbook/stylesheet/docbook-xsl-ns/manpages/docbook.xsl $koha_debian_dir/docs/*.xml", verbose => 1 );
run( command => "sudo rm /usr/share/man/man8/koha-*.8.gz", verbose => 1 );
run( command => "sudo gzip /usr/share/man/man8/koha-*.8", verbose => 1 );

# Update *-git.conf apache files
run( command => "sudo cp $koha_dir/debian/templates/apache-shared*.conf /etc/koha/" );
run( command => "sudo rm /etc/koha/apache-shared-opac-git.conf /etc/koha/apache-shared-intranet-git.conf" );
run( command => "cd $gitify_dir; sudo ./koha-gitify $instance $koha_dir" );

run( command => "sudo chown -R $instance-koha:$instance-koha /etc/koha/sites/$instance" );

exit(0);
