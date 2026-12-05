#!/usr/bin/env perl
#
# Live-stream cover lookup: iTunes result choice and cache keys.
#
# Runs without a Lyrion install: t/lib/LiveStubs.pm stands in for the LMS
# modules Live.pm uses.
#
#   prove t/

use strict;
use warnings;
use utf8;

use Digest::MD5 ();
use FindBin;
use JSON::PP ();
use Test::More;
use Unicode::Normalize ();

binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);

use lib "$FindBin::Bin/lib";
use LiveStubs;

my $L = LiveStubs::load("$FindBin::Bin/..");

# --- cache keys ------------------------------------------------------------

{
	my $song = { artist => 'Akiko Yano', title => '待ちくたびれて' };
	my $key  = eval { $L->can('_songKey')->($song) };
	ok( defined $key, 'iTunes key builds for a Japanese title' );
	ok( eval { Digest::MD5::md5_hex($key); 1 }, 'and DbCache can hash it' ) or diag $@;

	my $flagged = $L->can('_songKey')->( { artist => 'Nilüfer Yanya', title => 'Mutations' } );
	my $plain   = do {
		my ( $a, $t ) = ( 'Nilüfer Yanya', 'Mutations' );
		utf8::downgrade($a);
		$L->can('_songKey')->( { artist => $a, title => $t } );
	};
	is( $plain, $flagged, 'same key whether or not the string is flagged as characters' );

	ok( eval { $L->can('_cacheKey')->("fullres_https://x/ルール-640x640.jpg"); 1 }, 'fullres key with wide chars' );
}

# _pickSong reads the cache for the song it picks: this died on every poll
# while a song with a wide-character title was on air.
{
	my $doc = {
		last_playing => [
			{ artist => 'Akiko Yano', song => '待ちくたびれて', length => '03:45', _start => time() - 10 },
			JSON::PP::false,
		],
	};
	my $song = eval { $L->can('_pickSong')->($doc) };
	is( $@, '', '_pickSong survives a wide-character title' );
	is( $song && $song->{title}, '待ちくたびれて', 'and returns the song' );
}

# --- result choice ---------------------------------------------------------

my $best = $L->can('_bestResult');

# Real FI-store answers (limit=10) for one evening of the station's song log.
my $fixtures = do {
	open my $fh, '<:raw', "$FindBin::Bin/itunes-fixtures.json" or die $!;
	local $/;
	JSON::PP->new->utf8->decode(<$fh>);
};

# Expected pick per song: undef = nothing trustworthy in the answer.
my %expect = (
	'Oliver Bentley|Lonely Life'  => [ 'Oliver Bentley', 'Come Take Me Home' ],    # double single
	'Akiko Yano|待ちくたびれて'          => undef,                                   # not in the FI store
);

for my $f (@$fixtures) {
	my $song = { artist => $f->{artist}, title => $f->{title} };
	my $r    = $best->( $song, $f->{results} );
	my $id   = Unicode::Normalize::NFC("$f->{artist}|$f->{title}");    # the log sends び as ひ + U+3099

	if ( exists $expect{$id} ) {
		my $want = $expect{$id};
		if ($want) {
			is_deeply( $r && [ @{$r}{qw(artistName trackName)} ], $want, "$id: picks $want->[1]" );
		}
		else {
			is( $r, undef, "$id: no pick" );
		}
		next;
	}

	ok( $r, "$id: found" ) or next;
	ok( $L->can('_sameArtist')->( $f->{artist}, $r->{artistName} ), "$id: by $r->{artistName}" );
}

