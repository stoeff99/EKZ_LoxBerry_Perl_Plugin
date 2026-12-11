#!/usr/bin/perl
use strict;
use warnings;

use LoxBerry::System;
use CGI;
use File::Spec;
use FindBin;
require "$FindBin::Bin/common.pl";

our ($lbpdatadir, $lbpurl, $lbptemplatedir);

my $q = CGI->new;
print $q->header('text/plain; charset=utf-8');

my $cfg_path   = File::Spec->catfile($lbpdatadir, 'ekz_config.json');
my $cfg = eval { load_cfg() } // {};
# Same location the fetch uses (token_store_path or the plugin data dir)
my $tok_path = eval { tokens_path($cfg) } // File::Spec->catfile($lbpdatadir, 'tokens.json');

my $cfg_ok  = -f $cfg_path ? 'OK' : 'MISSING';
my $tok_ok   = -f $tok_path ? "present ($tok_path)" : "MISSING ($tok_path)";

print "health: OK\n";
print "config: $cfg_ok\n";
print "tokens: $tok_ok\n";
