package Plugins::RadioHelsinki::Live;

# Now-playing metadata for the live stream (stream.radiohelsinki.fi).
#
# The stream itself carries no usable metadata: its SHOUTcast server advertises
# icy-metaint but only ever sends empty metadata blocks, so the station's
# djonline.js feed (the same document behind the website's player and our
# "Nyt soi" menu) is the only now-playing source that exists. While a player is
# on the stream this module polls that feed on a short timer, decides between
# "a song is playing" and "programme only" itself, resolves cover art, and
# pushes the result to the player.
#
# Registration claims the live URL in BOTH RemoteMetadata registries:
#
#  - the PROVIDER, so status queries get title/artist/album/cover from here.
#    Tie::RegexpHash hands a URL to the first registered matching entry and
#    plugins initialise alphabetically, so RadioHelsinki beats RadioNowPlaying
#    deterministically — with this module active, RadioNowPlaying is never
#    consulted for this URL and (verified against its source: its poll chain
#    is seeded exclusively from its provider/parser being called, it holds no
#    notification subscriptions) does no background work for it either. It
#    keeps working normally for any other station, and takes this one back
#    automatically if this plugin is removed.
#
#  - the PARSER, returning "handled": Protocols::HTTP consults the parser
#    registry on every in-stream metadata block, and without this a matching
#    parser elsewhere (RadioNowPlaying registers one) would be woken by the
#    first non-empty ICY block the station ever sends — and core itself would
#    overwrite our title with the raw ICY text.
#
# The poll/push mechanics follow the two proven in-tree implementations:
# the timer lifecycle is Slim::Plugin::InternetRadio::TuneIn::Metadata's
# (provider seeds a self-re-arming per-client timer that stops when the client
# leaves the stream), the push sequence is RadioNowPlaying's (duration +
# startOffset for a truthful progress bar, wmaMeta pluginData, clientless
# setCurrentTitle, currentPlaylistUpdateTime, 'newmetadata').

use strict;
use warnings;

use JSON::XS::VersionOneAndTwo;
use Scalar::Util qw(refaddr);
use URI::Escape qw(uri_escape_utf8);

use Slim::Control::Request;
use Slim::Formats::RemoteMetadata;
use Slim::Music::Info;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Player::Playlist;
use Slim::Utils::Cache;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Time::HiRes ();
use Unicode::Normalize ();

use Plugins::RadioHelsinki::API;

use constant MATCH => qr{^https?://stream\.radiohelsinki\.fi/}i;

use constant POLL         => 4;      # feed poll cadence while the stream plays, s
use constant GRACE        => 90;     # song stays "current" this long past its nominal end
use constant FEED_TIMEOUT => 6;

# What the listener hears runs behind the air signal (Cloudflare + LMS +
# player buffering; ~7 s measured on the reference setup). Progress bars are
# shifted by the 'listendelay' pref (Settings → Advanced → Radio Helsinki)
# so they track the ears, not the transmitter — without this a song's bar
# already read ~7 s when its first note came out of the speakers.
use constant LISTEN_DELAY_DEFAULT => 7;

use constant ITUNES   => 'https://itunes.apple.com/search';
use constant DEEZER   => 'https://api.deezer.com/search';
use constant SONG_TTL => '90 days';    # a found album + cover
use constant MISS_TTL => 6 * 3600;     # every source answered, none had the song
use constant FAIL_TTL => 15 * 60;      # a source failed (throttled: iTunes allows ~20 searches a minute per address)

# The station's Cloudflare intermittently bot-blocks non-browser agents on
# wp-content; the website's own headers have a two-day clean record here.
use constant BROWSER_UA => 'Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0';

my $log   = logger('plugin.radiohelsinki');
my $prefs = preferences('plugin.radiohelsinki');

# MATCH as a scalar for `=~` sites (a bareword constant is not a pattern).
my $liveRE = MATCH;

# iTunes results and full-resolution cover checks go to the persistent
# namespace: song rotation repeats heavily and lookups survive restarts.
my $metacache = Slim::Utils::Cache->new( 'radiohelsinki', 1, 1 );

# The current on-air state, shared by all clients (there is one station):
# { at => epoch, song => { artist, title, album, cover, start, len } | undef,
#   prog => _parseCurrentProgram() result | undef }
my $live = { at => 0 };

my $held;           # a new song's state while its cover is looked up (see _gotFeed)
my $fetching = 0;    # epoch of the in-flight fetch, 0 when idle
my %lastPush;        # client id -> signature of the last pushed state

# An async fetch whose callbacks never fire (it happens: the feed's origin
# drops connections in bursts at song boundaries) would otherwise leave
# $fetching set forever and dead-lock the whole loop. Older than this =
# presumed lost.
use constant FETCH_LOST => 30;

# "Song (feat. X)" / "[Radio Version]" etc. hurt iTunes search precision.
my $noise = qr{\s*[\(\[][^)\]]*(?:feat\.|version|edit|remaster|mix)[^)\]]*[\)\]]\s*}i;


