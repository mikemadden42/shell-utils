package MirrorPublish;

use v5.34;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(check_mirror_names lock_mirror publish_mirror);

my $locked_stage;

sub lock_mirror {
    my ($stage) = @_;
    symlink "$stage", '.mirror-lock'
        or die "Error: mirror is locked by another run (.mirror-lock): $!\n";
    $locked_stage = $stage;
    $SIG{INT}  = sub { exit 130 };
    $SIG{TERM} = sub { exit 143 };
}

END {
    if ( defined $locked_stage ) {
        if ( -f "$locked_stage/.backup/.publishing" ) {
            warn "Error: publication was interrupted; recovery files are in $locked_stage/.backup.\n";
        }
        elsif ( ( readlink '.mirror-lock' // '' ) eq "$locked_stage" ) {
            unlink '.mirror-lock';
        }
    }
}

sub check_mirror_names {
    my %seen;
    for my $name (@_) {
        die "Error: conflicting mirror filename: $name.\n"
            if $seen{ lc $name }++;
    }
}

# The remaining arguments are staged checksum paths and destination basenames.
sub publish_mirror {
    my ( $stage, @checksums ) = @_;
    my @sources;
    opendir my $dir, "$stage" or die "Error: cannot read $stage: $!\n";
    for my $name ( sort readdir $dir ) {
        next if $name =~ /^\./ || !-f "$stage/$name";
        push @sources, [ "$stage/$name", $name ];
    }
    closedir $dir;
    my $artifact_count = scalar @sources;
    while (@checksums) {
        push @sources, [ splice @checksums, 0, 2 ];
    }

    check_mirror_names( map { $_->[1] } @sources );
    for my $entry (@sources) {
        my $name = $entry->[1];
        die "Error: destination is a directory: $name.\n" if -d $name;
    }

    my $backup = "$stage/.backup";
    mkdir $backup or die "Error: cannot create $backup: $!\n";
    open my $marker, '>', "$backup/.publishing"
        or die "Error: cannot mark publication: $!\n";
    close $marker or die "Error: cannot mark publication: $!\n";
    $stage->unlink_on_destroy(0);
    my ( @saved, @installed );
    my $ok = eval {
        # Back up checksum lists first and publish them last.
        for my $index ( reverse 0 .. $#sources ) {
            my $name = $sources[$index][1];
            next if !-e $name && !-l $name;
            rename $name, "$backup/$name"
                or die "cannot back up $name: $!\n";
            push @saved, $index;
        }
        for my $entry (@sources) {
            my ( $source, $name ) = @$entry;
            rename $source, $name or die "cannot publish $name: $!\n";
            push @installed, $name;
        }
        1;
    };
    if ($ok) {
        unlink "$backup/.publishing" or die "Error: cannot clear publication marker: $!\n";
        $stage->unlink_on_destroy(1);
        return;
    }

    my $error = $@;
    my $rollback_failed = 0;
    for my $name ( reverse @installed ) {
        $rollback_failed = 1 if !unlink $name;
    }
    for my $index ( reverse @saved ) {
        next if $rollback_failed && $index >= $artifact_count;
        my $name = $sources[$index][1];
        $rollback_failed = 1 if !rename "$backup/$name", $name;
    }
    if ($rollback_failed) {
        die "Error: $error rollback failed; recovery files are in $backup.\n";
    }
    unlink "$backup/.publishing" or die "Error: cannot clear publication marker: $!\n";
    $stage->unlink_on_destroy(1);
    die "Error: $error";
}

1;
