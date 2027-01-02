#!/usr/bin/perl
use strict;
use warnings;

use LoxBerry::System;
use LoxBerry::Log;
use JSON::PP;
use LWP::UserAgent;
use HTTP::Request::Common qw(POST);
use Time::Piece;
use File::Spec;
use File::Path qw(make_path);
use FindBin;
use URI::Escape qw(uri_escape_utf8);

# --------------------------
# Constants
# --------------------------
use constant {
  # Token management
  TOKEN_EXPIRY_BUFFER_SEC    => 30,     # Buffer before token expiry to trigger refresh
  TOKEN_DEFAULT_EXPIRES_SEC  => 300,    # Default token lifetime if not specified by server
  
  # HTTP settings
  HTTP_TIMEOUT_SEC           => 30,     # HTTP request timeout
  HTTP_RETRY_BASE_SLEEP_SEC  => 1,      # Base sleep duration between retries
  HTTP_RETRY_BACKOFF_FACTOR  => 2,      # Exponential backoff multiplier
  
  # Time windows
  WINDOW_END_OFFSET_SEC      => (24*3600 - 1),  # Offset for end of day window (23:59:59)
  GRACE_PERIOD_DEFAULT_MIN   => 5,      # Default grace period at 18:00 for next-day fetch
  HOUR_ROUNDING_THRESHOLD_MIN => 58,    # Minute threshold for rounding to next hour
  COMPUTE_CRON_MINUTE        => 59,     # Minute when compute cron job runs
  
  # Thresholds
  INTEGRATED_NONZERO_THRESHOLD => 0.90, # Threshold for integrated tariff validity check
  REGIONAL_FEE_FALLBACK_KWH    => 0.0016, # Fallback regional fee in CHF/kWh
  
  # Logging and archival
  EVENT_LOG_RETENTION_DAYS   => 14,     # Days to retain event logs
  RAW_LOG_RETENTION_DAYS     => 7,      # Days to retain raw API response logs
  FETCH_RECORDS_RING_SIZE    => 10,     # Number of fetch records to keep in ring buffer
  INFLUX_WRITE_TIMEOUT_SEC   => 20,     # Timeout for InfluxDB writes
};

# Export constants for scripts that require this file
our $EVENT_LOG_RETENTION_DAYS        = EVENT_LOG_RETENTION_DAYS;
our $GRACE_PERIOD_DEFAULT_MIN        = GRACE_PERIOD_DEFAULT_MIN;
our $INTEGRATED_NONZERO_THRESHOLD    = INTEGRATED_NONZERO_THRESHOLD;
our $REGIONAL_FEE_FALLBACK_KWH       = REGIONAL_FEE_FALLBACK_KWH;
our $RAW_LOG_RETENTION_DAYS          = RAW_LOG_RETENTION_DAYS;
our $FETCH_RECORDS_RING_SIZE         = FETCH_RECORDS_RING_SIZE;
our $INFLUX_WRITE_TIMEOUT_SEC        = INFLUX_WRITE_TIMEOUT_SEC;
our $TOKEN_EXPIRY_BUFFER_SEC         = TOKEN_EXPIRY_BUFFER_SEC;
our $TOKEN_DEFAULT_EXPIRES_SEC       = TOKEN_DEFAULT_EXPIRES_SEC;
our $HTTP_TIMEOUT_SEC                = HTTP_TIMEOUT_SEC;
our $HTTP_RETRY_BASE_SLEEP_SEC       = HTTP_RETRY_BASE_SLEEP_SEC;
our $HTTP_RETRY_BACKOFF_FACTOR       = HTTP_RETRY_BACKOFF_FACTOR;
our $WINDOW_END_OFFSET_SEC           = WINDOW_END_OFFSET_SEC;
our $HOUR_ROUNDING_THRESHOLD_MIN     = HOUR_ROUNDING_THRESHOLD_MIN;
our $COMPUTE_CRON_MINUTE             = COMPUTE_CRON_MINUTE;

# SDK globals under strict
our ($lbpdatadir, $lbpurl, $lbptemplatedir);

# Plugin data dir via SDK (no hard-coded paths)
my $LBPDATADIR = $lbpdatadir;

# Derive a base URL fallback if $lbpurl is not set
my $BASEURL = $lbpurl;
if (!$BASEURL) {
  my $path = $ENV{SCRIPT_NAME} // '';
  $path =~ s{/[^/]+$}{};
  $BASEURL = $path || '';
}

# --------------------------
# Logging helper (uses LoxBerry::Log if available; falls back to data-dir file)
# --------------------------
sub _lb_log {
  my ($level, $msg) = @_;
  $level ||= 'INF';
  $msg   ||= '';
  my $ok = eval {
    if ($level eq 'ERR') { LOGERR $msg }
    elsif ($level eq 'DEB') { LOGDEB $msg }
    else { LOGINF $msg }
    1;
  };
  return if $ok;

  # Fallback to data-dir fetch.log
  my $logfile = File::Spec->catfile($LBPDATADIR || '/opt/loxberry/data', 'fetch.log');
  if (open my $fh, '>>', $logfile) {
    print $fh scalar(localtime) . " - $msg\n";
    close $fh;
  }
}


# --------------------------
# Config loading
# --------------------------
sub _read_json_file {
  my ($path) = @_;
  open my $fh, '<', $path or die "Cannot read $path: $!";
  local $/ = undef;
  my $raw = <$fh>;
  close $fh;
  my $data = decode_json($raw);
  die "Invalid JSON in $path" unless ref $data eq 'HASH';
  return $data;
}

sub _shipped_default_cfg_path {
  # common.pl is in webfrontend/htmlauth; shipped defaults are at ../../config/ekz_config.json
  return File::Spec->catfile($FindBin::Bin, '../../config/ekz_config.json');
}

sub load_cfg {
  my $runtime = File::Spec->catfile($LBPDATADIR, 'ekz_config.json');
  my $cfg;

  if (-f $runtime) {
    $cfg = _read_json_file($runtime);
  } else {
    my $shipped = _shipped_default_cfg_path();
    die "Default config not found: $shipped" unless -f $shipped;
    $cfg = _read_json_file($shipped);
  }

  # Minimal runtime fallback: compute redirect_uri if missing
  if (!defined $cfg->{redirect_uri} || $cfg->{redirect_uri} eq '') {
    $cfg->{redirect_uri} = ($BASEURL ? "$BASEURL/callback.cgi" : '');
  }

  # Validate required keys exist in JSON
  for my $k (qw/auth_server_base realm client_id api_base ems_instance_id scope response_mode timezone/) {
    die "Missing cfg key: $k" unless defined $cfg->{$k};
  }

  return $cfg;
}