sub init {
	$prefs->init( {
		listendelay  => LISTEN_DELAY_DEFAULT,
		livemeta     => 1,
		pollinterval => POLL,
		songgrace    => GRACE,
	} );

	# The RadioNowPlaying override switch: with livemeta off nothing is
	# registered, so both registries fall through to whoever registers next
	# (RadioNowPlaying when installed, else core ICY handling). Registration
	# cannot be undone at runtime — the toggle takes effect at restart.
	return unless $prefs->get('livemeta');

	# Parser first: swallow any ICY metadata the stream might ever grow, and
	# keep it from reaching other plugins' parsers (see header comment).
	Slim::Formats::RemoteMetadata->registerParser(
		match => MATCH,
		func  => sub { return 1 },
	);

	Slim::Formats::RemoteMetadata->registerProvider(
		match => MATCH,
		func  => \&provider,
	);
}

# ---------------------------------------------------------------------------
# Provider: what every status query / track-info view sees. Also the seed for
# the poll loop — LMS asks for metadata as soon as the stream starts playing.
# ---------------------------------------------------------------------------

sub provider {
	my ( $client, $url ) = @_;

	$client = $client->master if $client;

	return _defaultMeta() unless $client && ( $client->isPlaying || $client->isPaused );

	# (Re)start the loop when there is no fresh state and nothing genuinely
	# in flight — first play, resume after pause, a died timer, or a fetch
	# whose callbacks were lost.
	my $busy = $fetching && time() - $fetching < FETCH_LOST;

	if ( !$busy && time() - $live->{at} > _pollInterval() + 1 ) {
		$log->error('live poll loop restarted after a silent stall')
			if $fetching;

		Slim::Utils::Timers::killTimers( $client, \&fetchLive );
		fetchLive( $client, $url );
	}

	return _meta();
}

# Pref reads, sanitised: free-text fields, so clamp anything unusable back
# into a sensible band.
sub _listenDelay {
	my $d = $prefs->get('listendelay');

	return LISTEN_DELAY_DEFAULT unless defined $d && $d =~ /^\d+$/;
	return $d > 60 ? 60 : $d;
}

# Poll cadence: floored at 2 s to stay a polite client of the station.
sub _pollInterval {
	my $p = $prefs->get('pollinterval');

	return POLL unless defined $p && $p =~ /^\d+$/;
	return $p < 2 ? 2 : $p > 30 ? 30 : $p;
}

sub _songGrace {
	my $g = $prefs->get('songgrace');

	return GRACE unless defined $g && $g =~ /^\d+$/;
	return $g > 600 ? 600 : $g;
}

# Slot length for the programme-position bar; bounded to keep a broken
# schedule row from producing an absurd bar.
sub _progLen {
	my $prog = shift;

	return 0 unless $prog->{begin} && $prog->{end};

	my $len = $prog->{end} - $prog->{begin};
	return ( $len > 0 && $len <= 12 * 3600 ) ? $len : 0;
}

