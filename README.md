# EKZ LoxBerry Perl Plugin

A LoxBerry plugin that fetches EKZ electricity tariffs and publishes them to MQTT. It includes an OAuth2/OIDC sign‑in to EKZ, an EMS “linking” flow, a rolling fetch window, and a simple web UI.

Important: You must host this plugin behind your own publicly‑reachable domain with HTTPS and a reverse proxy (e.g., Caddy or Nginx). EKZ’s identity provider must be able to redirect back to your domain on the plugin’s callback URL.

---

## Table of contents

- What you need
- Architecture overview
- Reverse proxy examples
  - Caddy
  - Nginx
- EKZ OIDC client setup
- Install the plugin
- Configure the plugin
- Sign-in and EMS linking
- Fetching and MQTT
- Scheduling (cron)
- Logs and troubleshooting
- Security notes
- Uninstall

---

## What you need

- A LoxBerry installation (tested on LoxBerry 3.x).
- A publicly reachable HTTPS domain you control (e.g., `https://ems.yourdomain.tld`).
- A reverse proxy in front of LoxBerry (Caddy or Nginx) that forwards requests for your domain to LoxBerry.
- Basic Perl runtime (bundled with LoxBerry) and these extras:
  - `mosquitto-clients` package (for CLI fallback to publish MQTT):  
    `sudo apt-get update && sudo apt-get install -y mosquitto-clients`
- An EKZ OIDC client configured for your domain’s callback URL.

---

## Architecture overview

- Browser opens plugin UI at `https://<your-domain>/admin/plugins/ekz_plugin/`.
- “Sign in (OIDC)” redirects to EKZ’s identity provider.
- EKZ redirects back to your callback URL:  
  `https://<your-domain>/admin/plugins/ekz_plugin/callback.cgi`
- Plugin exchanges the `code` for tokens and stores them in JSON.
- Plugin checks EMS link status and, if needed, redirects the user to link EMS.
- Scheduled or manual fetch reads tariffs (customer first, fallback to public), persists JSON, and publishes to MQTT.

---

## Reverse proxy examples

The proxy must terminate TLS and forward `/admin/plugins/ekz_plugin/*` to your LoxBerry host. It does not need special headers beyond the standard proxying; the plugin runs CGI under LoxBerry.

### Caddy (recommended)

```caddyfile
# Caddyfile
ems.yourdomain.tld {
  encode gzip
  tls you@yourdomain.tld

  # Proxy everything to your LoxBerry host
  reverse_proxy 192.168.20.45 {
    header_up X-Forwarded-Proto {scheme}
    header_up X-Forwarded-Host {host}
    header_up X-Forwarded-For {remote_host}
  }

  # Optional: increase limits if needed
  request_body {
    max_size 20MB
  }
}
```

### Nginx

```nginx
server {
  listen 443 ssl;
  server_name ems.yourdomain.tld;

  ssl_certificate     /etc/letsencrypt/live/ems.yourdomain.tld/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/ems.yourdomain.tld/privkey.pem;

  location / {
    proxy_pass http://192.168.20.45;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto https;
  }
}
```

Common pitfalls:
- 502 on callback: proxy not forwarding to LoxBerry correctly or callback URL path is wrong.
- Redirect URI mismatch: EKZ sends back to your domain root or a different path; must match exactly the plugin’s callback.

---

## EKZ OIDC client setup

Create or update a client at EKZ with:

- Realm: `myEKZ` (per your environment).
- Auth server base:
  - Production: `https://login.ekz.ch/auth`
  - Test: `https://login-test.ekz.ch/auth`
- Client ID and Secret: your application credentials from EKZ.
- Redirect URI (exact match!):  
  `https://ems.yourdomain.tld/admin/plugins/ekz_plugin/callback.cgi`
- Response mode: `query`
- Scope:
  - `openid`
  - `offline_access` (recommended, for refresh tokens)
- API base:
  - Production: `https://api.tariffs.ekz.ch/v1`
  - Test: `https://test-api.tariffs.ekz.ch/v1`

Make sure your plugin config uses either all “test” endpoints or all “production” endpoints; do not mix.

---

## Install the plugin

- Clone or download this repository into LoxBerry’s plugin path or install via the LoxBerry plugin manager if packaged.
- Place an optional banner image:  
  `webfrontend/htmlauth/Icons/banner.jpg`
- Ensure the plugin files are readable by LoxBerry’s web server.

---

## Configure the plugin

The plugin’s runtime configuration is stored in a common JSON file:

- Path:  
  `/opt/loxberry/data/plugins/ekz_plugin/ekz_config.json`

You can configure via the web UI at:
- `https://<your-domain>/admin/plugins/ekz_plugin/settings.cgi`