# --------------------------
# Centralized JSON File I/O
# --------------------------

sub read_json_file {
  my ($path, $opts) = @_;
  $opts //= {};
  
  my $default = $opts->{default};
  my $silent = $opts->{silent} // 0;
  
  unless (-f $path) {
    return $default if defined $default;
    _lb_log('ERR', "JSON file not found: $path") unless $silent;
    return undef;
  }
  
  my $ok = eval {
    open my $fh, '<', $path or die "Cannot open $path: $!";
    local $/ = undef;
    my $raw = <$fh>;
    close $fh;
    
    my $data = decode_json($raw);
    die "Invalid JSON in $path (not a hash)" unless ref $data eq 'HASH';
    return $data;
  };
  
  if ($@) {
    my $err = $@ || 'unknown error';
    return $default if defined $default;
    _lb_log('ERR', "Failed to read JSON from $path: $err") unless $silent;
    return undef;
  }
  
  return $ok;
}

sub write_json_file {
  my ($path, $data, $opts) = @_;
  $opts //= {};
  
  my $pretty = $opts->{pretty} // 1;
  my $canonical = $opts->{canonical} // 1;
  my $mode = $opts->{mode} // 0640;
  my $create_dirs = $opts->{create_dirs} // 1;
  
  return 0 unless defined $data && ref $data eq 'HASH';
  
  # Create parent directories if needed
  if ($create_dirs) {
    my ($vol, $dir, undef) = File::Spec->splitpath($path);
    if ($dir && !-d $dir) {
      eval { make_path($dir); 1 } or do {
        _lb_log('ERR', "Failed to create directory for $path: $@");
        return 0;
      };
    }
  }
  
  my $ok = eval {
    my $json = JSON::PP->new;
    $json->pretty(1) if $pretty;
    $json->canonical(1) if $canonical;
    
    open my $fh, '>', $path or die "Cannot write $path: $!";
    print $fh $json->encode($data);
    close $fh;
    
    chmod $mode, $path if $mode;
    1;
  };
  
  if ($@) {
    _lb_log('ERR', "Failed to write JSON to $path: $@");
    return 0;
  }
  
  return 1;
}

sub read_json_file_with_error {
  my ($path) = @_;
  
  unless (-f $path) {
    return (undef, { error => "not_found", message => "File not found: $path" });
  }
  
  my $data = eval {
    open my $fh, '<', $path or die "Cannot open $path: $!";
    local $/ = undef;
    my $raw = <$fh>;
    close $fh;
    
    my $d = decode_json($raw);
    die "Invalid JSON (not a hash)" unless ref $d eq 'HASH';
    return $d;
  };
  
  if ($@) {
    my $err = $@ || 'unknown error';
    if ($err =~ /Cannot open/) {
      return (undef, { error => "open_failed", message => "Cannot open $path: $err" });
    } else {
      return (undef, { error => "invalid_json", message => "Could not parse JSON: $err" });
    }
  }
  
  return ($data, undef);
}

# --------------------------
# MQTT publish helper with fallback for insecure password login
# --------------------------

# MQTT broker connection to use. By default the broker configured in LoxBerry
# (MQTT Gateway) is used, so host/user/password need not be entered in this plugin.
# Falls back to the plugin's own fields when switched off or not available.
# Returns { host, port, user, pass, source => 'loxberry'|'plugin', note }.
sub loxberry_mqtt_details {
  my $cd = eval {
    require LoxBerry::IO;
    LoxBerry::IO->can('mqtt_connectiondetails') ? LoxBerry::IO::mqtt_connectiondetails() : undef;
  };
  return undef unless $cd && ref($cd) eq 'HASH';
  my ($host, $port) = ($cd->{brokerhost}, $cd->{brokerport});
  if ((!defined $host || $host eq '') && defined $cd->{brokeraddress}) {
    ($host, $port) = split /:/, $cd->{brokeraddress}, 2;
  }
  return undef unless defined $host && $host ne '';
  return {
    host => $host,
    port => int($port || 1883),
    user => $cd->{brokeruser} // '',
    pass => $cd->{brokerpass} // '',
  };
}

sub mqtt_use_loxberry {
  my ($cfg) = @_;
  return exists $cfg->{mqtt_use_loxberry} ? ($cfg->{mqtt_use_loxberry} ? 1 : 0) : 1;   # default: on
}

sub mqtt_connection {
  my ($cfg) = @_;
  if (mqtt_use_loxberry($cfg)) {
    my $lb = loxberry_mqtt_details();
    return { %$lb, source => 'loxberry', note => '' } if $lb;
  }
  return {
    host   => $cfg->{mqtt_host} || 'localhost',
    port   => int($cfg->{mqtt_port} || 1883),
    user   => $cfg->{mqtt_username} // '',
    pass   => $cfg->{mqtt_password} // '',
    source => 'plugin',
    note   => (mqtt_use_loxberry($cfg) ? 'LoxBerry MQTT settings not available' : ''),
  };
}