sub _defaultMeta {
	return {
		title => 'Radio Helsinki',
		cover => Plugins::RadioHelsinki::API::LOGO,
		icon  => Plugins::RadioHelsinki::API::LOGO,
	};
}

sub _meta {
	my $song = $live->{song};
	my $prog = $live->{prog};

	my $progimg = $prog ? _progImage( $prog->{progid} ) : undef;

	# The album line doubles as the episode text when nothing better claims
	# it — same trick RadioNowPlaying used (its progsynopsis lands in album):
	# a song with a real album shows the album, everything else shows the
	# programme's description for the slot when the station wrote one.
	my $desc = $prog ? $prog->{desc} : undef;

	if ($song) {
		return {
			title  => $song->{title},
			artist => $song->{artist},
			( $song->{album} || $desc ) ? ( album => $song->{album} || $desc ) : (),
			cover  => $song->{cover} || $progimg || Plugins::RadioHelsinki::API::LOGO,
			icon   => $progimg || Plugins::RadioHelsinki::API::LOGO,
			$song->{len} ? ( duration => $song->{len} ) : (),
		};
	}

	if ($prog) {
		my $len = _progLen($prog);

		return {
			title => $prog->{title},
			$prog->{hosts} ? ( artist => $prog->{hosts} ) : (),
			$desc ? ( album => $desc ) : (),
			cover => $progimg || Plugins::RadioHelsinki::API::LOGO,
			icon  => $progimg || Plugins::RadioHelsinki::API::LOGO,
			$len ? ( duration => $len ) : (),
		};
	}

	return _defaultMeta();
}

# ---------------------------------------------------------------------------
# The poll loop
# ---------------------------------------------------------------------------

sub fetchLive {
	my ( $client, $url ) = @_;

	# Stop condition: the client has moved off the live stream (or stopped).
	# Resume re-seeds through the provider.
	my $playing = Slim::Player::Playlist::url($client) || '';
	unless ( $playing =~ $liveRE && ( $client->isPlaying || $client->isPaused ) ) {
		$fetching = 0;
		return;
	}

	$fetching = time();

	Slim::Networking::SimpleAsyncHTTP->new(
		\&_gotFeed,
		\&_feedError,
		{ client => $client, url => $url, timeout => FEED_TIMEOUT, cache => 0 },
	)->get(
		Plugins::RadioHelsinki::API::DJONLINE . '?dt=' . time() . '000_0',
		'User-Agent' => BROWSER_UA,
		'Accept'     => 'application/json, text/javascript, */*; q=0.01',
		'Referer'    => 'https://www.radiohelsinki.fi/',
	);
}

sub _rearm {
	my ( $client, $url ) = @_;

	$fetching = 0;

	Slim::Utils::Timers::killTimers( $client, \&fetchLive );
	Slim::Utils::Timers::setTimer( $client, time() + _pollInterval(), \&fetchLive, $url );
}

sub _feedError {
	my $http = shift;

	# The feed's origin 502s / truncates in short bursts at exactly the song
	# boundaries (it regenerates the file then); keep the last state and keep
	# polling at full cadence — backing off here is what costs the update.
	main::DEBUGLOG && $log->is_debug && $log->debug( 'live feed error: ' . ( $http->error || '?' ) );

	_rearm( $http->params('client'), $http->params('url') );
}