Key fields in the JSON:
- `auth_server_base`, `realm`, `client_id`, `client_secret`
- `redirect_uri` (the callback URL on your domain)
- `api_base` (EKZ tariffs API)
- `ems_instance_id` (identifier used for customer tariffs)
- `scope`, `response_mode`, `timezone`
- `mqtt_enabled`, `mqtt_use_loxberry` (default on), `mqtt_host`, `mqtt_port`, `mqtt_username`, `mqtt_password`
- `mqtt_topic_raw`, `mqtt_topic_summary`
- `tariff_cluster` / `fallback_tariff_name` (public fallback tariff; see “Tariff cluster”)
- `retries` (HTTP/API retry attempts)
- `token_store_path` (optional custom path for tokens)
- `fetch_schedule` (see Scheduling below)

Saving settings will write to the JSON file and update the cron wrapper.

### Settings survive plugin updates

When the plugin is updated through LoxBerry's plugin management, `preupgrade.sh` copies everything in
`/opt/loxberry/data/plugins/ekz_plugin/` (settings incl. client secret, InfluxDB token and MQTT password,
the EKZ sign-in in `tokens.json`, stored prices) to a temporary folder, and `postupgrade.sh` restores it
and rewrites the cron wrapper. You don't need to re-enter anything or sign in again.

If the backup fails, the update is cancelled rather than losing your settings. **Uninstalling** the
plugin still deletes all its data.

---

## Sign‑in and EMS linking

Steps:
1. Open `index.cgi` and click “Sign in (OIDC)”.
2. Authenticate at EKZ; you’ll be redirected back to the plugin’s `callback.cgi`.
3. The plugin exchanges the code for tokens and stores them (refresh + access).
4. The plugin checks EMS link status:
   - If `link_required`, you’ll be shown a link to complete the EMS linking flow at EKZ.
   - After linking, return to the plugin UI.

Tokens are stored with mode `0640`. If you enable `offline_access`, refresh tokens are used to renew access tokens automatically.

---

## Fetching and MQTT

- Manual fetch: click “Fetch now (rolling 24h)” on the UI.
- MQTT:
  - By default the plugin uses the broker, user and password of LoxBerry's **MQTT Gateway**
    (“Use the LoxBerry MQTT broker settings” in Settings), so you don't enter the MQTT password in the plugin.
    Untick it to use the plugin's own host/port/user/password fields. If LoxBerry's MQTT settings can't be
    read, the plugin's own fields are used and Settings says so.
  - The plugin tries `Net::MQTT::Simple`. If the library refuses insecure password login (common on port 1883), it falls back to `mosquitto_pub`.
  - Install `mosquitto-clients` for the fallback.
- Topics:
  - Raw data: `mqtt_topic_raw` (e.g., `ekz/ems/tariffs/raw`)
  - Summary: `mqtt_topic_summary` (e.g., `ekz/ems/tariffs/now_plus_24h`)

Tariffs JSON is persisted in `/opt/loxberry/data/plugins/ekz_plugin/`:
- `tariffs_today.json`, `tariffs_tomorrow.json`, `tariffs_latest.json`
- `tariffs_YYYY-MM-DD.json` (one file per day)

Each file starts with `source`, `from`, `to` and `publication_timestamp`, followed by `prices`: one block
per 15-minute interval that begins with its `start_timestamp` and `end_timestamp`, then the components as
EKZ returned them, one per line (`integrated`, `electricity`, `grid`, `regional_fees`, `metering`,
`feed_in`, `refund`, any others after). `CHF_kWh` values are per kWh, `CHF_M` values are monthly fees.

### How the published price is calculated

`total_chf` (intervals), `avg_total_chf` (hourly/relative) and the chart show the **energy price in CHF/kWh**:
the sum of the `CHF_kWh` components (electricity + grid + regional fees + metering, or integrated + regional
fees + metering). This matches the price shown by EKZ and Loxone.

Monthly fixed fees (`CHF_M`, e.g. metering) are **not** included. They do not depend on when or how much
energy is used, so they cannot be expressed per kWh and would only shift every interval by a constant.
For information they are still reported separately as `chf_m_per_hour`. To track total cost, add the
monthly fee separately (e.g. fee ÷ days in month per day) to Σ(kWh × price).

The old behaviour can be restored with `"include_fixed_fees_in_total": true` in the config (not recommended).

### Current price topics (every 15 minutes)

Two retained topics carry the price of the **current** 15-minute interval as a plain number in CHF/kWh,
easy to use directly as a Loxone virtual input (e.g. as a fallback):

- `ekz/ems/tariffs/current/purchase` – purchase price (same value as `chf_per_kwh_sum` in the intervals topic)
- `ekz/ems/tariffs/current/feed_in` – feed-in price (`0` when EKZ sends none)

They are updated at :00, :15, :30 and :45 by the plugin's `cron.15min` job, which only reads the stored
prices (no request to EKZ), and after every fetch. If no stored price covers the current interval, nothing
is published (the last retained value stays) and `fetch.log` gets a warning. Both topic names can be
changed in Settings.

### Feed-in tariff (from 2027)

If your plant is paid the dynamic EKZ feed-in tariff, `/customerTariffs` returns an extra `feed_in` component
from 01.01.2027 (already including the HKN remuneration where it applies). The plugin keeps it in the stored
tariff files and publishes it separately; it is never added to the purchase price:

- intervals: `feed_in_chf_per_kwh`
- hourly and relative: `avg_feed_in_chf_per_kwh`
- InfluxDB: fields `feed_in_chf_per_kwh` / `avg_feed_in_chf_per_kwh`

The value is `0` when EKZ returns no `feed_in` component (no dynamic feed-in tariff, or before 2027).

In the web UI the feed-in price is drawn as a blue line over the purchase-price bars (can be hidden with the
legend checkbox), the tooltip shows purchase, feed-in and their difference, and the “Next 24 hours” table gets
a feed-in column. All of this only appears for days on which EKZ returned feed-in prices; otherwise a short
note under the chart explains why there is none. `compute_costs.cgi` reports this via `feed_in_available`
and `feed_in_days`.
In production this tariff is only available through the linked customer tariffs, not the public fallback.

### Tariff cluster (location-differentiated dynamic tariff from 2027)

From 01.01.2027 EKZ's dynamic grid tariff differs by location (clusters 1–4). With a working myEKZ link
EKZ returns the right cluster automatically. When the plugin falls back to the public `/tariffs`
endpoint, it needs to know your cluster: select it in **Settings → EKZ tariff cluster**. Your cluster is
shown in the myEKZ portal under *Tarif* → dynamic tariff → *«Tarifgebiet 2027»*.

With a cluster selected (config key `tariff_cluster`: `1`–`4`, or `E` for EKZ Einsiedeln) the plugin uses
`integrated_400D` for dates until 31.12.2026 and `integrated_400D1`…`integrated_400D4` from 01.01.2027,
so it can be set now. EKZ Einsiedeln keeps `integrated_400D_E`. Without a cluster, the free-text
`fallback_tariff_name` is used as before, and the plugin warns while it is still `integrated_400D`.

---

## Scheduling (cron)

Schedules are hour‑based for reliability:

- 1× per day at 19:00
- 2× per day at 07:00 and 19:00
- 12× per day (every 2 hours, even hours)
- 24× per day (every hour)

EKZ publishes tomorrow's prices around 19:00. A scheduled run that starts within the grace period
(`publish_grace_minutes`, default 5) after 19:00 waits until it is over and then fetches, so the
19:00 run is not lost.

Implementation details:
- A small wrapper script is written to LoxBerry’s `cron.hourly` directory.
- The wrapper checks the current hour and starts the fetch CGI via Perl in the background
  (so the grace-period wait does not delay other hourly jobs):
  `/usr/bin/env perl "<path>/run_rolling_fetch.cgi"`
- Wrappers are rewritten when you save the settings. After updating the plugin, open Settings and press
  Save once; the grace-period wait works without that.

After saving settings, verify:
- Wrapper exists and is executable:
  - `/opt/loxberry/system/cron/cron.hourly/ekz_plugin`
- Log shows runs around expected times.

---

## Logs and troubleshooting

Plugin log:
- `/opt/loxberry/log/plugins/ekz_plugin/fetch.log`

Cron update log (if an error occurs while writing cron):
- `/opt/loxberry/data/plugins/ekz_plugin/cron_update.log`

Fetch records (ring buffer - last 10 successful fetches):
- `/opt/loxberry/data/plugins/ekz_plugin/fetch_records/fetch_record_00.json` (most recent)
- `/opt/loxberry/data/plugins/ekz_plugin/fetch_records/fetch_record_09.json` (oldest)
- See [docs/RING_BUFFER.md](docs/RING_BUFFER.md) for details

Common issues:
- 401 unauthorized_client during sign‑in:
  - Check `client_id/client_secret`, realm, and environment (prod vs test).
  - Ensure `redirect_uri` matches exactly the EKZ client setting.
- 502 on callback:
  - Reverse proxy not forwarding `/admin/plugins/ekz_plugin/`.
  - Callback URL points to the wrong path (e.g., site root).
- No scheduled fetch:
  - Ensure `fetch_schedule` is set.
  - Confirm the cron wrapper exists and is executable.
  - Check that your LoxBerry time/timezone is correct.
- MQTT publish failures:
  - Install `mosquitto-clients`.
  - Verify broker credentials and connectivity.
  - Ensure the broker allows credentials on port 1883 (or use TLS).

---

## Security notes

- Use HTTPS on your domain; EKZ redirects should not use plain HTTP.
- Keep `client_secret` confidential; it is only updated if you enter a new value in the UI.
- Token JSON is written with `0640` permissions; consider a dedicated secure path via `token_store_path`.

---

## Uninstall

- Remove the plugin directory from LoxBerry’s plugins.
- Delete the runtime data (optional):
  - `/opt/loxberry/data/plugins/ekz_plugin/`
- Remove cron wrappers:
  - `/opt/loxberry/system/cron/cron.hourly/ekz_plugin`

---

## Disclaimer

This project is not affiliated with EKZ. Use at your own risk. API endpoints, realms, and authentication requirements are controlled by EKZ and may change.

If you encounter issues or have feature requests, please open an issue with logs and your environment details (domain, reverse proxy, and which EKZ environment you’re using).
