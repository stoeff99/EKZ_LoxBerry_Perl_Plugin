#!/usr/bin/perl
# Rewrites the plugin's cron wrapper(s) from the saved settings.
# Called by postupgrade.sh: the settings are restored after an upgrade, but the
# cron wrapper is normally only written when Settings -> Save is pressed.
use strict;
use warnings;
use LoxBerry::System;

our ($lbpdatadir, $lbphtmlauthdir);

my $cfgfile = "$lbpdatadir/ekz_config.json";
unless (-f $cfgfile) {
  print "<INFO> No saved settings ($cfgfile) - cron schedule not changed.\n";
  exit 0;
}

require "$lbphtmlauthdir/common.pl";
my $cfg = eval { load_cfg() };
unless ($cfg) {
  print "<WARNING> Could not read settings: $@\n";
  exit 1;
}

my $schedule = $cfg->{fetch_schedule} // '';
if (update_cron_schedule($cfg)) {
  print "<OK> Fetch schedule restored (fetch_schedule=$schedule).\n";
  exit 0;
}
print "<WARNING> Fetch schedule not written (fetch_schedule='$schedule'). Open Settings and press Save.\n";
exit 1;