sub _gotFeed {
	my $http   = shift;
	my $client = $http->params('client');

	# The whole body is fenced: a die anywhere here would skip _rearm and
	# kill the loop for good.
	eval {
		my $doc = eval { from_json( $http->content ) };

		if ( ref $doc eq 'HASH' ) {
			my $next = {
				at   => time(),
				song => _pickSong($doc),
				prog => Plugins::RadioHelsinki::API::_parseCurrentProgram($doc) || $live->{prog},
			};

			_lookupSong( $client, $next->{song} ) if $next->{song};

			# A new song whose cover search is under way waits for its answer
			# (typically under a second; the search commits and repaints it).
			# Shown at once, it would go up with the programme cover and swap
			# to the album cover a moment later: two transitions on a cover
			# display. Held for one poll at most.
			if ( _awaitingCover( $next->{song} ) && !_sameSong( $live->{song}, $next->{song} ) ) {
				$held = $next;
				$live->{at} = time();    # the loop is alive: no provider restart
			}
			else {
				$held = undef;
				$live = $next;
				_push($client);
			}
		}
		# Unparseable body: same boundary-burst story as _feedError.
	};
	$log->error("live feed processing failed: $@") if $@;

	_rearm( $client, $http->params('url') );
}

# The newest played row, while its window is still current: from its logged
# start time until its nominal length plus GRACE. The station's DJ log is the
# only signal there is — after the window lapses (talk, or nobody logging)
# the display falls back to the programme. Real lengths throughout: no upper
# cap, so long mixes keep their song display.
sub _pickSong {
	my $doc = shift;

	my ($row) = grep { ref $_ eq 'HASH' } @{ ref $doc->{last_playing} eq 'ARRAY' ? $doc->{last_playing} : [] };

	return undef unless $row && $row->{_start} && $row->{_start} =~ /^\d+$/;

	my $title  = Plugins::RadioHelsinki::API::_clean( $row->{song}   || $row->{song_fi}   || '' );
	my $artist = Plugins::RadioHelsinki::API::_clean( $row->{artist} || $row->{artist_fi} || '' );

	return undef unless length $title;

	my $len = 0;
	if ( ( $row->{length} || '' ) =~ /^(?:(\d+):)?(\d+):(\d+)$/ ) {
		$len = ( $1 || 0 ) * 3600 + $2 * 60 + $3;
	}

	my $elapsed = time() - $row->{_start};
	return undef if $elapsed < -_pollInterval() || $elapsed > $len + _songGrace();

	my $song = {
		title  => $title,
		artist => $artist,
		album  => Plugins::RadioHelsinki::API::_clean( $row->{album} || '' ),
		start  => $row->{_start},
		len    => $len,
	};

	# Album + artwork from an earlier lookup of the same song, if any.
	if ( my $hit = $metacache->get( _songKey($song) ) ) {
		$song->{album} ||= $hit->{album} || '';
		$song->{cover} = $hit->{art} if $hit->{art};
	}

	return $song;
}

# ---------------------------------------------------------------------------
# Cover art
# ---------------------------------------------------------------------------

# Slim::Utils::DbCache MD5s every key, and Digest::MD5 dies on characters
# above U+00FF ("Wide character in subroutine entry"): a single Japanese or
# Cyrillic song title used to kill feed processing on every poll for the
# whole length of the song. Keys go in as UTF-8 bytes, whether or not the
# string arrived flagged as characters.
sub _cacheKey {
	my $key = shift;
	utf8::encode($key);
	return $key;
}

# song2_: the older itunes_ entries were written before the artist check
# below and may name the wrong song, so they are left to expire.
sub _songKey { _cacheKey( 'song2_' . lc( $_[0]->{artist} || '' ) . '|' . lc( $_[0]->{title} ) ) }

