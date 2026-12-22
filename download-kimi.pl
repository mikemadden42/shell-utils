#!/usr/bin/env perl
use v5.34;
use warnings;

use Digest::SHA;
use File::Path qw(make_path);
use File::Temp ();
use FindBin    qw($RealBin);
use lib $RealBin;
use MirrorPublish
    qw(check_mirror_names lock_mirror publish_mirror metadata_request);
use HTTP::Tiny;
use JSON::PP;
use Time::Local qw(timegm);

# Mirrors the Kimi Code CLI ("kimi") native binaries. The official install.sh
# resolves a version, reads a per-version manifest.json, downloads the single
# binary for the current platform, and installs it as kimi. This walks the
# manifest and downloads every platform's binary into kimi-code-<version>/,
# verifying each against the SHA256 the manifest advertises.
#
# Usage: download-kimi.pl [VERSION]   (VERSION defaults to latest)

# Print this script's header comment as its --help text.
sub print_help {
    open my $self, '<', __FILE__ or die "cannot read " . __FILE__ . ": $!\n";
    my ( $printed, $blanks, $usage ) = ( 0, 0, 0 );
    while ( my $line = <$self> ) {
        next if $. == 1;
        if ( $line =~ /^#/ ) {
            print "\n" x $blanks if $printed;
            $blanks = 0;
            $line =~ s/^# ?//;
            print $line;
            $usage   = 1 if $line =~ /^Usage:/;
            $printed = 1;
        }
        elsif ( $line =~ /^\s*$/ ) {
            last if $usage;
            $blanks++;
        }
        elsif ($printed) {last}
    }
    close $self;
}

if ( @ARGV && ( $ARGV[0] eq '-h' || $ARGV[0] eq '--help' ) ) {
    print_help();
    exit 0;
}

# Like the shell's ${VAR:-default}: the first value that is set and non-empty.
sub first_set {
    return ( grep { defined && length } @_ )[0];
}

my $base_url =
    first_set( $ENV{KIMI_DOWNLOAD_BASE}, 'https://code.kimi.com/kimi-code' );
my $binary_base   = "$base_url/binaries";
my $version_input = first_set( $ARGV[0], $ENV{KIMI_VERSION}, 'latest' );

my $max_redirects  = 3;
my $retries        = 3;
my $retry_delay    = 2;
my $progress_width = 50;

sub fail {
    print STDERR "Error: $_[0]\n";
    exit 1;
}

my ( $can_ssl, $ssl_reason ) = HTTP::Tiny->can_ssl;
fail("HTTPS support unavailable: $ssl_reason") if !$can_ssl;

# HTTP::Tiny has a single inactivity timeout rather than curl's separate
# connect and total limits. Follow redirects by hand to prevent HTTPS
# downgrades, including with older HTTP::Tiny versions.
my $api = HTTP::Tiny->new( timeout => 30, verify_SSL => 1, max_redirect => 0 );
my $dl  = HTTP::Tiny->new(
    timeout      => 30,
    verify_SSL   => 1,
    max_redirect => 0,
    SSL_options  => { SSL_version => 'SSLv23:!SSLv2:!SSLv3:!TLSv1:!TLSv1_1' },
);
my $json = JSON::PP->new;

# Keep progress lines and errors in order when both go to a terminal.
STDOUT->autoflush(1);

sub sha256_of {
    my ($file) = @_;
    return Digest::SHA->new(256)->addfile( $file, 'b' )->hexdigest;
}

