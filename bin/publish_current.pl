#!/usr/bin/perl
# Publishes the current 15-minute purchase and feed-in price (CHF/kWh) to MQTT
# as plain numbers on two retained topics. Run every 15 minutes by the
# plugin's cron.15min job; reads only the stored prices (no EKZ request).
use strict;
use warnings;
use LoxBerry::System;
use LoxBerry::Log;

our ($lbpdatadir, $lbphtmlauthdir, $lbplogdir);

require "$lbphtmlauthdir/common.pl";

my $log = eval {
  LoxBerry::Log->new(
    name      => 'current',
    filename  => "$lbplogdir/fetch.log",
    append    => 1,
    loglevel  => 6,
    addtime   => 1,
    stderr    => 0,
    nosession => 1,
  );
};

my $cfg = eval { load_cfg() };
exit 0 unless $cfg && $cfg->{mqtt_enabled};

my $status = eval { publish_current_prices($cfg) } // "error: $@";
# Log only problems; a line every 15 minutes would flood fetch.log.
if ($status !~ /^published/) {
  eval { LOGWARN("current prices: $status"); 1; };
  print "$status\n" if -t STDOUT;
  exit 1;
}
print "$status\n" if -t STDOUT;
exit 0;