# Letters and digits only, lowercased, accents dropped, '&' read as 'and':
# "The War On Drugs" = "The War on Drugs", "Nilufer" = "Nilüfer".
sub _norm {
	my $s = Unicode::Normalize::NFD( lc( shift // '' ) );
	$s =~ s/\p{Mn}//g;
	$s =~ s/&/and/g;
	$s =~ s/[^\p{L}\p{N}]+//g;
	return $s;
}

# The first credited name: "X feat. Y", "X & Y", "X, Y", "X x Y" -> "X".
sub _firstCredit {
	my $s = shift // '';
	$s =~ s/\s*(?:,|&|\+|\/|\bfeat\b\.?|\bft\b\.?|\bfeaturing\b|\bwith\b|\bx\b|\band\b|\bja\b).*//i;
	return $s;
}

sub _primaryArtist { _norm( _firstCredit(shift) ) }

# Either string contains the other (titles: "Kunnon suomalainen" is in
# "Kunnon suomalainen - Okie from Muskogee"). Very short strings must match
# exactly, or "A" would be found in everything.
sub _overlaps {
	my ( $x, $y ) = @_;

	return 0 unless length $x && length $y;
	return $x eq $y if length $x < 3 || length $y < 3;
	return index( $x, $y ) >= 0 || index( $y, $x ) >= 0;
}

# Name words as a set, joiners dropped: "BROWN JAMES" (archive style,
# surname first) = "James Brown", "BRAGG BILLY & WILCO" = "Billy Bragg & Wilco".
sub _nameWords {
	my $s = Unicode::Normalize::NFD( lc( shift // '' ) );
	$s =~ s/\p{Mn}//g;
	my %w = map { $_ => 1 } grep { length && !/^(?:and|ja|feat|ft|featuring|with|the)$/ } split /[^\p{L}\p{N}]+/, $s;
	return \%w;
}

# Every word of $part is in $whole.
sub _wordsIn {
	my ( $part, $whole ) = @_;
	return !grep { !$whole->{$_} } keys %$part;
}

sub _sameArtist {
	my ( $ours, $theirs ) = @_;

	my ( $no, $nt ) = ( _norm($ours), _norm($theirs) );
	return 0 unless length $no && length $nt;
	return 1 if $no eq $nt;

	# Same first credit: "Mura Masa feat. Bonzai" = "Mura Masa",
	# "Anki" = "Anki & Cumulus".
	my ( $po, $pt ) = ( _primaryArtist($ours), _primaryArtist($theirs) );
	return 1 if length $po && length $pt && ( $po eq $pt || $po eq $nt || $no eq $pt );

	# Same words in another order, or one credit inside the other. Two words
	# at least: "James" is not "James Blake". (Plain substrings were looser
	# still: "Sia" is inside "Asian Dub Foundation".)
	my ( $o, $t ) = ( _nameWords($ours), _nameWords($theirs) );

	return ( keys %$o >= 2 && _wordsIn( $o, $t ) ) || ( keys %$t >= 2 && _wordsIn( $t, $o ) );
}

# Edit distance, for near-identical titles ("Thing To Do" / "Things to Do").
sub _distance {
	my ( $x, $y ) = @_;

	my @prev = 0 .. length $y;
	for my $i ( 1 .. length $x ) {
		my @cur = ($i);
		for my $j ( 1 .. length $y ) {
			my $cost = substr( $x, $i - 1, 1 ) eq substr( $y, $j - 1, 1 ) ? 0 : 1;
			my $best = $prev[$j] + 1;
			$best = $cur[ $j - 1 ] + 1      if $cur[ $j - 1 ] + 1 < $best;
			$best = $prev[ $j - 1 ] + $cost if $prev[ $j - 1 ] + $cost < $best;
			push @cur, $best;
		}
		@prev = @cur;
	}

	return $prev[-1];
}

# One typo allowed from 6 letters, two from 12. Only ever applied to results
# whose artist already matched.
sub _nearTitle {
	my ( $x, $y ) = @_;

	my $len = length $x < length $y ? length $x : length $y;
	return 0 if $len < 6 || abs( length($x) - length($y) ) > 2;

	return _distance( $x, $y ) <= ( $len >= 12 ? 2 : 1 );
}

# iTunes ranks by popularity, not by who sings: a little-known artist's song
# comes back as some hit with a similar title ("Oliver Bentley - Lonely Life"
# as Alec Benjamin's "Let Me Down Slowly"), and that hit's album and cover
# were shown as ours. A result counts only when the artist matches and the
# song is the one logged, either as the track or inside the release name
# (a double single "Lonely Life / Come Take Me Home" lists the other side).
sub _bestResult {
	my ( $song, $results ) = @_;

	my $title = $song->{title};
	$title =~ s/$noise/ /g;
	$title = _norm($title);

	return undef unless length $title;

	my ( $near, $onRelease );

	for my $r ( grep { ref $_ eq 'HASH' } @{ $results || [] } ) {
		next unless _sameArtist( $song->{artist}, $r->{artistName} );

		my $track = $r->{trackName} // '';
		$track =~ s/$noise/ /g;
		$track = _norm($track);

		return $r if _overlaps( $track, $title );

		$near      ||= $r if _nearTitle( $track, $title );
		$onRelease ||= $r if _overlaps( _norm( $r->{collectionName} ), $title );
	}

	return $near || $onRelease;
}

# Guests only narrow the search: the store wants every word of the query in
# the result ("The Flaming Lips Feat. MGMT Worm Mountain" finds nothing).
sub _queryArtist {
	my $artist = shift // '';
	$artist =~ s/\s+(?:feat\.?|ft\.?|featuring)\s.*$//i;
	return _queryText($artist);
}

# Symbols the store's search chokes on ("brand new chanel$" finds nothing).
sub _queryText {
	my $text = shift // '';
	$text =~ s/[^\p{L}\p{N}\s'\x{2019}&.,:\-]+/ /g;
	$text =~ s/\s+/ /g;
	$text =~ s/^ | $//g;
	return $text;
}

# Search terms in the order tried: the whole credit, then the first credited
# name alone when there is more than one (a classical credit listing composer,
# soloists, conductor and orchestra never matches as a whole).
sub _searchTerms {
	my $song = shift;

	my $title = $song->{title};
	$title =~ s/$noise/ /g;
	$title = _queryText($title);

	my $artist = _queryArtist( $song->{artist} );
	my $first  = _queryText( _firstCredit($artist) );

	my @terms = ("$artist $title");
	push @terms, "$first $title" if length $first && lc $first ne lc $artist;

	return @terms;
}

# Where covers come from, tried in order: the iTunes FI store (whole credit,
# then the first name alone), then Deezer. Measured on 240 songs from the
# station's own tracklists: iTunes FI finds 82 %, Deezer finds a quarter of
# the rest; its plain search beats its artist:/track: fields by far.
# Results come back in one shape for _bestResult; covers at 600 px from both
# CDNs (both serve any size up to the original).
my %sources = (
	itunes => {
		url => sub {
			ITUNES . '?term=' . uri_escape_utf8(shift) . '&entity=song&limit=10&country=FI';
		},
		results => sub {
			my $doc = shift;
			return [] unless ref $doc->{results} eq 'ARRAY';
			return [ map {
				my $art = $_->{artworkUrl100} || '';
				$art =~ s/100x100bb/600x600bb/;
				{
					artistName     => $_->{artistName},
					trackName      => $_->{trackName},
					collectionName => $_->{collectionName},
					art            => $art,
				};
			} grep { ref $_ eq 'HASH' } @{ $doc->{results} } ];
		},
	},
	deezer => {
		url => sub {
			DEEZER . '?q=' . uri_escape_utf8(shift) . '&limit=10';
		},
		results => sub {
			my $doc = shift;
			die "deezer: quota or error\n" if $doc->{error};    # sent with HTTP 200
			return [] unless ref $doc->{data} eq 'ARRAY';
			return [ map {
				my $album = ref $_->{album}  eq 'HASH' ? $_->{album}  : {};
				my $by    = ref $_->{artist} eq 'HASH' ? $_->{artist} : {};
				my $art   = $album->{cover_xl} || '';
				$art =~ s{/1000x1000-}{/600x600-};
				{
					artistName     => $by->{name},
					trackName      => $_->{title},
					collectionName => $album->{title},
					art            => $art,
				};
			} grep { ref $_ eq 'HASH' } @{ $doc->{data} } ];
		},
	},
);

sub _searchSteps {
	my $song  = shift;
	my @terms = _searchTerms($song);
	return ( ( map { [ itunes => $_ ] } @terms ), [ deezer => $terms[0] ] );
}

my %lookups;    # song key -> epoch its search started

# One search chain per (artist, title) gives both the album name and the
# cover. Results, including misses, live in the persistent cache.
sub _lookupSong {
	my ( $client, $song ) = @_;

	return unless length( $song->{artist} || '' );
	return if $song->{cover};

	my $key = _songKey($song);

	# The feed is polled every few seconds: one search per song at a time
	# (a search whose callbacks never came back counts as lost, see FETCH_LOST).
	return if ( $lookups{$key} || 0 ) > Time::HiRes::time() - FETCH_LOST;
	return if $metacache->get($key);

	$lookups{$key} = Time::HiRes::time();
	_search( $client, $song, $key, [ _searchSteps($song) ], 0 );
}

sub _sameSong {
	my ( $x, $y ) = @_;
	return $x && $y && $x->{start} == $y->{start};
}

# A song without a cover whose search started less than one poll ago.
sub _awaitingCover {
	my $song = shift;

	return 0 unless $song && !$song->{cover};

	my $started = $lookups{ _songKey($song) } or return 0;
	return Time::HiRes::time() - $started < _pollInterval();
}

sub _search {
	my ( $client, $song, $key, $steps, $failed ) = @_;

	my ( $source, $term ) = @{ shift @$steps };
	my $src = $sources{$source};

	my $next = sub {
		my ( $r, $failedNow ) = @_;

		$failed ||= $failedNow;
		return _search( $client, $song, $key, $steps, $failed ) if !$r && @$steps;

		delete $lookups{$key};

		my $hit = { album => '', art => '' };
		if ($r) {
			$hit->{album} = $r->{collectionName} || '';
			$hit->{art}   = $r->{art}            || '';
		}

		# A failure anywhere in the chain may have hidden the song: retry
		# sooner than a clean miss, but never on every poll.
		my $ttl = ( $hit->{album} || $hit->{art} ) ? SONG_TTL : $failed ? FAIL_TTL : MISS_TTL;
		$metacache->set( $key, $hit, $ttl );

		# The song held back for this answer goes on air now.
		if ( $held && _sameSong( $held->{song}, $song ) ) {
			$live = $held;
			$held = undef;
		}

		# Still the same song on air? Enrich it and repaint.
		if ( _sameSong( $live->{song}, $song ) ) {
			$live->{song}->{album} ||= $hit->{album};
			$live->{song}->{cover} = $hit->{art} if $hit->{art};
			eval { _push($client) };
		}
	};

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;

			my $results = eval { $src->{results}->( from_json( $http->content ) ) };
			if ( !$results ) {
				main::DEBUGLOG && $log->is_debug && $log->debug("$source answer unusable: $@");
				return $next->( undef, 1 );
			}

			$next->( _bestResult( $song, $results ) );
		},
		sub {
			my $http = shift;
			main::DEBUGLOG && $log->is_debug && $log->debug( "$source error: " . ( $http->error || '?' ) );
			$next->( undef, 1 );
		},
		{ timeout => FEED_TIMEOUT, cache => 0 },
	)->get( $src->{url}->($term), 'User-Agent' => BROWSER_UA );
}

# Programme cover from the programme directory, upgraded to the full-size
# original when the CDN has one (the directory serves WordPress "-640x640"
# renditions; stripping the suffix usually reveals the original — checked
# once with a 1-byte ranged GET, remembered persistently).
sub _progImage {
	my $progid = shift;

	return undef unless $progid;

	my $prog = Plugins::RadioHelsinki::API::programById($progid) or return undef;
	my $img  = $prog->{img} or return undef;

	my $key = _cacheKey("fullres_$img");

	if ( my $best = $metacache->get($key) ) {
		return $best;
	}

	if ( $img =~ /^(.+)-\d+x\d+(\.\w+)$/ ) {
		my $candidate = "$1$2";

		# Serve the sized rendition until the check answers; the next repaint
		# picks the upgrade up from the cache.
		$metacache->set( $key, $img, '30 days' );

		Slim::Networking::SimpleAsyncHTTP->new(
			sub {
				my $http = shift;
				$metacache->set( $key, $candidate, '30 days' )
					if ( $http->code || 0 ) =~ /^20[06]$/;
			},
			sub {},
			{ timeout => FEED_TIMEOUT, cache => 0 },
		)->get( $candidate, 'User-Agent' => BROWSER_UA, 'Range' => 'bytes=0-0' );

		return $img;
	}

	$metacache->set( $key, $img, '30 days' );
	return $img;
}

# ---------------------------------------------------------------------------
# Push: make the new state visible without waiting for a UI poll
# ---------------------------------------------------------------------------

sub _push {
	my $client = shift;

	return unless $client;
	$client = $client->master;

	my $song = $client->playingSong or return;
	my $surl = $song->track ? $song->track->url : '';
	return unless $surl =~ $liveRE;

	my $meta = _meta();
	my $prog = $live->{prog};

	# The station line: channel name plus the programme — never a copy of the
	# track title.
	my $progline = 'Radio Helsinki'
		. ( $prog
			? " \x{2013} $prog->{title}" . ( $prog->{hosts} ? " / $prog->{hosts}" : '' )
			: '' );

	my $sig = join "\0", refaddr($song), map { $_ // '' }
		@{$meta}{qw(title artist album cover duration)}, $progline;

	my $signew = ( $lastPush{ $client->id } || '' ) ne $sig;
	$lastPush{ $client->id } = $sig;

	# Progress bar: the song's real position and length, or — between songs —
	# the position within the programme's time slot. Displayed elapsed is the
	# player's stream elapsed plus the offset. Re-applied on EVERY cycle, not
	# just on change: the core stream-open path resets the Song's startOffset
	# (and can land after our first push — the stream is still connecting when
	# the provider seeds the loop), and recomputing also corrects clock drift.
	my $delay = _listenDelay();

	if ( my $s = $live->{song} ) {
		$song->duration( $s->{len} || 0 );

		$song->startOffset( ( time() - $delay - $s->{start} ) - $client->songElapsedSeconds )
			if $s->{len};
	}
	elsif ( $prog && _progLen($prog) ) {
		$song->duration( _progLen($prog) );
		$song->startOffset( ( time() - $delay - $prog->{begin} ) - $client->songElapsedSeconds );
	}
	else {
		$song->duration(0);
	}

	# Same story for the station line: stream connect overwrites it with the
	# icy-name header, so assert it whenever the observed value differs.
	# Clientless on purpose: with a client this would also fire a
	# 'playlist newsong' notification per update (Slim::Music::Info:535).
	my $titlefix = ( Slim::Music::Info::getCurrentTitle( $client, $surl ) || '' ) ne $progline;
	Slim::Music::Info::setCurrentTitle( $surl, $progline ) if $titlefix;

	return unless $signew || $titlefix;

	$song->pluginData( wmaMeta => {
		artist => $meta->{artist},
		album  => $meta->{album},
		title  => $meta->{title},
		cover  => $meta->{cover},
	} );

	$client->currentPlaylistUpdateTime( Time::HiRes::time() );

	Slim::Control::Request::notifyFromArray( $client, ['newmetadata'] );

	main::DEBUGLOG && $log->is_debug && $log->debug(
		'live push: ' . ( $meta->{artist} ? "$meta->{artist} - " : '' ) . ( $meta->{title} || '' ) );
}

1;
