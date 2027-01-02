#!/usr/bin/perl
use strict;
use warnings;

use LoxBerry::System;
use CGI;
use JSON::PP;
use File::Spec;
use File::Path qw(make_path);
use FindBin;

# SDK globals
our ($lbpurl, $lbpdatadir, $lbptemplatedir, $lbhomedir, $lbpplugindir, $lbphtmlauthdir);

# HTML escape
sub h { return '' unless defined $_[0]; return CGI::escapeHTML($_[0]); }

# Base URLs and assets
my $BASEURL    = $lbpurl || do { (my $p = $ENV{SCRIPT_NAME}//'') =~ s{/[^/]+$}{}r || '.' };
my $ASSET_BASE = "$BASEURL/assets";
my $ICON_BASE  = "$BASEURL/Icons";

# Safe escaped base for href attributes
my $SAFE_BASEURL = CGI::escapeHTML($BASEURL);

# Load shared helpers from common.pl (provides load_cfg())
require "$FindBin::Bin/common.pl";
our %TARIFF_CLUSTERS;   # from common.pl

my $q = CGI->new;
print $q->header('text/html; charset=utf-8');

# Ensure plugin data dir exists
my $LBPDATADIR = $lbpdatadir;
eval { make_path($LBPDATADIR) unless -d $LBPDATADIR; 1 } or do {
  print "<p class='alert alert-err'>Failed to create data dir " . h($LBPDATADIR) . ": " . h($@) . "</p>";
  exit;
};

# Common runtime config JSON path (shared across the plugin)
my $cfgfile = File::Spec->catfile($LBPDATADIR, 'ekz_config.json');

# Load configuration (runtime JSON if present, otherwise shipped default via common.pl)
my $cfg = eval { load_cfg() };
if ($@ || !defined $cfg || ref($cfg) ne 'HASH') {
  $cfg = {};
}

# Prepare escaped template variables and helpers to avoid @{[ ... ]} interpolation in heredoc
my %esc;
for my $k (qw/
  auth_server_base realm client_id redirect_uri api_base ems_instance_id
  scope response_mode timezone
  mqtt_host mqtt_port mqtt_username
  mqtt_topic_raw mqtt_topic_summary
  mqtt_topic_intervals mqtt_topic_hourly
  mqtt_topic_current_purchase mqtt_topic_current_feed_in
  fallback_tariff_name token_store_path retries
  influx_url influx_version influx_org influx_bucket influx_db influx_user
/) {
  $esc{$k} = h($cfg->{$k}//'');
}
my $checked_mqtt_enabled      = $cfg->{mqtt_enabled} ? 'checked' : '';
my $checked_mqtt_use_loxberry = mqtt_use_loxberry($cfg) ? 'checked' : '';
my $checked_publish_relative  = $cfg->{publish_relative_hourly} ? 'checked' : '';
my $checked_influx_enabled    = $cfg->{influx_enabled} ? 'checked' : '';

# Select helpers for fetch schedule
my $fs = $cfg->{fetch_schedule} // '';
my $sel_schedule_1  = ($fs eq '1')  ? 'selected' : '';
my $sel_schedule_2  = ($fs eq '2')  ? 'selected' : '';
my $sel_schedule_12 = ($fs eq '12') ? 'selected' : '';
my $sel_schedule_24 = ($fs eq '24') ? 'selected' : '';

# Select helper for influx version
my $iv = $cfg->{influx_version} // '2';
my $sel_influx_v2 = ($iv eq '2') ? 'selected' : '';
my $sel_influx_v1 = ($iv eq '1') ? 'selected' : '';

# Handle POST to update config JSON (write back to $LBPDATADIR/ekz_config.json)
my $msg = '';
if ($q->request_method eq 'POST') {
  my @fields = qw/
    auth_server_base realm client_id redirect_uri api_base ems_instance_id
    scope response_mode timezone
    mqtt_host mqtt_port mqtt_username
    mqtt_topic_raw mqtt_topic_summary
    mqtt_topic_intervals mqtt_topic_hourly
    mqtt_topic_current_purchase mqtt_topic_current_feed_in
    fallback_tariff_name token_store_path fetch_schedule retries
    influx_url influx_version influx_org influx_bucket influx_db influx_user
  /;

  # Update regular fields
  for my $f (@fields) {
    my $v = $q->param($f);
    if (defined $v) { $v =~ s/^\s+|\s+$//g; }
    $cfg->{$f} = defined $v ? $v : $cfg->{$f};
  }

  # EKZ tariff cluster (2027 location-differentiated dynamic tariff)
  if (defined $q->param('tariff_cluster')) {
    my $c = $q->param('tariff_cluster') // '';
    $c =~ s/^\s+|\s+$//g;
    $cfg->{tariff_cluster} = (exists $TARIFF_CLUSTERS{$c}) ? $c : '';
  }

  # Boolean checkboxes
  $cfg->{mqtt_enabled} = $q->param('mqtt_enabled') ? JSON::PP::true : JSON::PP::false;
  $cfg->{mqtt_use_loxberry} = $q->param('mqtt_use_loxberry') ? JSON::PP::true : JSON::PP::false;
  $cfg->{publish_relative_hourly} = $q->param('publish_relative_hourly') ? JSON::PP::true : JSON::PP::false;
  $cfg->{influx_enabled} = $q->param('influx_enabled') ? JSON::PP::true : JSON::PP::false;

  # Sensitive fields: only update if non-empty
  if (defined $q->param('client_secret')) {
    my $newsec = $q->param('client_secret');
    $cfg->{client_secret} = $newsec if defined $newsec && $newsec ne '';
  }
  if (defined $q->param('mqtt_password')) {
    my $newpw = $q->param('mqtt_password');
    $cfg->{mqtt_password} = $newpw if defined $newpw && $newpw ne '';
  }
  # Influx sensitive fields
  if (defined $q->param('influx_token')) {
    my $tok = $q->param('influx_token');
    $tok =~ s/^\s+|\s+$//g if defined $tok;   # pasted tokens often carry a trailing space/newline
    $cfg->{influx_token} = $tok if defined $tok && $tok ne '';
  }
  if (defined $q->param('influx_password')) {
    my $pw = $q->param('influx_password');
    $cfg->{influx_password} = $pw if defined $pw && $pw ne '';
  }

  # Write updated JSON using centralized function
  if (write_json_file($cfgfile, $cfg, { mode => 0640 })) {
    # Update cron wrappers. Pass the whole cfg hashref so update_cron_schedule can manage compute wrapper too.
    my $ok = update_cron_schedule($cfg);
    $msg = $ok ? "<div class='alert alert-ok'>Settings saved. Cron schedule updated.</div>"
               : "<div class='alert alert-warn'>Settings saved but cron update failed. Check permissions.</div>";
  } else {
    $msg = "<div class='alert alert-err'>Cannot write " . h($cfgfile) . "</div>";
  }

  # Refresh escaped values and helpers after save so the form shows new values
  for my $k (keys %esc) { $esc{$k} = h($cfg->{$k}//''); }
  $checked_mqtt_enabled     = $cfg->{mqtt_enabled} ? 'checked' : '';
  $checked_mqtt_use_loxberry = mqtt_use_loxberry($cfg) ? 'checked' : '';
  $checked_publish_relative = $cfg->{publish_relative_hourly} ? 'checked' : '';
  $checked_influx_enabled   = $cfg->{influx_enabled} ? 'checked' : '';
  $fs = $cfg->{fetch_schedule} // '';
  $sel_schedule_1  = ($fs eq '1')  ? 'selected' : '';
  $sel_schedule_2  = ($fs eq '2')  ? 'selected' : '';
  $sel_schedule_12 = ($fs eq '12') ? 'selected' : '';
  $sel_schedule_24 = ($fs eq '24') ? 'selected' : '';
  $iv = $cfg->{influx_version} // '2';
  $sel_influx_v2 = ($iv eq '2') ? 'selected' : '';
  $sel_influx_v1 = ($iv eq '1') ? 'selected' : '';
}

# Which MQTT broker is used (built after a possible save)
my $mqtt_status = build_mqtt_status($cfg);

# EKZ tariff cluster section (built after a possible save so it shows the new values)
my $cluster_section = build_cluster_section($cfg);

# Render page using shared styles (same look as index.cgi)
print <<"HTML_HEAD";
<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <title>EKZ Settings</title>
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <link rel="preload" as="image" href="$ICON_BASE/banner.jpg">
  <link rel="stylesheet" href="$BASEURL/style.css">
  <link rel="stylesheet" href="$ASSET_BASE/styles.css?v=20251220">
</head>
<body id="ekz-plugin" class="plugincontent">
  <div class="app-header">
    <div class="banner">
      <div class="title">EKZ Tariffs – Plugin Settings</div>
    </div>
  </div>

  <div class="nav-actions">
    <a class="btn btn-slate"   href="/admin/system/index.cgi"><span class="emoji">🏠</span> LoxBerry Home</a>
    <a class="btn btn-primary" href="start.cgi"><span class="emoji">🔐</span> Sign in (OIDC)</a>
    <a class="btn btn-green"   href="index.cgi?fetch=1"><span class="emoji">⚡</span> Fetch now</a>
    <a class="btn btn-slate"   href="health.cgi"><span class="emoji">🩺</span> Health</a>
    <a class="btn btn-primary" href="index.cgi"><span class="emoji">📊</span> Prices</a>
    <a class="btn btn-primary" href="settings.cgi"><span class="emoji">⚙️</span> Settings</a>
  </div>

  <div class="container">
    <div class="card">
      $msg
      <form method="post" autocomplete="off" novalidate>

        <fieldset>
          <legend>EKZ / OIDC</legend>
          <label>Auth server base</label>
          <input name="auth_server_base" type="text" size="60" value="$esc{auth_server_base}">
          <label>Realm</label>
          <input name="realm" type="text" value="$esc{realm}">
          <label>Client ID</label>
          <input name="client_id" type="text" value="$esc{client_id}">
          <label>Client secret <span class="small">(enter to update)</span></label>
          <input type="password" name="client_secret" placeholder="••••••••">
          <label>Redirect URI</label>
          <input name="redirect_uri" type="text" size="80" value="$esc{redirect_uri}">
          <div class="hint small">Example: https://your.host/admin/plugins/ekz_plugin/callback.cgi</div>
          <label>API base</label>
          <input name="api_base" type="text" size="60" value="$esc{api_base}">
          <label>EMS instance ID</label>
          <input name="ems_instance_id" type="text" value="$esc{ems_instance_id}">
          <label>Scope</label>
          <input name="scope" type="text" value="$esc{scope}">
          <label>Response mode</label>
          <input name="response_mode" type="text" value="$esc{response_mode}">
          <label>Timezone</label>
          <input name="timezone" type="text" value="$esc{timezone}">
        </fieldset>

$cluster_section

        <fieldset>
          <legend>MQTT</legend>
          <label><input type="checkbox" name="mqtt_enabled" $checked_mqtt_enabled> Enable MQTT</label>
          <label><input type="checkbox" name="mqtt_use_loxberry" $checked_mqtt_use_loxberry> Use the LoxBerry MQTT broker settings (recommended)</label>
          <div class="hint small">$mqtt_status</div>
          <div class="hint small">Host, port, user and password below are only used when this option is off,
            or when LoxBerry provides no MQTT settings.</div>
          <label>Broker host</label>
          <input name="mqtt_host" type="text" value="$esc{mqtt_host}">
          <label>Broker port</label>
          <input name="mqtt_port" type="text" value="$esc{mqtt_port}">
          <label>Username (optional)</label>
          <input name="mqtt_username" type="text" value="$esc{mqtt_username}">
          <label>Password (optional) <span class="small">(enter to update)</span></label>
          <input type="password" name="mqtt_password" placeholder="••••••••">
          <div class="hr"></div>
          <label>Raw topic (legacy)</label>
          <input name="mqtt_topic_raw" type="text" size="50" value="$esc{mqtt_topic_raw}">
          <label>Summary topic (legacy)</label>
          <input name="mqtt_topic_summary" type="text" size="50" value="$esc{mqtt_topic_summary}">
          <div class="hr"></div>
          <label>Intervals topic (computed 15‑min values)</label>
          <input name="mqtt_topic_intervals" type="text" size="50" value="$esc{mqtt_topic_intervals}">
          <label>Hourly averages topic (computed hourly means)</label>
          <input name="mqtt_topic_hourly" type="text" size="50" value="$esc{mqtt_topic_hourly}">
          <div class="hr"></div>
          <label>Current purchase price topic (plain number, CHF/kWh, updated every 15 min)</label>
          <input name="mqtt_topic_current_purchase" type="text" size="50" value="$esc{mqtt_topic_current_purchase}" placeholder="ekz/ems/tariffs/current/purchase">
          <label>Current feed-in price topic (plain number, CHF/kWh, updated every 15 min)</label>
          <input name="mqtt_topic_current_feed_in" type="text" size="50" value="$esc{mqtt_topic_current_feed_in}" placeholder="ekz/ems/tariffs/current/feed_in">
        </fieldset>

        <fieldset>
          <legend>InfluxDB</legend>
          <label><input type="checkbox" name="influx_enabled" $checked_influx_enabled> Enable InfluxDB writes</label>

          <label>Version</label>
          <select name="influx_version" id="influx_version">
            <option value="2" $sel_influx_v2>v2.x</option>
            <option value="1" $sel_influx_v1>v1.x</option>
          </select>

          <label>URL</label>
          <input name="influx_url" type="text" size="60" value="$esc{influx_url}" placeholder="http://influxvm:8086">

          <div id="influx_v2_block">
            <label>Organization</label>
            <input name="influx_org" type="text" value="$esc{influx_org}" placeholder="your-org">
            <label>Bucket</label>
            <input name="influx_bucket" type="text" value="$esc{influx_bucket}" placeholder="ekz">
            <label>Token <span class="small">(enter to update)</span></label>
            <input type="password" name="influx_token" placeholder="••••••••">
          </div>

          <div id="influx_v1_block">
            <label>Database</label>
            <input name="influx_db" type="text" value="$esc{influx_db}" placeholder="ekz">
            <label>Username (optional)</label>
            <input name="influx_user" type="text" value="$esc{influx_user}">
            <label>Password (optional) <span class="small">(enter to update)</span></label>
            <input type="password" name="influx_password" placeholder="••••••••">
          </div>

          <div class="hint small">For InfluxDB v2, set URL + Org + Bucket + Token. For v1, set URL + DB (+ optional user/password).</div>
        </fieldset>

        <fieldset>
          <legend>Scheduling</legend>
          <label>Fetch frequency</label>
          <select name="fetch_schedule">
            <option value="1"  $sel_schedule_1>1x per day (at 19:00)</option>
            <option value="2"  $sel_schedule_2>2x per day (at 07:00 and 19:00)</option>
            <option value="12" $sel_schedule_12>12x per day (every 2 hours, even hours)</option>
            <option value="24" $sel_schedule_24>24x per day (every hour)</option>
          </select>
          <div class="hint">After each fetch, computed costs are published to MQTT (intervals + hourly).</div>

          <div style="margin-top:.5rem;">
            <label><input type="checkbox" name="publish_relative_hourly" $checked_publish_relative> Publish relative 24h view hourly (compute_costs executed hourly)</label>
            <div class="hint small">When enabled, a cron.hourly wrapper will be created to run compute_costs.cgi every hour and republish the relative +0..+23 topic.</div>
          </div>
        </fieldset>

        <fieldset>
          <legend>Advanced</legend>
          <label>Token store path (optional)</label>
          <input name="token_store_path" type="text" size="80" value="$esc{token_store_path}">
          <div class="hint small">Example: /opt/loxberry/data/plugins/ekz_plugin/tokens.json</div>
          <label>Retries (HTTP/API)</label>
          <input name="retries" type="text" value="$esc{retries}">
        </fieldset>

        <div class="hr"></div>
        <div class="actions">
          <button type="submit">Save</button>
          <a href="index.cgi"><button class="btn-secondary" type="button">Back</button></a>
        </div>
      </form>
    </div>
  </div>

  <script>
  // Simple toggler for Influx v1/v2 blocks
  (function() {
    const sel = document.getElementById('influx_version');
    const v1  = document.getElementById('influx_v1_block');
    const v2  = document.getElementById('influx_v2_block');
    function apply() {
      if (!sel || !v1 || !v2) return;
      const val = sel.value || '2';
      if (val === '1') { v1.style.display = ''; v2.style.display = 'none'; }
      else             { v1.style.display = 'none'; v2.style.display = '';  }
    }
    if (sel) { sel.addEventListener('change', apply); apply(); }
  })();
  </script>
</body>
</html>
HTML_HEAD


# --------------------------
# EKZ tariff cluster section
# --------------------------
sub build_cluster_section {
  my ($c) = @_;
  our %TARIFF_CLUSTERS;
  my $cur  = $c->{tariff_cluster} // '';
  my $name = $c->{fallback_tariff_name} // '';
  # No cluster stored yet but the old free-text field names one: preselect it
  if ($cur eq '') {
    my %by_name = reverse %TARIFF_CLUSTERS;
    $cur = $by_name{$name} // '';
  }
  my @opts = (
    [''  => 'Not set (use the custom tariff name below)'],
    ['1' => 'Cluster 1 (integrated_400D1)'],
    ['2' => 'Cluster 2 (integrated_400D2)'],
    ['3' => 'Cluster 3 (integrated_400D3)'],
    ['4' => 'Cluster 4 (integrated_400D4)'],
    ['E' => 'EKZ Einsiedeln (integrated_400D_E)'],
  );
  my $options = join "\n", map {
    my ($v, $l) = @$_;
    sprintf('            <option value="%s"%s>%s</option>', h($v), ($v eq $cur ? ' selected' : ''), h($l));
  } @opts;

  my $status;
  if ($cur eq 'E') {
    $status = 'Using <b>integrated_400D_E</b> (EKZ Einsiedeln, unchanged in 2027).';
  } elsif ($cur ne '') {
    $status = "Until 31.12.2026: <b>integrated_400D</b>. From 01.01.2027 automatically: <b>"
            . h($TARIFF_CLUSTERS{$cur}) . "</b>.";
  } elsif (($name eq '' ? 'integrated_400D' : $name) eq 'integrated_400D') {
    $status = '<span style="color:#b00"><b>No cluster selected.</b> The tariff <b>integrated_400D</b> '
            . 'ends on 31.12.2026 &ndash; please select your cluster.</span>';
  } else {
    $status = 'Using the custom tariff name <b>' . h($name) . '</b>.';
  }

  my $esc_name = h($name);
  return <<"HTML";
        <fieldset>
          <legend>EKZ tariff cluster (dynamic tariff 2027)</legend>
          <label for="tariff_cluster">Tariff cluster</label>
          <select name="tariff_cluster" id="tariff_cluster">
$options
          </select>
          <div class="hint small">$status</div>
          <div class="hint small">From 01.01.2027 EKZ's dynamic grid tariff differs by location. Your cluster is shown
            in the myEKZ portal under <b>Tarif</b> &rarr; dynamic tariff &rarr; <b>&laquo;Tarifgebiet 2027&raquo;</b>.
            It is used when the plugin reads the public tariffs (/tariffs), i.e. when the tariffs of your
            linked EKZ account are not available. With a working myEKZ link EKZ selects the cluster automatically.</div>
          <label for="fallback_tariff_name">Custom tariff name <span class="small">(advanced, only used when no cluster is selected)</span></label>
          <input name="fallback_tariff_name" id="fallback_tariff_name" type="text" value="$esc_name">
        </fieldset>
HTML
}

# --------------------------
# MQTT broker status line
# --------------------------
sub build_mqtt_status {
  my ($c) = @_;
  my $lb = loxberry_mqtt_details();
  if (mqtt_use_loxberry($c)) {
    return $lb
      ? 'Using LoxBerry MQTT Gateway: <b>' . h("$lb->{host}:$lb->{port}") . '</b>'
        . ($lb->{user} ne '' ? ', user <b>' . h($lb->{user}) . '</b>' : ', no user')
        . ' (password taken from LoxBerry).'
      : '<span style="color:#b00">LoxBerry MQTT settings not found (MQTT Gateway configured?). '
        . 'Using the fields below.</span>';
  }
  return 'Using the fields below.'
    . ($lb ? ' LoxBerry MQTT Gateway available: ' . h("$lb->{host}:$lb->{port}") . '.' : '');
}
