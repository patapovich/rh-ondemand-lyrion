package LiveStubs;

# Stand-ins for the Lyrion modules RadioHelsinki/Live.pm uses, so its pure
# helpers can be loaded and exercised without a server. The cache stub hashes
# keys exactly like Slim::Utils::DbCache (Digest::MD5::md5_hex), so a key LMS
# would choke on fails here too.
#
#   use lib "$FindBin::Bin/lib";
#   use LiveStubs;    # then require RadioHelsinki/Live.pm

use strict;
use warnings;

use Digest::MD5 ();
use JSON::PP ();

BEGIN {
	for my $m (
		qw(JSON::XS::VersionOneAndTwo Slim::Control::Request Slim::Formats::RemoteMetadata
		Slim::Music::Info Slim::Networking::SimpleAsyncHTTP Slim::Player::Playlist
		Slim::Utils::Cache Slim::Utils::Log Slim::Utils::Prefs Slim::Utils::Timers
		Plugins::RadioHelsinki::API)
	) {
		( my $file = "$m.pm" ) =~ s{::}{/}g;
		$INC{$file} = __FILE__;
	}
}

sub main::DEBUGLOG { 0 }

package JSON::XS::VersionOneAndTwo {
	sub import {
		no strict 'refs';
		my $caller = caller;
		*{"${caller}::from_json"} = sub { JSON::PP->new->utf8->decode( $_[0] ) };
		*{"${caller}::to_json"}   = sub { JSON::PP->new->utf8->encode( $_[0] ) };
	}
}

package Slim::Utils::Log {
	sub import { no strict 'refs'; *{ caller() . '::logger' } = sub { bless {}, 'StubLog' } }
}

package StubLog {
	our $AUTOLOAD;
	sub AUTOLOAD { return 0 }
	sub DESTROY  { }
}

package Slim::Utils::Prefs {
	sub import { no strict 'refs'; *{ caller() . '::preferences' } = sub { bless {}, 'StubPrefs' } }
}

package StubPrefs {
	sub init { }
	sub get  { undef }
}

package Slim::Utils::Cache {
	our ( %store, %ttl );
	sub new { bless {}, shift }
	sub _k  { Digest::MD5::md5_hex( $_[0] ) }    # Slim::Utils::DbCache::_key
	sub get { $store{ _k( $_[1] ) } }
	sub set { $store{ _k( $_[1] ) } = $_[2]; $ttl{ _k( $_[1] ) } = $_[3] }
	sub ttl { $ttl{ _k( $_[1] ) } }
	sub clear { %store = %ttl = () }
}

package Slim::Utils::Timers {
	sub setTimer   { }
	sub killTimers { }
}

# A djonline.js answer for _gotFeed.
package LiveStubs::Feed {
	sub new     { my ( $class, $doc ) = @_; bless { content => JSON::PP->new->utf8->encode($doc) }, $class }
	sub content { $_[0]->{content} }
	sub params  { undef }
}

# Requests are queued, not sent: a test answers them with respond()/fail().
package Slim::Networking::SimpleAsyncHTTP {
	our @queue;
	sub new { my ( $class, $cb, $ecb, $opts ) = @_; bless { cb => $cb, ecb => $ecb }, $class }
	sub get { my ( $self, $url ) = @_; $self->{url} = $url; push @queue, $self; $self }
	sub url { $_[0]->{url} }
	sub respond { my ( $self, $body ) = @_; $self->{content} = $body; $self->{cb}->($self) }
	sub fail { my $self = shift; $self->{error} = 'stub failure'; $self->{ecb}->($self) }
	sub content { $_[0]->{content} }
	sub error   { $_[0]->{error} }
	sub params  { undef }
}

package Plugins::RadioHelsinki::API {
	use constant LOGO     => 'logo.jpg';
	use constant DJONLINE => 'https://example.invalid/djonline.js';
	sub _clean { my $t = shift // ''; $t =~ s/^\s+|\s+$//g; $t }
	sub _parseCurrentProgram { undef }
	sub programById { undef }
}

package LiveStubs;

sub load {
	my $root = shift;
	require "$root/RadioHelsinki/Live.pm";
	return 'Plugins::RadioHelsinki::Live';
}

1;
