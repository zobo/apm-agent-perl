use strict;
use warnings;
use Test::More;
use JSON qw(decode_json);
use lib '.';
use Apm;

local $ENV{ELASTIC_APM_TRANSACTION_SAMPLE_RATE};
delete $ENV{ELASTIC_APM_TRANSACTION_SAMPLE_RATE};

sub transaction {
    my ($agent) = @_;
    return decode_json( $agent->end_tx )->{transaction};
}

is( Apm->new({})->{transaction_sample_rate}, 1, 'default samples all transactions' );
$ENV{ELASTIC_APM_TRANSACTION_SAMPLE_RATE} = '0.5';
is( Apm->new({})->{transaction_sample_rate}, 0.5, 'environment rate' );
is( Apm->new({ transaction_sample_rate => 0 })->{transaction_sample_rate}, 0, 'constructor zero overrides environment' );
{
    local $SIG{__WARN__} = sub {};
    is( Apm->new({ transaction_sample_rate => 'invalid' })->{transaction_sample_rate}, 0.5, 'invalid constructor falls back to environment' );
    $ENV{ELASTIC_APM_TRANSACTION_SAMPLE_RATE} = '1.1';
    is( Apm->new({})->{transaction_sample_rate}, 1, 'invalid environment falls back to default' );
    $ENV{ELASTIC_APM_TRANSACTION_SAMPLE_RATE} = '-0.1';
    is( Apm->new({})->{transaction_sample_rate}, 1, 'negative rate is invalid' );
}
delete $ENV{ELASTIC_APM_TRANSACTION_SAMPLE_RATE};
is( Apm->new({ transaction_sample_rate => 0.00001 })->{transaction_sample_rate}, 0.0001, 'positive rate has minimum precision' );
is( Apm->new({ transaction_sample_rate => '1e-400' })->{transaction_sample_rate}, 0.0001, 'tiny positive rate has minimum precision' );
is( Apm->new({ transaction_sample_rate => 0.55555 })->{transaction_sample_rate}, 0.5556, 'rate rounded half up' );
is( Apm->new({ transaction_sample_rate => 0.55554 })->{transaction_sample_rate}, 0.5555, 'rate rounded down' );
is( Apm->new({ transaction_sample_rate => '0.00015' })->{transaction_sample_rate}, 0.0002, 'decimal halfway rate rounds up exactly' );

my $agent = Apm->new({ transaction_sample_rate => 0 });
$agent->start_tx( 'request', 'request' );
$agent->{tx}->{context}->{request} = { method => 'GET' };
my $span = $agent->start_span('outer');
$span->{context}->{db} = { statement => 'select 1' };
$agent->start_span('inner');
my $error = decode_json( $agent->make_error('failure') )->{error};
is( $error->{parent_id}, $agent->{tx}->{id}, 'unsampled error refers to transaction, not unrecorded span' );
my $tx = transaction($agent);
ok( !$tx->{sampled}, 'zero rate is unsampled' );
is( $tx->{sample_rate}, 0, 'unsampled transaction has zero sample rate' );
ok( !exists $tx->{context}, 'unsampled transaction omits context' );
is_deeply( $tx->{span_count}, { started => 0, dropped => 0 }, 'unsampled spans do not affect span counts' );
is( scalar( split /\n/, $agent->{events} ), 3, 'only error and transaction are recorded' );

$agent = Apm->new({ transaction_sample_rate => 1 });
$agent->start_tx( 'request', 'request' );
my $outer = $agent->start_span('outer');
my $inner = $agent->start_span('inner');
is( $inner->{parent_id}, $outer->{id}, 'sampled spans retain nesting' );
my $recorded = decode_json( $agent->end_span )->{span};
is( $recorded->{sample_rate}, 1, 'sampled span contains rate' );
$tx = transaction($agent);
ok( $tx->{sampled}, 'default full rate samples' );
is( $tx->{sample_rate}, 1, 'sampled transaction contains rate' );
is( $tx->{span_count}->{started}, 2, 'sampled spans counted' );

my $trace = '00-00112233445566778899aabbccddeeff-0011223344556677-';
$agent = Apm->new({ transaction_sample_rate => 0 });
$agent->start_tx( 'remote', 'request' );
$agent->parse_trace_header( $trace . '03', 'other=value,es=x:y;s:0.25' );
is( $agent->{tx}->{parent_id}, '0011223344556677', 'incoming parent retained' );
ok( $agent->{tx}->{sampled}, 'sampled bit honored even with other flags' );
is( $agent->{tx}->{sample_rate}, 0.25, 'incoming tracestate rate retained' );
$agent->start_span('remote span');
is( decode_json( $agent->end_span )->{span}->{sample_rate}, 0.25, 'incoming rate attached to span' );
is( transaction($agent)->{sample_rate}, 0.25, 'incoming rate attached to transaction' );

$agent = Apm->new({ transaction_sample_rate => 0 });
$agent->start_tx( 'remote', 'request' );
$agent->parse_trace_header( $trace . '01', 'es=k:hello world;s:0.5' );
is( transaction($agent)->{sample_rate}, 0.5, 'spaces in other tracestate attributes preserve rate' );

$agent = Apm->new({ transaction_sample_rate => 1 });
$agent->start_tx( 'remote', 'request' );
$agent->parse_trace_header( $trace . '00', 'es=s:0.5' );
$agent->start_span('suppressed');
$tx = transaction($agent);
ok( !$tx->{sampled}, 'incoming unsampled flag overrides local rate' );
is( $tx->{sample_rate}, 0, 'incoming unsampled transaction uses zero rate' );
is( scalar( split /\n/, $agent->{events} ), 2, 'incoming unsampled span suppressed' );

$agent = Apm->new({ transaction_sample_rate => 1 });
$agent->start_tx( 'remote', 'request' );
$agent->start_span('active span');
$agent->parse_trace_header( $trace . '00' );
$agent->end_span;
is( $agent->{events}, '', 'late unsampled decision suppresses an active span' );

for my $state ( undef, '', 'es=s:2', 'es=s:0.12345', 'other=s:0.2' ) {
    $agent = Apm->new({ transaction_sample_rate => 1 });
    $agent->start_tx( 'remote', 'request' );
    $agent->parse_trace_header( $trace . '01', $state );
    $agent->start_span('remote span');
    $recorded = decode_json( $agent->end_span )->{span};
    ok( !exists $recorded->{sample_rate}, 'missing or invalid tracestate omits span rate' );
    $tx = transaction($agent);
    ok( !exists $tx->{sample_rate}, 'missing or invalid tracestate omits transaction rate' );
}

$agent = Apm->new({ transaction_sample_rate => 1 });
$agent->start_tx( 'root', 'request' );
my $root_id = $agent->{tx}->{trace_id};
for my $invalid ( '', '00-' . ('0' x 32) . '-0011223344556677-00', '00-00112233445566778899aabbccddeeff-' . ('0' x 16) . '-00' ) {
    $agent->parse_trace_header($invalid);
    is( $agent->{tx}->{trace_id}, $root_id, 'invalid traceparent ignored' );
    ok( $agent->{tx}->{sampled}, 'invalid traceparent leaves decision unchanged' );
}

srand(1234);
$agent = Apm->new({ transaction_sample_rate => 0.5 });
my $sampled = 0;
for ( 1 .. 2000 ) {
    $agent->start_tx( 'root', 'request' );
    $sampled++ if $agent->{tx}->{sampled};
}
cmp_ok( $sampled, '>', 850, 'intermediate rate samples some transactions' );
cmp_ok( $sampled, '<', 1150, 'intermediate rate leaves some transactions unsampled' );

done_testing;