sub publish_mqtt {
  my ($cfg, $topic, $payload, $opts) = @_;
  $opts //= {};
  
  my $retain      = $opts->{retain}      // 0;
  my $pre_encoded = $opts->{pre_encoded} // 0;

  return 1 unless $cfg && $cfg->{mqtt_enabled};
  return 1 unless $topic;

  my $conn = mqtt_connection($cfg);
  my $host = $conn->{host};
  my $port = $conn->{port};
  my $user = $conn->{user};
  my $pass = $conn->{pass};
  
  # Handle payload encoding based on pre_encoded flag
  my $msg = $pre_encoded ? $payload : (ref($payload) ? encode_json($payload) : $payload);

  my $ok = 1;
  my $used_cli_fallback = 0;

  my $try_net_mqtt_simple = sub {
    eval {
      require Net::MQTT::Simple;
      Net::MQTT::Simple->import();
      my $mqtt = Net::MQTT::Simple->new("$host:$port");

      # Only call login if credentials provided
      if (defined $user && $user ne '') {
        $mqtt->login($user, $pass // '');
      }

      # Net::MQTT::Simple doesn't directly support retain flag
      # So we need to use retain method or fall back to CLI
      if ($retain) {
        $mqtt->retain($topic => $msg);
      } else {
        $mqtt->publish($topic => $msg);
      }
      1;
    };
  };

  my $net_ok = $try_net_mqtt_simple->();

  if (!$net_ok) {
    my $err = $@ || 'unknown';

    # If credentials are set and Net::MQTT::Simple blocks insecure login,
    # or any other failure happened with creds, fallback to mosquitto_pub.
    if (defined $user && $user ne '') {
      $used_cli_fallback = 1;

      # Write payload to a PID-based temp file to avoid race conditions
      my $tmpfile = File::Spec->catfile($LBPDATADIR || '/tmp', "mqtt_payload_$$.json");
      eval {
        open my $tfh, '>', $tmpfile or die "Cannot write $tmpfile: $!";
        print $tfh $msg;
        close $tfh;
        1;
      } or do {
        $ok = 0;
        my $logfile = File::Spec->catfile($LBPDATADIR, 'fetch.log');
        if (open my $lf, '>>', $logfile) {
          print $lf scalar(localtime) . " - MQTT publish fallback failed: cannot write temp file ($@)\n";
          close $lf;
        }
        return $ok;
      };

      my @cmd = ('mosquitto_pub', '-h', $host, '-p', $port, '-t', $topic, '-f', $tmpfile);
      push @cmd, '-r' if $retain;  # Add retain flag if requested
      push @cmd, ('-u', $user, '-P', $pass // '') if $user ne '';

      my $rc = system(@cmd);
      my $exit = ($rc == -1) ? -1 : ($rc >> 8);

      unlink $tmpfile;

      if ($exit != 0) {
        $ok = 0;
        my $logfile = File::Spec->catfile($LBPDATADIR, 'fetch.log');
        if (open my $lf, '>>', $logfile) {
          # Do not log the command line: it contains the MQTT password
          print $lf scalar(localtime) . " - MQTT publish via mosquitto_pub failed (exit=$exit) host=$host port=$port topic=$topic\n";
          close $lf;
        }
      }
    } else {
      # Anonymous publish failed; log and return
      $ok = 0;
      my $logfile = File::Spec->catfile($LBPDATADIR, 'fetch.log');
      if (open my $lf, '>>', $logfile) {
        print $lf scalar(localtime) . " - MQTT publish failed via Net::MQTT::Simple: $err\n";
        close $lf;
      }
    }
  }

  if ($used_cli_fallback) {
    my $logfile = File::Spec->catfile($LBPDATADIR, 'fetch.log');
    if (open my $lf, '>>', $logfile) {
      print $lf scalar(localtime) . " - MQTT publish used mosquitto_pub fallback\n";
      close $lf;
    }
  }

  return $ok;
}

# --------------------------
# Misc helpers
# --------------------------
sub _randhex {
  my ($len) = @_;
  my @hex = ('0'..'9', 'a'..'f');
  my $out = '';
  for (1..($len||16)) { $out .= $hex[int(rand(@hex))]; }
  return $out;
}

sub same_calendar_day {
  my ($epoch1, $epoch2) = @_;
  my @t1 = localtime($epoch1);
  my @t2 = localtime($epoch2);
  return ($t1[3] == $t2[3] && $t1[4] == $t2[4] && $t1[5] == $t2[5]);
}

# --------------------------
# Tokens storage helpers
# --------------------------
sub tokens_path {
  my ($cfg) = @_;
  if ($cfg && $cfg->{token_store_path}) {
    my ($vol, $dir, undef) = File::Spec->splitpath($cfg->{token_store_path});
    make_path($dir) unless -d $dir;
    return $cfg->{token_store_path};
  }
  return File::Spec->catfile($LBPDATADIR, 'tokens.json');
}

sub load_tokens {
  my ($cfg) = @_;
  my $path = tokens_path($cfg);
  return {} unless -f $path;
  open my $fh, '<', $path or return {};
  local $/ = undef;
  my $raw = <$fh>; close $fh;
  my $tok = eval { decode_json($raw) } // {};
  return $tok;
}

sub save_tokens {
  my ($tok, $cfg) = @_;
  my $path = tokens_path($cfg);
  my ($vol, $dir, undef) = File::Spec->splitpath($path);
  make_path($dir) unless -d $dir;
  open my $fh, '>', $path or die "Cannot write $path: $!";
  print $fh encode_json($tok);
  close $fh;
  chmod 0640, $path;
}

# --------------------------
# Access token handling (refresh)
# Uses HTTP Basic auth for token endpoint
# --------------------------
sub ensure_access_token {
  my ($cfg) = @_;
  my $tok = load_tokens($cfg);

  if ($tok->{access_token} && $tok->{expires_at} && time() < ($tok->{expires_at} - TOKEN_EXPIRY_BUFFER_SEC)) {
    return $tok->{access_token};
  }
  unless ($tok->{refresh_token}) {
    die "No refresh_token; sign in via UI once (or include offline_access in scope).";
  }

  my $ua = LWP::UserAgent->new(timeout => HTTP_TIMEOUT_SEC);
  my $endpoint = $cfg->{auth_server_base} . "/realms/$cfg->{realm}/protocol/openid-connect/token";

  my $req = POST $endpoint, [
    grant_type    => 'refresh_token',
    refresh_token => $tok->{refresh_token},
  ];
  $req->authorization_basic($cfg->{client_id}, $cfg->{client_secret});

  my $res = $ua->request($req);
  die "Token refresh HTTP ".$res->code.": ".$res->decoded_content unless $res->is_success;

  my $j = decode_json($res->decoded_content);
  $tok->{access_token}  = $j->{access_token} // '';
  $tok->{refresh_token} = $j->{refresh_token} // $tok->{refresh_token};
  $tok->{expires_at}    = time() + int($j->{expires_in} // TOKEN_DEFAULT_EXPIRES_SEC);
  save_tokens($tok, $cfg);
  return $tok->{access_token};
}

# --------------------------
# HTTP GET with retries and URL-encoded query string
# --------------------------
sub get_json_with_retry {
  my ($url, $headers, $params, $attempts) = @_;
  $attempts = ($attempts && $attempts > 0) ? $attempts : 3;
  my $ua = LWP::UserAgent->new(timeout => HTTP_TIMEOUT_SEC);

  # URL-encode query parameters
  my $qs = '';
  if ($params && ref $params eq 'HASH' && keys %$params) {
    my @pairs = map {
      my $k = $_;
      my $v = defined $params->{$k} ? $params->{$k} : '';
      uri_escape_utf8($k) . '=' . uri_escape_utf8($v)
    } sort keys %$params;
    $qs = join '&', @pairs;
  }
  my $full_url = $qs ne '' ? "$url?$qs" : $url;

  my ($last_code, $last_body) = (undef, undef);

  for my $i (0..$attempts-1) {
    my $req = HTTP::Request->new(GET => $full_url);
    for my $k (keys %{$headers // {}}) {
      $req->header($k => $headers->{$k});
    }
    my $res = $ua->request($req);
    if ($res->is_success) {
      return decode_json($res->decoded_content);
    }
    $last_code = $res->code;
    $last_body = eval { $res->decoded_content } // '';
    sleep($i == 0 ? HTTP_RETRY_BASE_SLEEP_SEC : (HTTP_RETRY_BACKOFF_FACTOR**$i));
  }
  die "GET $full_url failed after $attempts attempts; last HTTP $last_code: $last_body";
}

# --------------------------
# Fetch Data Window
# --------------------------
sub _normalize_payload {
  my ($p) = @_;
  return {} unless defined $p && ref($p) eq 'HASH';

  # If API returned 'prices' (public format), map to 'rows'
  if (exists $p->{prices} && ref($p->{prices}) eq 'ARRAY' && (!exists $p->{rows} || ref($p->{rows}) ne 'ARRAY')) {
    $p->{rows} = $p->{prices};
  }

  # Ensure interval_count is present
  unless (defined $p->{interval_count}) {
    if (exists $p->{rows} && ref($p->{rows}) eq 'ARRAY') {
      $p->{interval_count} = scalar @{ $p->{rows} };
    } elsif (exists $p->{prices} && ref($p->{prices}) eq 'ARRAY') {
      $p->{interval_count} = scalar @{ $p->{prices} };
    } else {
      $p->{interval_count} = 0;
    }
  }

  return $p;
}

# Tariff name used for the public /tariffs fallback.
# EKZ retires 'integrated_400D' on 31.12.2026. From 2027 customers in the EKZ
# area must use their location cluster ('integrated_400D1'..'integrated_400D4',
# shown in the myEKZ portal); EKZ Einsiedeln keeps 'integrated_400D_E'.
# The cluster cannot be derived automatically, so we only warn loudly.
sub legacy_tariff_name_expired {
  my ($name, $start_iso) = @_;
  return 0 unless defined $name && $name eq 'integrated_400D';
  my ($year) = ($start_iso // '') =~ /^(\d{4})-/;
  return (defined $year && $year >= 2027) ? 1 : 0;
}

# Valid values of the 'tariff_cluster' setting (Settings -> EKZ tariff cluster)
our %TARIFF_CLUSTERS = (
  '1' => 'integrated_400D1',
  '2' => 'integrated_400D2',
  '3' => 'integrated_400D3',
  '4' => 'integrated_400D4',
  'E' => 'integrated_400D_E',   # EKZ Einsiedeln: no change in 2027
);

# Tariff name for the public /tariffs fallback for the window starting at $start_iso.
# With a cluster selected: 'integrated_400D' for dates before 2027 (the cluster
# tariffs only exist from 01.01.2027), the cluster's tariff from 2027 on.
# Without a cluster: the free-text 'fallback_tariff_name' (old behaviour).
sub effective_fallback_tariff_name {
  my ($cfg, $start_iso) = @_;
  my $cluster = $cfg->{tariff_cluster} // '';
  if ($cluster ne '' && exists $TARIFF_CLUSTERS{$cluster}) {
    return $TARIFF_CLUSTERS{$cluster} if $cluster eq 'E';
    my ($year) = ($start_iso // '') =~ /^(\d{4})-/;
    return (defined $year && $year < 2027) ? 'integrated_400D' : $TARIFF_CLUSTERS{$cluster};
  }
  my $name = $cfg->{fallback_tariff_name};
  $name = 'integrated_400D' if !defined $name || $name eq '';
  if (legacy_tariff_name_expired($name, $start_iso)) {
    my $msg = "fallback_tariff_name 'integrated_400D' is discontinued from 2027-01-01. "
            . "Select your tariff cluster (shown in myEKZ under Tarif -> 'Tarifgebiet 2027') "
            . "in the plugin settings.";
    eval { LOGWARN($msg); 1; } or warn "$msg\n";
  }
  return $name;
}

sub fetch_window {
  my ($cfg, $access, $start_iso, $end_iso) = @_;

  my %hdr = ( Authorization => "Bearer $access", accept => "application/json" );
  my $base    = $cfg->{api_base};
  my $logfile = File::Spec->catfile($LBPDATADIR, 'fetch.log');

  my $attempts = int($cfg->{retries} || 3);

  # Helper to log a message to fetch.log (best-effort)
  my $log = sub {
    my ($m) = @_;
    eval {
      if (open my $fh, '>>', $logfile) {
        print $fh scalar(localtime) . " - $m\n";
        close $fh;
      }
      1;
    };
  };

  my ($payload, $source);

  # 1) Try customerTariffs
  my $cust_params = {
    ems_instance_id => $cfg->{ems_instance_id},
    start_timestamp => $start_iso,
    end_timestamp   => $end_iso,
  };

  eval {
    $payload = get_json_with_retry("$base/customerTariffs", \%hdr, $cust_params, $attempts);
    $source  = 'customer';
    1;
  } or do {
    my $err = $@ || 'unknown error';
    $log->("customerTariffs failed: $err");
    $payload = undef;
    $source  = undef;
  };

  # Normalize if needed and return if rows present
  if (defined $payload && ref($payload) eq 'HASH') {
    $payload = _normalize_payload($payload);
    if ($payload->{rows} && ref($payload->{rows}) eq 'ARRAY' && @{ $payload->{rows} }) {
      $log->("customerTariffs: returned " . scalar(@{$payload->{rows}}) . " rows");
      return ($payload, 'customer');
    }
    $log->("customerTariffs returned empty rows (count=" . ($payload->{interval_count}//0) . "), falling back to public tariffs");
  }

  # 2) Try public /tariffs with fallback_tariff_name (if set)
  my $pub_payload;
  my $tariff_name = effective_fallback_tariff_name($cfg, $start_iso);

  if ($tariff_name ne '') {
    my $pub_params = {
      tariff_name     => $tariff_name,
      start_timestamp => $start_iso,
      end_timestamp   => $end_iso,
    };
    eval {
      $pub_payload = get_json_with_retry("$base/tariffs", \%hdr, $pub_params, $attempts);
      1;
    } or do {
      my $err = $@ || 'unknown error';
      $log->("public /tariffs (tariff_name=$tariff_name) failed: $err");
      $pub_payload = undef;
    };

    if (defined $pub_payload && ref($pub_payload) eq 'HASH') {
      $pub_payload = _normalize_payload($pub_payload);
      if ($pub_payload->{rows} && ref($pub_payload->{rows}) eq 'ARRAY' && @{ $pub_payload->{rows} }) {
        $log->("public /tariffs (tariff_name=$tariff_name): returned " . scalar(@{$pub_payload->{rows}}) . " rows");
        return ($pub_payload, 'public');
      }
      $log->("public /tariffs (tariff_name=$tariff_name) returned empty rows (count=" . ($pub_payload->{interval_count}//0) . ")");
    }
  } else {
    $log->("No fallback_tariff_name configured; skipping tariff_name-based public request");
  }

  # 3) Try public /tariffs without tariff_name (defaults)
  eval {
    $pub_payload = get_json_with_retry("$base/tariffs", \%hdr, { start_timestamp => $start_iso, end_timestamp => $end_iso }, $attempts);
    1;
  } or do {
    my $err = $@ || 'unknown error';
    $log->("public /tariffs (no tariff_name) failed: $err");
    $pub_payload = undef;
  };

  if (defined $pub_payload && ref($pub_payload) eq 'HASH') {
    $pub_payload = _normalize_payload($pub_payload);
    if ($pub_payload->{rows} && ref($pub_payload->{rows}) eq 'ARRAY' && @{ $pub_payload->{rows} }) {
      $log->("public /tariffs (no tariff_name): returned " . scalar(@{$pub_payload->{rows}}) . " rows");
      return ($pub_payload, 'public');
    }
    $log->("public /tariffs (no tariff_name) returned empty rows (count=" . ($pub_payload->{interval_count}//0) . ")");
  }

  # Nothing returned rows; log and return empty payload with 'public' source
  $log->("No tariff rows found from customerTariffs or public /tariffs endpoints; returning empty payload.");
  $pub_payload = {} unless defined $pub_payload && ref($pub_payload) eq 'HASH';
  $pub_payload = _normalize_payload($pub_payload);
  return ($pub_payload, 'public');
}


# --------------------------
# Saves tariffs to JSON
# --------------------------

sub save_tariffs_json {
  my ($cfg, $payload, $source, $start_iso, $end_iso) = @_;
  return 1 unless $cfg && $payload && ref($payload) eq 'HASH';

  my $dir = $LBPDATADIR || '/opt/loxberry/data';
  eval { File::Path::make_path($dir) unless -d $dir; 1 } or return 0;

  # Filenames: latest.json and a windowed file
  (my $start_safe = $start_iso) =~ s/[:+]/_/g;
  (my $end_safe   = $end_iso)   =~ s/[:+]/_/g;
  my $window_file = File::Spec->catfile($dir, "tariffs_${source}_${start_safe}_${end_safe}.json");
  my $latest_file = File::Spec->catfile($dir, "tariffs_latest.json");

  my $doc = {
    source         => $source || 'unknown',
    from           => $start_iso,
    to             => $end_iso,
    interval_count => $payload->{interval_count} // 0,
    rows           => $payload->{rows} // [],
  };

  eval {
    open my $fh, '>', $window_file or die "Cannot write $window_file: $!";
    print $fh encode_json($doc);
    close $fh;
    chmod 0640, $window_file;

    open my $fl, '>', $latest_file or die "Cannot write $latest_file: $!";
    print $fl encode_json($doc);
    close $fl;
    chmod 0640, $latest_file;
    1;
  } or do {
    my $logfile = File::Spec->catfile($dir, 'fetch.log');
    if (open my $lf, '>>', $logfile) {
      print $lf scalar(localtime) . " - save_tariffs_json failed: $@\n";
      close $lf;
    }
    return 0;
  };

  return 1;
}

# Publish full tariffs payload to MQTT (raw topic)
sub publish_tariffs_to_mqtt {
  my ($cfg, $payload, $source, $start_iso, $end_iso) = @_;
  return 1 unless $cfg && $cfg->{mqtt_enabled};
  return 1 unless $cfg->{mqtt_topic_raw};
  return 1 unless $payload && ref($payload) eq 'HASH';

  my $doc = {
    source         => $source || 'unknown',
    from           => $start_iso,
    to             => $end_iso,
    interval_count => $payload->{interval_count} // 0,
    rows           => $payload->{rows} // [],
  };

  my $ok = 1;
  eval { publish_mqtt($cfg, $cfg->{mqtt_topic_raw}, $doc); 1 } or do {
    $ok = 0;
    my $err = $@ || 'unknown';
    my $logfile = File::Spec->catfile($LBPDATADIR, 'fetch.log');
    if (open my $fh, '>>', $logfile) {
      print $fh scalar(localtime) . " - MQTT raw publish failed: $err\n";
      close $fh;
    }
  };
  return $ok;
}

# --------------------------
# EMS linking & helpers (must appear AFTER get_json_with_retry and fetch_window)
# --------------------------
sub ems_link_status {
  my ($cfg, $access, $redirect_uri) = @_;
  my %hdr = ( Authorization => "Bearer $access", accept => "application/json" );
  my $base = $cfg->{api_base};

  my $params = {
    ems_instance_id => $cfg->{ems_instance_id},
    redirect_uri    => $redirect_uri,
  };

  return get_json_with_retry("$base/emsLinkStatus", \%hdr, $params, int($cfg->{retries}));
}

sub ensure_linked {
  my ($cfg) = @_;
  my $access = ensure_access_token($cfg);

  my $oauth_cb = ($cfg->{redirect_uri} && $cfg->{redirect_uri} ne '')
    ? $cfg->{redirect_uri}
    : ($BASEURL ? "$BASEURL/callback.cgi" : '');

  my $return_uri = $oauth_cb;
  $return_uri =~ s{/callback\.cgi$}{/link_return.cgi};

  my $st = ems_link_status($cfg, $access, $return_uri);

  if ($st && $st->{link_status} && $st->{link_status} eq 'link_required') {
    my $redir = $st->{linking_process_redirect_uri} || '';
    return ('link_required', $redir);
  }
  return ('linked', undef);
}

sub fetch_customer_tariffs_window {
  my ($cfg, $start_iso, $end_iso) = @_;
  my $access = ensure_access_token($cfg);
  my %hdr = ( Authorization => "Bearer $access", accept => "application/json" );
  my $base = $cfg->{api_base};

  return get_json_with_retry(
    "$base/customerTariffs", \%hdr,
    { ems_instance_id => $cfg->{ems_instance_id}, start_timestamp => $start_iso, end_timestamp => $end_iso },
    int($cfg->{retries})
  );
}

sub has_tokens {
  my ($cfg) = @_;
  my $tok = load_tokens($cfg) || {};
  return 1 if ($tok->{refresh_token});
  return 1 if ($tok->{access_token} && $tok->{expires_at} && time() < ($tok->{expires_at} - TOKEN_EXPIRY_BUFFER_SEC));
  return 0;
}

sub try_ensure_linked {
  my ($cfg) = @_;
  return ('not_signed_in', undef, undef) unless has_tokens($cfg);

  my ($status, $link_url);
  my $err;
  eval {
    ($status, $link_url) = ensure_linked($cfg);
    1;
  } or do {
    $err = $@ || 'unknown error';
    $status = 'error';
  };
  return ($status, $link_url, $err);
}

# --------------------------
# Unified Time Window Building
# --------------------------

sub build_calendar_day_window {
  my ($date_epoch, $offset_days) = @_;
  $offset_days //= 0;
  
  # Get the target day by adding offset
  my $target_epoch = $date_epoch + ($offset_days * 24 * 3600);
  my $now = localtime($target_epoch);
  
  # Build window for the calendar day: 00:00:00 to 23:59:59
  my $start = Time::Piece->strptime($now->strftime('%Y-%m-%d') . ' 00:00:00', '%Y-%m-%d %H:%M:%S');
  my $end = $start + WINDOW_END_OFFSET_SEC;
  
  # Keep local timezone offset in the ISO strings (e.g. +01:00)
  my $off = $now->strftime('%z');            # e.g. +0100
  $off =~ s/^([+-])(\d{2})(\d{2})$/$1$2:$3/; # +0100 -> +01:00
  
  my $start_iso = $start->strftime('%Y-%m-%dT%H:%M:%S') . $off;
  my $end_iso   = $end->strftime('%Y-%m-%dT%H:%M:%S') . $off;
  
  return ($start_iso, $end_iso);
}

sub build_today_window {
  return build_calendar_day_window(time(), 0);
}

sub build_tomorrow_window {
  return build_calendar_day_window(time(), 1);
}

sub build_scheduled_window {
  # Backward compatibility alias for build_tomorrow_window
  # Build window for the "following day" (next-day 00:00 local -> +24h)
  # Per EKZ API: dynamic tariffs are published until 18:00 for the following day,
  # and the tariffs themselves cover the next day's 00:00..24:00 (96 intervals).
  return build_tomorrow_window();
}

# ----------------------------
# Cron updater (updated to accept either $schedule or $cfg hashref and manage compute wrapper)
# ----------------------------
# Writes the LoxBerry cron wrapper(s) for the configured fetch schedule.
# Used by settings.cgi (on Save) and bin/update_cron.pl (after an upgrade).
sub update_cron_schedule {
  our ($lbhomedir, $lbphtmlauthdir, $lbpplugindir);
  my ($cfg_or_schedule) = @_;

  # Determine $schedule and whether relative hourly publish is enabled
  my $schedule;
  my $publish_relative = 0;
  if (ref($cfg_or_schedule) eq 'HASH') {
    $schedule = $cfg_or_schedule->{fetch_schedule} // '';
    $publish_relative = $cfg_or_schedule->{publish_relative_hourly} ? 1 : 0;
  } else {
    $schedule = $cfg_or_schedule // '';
    $publish_relative = 0;
  }

  my $cron_file;
  my $cron_content;

  # Run CGI directly with Perl to avoid any web auth/session
  # Runs in the background: shortly after 19:00 the fetch waits for EKZ to
  # publish (grace period) and must not block the other hourly cron jobs.
  my $run_cmd     = "/usr/bin/env perl \"$lbphtmlauthdir/run_rolling_fetch.cgi\" >/dev/null 2>&1 &";
  my $compute_cmd = "/usr/bin/env perl \"$lbphtmlauthdir/compute_costs.cgi\" >/dev/null 2>&1";

  # Paths for wrappers
  my $fetch_wrapper_name   = $lbpplugindir;
  my $compute_wrapper_name = "${lbpplugindir}-compute";

  # Decide fetch wrapper content based on schedule
  if ($schedule && $schedule eq '1') {
    # Once per day at 19:00 (the fetch waits out the grace period itself)
    $cron_file = "$lbhomedir/system/cron/cron.hourly/$fetch_wrapper_name";
    $cron_content = <<"BASH";
#!/bin/bash
HOUR=\$(date +\\%H)
if [[ "\$HOUR" == "19" ]]; then
  $run_cmd
fi
BASH
  }
  elsif ($schedule && $schedule eq '2') {
    # Twice per day at 07:00 and 19:00
    $cron_file = "$lbhomedir/system/cron/cron.hourly/$fetch_wrapper_name";
    $cron_content = <<"BASH";
#!/bin/bash
HOUR=\$(date +\\%H)
if [[ "\$HOUR" == "07" || "\$HOUR" == "19" ]]; then
  $run_cmd
fi
BASH
  }
  elsif ($schedule && $schedule eq '12') {
    # Every 2 hours on even hours: 00, 02, 04, ...
    $cron_file = "$lbhomedir/system/cron/cron.hourly/$fetch_wrapper_name";
    $cron_content = <<"BASH";
#!/bin/bash
HOUR=\$(date +\\%H)
if (( 10#\$HOUR % 2 == 0 )); then
  $run_cmd
fi
BASH
  }
  elsif ($schedule && $schedule eq '24') {
    # Every hour
    $cron_file = "$lbhomedir/system/cron/cron.hourly/$fetch_wrapper_name";
    $cron_content = <<"BASH";
#!/bin/bash
$run_cmd
BASH
  }
  else {
    # Disabled/invalid schedule: remove fetch wrapper and compute wrapper
    my @cron_dirs = ("$lbhomedir/system/cron/cron.01min",
                     "$lbhomedir/system/cron/cron.03min",
                     "$lbhomedir/system/cron/cron.05min",
                     "$lbhomedir/system/cron/cron.10min",
                     "$lbhomedir/system/cron/cron.15min",
                     "$lbhomedir/system/cron/cron.30min",
                     "$lbhomedir/system/cron/cron.hourly",
                     "$lbhomedir/system/cron/cron.daily");
    foreach my $dir (@cron_dirs) {
      unlink "$dir/$fetch_wrapper_name"   if -e "$dir/$fetch_wrapper_name";
      unlink "$dir/$compute_wrapper_name" if -e "$dir/$compute_wrapper_name";
    }
    return 0;
  }

  # Write or update fetch wrapper
  eval {
    open my $fh, '>', $cron_file or die "Cannot write $cron_file: $!";
    print $fh $cron_content;
    close $fh;
    chmod 0755, $cron_file;
    1;
  } or do {
    return 0;
  };

  # We'll place the compute wrapper into cron.01min so we can run it once per hour at minute :59.
  my $compute_wrapper_path = "$lbhomedir/system/cron/cron.01min/$compute_wrapper_name";
  if ($publish_relative) {
    # The wrapper runs every minute (cron.01min). It checks the current minute and only runs
    # compute_costs.cgi when minute == 59 so the relative payload represents the price "now" at :59.
    my $compute_content = <<"BASH";
#!/bin/bash
# Run compute_costs.cgi only at minute 59 past the hour
MIN=\$(date +\\%M)
if [ "\$MIN" = "59" ]; then
  $compute_cmd
fi
BASH
    eval {
      open my $cfh, '>', $compute_wrapper_path or die "Cannot write $compute_wrapper_path: $!";
      print $cfh $compute_content;
      close $cfh;
      chmod 0755, $compute_wrapper_path;
      1;
    } or do {
      # Unable to write compute wrapper; log and continue (we already created fetch wrapper)
      return 0;
    };
  } else {
    # Remove compute wrapper from all known cron dirs
    my @cron_dirs_all = ("$lbhomedir/system/cron/cron.01min",
                         "$lbhomedir/system/cron/cron.03min",
                         "$lbhomedir/system/cron/cron.05min",
                         "$lbhomedir/system/cron/cron.10min",
                         "$lbhomedir/system/cron/cron.15min",
                         "$lbhomedir/system/cron/cron.30min",
                         "$lbhomedir/system/cron/cron.hourly",
                         "$lbhomedir/system/cron/cron.daily");
    foreach my $dir (@cron_dirs_all) {
      unlink "$dir/$compute_wrapper_name" if -e "$dir/$compute_wrapper_name";
    }
  }

  # Clean up old fetch wrapper locations (keep only the new one)
  my @all_dirs = ("$lbhomedir/system/cron/cron.01min",
                  "$lbhomedir/system/cron/cron.03min",
                  "$lbhomedir/system/cron/cron.05min",
                  "$lbhomedir/system/cron/cron.10min",
                  "$lbhomedir/system/cron/cron.15min",
                  "$lbhomedir/system/cron/cron.30min",
                  "$lbhomedir/system/cron/cron.hourly",
                  "$lbhomedir/system/cron/cron.daily");
  foreach my $dir (@all_dirs) {
    next if $cron_file =~ /\Q$dir\E/;
    unlink "$dir/$fetch_wrapper_name" if -e "$dir/$fetch_wrapper_name";
  }

  return 1;
}

# ---------------------------------------------------------------------------
# Tariff helpers shared by compute_costs.cgi and bin/publish_current.pl
# ---------------------------------------------------------------------------
use Time::Local qw(timegm);

sub get_unit_value {
  my ($arr, $wanted) = @_;
  return 0 unless $arr && ref($arr) eq 'ARRAY';
  for my $e (@$arr) {
    next unless ref($e) eq 'HASH';
    my $u = $e->{unit};
    next unless defined $u;
    if (lc($u) eq lc($wanted)) {
      my $v = $e->{value};
      return 0 + ($v // 0);
    }
  }
  return 0;
}

sub kwh_total_for_block {
  my ($b) = @_;
  return 0 unless ref($b) eq 'HASH';
  my $e_kwh = get_unit_value($b->{electricity}, 'CHF_kWh');
  my $g_kwh = get_unit_value($b->{grid}, 'CHF_kWh');
  my $r_kwh = get_unit_value($b->{regional_fees}, 'CHF_kWh');
  my $metering_kwh = get_unit_value($b->{metering}, 'CHF_kWh');
  if ($e_kwh || $g_kwh) {
    return $e_kwh + $g_kwh + $r_kwh + $metering_kwh;
  } else {
    my $i_kwh = get_unit_value($b->{integrated}, 'CHF_kWh');
    return $i_kwh + $r_kwh + $metering_kwh;
  }
}

# Feed-in remuneration (CHF/kWh) for this interval. From 2027 EKZ returns a
# 'feed_in' component via /customerTariffs for plants on the dynamic feed-in
# tariff (already including HKN remuneration where applicable). It is reported
# separately and never added to the purchase price. 0 when not present.
sub feed_in_kwh_for_block {
  my ($b) = @_;
  return 0 unless ref($b) eq 'HASH';
  return get_unit_value($b->{feed_in}, 'CHF_kWh');
}

sub _iso_to_epoch {
  my ($iso) = @_;
  return undef unless defined $iso;
  if ($iso =~ /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(Z|([+\-])(\d{2}):(\d{2}))?$/) {
    my ($Y,$M,$D,$h,$m,$s,$z, $sign, $oh, $om) = ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10);
    $Y += 0; $M += 0; $D += 0; $h += 0; $m += 0; $s += 0;
    my $utc_epoch = timegm($s, $m, $h, $D, $M-1, $Y-1900);
    my $offset_secs = 0;
    if (defined $z && $z ne 'Z' && defined $sign && defined $oh) {
      $offset_secs = ($oh * 3600) + ($om * 60);
      $offset_secs *= ($sign eq '+') ? 1 : -1;
    }
    return $utc_epoch - $offset_secs;
  }
  return undef;
}

# Returns the stored 15-minute interval that contains $epoch (default: now)
# as { start, end, purchase, feed_in, has_feed_in }, or undef if no stored
# price covers that moment. Reads tariffs_today/tomorrow/latest.json.
sub current_interval_prices {
  my ($epoch) = @_;
  our $lbpdatadir;
  $epoch //= time;
  for my $name (qw(tariffs_today.json tariffs_tomorrow.json tariffs_latest.json)) {
    my $doc = read_json_file(File::Spec->catfile($lbpdatadir, $name), { silent => 1 });
    next unless ref($doc) eq 'HASH' && ref($doc->{prices}) eq 'ARRAY';
    for my $b (@{ $doc->{prices} }) {
      next unless ref($b) eq 'HASH';
      my $s = _iso_to_epoch($b->{start_timestamp});
      my $e = _iso_to_epoch($b->{end_timestamp});
      next unless defined $s && defined $e && $s <= $epoch && $epoch < $e;
      return {
        start       => $b->{start_timestamp},
        end         => $b->{end_timestamp},
        purchase    => kwh_total_for_block($b),
        feed_in     => feed_in_kwh_for_block($b),
        has_feed_in => (ref($b->{feed_in}) eq 'ARRAY' ? 1 : 0),
      };
    }
  }
  return undef;
}

# Publishes the current purchase and feed-in price (CHF/kWh) as plain numbers
# on two retained topics. Called every 15 minutes by the cron.15min job and
# after each fetch. Returns a short status string for logging.
sub publish_current_prices {
  my ($cfg) = @_;
  return 'mqtt disabled' unless $cfg && $cfg->{mqtt_enabled};
  my $cur = current_interval_prices(time + 5);   # +5 s: cron may fire a hair early
  return 'no stored price for the current 15 minutes' unless $cur;
  my $t_p = $cfg->{mqtt_topic_current_purchase} || 'ekz/ems/tariffs/current/purchase';
  my $t_f = $cfg->{mqtt_topic_current_feed_in}  || 'ekz/ems/tariffs/current/feed_in';
  my $p = sprintf('%.5f', $cur->{purchase});
  my $f = sprintf('%.5f', $cur->{feed_in});
  my $ok1 = publish_mqtt($cfg, $t_p, $p, { retain => 1, pre_encoded => 1 }) ? 1 : 0;
  my $ok2 = publish_mqtt($cfg, $t_f, $f, { retain => 1, pre_encoded => 1 }) ? 1 : 0;
  return sprintf('%s %s=%s, %s=%s (interval %s)', ($ok1 && $ok2 ? 'published' : 'publish FAILED'),
                 $t_p, $p, $t_f, $f, $cur->{start});
}


# ---------------------------------------------------------------------------
# Tidy tariff files
# ---------------------------------------------------------------------------
# Stored tariff files (tariffs_today/tomorrow/latest.json, tariffs_YYYY-MM-DD.json)
# are written in a fixed, readable layout: header fields first, then one block per
# 15-minute interval that starts with its start/end timestamps, followed by the
# price components in a fixed order, each on one line. The old duplicate 'rows'
# copy of 'prices' is dropped (all readers use 'prices' first).
my @TARIFF_KEY_ORDER = qw(
  source from to publication_timestamp interval_count
  start_timestamp end_timestamp
  integrated electricity grid regional_fees metering feed_in refund
  unit value
  prices
);
my %TARIFF_KEY_RANK;
@TARIFF_KEY_RANK{@TARIFF_KEY_ORDER} = (0 .. $#TARIFF_KEY_ORDER);

sub _tidy_sorted_keys {
  my ($h) = @_;
  return sort {
    my $ra = $TARIFF_KEY_RANK{$a} // 1000;
    my $rb = $TARIFF_KEY_RANK{$b} // 1000;
    $ra <=> $rb || $a cmp $b
  } keys %$h;
}

# A value that fits on one line: a scalar, a hash of scalars, or an array of those.
sub _tidy_is_scalar { my ($v) = @_; return !ref($v) || JSON::PP::is_bool($v); }
sub _tidy_is_inline {
  my ($v) = @_;
  return 1 if _tidy_is_scalar($v);
  if (ref $v eq 'HASH') {
    return !grep { !_tidy_is_scalar($_) } values %$v;
  }
  if (ref $v eq 'ARRAY') {
    return !grep { !(_tidy_is_scalar($_) || (ref $_ eq 'HASH' && _tidy_is_inline($_))) } @$v;
  }
  return 0;
}

sub _tidy_encode {
  my ($v, $ind) = @_;
  my $json = JSON::PP->new->allow_nonref->allow_blessed->convert_blessed;
  return $json->encode($v) if !ref $v || JSON::PP::is_bool($v);
  my $pad  = '  ' x $ind;
  my $pad1 = '  ' x ($ind + 1);
  if (ref $v eq 'HASH') {
    my @k = _tidy_sorted_keys($v);
    return '{}' unless @k;
    if (_tidy_is_inline($v) && !grep { $_ eq 'start_timestamp' } @k) {
      return '{' . join(', ', map { $json->encode("$_") . ': ' . _tidy_encode($v->{$_}, 0) } @k) . '}';
    }
    return "{\n" . join(",\n", map { $pad1 . $json->encode("$_") . ': ' . _tidy_encode($v->{$_}, $ind + 1) } @k) . "\n$pad}";
  }
  if (ref $v eq 'ARRAY') {
    return '[]' unless @$v;
    if (_tidy_is_inline($v) && !grep { ref $_ eq 'HASH' && exists $_->{start_timestamp} } @$v) {
      return '[' . join(', ', map { _tidy_encode($_, 0) } @$v) . ']';
    }
    return "[\n" . join(",\n", map { $pad1 . _tidy_encode($_, $ind + 1) } @$v) . "\n$pad]";
  }
  return $json->encode($v);
}

sub write_tariff_file {
  my ($path, $doc) = @_;
  return 0 unless ref $doc eq 'HASH';
  my %out = %$doc;
  $out{prices} //= $out{rows};
  delete $out{rows};
  my $ok = eval {
    open my $fh, '>', $path or die "Cannot write $path: $!";
    print $fh _tidy_encode(\%out, 0), "\n";
    close $fh or die "Cannot write $path: $!";
    chmod 0640, $path;
    1;
  };
  _lb_log('ERR', "Failed to write tariff file $path: $@") unless $ok;
  return $ok ? 1 : 0;
}

1;
