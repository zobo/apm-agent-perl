#
# Copyright (C) 2023 Damjan Cvetko
#

package Apm;

use strict;
use warnings;

use POSIX;
use JSON;
use Time::HiRes qw(time);
use Data::Dumper;
use LWP::UserAgent;
use Math::BigFloat;

sub new {
    my ( $class, $args ) = @_;
    $args = $args || {};
    my $sample_rate;
    for my $value ( $args->{transaction_sample_rate}, $ENV{ELASTIC_APM_TRANSACTION_SAMPLE_RATE} ) {
        next unless defined $value;
        if ( !ref($value) && $value =~ /^\s*(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\s*$/ && $value >= 0 && $value <= 1 ) {
            $sample_rate = Math::BigFloat->new($value)->bmul(10000)->badd('0.5')->bfloor->bdiv(10000)->numify;
            my ($mantissa) = split /[eE]/, $value;
            $sample_rate = 0.0001 if $mantissa =~ /[1-9]/ && !$sample_rate;
            last;
        }
        warn "Invalid transaction sample rate; ignoring value\n";
    }
    $sample_rate = 1 unless defined $sample_rate;
    my $self = bless {
        service_name => $args->{name}
          || $ENV{ELASTIC_APM_SERVICE_NAME}
          || undef,
        service_version => $args->{version}
          || $ENV{ELASTIC_APM_SERVICE_VERSION}
          || undef,
        service_env => $args->{env}
          || $ENV{ELASTIC_APM_ENVIRONMENT}
          || $ENV{ENVIRONMENT}
          || undef,
        hostname => $args->{hostname} || $ENV{ELASTIC_APM_HOSTNAME}   || undef,
        url      => $args->{url}      || $ENV{ELASTIC_APM_SERVER_URL} || undef,
        meta     => '',
        events   => '',
        spans    => [],
        transaction_sample_rate => $sample_rate,
    }, $class;

}

# https://github.com/elastic/apm-server/blob/72d58a75c8d155bfcfbd3db3ccf2d1ead56b2e64/docs/spec/v2/metadata.json

sub make_meta {
    my $self = shift;

    my ( $sysname, $nodename, $release, $version, $machine ) = POSIX::uname();

    my $meta = {
        metadata => {
            service => {
                name        => $self->{service_name},
                version     => $self->{service_version},
                environment => $self->{service_env},
                agent       => {
                    name    => "monotek-apm-perl",
                    version => "0.1",
                },
                language => {
                    name    => "perl",
                    version => "$^V",
                },
            },
            process => {
                pid => $$,
            },
            system => {
                hostname => $self->{hostname} ? $self->{hostname} : $nodename,
                architecture => $machine,
                platform     => $sysname,
            }
        },
    };
    $self->{meta} = encode_json $meta;
}

sub make_id {
    my ($count) = @_;

    my $id = "";
    $id .= [ '0' .. '9', 'a' .. 'f' ]->[ rand 16 ] for 1 .. $count;
    return $id;
}

sub parse_trace_header {
    my ( $self, $d, $tracestate ) = @_;

    # $d = "00-00112233445566778899aabbccddeeff-0011223344556677-00";
    if ( defined $d && $d =~ /^00-([a-f0-9]{32})-([a-f0-9]{16})-([a-f0-9]{2})$/ &&
         $1 ne '0' x 32 && $2 ne '0' x 16 ) {
        my ( $trace_id, $parent_id, $flags ) = ( $1, $2, $3 );
        ( $self->{tx}->{trace_id}, $self->{tx}->{parent_id} ) = ( $trace_id, $parent_id );
        $self->{tx}->{sampled} = hex($flags) & 1 ? JSON::true : JSON::false;
        delete $self->{tx}->{sample_rate};
        if ( defined $tracestate ) {
            for my $entry ( split /,/, $tracestate ) {
                next unless $entry =~ /^\s*es=([\x20-\x3c\x3e-\x7e]+?)\s*$/;
                my $value = $1;
                last if length($value) > 256;
                for my $attribute ( split /;/, $value ) {
                    if ( $attribute =~ /^s:(0(?:\.\d{1,4})?|1(?:\.0{1,4})?)$/ ) {
                        $self->{tx}->{sample_rate} = 0 + $1;
                        last;
                    }
                }
                last;
            }
        }
    }
}

# https://github.com/elastic/apm-server/blob/72d58a75c8d155bfcfbd3db3ccf2d1ead56b2e64/docs/spec/v2/transaction.json

sub start_tx {
    my ( $self, $name, $type ) = @_;

    my $sample_rate = $self->{transaction_sample_rate};
    $self->{tx} = {
        id         => make_id(16),
        parent_id  => undef,
        trace_id   => make_id(32),
        name       => substr( $name, 0, 1024 ),
        type       => substr( $type, 0, 1024 ),
        timestamp  => int( time * 1000000 ),
        span_count => { started => 0, dropped => 0 },
        context    => {},
        sampled    => rand() < $sample_rate ? JSON::true : JSON::false,
        sample_rate => $sample_rate,
    };
}

sub end_tx {
    my ($self) = @_;

    # finish spans
    while ( @{ $self->{spans} } ) {
        $self->end_span;
    }

    $self->{tx}->{duration} =
      ( int( time * 1000000 ) - $self->{tx}->{timestamp} ) / 1000;

    my %transaction = %{ $self->{tx} };
    if ( !$transaction{sampled} ) {
        delete $transaction{context};
        $transaction{sample_rate} = 0;
    }
    my $json = encode_json { transaction => \%transaction };

    $self->{events} .= "\n" . $json;
    return $json;
}

# https://github.com/elastic/apm-server/blob/72d58a75c8d155bfcfbd3db3ccf2d1ead56b2e64/docs/spec/v2/span.json

sub start_span {
    my ( $self, $name, $type ) = @_;
    $type = $type || "custom";

    my $span = {
        id        => make_id(16),
        parent_id => (
            scalar @{ $self->{spans} }
            ? $self->{spans}[0]->{id}
            : $self->{tx}->{id}
        ),
        trace_id  => $self->{tx}->{trace_id},
        name      => substr( $name, 0, 1024 ),
        type      => substr( $type, 0, 1024 ),
        timestamp => int( time * 1000000 ),
        track     => $self->{tx}->{sampled} && $self->{tx}->{span_count}->{started} < 100,

    };

    if ( $self->{tx}->{sampled} ) {
        $self->{tx}->{span_count}->{started}++;
        $self->{tx}->{span_count}->{dropped} += $span->{track} ? 0 : 1;
        $span->{sample_rate} = $self->{tx}->{sample_rate}
          if exists $self->{tx}->{sample_rate};
    }

    unshift( @{ $self->{spans} }, $span );

    return $span;
}

sub end_span {
    my ($self) = @_;

    if ( @{ $self->{spans} } ) {

        my $span = shift( @{ $self->{spans} } );
        $span->{duration} =
          ( int( time * 1000000 ) - $span->{timestamp} ) / 1000;

        if ( $span->{track} && $self->{tx}->{sampled} ) {
            delete $span->{track};

            my $json = encode_json { span => $span };

            $self->{events} .= "\n" . $json;
            return $json;
        }
    }

    # broken

}

# https://github.com/elastic/apm-server/blob/72d58a75c8d155bfcfbd3db3ccf2d1ead56b2e64/docs/spec/v2/error.json

sub make_error {
    my ( $self, $message ) = @_;

    $message =~ s/^\s+|\s+$//g;

    my $error_id = make_id(32);
    my ( $trace_id, $parent_id, $transaction_id ) = ( undef, undef, undef );
    if ( $self->{tx} ) {
        $trace_id  = $self->{tx}->{trace_id};
        $parent_id = (
            @{ $self->{spans} } && $self->{tx}->{sampled}
            ? $self->{spans}[0]->{id}
            : $self->{tx}->{id}
        );
        $transaction_id = $self->{tx}->{id};
    }

    my @stack = $self->get_stack;
    my $error = {
        error => {
            id             => $error_id,
            parent_id      => $parent_id,
            trace_id       => $trace_id,
            transaction_id => $transaction_id,

            timestamp => int( time * 1000000 ),

            # context => { },
            # culprit => { },
            exception => {
                message    => $message,
                stacktrace => \@stack,
            },

            # log => { },
        },
    };

    my $json = encode_json $error;

    $self->{events} .= "\n" . $json;

    return $json;
}

sub get_stack {
    my ($self) = @_;
    my @stack;

    my $deepness = 0;
    while ( my ( $package, $file, $line ) = caller( $deepness++ ) ) {
        push @stack, { filename => $file, lineno => $line, module => $package };
    }

    return @stack;
}

sub send {
    my $self = shift;

    if ( !$self->{service_name} ) {

        # not configured
        return;
    }

    my $url = $self->{url} ? $self->{url} : 'http://127.0.0.1:8200';

    my $req = HTTP::Request->new( 'POST', $url . '/intake/v2/events' );
    $req->header( 'Content-Type' => 'application/x-ndjson' );
    $req->header( 'User-Agent'   => 'elasticapm-perl/1.0' );
    $req->header( 'Accept'       => 'application/json' );
    $req->content( $self->{meta} . $self->{events} );

    #debug "\n";
    #debug Dumper($req);

    my $lwp = LWP::UserAgent->new( timeout => 3 );
    my $ret = $lwp->request($req);

    #debug Dumper($ret);
    #debug Dumper(%ENV);
}

1;

__END__

=pod

=encoding UTF-8

=head1 NAME

Apm - Extremely simple Elastic APM Agent for PERL

=head1 VERISON

version 0.1

=head1 SYNOPSIS

 use Apm;

 my $apm = Apm->new({});
 $apm->make_meta;
 $apm->start_tx("TX NAME", "request");
 $apm->start_span("span1");
 $apm->start_span("span2", "db.mysql");
 $apm->end_span;
 $apm->make_error("Error Text");
 $apm->end_span;
 $apm->end_tx;
 $apm->send;

=head1 DESCRIPTION

This module is a implementation of a very simple Elastic APM Agent for PERL.
It support configuration over ENV or constructor object values. It can create one
transaction and multiple spans, where nesting of spans is doens automatically.

=head1 METHODS

=over

=item Apm<new>

Creates a new Apm agent instance. It configures the agent from $ENV or the optional $options object.

 my $apm = Apm->new({
     # Optional
     service_name    => # Name of the service reported, $ENV{ELASTIC_APM_SERVICE_NAME}
     service_version => # Version of service reported, $ENV{ELASTIC_APM_SERVICE_VERSION}
     service_env     => # Service environment reported, $ENV{ELASTIC_APM_ENVIRONMENT}, $ENV{ENVIRONMENT}
     hostname        => # Hostname reported, $ENV{ELASTIC_APM_HOSTNAME}, POSIX::uname()->nodename
     url             => # APM ingest URL, $ENV{ELASTIC_APM_SERVER_URL}
     transaction_sample_rate => # Sampling probability from 0 to 1, $ENV{ELASTIC_APM_TRANSACTION_SAMPLE_RATE}, default 1
 });

=item Apm<make_meta>

 $apm->make_meta;

Constructs the metadata object that will be sent to APM ingest. The method uses the provided configuration
and POSIX::uname() to fill the stucture.

See https://github.com/elastic/apm-server/blob/72d58a75c8d155bfcfbd3db3ccf2d1ead56b2e64/docs/spec/v2/metadata.json

=item Apm<start_tx>($name, $type)

Creates a new transaction with $name and $type.

See https://github.com/elastic/apm-server/blob/72d58a75c8d155bfcfbd3db3ccf2d1ead56b2e64/docs/spec/v2/transaction.json

 $apm->start_tx("transaction name", "request");

=item Apm<parse_trace_header>($d, $tracestate)

Parses the distributed tracing header and optional tracestate, inheriting the
upstream sampling decision and rate. Call after start_tx and before start_span.

 $apm->parse_trace_header("00-00112233445566778899aabbccddeeff-0011223344556677-01", "es=s:0.5");

=item Apm<end_tx>

Finishes transaction and calcualtes duration.

 $apm->end_tx;

=item Apm<start_span>($name, $type)

Creates a new span. Should be called after start_tx. If a span is already active the current span is
referenced as its parent.

See https://github.com/elastic/apm-server/blob/72d58a75c8d155bfcfbd3db3ccf2d1ead56b2e64/docs/spec/v2/span.json

 $apm->start_span("span 1", "db.mysql");

=item Apm<end_span>

Finishes current span and calculates the duration.

 $apm->end_span;

=item Apm<make_error>($message)

Creates an error structure. If a span is already active, the error will refernece it as its parent.
A Stack trace is also created.

See https://github.com/elastic/apm-server/blob/72d58a75c8d155bfcfbd3db3ccf2d1ead56b2e64/docs/spec/v2/error.json

 $apm->make_error("Error Message");

=item Apm<send>

Sends the accumulated objects to APM ingest.

=back