sub describe {
    my ($res) = @_;

    # Status 599 is HTTP::Tiny's own connection or TLS error; the detail is in
    # the content.
    return $res->{status} == 599
        ? ( split /\n/, $res->{content} // '' )[0] // 'connection failed'
        : "$res->{status} $res->{reason}";
}

sub get_text {
    my ($url) = @_;
    my $res = metadata_request( $api, 'GET', $url );
    fail( "could not fetch $url: " . describe($res) ) if !$res->{success};
    return $res->{content};
}

# The metadata value as jq -r '... // empty' prints it: scalars as text,
# anything missing or null as the empty string.
sub text_of {
    my ($value) = @_;
    return defined $value && !ref $value ? "$value" : '';
}

# Seconds since the epoch for an RFC 1123 date such as a Last-Modified header.
sub http_date {
    my ($date) = @_;
    my %month;
    @month{qw(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)} = 0 .. 11;
    my ( $d, $mon, $y, $h, $m, $s ) =
        ( $date // '' )
        =~ /^\w{3}, (\d\d) (\w{3}) (\d{4}) (\d\d):(\d\d):(\d\d) GMT\z/
        or return;
    return if !exists $month{$mon};
    return timegm( $s, $m, $h, $d, $month{$mon}, $y );
}

sub absolute_url {
    my ( $location, $base ) = @_;
    return $location if $location =~ m{^[A-Za-z][A-Za-z0-9+.-]*://};
    my ( $scheme, $authority, $path ) =
        $base =~ m{^([^:]+)://([^/?#]+)([^?#]*)};
    return "$scheme:$location"             if $location =~ m{^//};
    return "$scheme://$authority$location" if $location =~ m{^/};
    ( my $dir = $path ) =~ s{[^/]*\z}{};
    return "$scheme://$authority" . ( length $dir ? $dir : '/' ) . $location;
}

# The full length of the file a response is delivering: the total from a
# Content-Range on a resumed download, otherwise the Content-Length.
sub total_size {
    my ($res) = @_;
    my $range = $res->{headers}{'content-range'} // '';
    return $1 if $range =~ m{/([0-9]+)\s*\z};
    my $length = $res->{headers}{'content-length'} // '';
    return $length =~ /^[0-9]+\z/ ? $length : 0;
}

# Draws a curl --progress-bar style bar on a terminal.
sub show_progress {
    my ( $done, $total ) = @_;
    return if !-t STDERR || !$total;
    my $fraction = $done / $total;
    $fraction = 1 if $fraction > 1;
    my $filled = int( $fraction * $progress_width );
    printf STDERR "\r%s%s %5.1f%%", '#' x $filled,
        ' ' x ( $progress_width - $filled ), 100 * $fraction;
}

# One attempt at fetching $url into $file, resuming from whatever is already
# there like curl -C -. Returns undef on success, or a message and whether the
# failure is worth retrying.
sub fetch_once {
    my ( $url, $file ) = @_;
    my $offset = -s $file // 0;

    return ( "refusing to fetch non-HTTPS URL $url", 0 )
        if $url !~ m{^https://}i;
    open my $fh, '>>:raw', $file or fail("cannot write $file: $!");
    my %headers = $offset ? ( Range => "bytes=$offset-" ) : ();

    for ( my $hops = 0;; $hops++ ) {
        return ( "refusing to follow non-HTTPS URL $url", 0 )
            if $url !~ m{^https://}i;

        my $written = $offset;
        my $started = 0;
        my $total   = 0;
        my $res     = $dl->request(
            'GET', $url,
            {   headers       => \%headers,
                data_callback => sub {
                    my ( $chunk, $res ) = @_;
                    if ( !$started++ ) {

                        # A 200 is the whole file, so the server has ignored
                        # the range and the partial copy is dropped.
                        if ( $res->{status} == 200 && $written ) {
                            truncate $fh, 0
                                or fail("cannot truncate $file: $!");
                            $written = 0;
                        }
                        $total = total_size($res);
                        $total += $written
                            if $total
                            && $res->{status} == 206
                            && !defined $res->{headers}{'content-range'};
                    }
                    print {$fh} $chunk or fail("cannot write $file: $!");
                    $written += length $chunk;
                    show_progress( $written, $total );
                },
            }
        );
        print STDERR "\n" if $started && -t STDERR;

        my $status = $res->{status};
        if ( $status =~ /^3/ && defined $res->{headers}{location} ) {
            return ( "too many redirects fetching $url", 0 )
                if $hops >= $max_redirects;
            $url = absolute_url( $res->{headers}{location}, $url );
            next;
        }

        if ( $res->{success} ) {
            close $fh or fail("cannot write $file: $!");
            if ( my $mtime = http_date( $res->{headers}{'last-modified'} ) ) {
                utime $mtime, $mtime, $file;
            }
            return;
        }

        # Nothing left to fetch: the file is already as long as the remote
        # copy, so the checksum check decides whether it is good.
        return if $status == 416 && $offset;

        my $retry =
               $status == 599
            || $status == 408
            || $status == 429
            || $status =~ /^5/;
        return ( "download of $url failed: " . describe($res), $retry );
    }
}

# Fetches with up to $retries retries on transient failures, like curl --retry.
sub download {
    my ( $url, $file ) = @_;
    for my $attempt ( 0 .. $retries ) {
        my ( $error, $retry ) = fetch_once( $url, $file );
        return       if !defined $error;
        fail($error) if !$retry || $attempt == $retries;
        print STDERR "  $error; retrying in ${retry_delay}s...\n";
        sleep $retry_delay;
    }
}

# Resolve the version: latest (plain-text endpoint) or a pinned x.y.z.
( my $version = $version_input ) =~ s/^v//;
if ( $version eq 'latest' ) {
    say "Resolving latest version from $base_url/latest...";
    ( $version = get_text("$base_url/latest") ) =~ s/\s//g;
    fail('could not resolve latest version.') if $version eq '';
}
fail("invalid version '$version_input'.")
    if $version !~ /^[0-9]+\.[0-9]+\.[0-9]+(?:[.-][A-Za-z0-9.-]+)?\z/;

say "Fetching manifest for $version...";
my $manifest =
    eval { $json->decode( get_text("$binary_base/$version/manifest.json") ) };
fail("manifest for $version is not a JSON object.")
    if ref $manifest ne 'HASH';

# The manifest carries the authoritative version; trust it for naming.
my $VERSION = text_of( $manifest->{version} );
fail('manifest has no usable version.')
    if $VERSION !~ /^[0-9]+\.[0-9]+\.[0-9]+(?:[.+-][A-Za-z0-9._+-]+)?\z/;
fail("manifest version '$VERSION' does not match requested $version.")
    if $VERSION ne $version;

my $entries = $manifest->{platforms};
fail('manifest lists no platforms.')
    if ref $entries ne 'HASH' || !%$entries;

my $outdir = "kimi-code-$VERSION";
make_path($outdir);
chdir $outdir or fail("cannot cd to $outdir: $!");
my $stage_dir =
    File::Temp->newdir( ".download.XXXXXXXX", DIR => ".", CLEANUP => 1 );
lock_mirror($stage_dir);

my $sums_file = "kimi-code-$VERSION-sha256sums.txt";
my $sums_path = "$stage_dir/.sums";
open my $sums, '>', $sums_path or fail("cannot write $sums_file: $!");
$sums->autoflush(1);

# chmod +x: add execute wherever the umask allows it.
my $exec_bits = 0111 & ~umask;

# Mirror whatever platforms the manifest publishes (keys are sorted: darwin,
# linux, then win32), so newly added targets are picked up automatically.
my @artifacts;
for my $platform ( sort keys %$entries ) {
    fail('empty platform in manifest.') if $platform eq '';
    my $entry =
        ref $entries->{$platform} eq 'HASH' ? $entries->{$platform} : {};
    my $filename = text_of( $entry->{filename} );
    my $checksum = text_of( $entry->{checksum} );
    fail("no filename in manifest for $platform.") if $filename eq '';
    fail("unsafe filename for $platform: $filename.")
        if $filename !~ /^[A-Za-z0-9][A-Za-z0-9._+-]*\z/
        || $filename eq $sums_file;
    fail("bad checksum for $platform.") if $checksum !~ /^[0-9a-f]{64}\z/;

    push @artifacts, [ $platform, $filename, $checksum ];
}

check_mirror_names( $sums_file, map { $_->[1] } @artifacts );
for my $artifact (@artifacts) {
    my ( $platform, $filename, $checksum ) = @$artifact;
    say "[$platform] $filename";

    # Skip only when the existing file already matches the advertised digest.
    if ( -f $filename && sha256_of($filename) eq $checksum ) {
        say '  already complete, skipping';
        if ( $filename !~ /\.exe\z/ ) {
            my $mode = ( stat $filename )[2] & 07777;
            chmod $mode | $exec_bits, $filename
                or fail("cannot chmod $filename: $!");
        }
        print {$sums} "$checksum  $filename\n";
        next;
    }

    my $part = "$stage_dir/$filename";
    download( "$binary_base/$VERSION/$filename", $part );

    my $actual = sha256_of($part);
    if ( $actual ne $checksum ) {
        print STDERR "Error: checksum mismatch for $filename\n",
            "  expected $checksum\n",
            "  actual   $actual\n",
            "  re-run to download it fresh.\n";
        exit 1;
    }
    say "  verified $checksum";
    print {$sums} "$checksum  $filename\n";

    if ( $filename !~ /\.exe\z/ ) {
        my $mode = ( stat $part )[2] & 07777;
        chmod $mode | $exec_bits, $part
            or fail("cannot chmod $filename: $!");
    }
}

close $sums or fail("cannot write $sums_file: $!");

publish_mirror( $stage_dir, $sums_path, $sums_file );

say '';
say "SHA256 sums written to $outdir/$sums_file";
open $sums, '<', $sums_file or fail("cannot read $sums_file: $!");
print while <$sums>;
close $sums;
