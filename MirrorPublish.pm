package MirrorPublish;

use v5.34;
use warnings;
use Exporter 'import';
use Fcntl      qw(O_WRONLY O_CREAT O_NOFOLLOW LOCK_EX LOCK_NB);
use File::Path qw(remove_tree);

our @EXPORT_OK =
    qw(check_mirror_names lock_mirror publish_mirror metadata_request);

my ( $locked_stage, $guard );

sub lock_mirror {
    my ($stage) = @_;
    die "Error: invalid mirror guard file (.mirror-guard).\n"
        if -l '.mirror-guard' || ( -e '.mirror-guard' && !-f '.mirror-guard' );
    sysopen $guard, '.mirror-guard', O_WRONLY | O_CREAT | O_NOFOLLOW, 0666
        or die "Error: cannot open .mirror-guard: $!\n";
    flock $guard, LOCK_EX | LOCK_NB
        or die "Error: mirror is locked by another run (.mirror-guard): $!\n";

    if ( -l '.mirror-lock' ) {
        my $old = readlink '.mirror-lock';
        die "Error: unrecognized mirror lock target.\n"
            if !defined $old
            || $old !~ m{^(?:\./)?\.download\.[A-Za-z0-9]+\z}
            || -l $old;
        die
            "Error: legacy mirror lock; confirm no older run is active before removing .mirror-lock.\n"
            if -e $old && !-f "$old/.guarded";
        die
            "Error: publication was interrupted; recovery files are in $old/.backup.\n"
            if -f "$old/.backup/.publishing";
        remove_tree($old);
        die "Error: cannot remove abandoned staging directory $old.\n"
            if -e $old || -l $old;
        unlink '.mirror-lock' or die "Error: cannot remove .mirror-lock: $!\n";
    }
    elsif ( -e '.mirror-lock' ) {
        die "Error: invalid mirror lock (.mirror-lock).\n";
    }
    open my $marker, '>', "$stage/.guarded"
        or die "Error: cannot mark guarded staging directory: $!\n";
    close $marker or die "Error: cannot mark guarded staging directory: $!\n";
    symlink "$stage", '.mirror-lock'
        or die "Error: mirror is locked by another run (.mirror-lock): $!\n";
    $locked_stage = $stage;
    $SIG{INT}     = sub { exit 130 };
    $SIG{TERM}    = sub { exit 143 };
}

# Older HTTP::Tiny releases follow HTTPS-to-HTTP redirects by default. All
# metadata clients must disable its automatic redirects before calling here.
sub metadata_request {
    my ( $client, $method, $url, $options ) = @_;
    $options //= {};
    for my $hop ( 0 .. 5 ) {
        die "Error: refusing non-HTTPS metadata URL: $url.\n"
            if $url !~ m{^https://}i
            && ( $hop
            || $url
            !~ m{^http://(?:localhost|127\.0\.0\.1|\[::1\])(?::[0-9]+)?(?:/|\?|\z)}i
            );

        my $res =
              $method eq 'HEAD'
            ? $client->head( $url, $options )
            : $client->get( $url, $options );
        my $location = $res->{headers}{location};
        if ( $res->{status} !~ /^30[12378]\z/ || !defined $location ) {
            $res->{url} = $url;
            return $res;
        }
        die "Error: too many metadata redirects fetching $url.\n" if $hop == 5;
        die "Error: invalid metadata redirect from $url.\n" if ref $location;

        # Resolve absolute, scheme-relative, root-relative, query-only and
        # ordinary relative locations before checking the next hop's scheme.
        if ( $location =~ m{^[A-Za-z][A-Za-z0-9+.-]*:} ) {
            $url = $location;
        }
        else {
            my ( $scheme, $authority, $path ) =
                $url =~ m{^([^:]+)://([^/?#]+)([^?#]*)};
            if ( $location =~ m{^//} ) {
                $url = "$scheme:$location";
            }
            elsif ( $location =~ m{^/} ) {
                $url = "$scheme://$authority$location";
            }
            elsif ( $location =~ /^\?/ ) {
                $url = "$scheme://$authority$path$location";
            }
            elsif ( $location =~ /^#/ ) {
                $url =~ s/#.*\z//;
                $url .= $location;
            }
            else {
                $path =~ s{[^/]*\z}{};
                $url = "$scheme://$authority" . ( $path || '/' ) . $location;
            }
        }
    }
}

END {
    if ( defined $locked_stage ) {
        if ( -f "$locked_stage/.backup/.publishing" ) {
            warn
                "Error: publication was interrupted; recovery files are in $locked_stage/.backup.\n";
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
        unlink "$backup/.publishing"
            or die "Error: cannot clear publication marker: $!\n";
        $stage->unlink_on_destroy(1);
        return;
    }

    my $error           = $@;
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
    unlink "$backup/.publishing"
        or die "Error: cannot clear publication marker: $!\n";
    $stage->unlink_on_destroy(1);
    die "Error: $error";
}

1;