# Synthetic cases around the artist and title rules.
my @cases = (
	[ 'popular hit by someone else is refused',
		{ artist => 'Oliver Bentley', title => 'Lonely Life' },
		[ { artistName => 'Alec Benjamin', trackName => 'Let Me Down Slowly', collectionName => 'Narrated for You' } ],
		undef ],
	[ 'other track by the same artist is refused',
		{ artist => 'Joni Mitchell', title => 'Carey' },
		[ { artistName => 'Joni Mitchell', trackName => 'River', collectionName => 'Blue' } ],
		undef ],
	[ 'featured guest in the log, not in iTunes',
		{ artist => 'Mura Masa feat. Bonzai', title => 'What If I Go?' },
		[ { artistName => 'Mura Masa', trackName => 'What If I Go?', collectionName => 'Mura Masa' } ],
		'Mura Masa' ],
	[ 'duo written with a comma in the log, & in iTunes',
		{ artist => 'Simon, Garfunkel', title => 'America' },
		[ { artistName => 'Simon & Garfunkel', trackName => 'America', collectionName => 'Bookends' } ],
		'Simon & Garfunkel' ],
	[ 'accents and case ignored',
		{ artist => 'Nilufer Yanya', title => 'MUTATIONS' },
		[ { artistName => 'Nilüfer Yanya', trackName => 'Mutations', collectionName => 'My Method Actor' } ],
		'Nilüfer Yanya' ],
	[ 'remaster tag on the iTunes side',
		{ artist => 'David Bowie', title => 'Fantastic Voyage' },
		[ { artistName => 'David Bowie', trackName => 'Fantastic Voyage (2017 Remaster)', collectionName => 'Lodger' } ],
		'David Bowie' ],
	[ 'exact track preferred over a release-name hit',
		{ artist => 'X Band', title => 'Echo' },
		[ { artistName => 'X Band', trackName => 'Other', collectionName => 'Echo' },
		  { artistName => 'X Band', trackName => 'Echo',  collectionName => 'Best Of' } ],
		'X Band', 'Echo' ],
	[ 'archive style, surname first',
		{ artist => 'BROWN JAMES', title => 'Have A Happy Day' },
		[ { artistName => 'James Brown', trackName => 'Have a Happy Day', collectionName => "Mutha's Nature" } ],
		'James Brown' ],
	[ 'surname first inside a joint credit',
		{ artist => 'BRAGG BILLY & WILCO', title => 'Way Over Yonder In The Minor Key' },
		[ { artistName => 'Billy Bragg & Wilco', trackName => 'Way Over Yonder In the Minor Key', collectionName => 'Mermaid Avenue' } ],
		'Billy Bragg & Wilco' ],
	[ 'one shared first name is not the same artist',
		{ artist => 'James', title => 'Sit Down' },
		[ { artistName => 'James Blake', trackName => 'Sit Down', collectionName => 'X' } ],
		undef ],
	[ 'one-letter typo in a title',
		{ artist => 'ALEX G', title => 'Thing To Do' },
		[ { artistName => 'Alex G', trackName => 'Things to Do', collectionName => 'Race' } ],
		'Alex G' ],
	[ 'short titles get no typo allowance',
		{ artist => 'Joni Mitchell', title => 'Carey' },
		[ { artistName => 'Joni Mitchell', trackName => 'Cary', collectionName => 'Other' } ],
		undef ],
	[ 'one-letter artist must match exactly',
		{ artist => 'A', title => 'Song' },
		[ { artistName => 'ABBA', trackName => 'Song', collectionName => 'Gold' } ],
		undef ],
);

for my $c (@cases) {
	my ( $name, $song, $results, $artist, $track ) = @$c;
	my $r = $best->( $song, $results );

	if ( defined $artist ) {
		is( $r && $r->{artistName}, $artist, $name );
		is( $r->{trackName}, $track, "$name (track)" ) if $track;
	}
	else {
		is( $r, undef, $name );
	}
}

# --- search terms and the lookup flow ----------------------------------------

{
	my $terms = $L->can('_searchTerms');

	is_deeply( [ $terms->( { artist => 'The Flaming Lips Feat. MGMT', title => 'Worm Mountain' } ) ],
		['The Flaming Lips Worm Mountain'], 'featured guest left out of the query' );
	is_deeply( [ $terms->( { artist => 'Slayyyter', title => 'brand new chanel$' } ) ],
		['Slayyyter brand new chanel'], 'symbols left out of the query' );
	is_deeply( [ $terms->( { artist => 'Lotta Wennäkoski, Kersten McCall, Radion Sinfoniaorkesteri', title => 'Soie: I. Voile' } ) ],
		[ 'Lotta Wennäkoski, Kersten McCall, Radion Sinfoniaorkesteri Soie: I. Voile', 'Lotta Wennäkoski Soie: I. Voile' ],
		'long credit: retried with the first name' );
	is_deeply( [ $terms->( { artist => 'Joni Mitchell', title => 'Carey (2021 Remaster)' } ) ],
		['Joni Mitchell Carey'], 'one credit, one term; remaster tag dropped' );
}

{
	my $q      = \@Slim::Networking::SimpleAsyncHTTP::queue;
	my $lookup = $L->can('_lookupSong');
	my $cache  = Slim::Utils::Cache->new;
	my $key    = $L->can('_songKey');
	my $json   = sub { JSON::PP->new->utf8->encode( { results => $_[0] } ) };

	# Poll after poll while the search is out: one request.
	my $song = { artist => 'Gillian Welch, David Rawlings', title => 'Coat Of Many Colours', start => 1 };
	$lookup->( undef, $song ) for 1 .. 3;
	is( scalar @$q, 1, 'one search while the first is in flight' );

	# No match for the whole credit -> second request with the first name.
	( shift @$q )->respond( $json->( [] ) );
	is( scalar @$q, 1, 'miss on the whole credit sends a second search' );
	like( $q->[0]->url, qr/term=Gillian%20Welch%20Coat/, 'with the first credited name' );

	( shift @$q )->respond( $json->( [ {
		artistName => 'Gillian Welch & David Rawlings', trackName => 'Coat of Many Colours',
		collectionName => 'Woodland', artworkUrl100 => 'https://is1.example/a/100x100bb.jpg',
	} ] ) );
	is( $cache->get( $key->($song) )->{art}, 'https://is1.example/a/600x600bb.jpg', 'second answer cached' );

	$lookup->( undef, $song );
	is( scalar @$q, 0, 'cached: no new search' );

	# Neither iTunes search has it -> Deezer, cover asked at 600 px.
	my $dz = { artist => 'Cannelle', title => 'FILLE', start => 2 };
	$lookup->( undef, $dz );
	( shift @$q )->respond( $json->( [] ) );
	is( scalar @$q, 1, 'iTunes miss goes on to Deezer' );
	like( $q->[0]->url, qr{^https://api\.deezer\.com/search\?q=Cannelle%20FILLE}, 'plain Deezer query' );
	( shift @$q )->respond( JSON::PP->new->utf8->encode( { data => [ {
		title  => 'FILLE',
		artist => { name => 'Cannelle' },
		album  => { title => 'FILLE', cover_xl => 'https://cdn-images.dzcdn.net/images/cover/abc/1000x1000-000000-80-0-0.jpg' },
	} ] } ) );
	is( $cache->get( $key->($dz) )->{art}, 'https://cdn-images.dzcdn.net/images/cover/abc/600x600-000000-80-0-0.jpg', 'Deezer cover at 600 px' );
	is( $cache->ttl( $key->($dz) ), '90 days', 'kept 90 days' );

	# iTunes throttled: Deezer still asked; its answer counts.
	my $thr = { artist => 'Visa', title => 'All Of My Life', start => 3 };
	$lookup->( undef, $thr );
	( shift @$q )->fail;
	is( scalar @$q, 1, 'iTunes failure goes on to Deezer' );
	( shift @$q )->respond( JSON::PP->new->utf8->encode( { data => [] } ) );
	is( $cache->ttl( $key->($thr) ), 15 * 60, 'miss after a failure: retried in 15 min, not 6 h' );
	$lookup->( undef, $thr ) for 1 .. 3;
	is( scalar @$q, 0, 'and not on every poll meanwhile' );

	# Deezer's quota answer arrives as HTTP 200 with an error object.
	my $quota = { artist => 'Tuija', title => 'Fiilis', start => 4 };
	$lookup->( undef, $quota );
	( shift @$q )->respond( $json->( [] ) );
	( shift @$q )->respond( JSON::PP->new->utf8->encode( { error => { type => 'Exception', code => 4, message => 'Quota limit exceeded' } } ) );
	is( $cache->ttl( $key->($quota) ), 15 * 60, 'Deezer quota error counts as a failure' );

	# Clean miss everywhere: 6 h.
	my $none = { artist => 'Omenaisten monsuunisateiden aika', title => 'Teema', start => 5 };
	$lookup->( undef, $none );
	( shift @$q )->respond( $json->( [] ) );
	( shift @$q )->respond( JSON::PP->new->utf8->encode( { data => [] } ) );
	is( $cache->ttl( $key->($none) ), 6 * 3600, 'clean miss: 6 h' );
	is( scalar @$q, 0, 'nothing left in flight' );
}

# --- a new song waits for its cover ------------------------------------------

{
	no warnings 'redefine';

	my $q    = \@Slim::Networking::SimpleAsyncHTTP::queue;
	my $meta = $L->can('_meta');
	my $feed = sub { $L->can('_gotFeed')->( LiveStubs::Feed->new( { last_playing => [ $_[0] ] } ) ) };
	my $json = sub { JSON::PP->new->utf8->encode( { results => [ {
		artistName => $_[0], trackName => $_[1], collectionName => 'LP',
		artworkUrl100 => "https://is1.example/$_[1]/100x100bb.jpg",
	} ] } ) };

	my @pushed;
	local *Plugins::RadioHelsinki::Live::_push = sub { push @pushed, $meta->()->{title} };

	my $now = 1_000_000;
	local *Time::HiRes::time = sub { $now };

	@$q = ();

	my $first = { artist => 'Hold Artist', song => 'First Song', length => '03:00', _start => time() - 10 };
	$feed->($first);
	is( scalar @pushed, 0, 'new song held while its cover is looked up' );
	isnt( $meta->()->{title}, 'First Song', 'and not visible to status queries yet' );

	( shift @$q )->respond( $json->( 'Hold Artist', 'First Song' ) );
	is_deeply( \@pushed, ['First Song'], 'the answer puts it on air, in one push' );
	is( $meta->()->{cover}, 'https://is1.example/First Song/600x600bb.jpg', 'with its album cover' );

	$feed->($first);
	is( scalar @pushed, 2, 'cached cover: the next poll is not held' );

	# A slow answer holds the song one poll at most.
	my $second = { artist => 'Slow Artist', song => 'Second Song', length => '03:00', _start => time() - 2 };
	$feed->($second);
	is( $pushed[-1], 'First Song', 'second song held' );
	$now += 4;
	$feed->($second);
	is( $pushed[-1], 'Second Song', 'on air at the next poll when the answer is late' );
	is( $meta->()->{cover}, 'logo.jpg', 'without a cover for now' );
	( shift @$q )->respond( $json->( 'Slow Artist', 'Second Song' ) );
	is( $meta->()->{cover}, 'https://is1.example/Second Song/600x600bb.jpg', 'cover added when it arrives' );
	is( $pushed[-1], 'Second Song', 'and pushed' );
}

done_testing;
