#!/usr/bin/perl
use strict;
use warnings;

use CGI::Carp qw(fatalsToBrowser warningsToBrowser);
use CGI;

my $q = CGI->new;
# no-store: an old cached copy of this page would bring back old button behaviour
print $q->header(-type => 'text/html', -charset => 'utf-8', -Cache_Control => 'no-store');

# Derive base URL from this script path
my $BASEURL = do {
  my $p = $ENV{SCRIPT_NAME} // '';
  $p =~ s{/[^/]+$}{};
  $p || '.'
};
my $ASSET_BASE = "$BASEURL/assets";
my $ICON_BASE  = "$BASEURL/Icons";

# Use an HTML-escaped base URL for href attributes
my $SAFE_BASEURL = CGI::escapeHTML($BASEURL);

# HTML head and body up to the <script> tag (interpolate variables)
print <<"HTML_HEAD";
<!doctype html>
<html>
<head>
  <meta charset="utf-8">
  <title>EKZ – Preise (berechnet)</title>
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <link rel="preload" as="image" href="$ICON_BASE/banner.jpg">
  <link rel="stylesheet" href="$BASEURL/style.css">
  <link rel="stylesheet" href="$ASSET_BASE/styles.css?v=20251220">
  <style>
    #chartwrap { position: relative; width: 100%; min-height: 340px; }
    canvas { max-height: 520px; }
    .controls { display: flex; gap:.75rem; align-items: center; flex-wrap:wrap; margin-bottom:.5rem;}
    .legend { display:flex; gap: 16px; align-items:center; flex-wrap:wrap; margin-top:.5rem; color:#cbd5e1 }
    .dot { width:11px; height:11px; border-radius:50%; display:inline-block; margin-right: 6px; vertical-align:middle }
    .muted { color:#94a3b8 }
    .btn { padding:.45rem .8rem; border-radius: 8px; border:1px solid rgba(255,255,255,.18); background:#0f172a; color:#e5e7eb; cursor:pointer }
    .btn:hover { background:#111827 }
    .btn:disabled { opacity: 0.5; cursor:not-allowed; }
    select { padding:.35rem .6rem; border-radius:8px; border:1px solid rgba(255,255,255,.15); background:#0b1220; color:#e5e7eb }
    .status { margin:.4rem 0 .3rem 0; font-size:.9rem; padding:.35rem .6rem; border-radius:8px; border:1px solid transparent; }
    .status.ok   { color:#bbf7d0; background:rgba(22,163,74,.15);  border-color:rgba(22,163,74,.45); }
    .status.warn { color:#fde68a; background:rgba(251,191,36,.12); border-color:rgba(251,191,36,.45); }
    .status.err  { color:#fecaca; background:rgba(239,68,68,.15);  border-color:rgba(239,68,68,.5); }
    .status a { color:inherit; text-decoration:underline; }

    /* Day navigation buttons */
    .day-nav { display:flex; gap: 0.5rem; align-items:center; margin-bottom:0.75rem; }
    .day-nav .btn-nav { padding: 0.4rem 0.7rem; min-width:80px; font-weight:600; }
    .day-nav .btn-nav.active { background:#1e40af; border-color:#3b82f6; }
    .day-nav .day-label { font-size: 1.1rem; font-weight:600; color:#e5e7eb; min-width:120px; text-align:center; }

    /* Next 24 hours table */
    .costs-table { width:  100%; border-collapse: collapse; margin-top:  6px; }
    .costs-table th, .costs-table td { padding: 8px 10px; border-bottom: 1px solid rgba(255,255,255,.08); }
    .costs-table th { text-align: left; color: #9fb0c9; font-weight: 700; }
    .costs-table td.cost, .costs-table th.cost { text-align: right; font-variant-numeric: tabular-nums; }
    .feedin-toggle { display:inline-flex; align-items:center; gap:6px; cursor:pointer; }
    .line-swatch { width:18px; height:0; border-top:3px solid #38bdf8; display:inline-block; }
  </style>

  <!-- Try to load Chart.js early; JS below also has a fallback to local assets -->
  <script src="https://cdn.jsdelivr.net/npm/chart.js@4.4.1/dist/chart.umd.min.js"></script>
  <script>
    const BASEURL = "$BASEURL";
  </script>
</head>
<body id="ekz-plugin" class="plugincontent">
  <div class="app-header">
    <div class="banner">
      <div class="title">EKZ – Preise (berechnet)</div>
    </div>
  </div>

  <div class="nav-actions">
    <a class="btn btn-slate"   href="/admin/system/index.cgi"><span class="emoji">🏠</span> LoxBerry Home</a>
    <a class="btn btn-primary" href="start.cgi"><span class="emoji">🔐</span> Sign in (OIDC)</a>
    <a class="btn btn-green"   href="index.cgi?fetch=1" id="navFetch"><span class="emoji">⚡</span> Fetch now</a>
    <a class="btn btn-slate"   href="health.cgi"><span class="emoji">🩺</span> Health</a>
    <a class="btn btn-primary" href="settings.cgi"><span class="emoji">⚙️</span> Settings</a>
  </div>

  <div class="container">
    <!-- Chart card -->
    <div class="card">
      <!-- Day navigation -->
      <div class="day-nav">
        <button id="btnPrevDay" class="btn btn-nav" title="Previous day">◀ Left</button>
        <div id="dayLabel" class="day-label">Today</div>
        <button id="btnNextDay" class="btn btn-nav" title="Next day">Right ▶</button>
      </div>

      <div class="controls">
        <button id="btnFetch" class="btn"><span class="emoji">⚡</span> Fetch now</button>
        <label for="view" class="sr-only">View</label>
        <select id="view">
          <option value="intervals" selected>15‑minute intervals (total)</option>
          <option value="hourly">Hourly average (total)</option>
        </select>
        <span class="muted small">Bars colored by relative level (very low → very high)</span>
      </div>
      <div id="status" class="status muted" role="status" aria-live="polite">Loading…</div>
      <div id="chartwrap">
        <canvas id="priceChart" aria-label="Price chart" role="img"></canvas>
      </div>
      <div class="legend">
        <span><span class="dot" style="background:#16a34a"></span>Sehr niedrig</span>
        <span><span class="dot" style="background:#4ade80"></span>Niedrig</span>
        <span><span class="dot" style="background:#fbbf24"></span>Hoch</span>
        <span><span class="dot" style="background:#ef4444"></span>Sehr hoch</span>
        <label id="feedinToggleWrap" class="feedin-toggle" style="display:none;">
          <input type="checkbox" id="feedinToggle" checked>
          <span class="line-swatch"></span>Rückliefertarif (feed-in)
        </label>
      </div>
      <div id="feedinNote" class="small muted" style="margin-top:.4rem;"></div>
    </div>

    <!-- Next 24 hours table -->
    <div class="card" id="next24h-card">
      <div style="display:flex;align-items:baseline;gap: 10px;">
        <h3 style="margin:0;">Next 24 hours</h3>
        <span class="small muted">Hourly average = mean of four 15‑min intervals</span>
      </div>
      <div id="next24h-note" class="small muted" style="margin-top:6px;">Reading computed costs…</div>
      <table class="costs-table" id="next24h-table" style="display:none;">
        <thead>
          <tr>
            <th scope="col">Hour (local)</th>
            <th scope="col" class="cost">Purchase (CHF/kWh)</th>
            <th scope="col" class="cost feedin-col" style="display:none;">Feed-in (CHF/kWh)</th>
          </tr>
        </thead>
        <tbody id="next24h-body"></tbody>
      </table>
    </div>
  </div>

  <script>
HTML_HEAD

# Emit JavaScript using a single-quoted heredoc so Perl doesn't try to parse JS keywords
print <<'JAVASCRIPT';
(() => {
  const $ = (sel) => document.querySelector(sel);
  const status = $('#status');
  const viewSel = $('#view');
  const btnFetch = $('#btnFetch');
  const navFetch = $('#navFetch');
  const btnPrevDay = $('#btnPrevDay');
  const btnNextDay = $('#btnNextDay');
  const dayLabel = $('#dayLabel');
  const ctx = document.getElementById('priceChart').getContext('2d');

  const next24Note  = $('#next24h-note');
  const next24Table = $('#next24h-table');
  const next24Body  = $('#next24h-body');
  const feedinToggleWrap = $('#feedinToggleWrap');
  const feedinToggle = $('#feedinToggle');
  const feedinNote = $('#feedinNote');
  const FEEDIN_COLOR = '#38bdf8';

  // Remember whether the user hid the feed-in line
  try { feedinToggle.checked = localStorage.getItem('ekz_show_feedin') !== '0'; } catch {}

  let chart;
  let lastReport = null;
  let currentDayOffset = 0; // 0 = today, 1 = tomorrow

  // kind: 'info' | 'ok' | 'warn' | 'err' (true = 'err' for older calls)
  function setStatus(msg, kind='info') {
    if (kind === true) kind = 'err';
    if (kind === false) kind = 'info';
    status.textContent = msg;
    status.className = 'status ' + (kind === 'info' ? 'muted' : kind);
  }

  function updateDayNavigation() {
    // Update label
    if (currentDayOffset === 0) {
      dayLabel.textContent = 'Today';
    } else if (currentDayOffset === 1) {
      dayLabel.textContent = 'Tomorrow';
    } else {
      const date = new Date();
      date.setDate(date.getDate() + currentDayOffset);
      dayLabel.textContent = date.toLocaleDateString(undefined, { weekday: 'short', month: 'short', day: 'numeric' });
    }

    // Update button states
    btnPrevDay.classList.toggle('active', currentDayOffset === 0);
    btnNextDay.classList.toggle('active', currentDayOffset === 1);
    
    // Disable prev button if we're at today
    btnPrevDay.disabled = currentDayOffset <= 0;
  }

  function loadScript(src) {
    return new Promise((resolve, reject) => {
      const s = document.createElement('script');
      s.src = src;
      s.async = true;
      s.onload = () => resolve();
      s.onerror = () => reject(new Error('Failed to load ' + src));
      document.head.appendChild(s);
    });
  }

  async function ensureChartLib() {
    if (window.Chart) return;
    try { await loadScript('https://cdn.jsdelivr.net/npm/chart.js@4.4.1/dist/chart.umd.min.js'); } catch {}
    if (window.Chart) return;
    const local = (typeof BASEURL === 'string' ?  BASEURL : '.') + '/assets/chart.umd.min.js';
    try { await loadScript(local); } catch {}
    if (! window.Chart) throw new Error('Chart.js not available');
  }

  async function ensureTimeAdapter() {
    const hasAdapter = () => ! !(window.Chart && Chart._adapters && Chart._adapters._date && Chart._adapters._date.parse);
    if (hasAdapter()) return;
    try {
      await loadScript('https://cdn.jsdelivr.net/npm/chartjs-adapter-date-fns@3/dist/chartjs-adapter-date-fns.bundle.min.js');
    } catch (e) {
      console.warn('CDN adapter failed:', e.message);
    }
    if (hasAdapter()) return;
    const local = (typeof BASEURL === 'string' ? BASEURL :  '.') + '/assets/chartjs-adapter-date-fns.bundle.min.js';
    try { await loadScript(local); } catch (e) { console.error('Local adapter failed:', e.message); }
  }

  function colorByQuantiles(values) {
    const vs = [...values].filter(v => Number.isFinite(v)).sort((a,b)=>a-b);
    const q = (p) => {
      if (vs.length === 0) return 0;
      const idx = (vs.length-1) * p;
      const lo = Math.floor(idx), hi = Math.ceil(idx);
      if (lo === hi) return vs[lo];
      return vs[lo] + (vs[hi]-vs[lo])*(idx-lo);
    };
    const q25 = q(0.25), q50 = q(0.50), q75 = q(0.75);
    return (v) => v <= q25 ? '#16a34a' : v <= q50 ? '#4ade80' : v <= q75 ? '#fbbf24' :  '#ef4444';
  }

  function getStartAndEndOfDay(dayOffset) {
    const start = new Date();
    start.setDate(start.getDate() + dayOffset);
    start.setHours(0, 0, 0, 0);
    
    const end = new Date(start);
    end.setDate(end.getDate() + 1);
    
    return { start:  start.getTime(), end: end.getTime() };
  }

  // Local date (YYYY-MM-DD) of the day currently shown
  function selectedDayKey() {
    const d = new Date(getStartAndEndOfDay(currentDayOffset).start);
    const pad = (n) => String(n).padStart(2, '0');
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
  }

  // EKZ only returns feed-in prices for plants on the dynamic feed-in tariff (from 2027)
  function feedinDays() {
    return new Set(lastReport && Array.isArray(lastReport.feed_in_days) ? lastReport.feed_in_days : []);
  }

  // Points for the selected day: x = start, y = purchase price, f = feed-in price
  function pointsFromReport(mode) {
    if (!lastReport) return [];
    const { start, end } = getStartAndEndOfDay(currentDayOffset);
    const hourly = mode === 'hourly';
    const rows = hourly
      ? (Array.isArray(lastReport.hourly) ? lastReport.hourly : [])
      : (Array.isArray(lastReport.intervals) ? lastReport.intervals : []);
    return rows
      .map(r => {
        const x = hourly ? r.hour_start : r.start_timestamp;
        return {
          x,
          y: Number((hourly ? r.avg_total_chf : r.total_chf) || 0),
          f: Number((hourly ? r.avg_feed_in_chf_per_kwh : r.feed_in_chf_per_kwh) || 0),
          _t: Date.parse(x),
        };
      })
      .filter(p => !isNaN(p._t) && p._t >= start && p._t < end)
      .map(({ x, y, f }) => ({ x, y, f }));
  }

  function updateFeedinNote() {
    const any = !!(lastReport && lastReport.feed_in_available);
    const today = feedinDays().has(selectedDayKey());
    feedinToggleWrap.style.display = any ? '' : 'none';
    if (!any) {
      feedinNote.textContent = 'Rückliefertarif: not provided by EKZ for your connection. '
        + 'Expected from 01.01.2027 for plants paid the dynamic feed-in tariff (via the linked EKZ account).';
    } else if (!today) {
      feedinNote.textContent = 'Rückliefertarif: no feed-in prices from EKZ for this day.';
    } else {
      feedinNote.textContent = 'Rückliefertarif: dynamic feed-in price from EKZ (incl. HKN where applicable). '
        + 'The gap to the purchase price is what a self-used kWh saves compared with exporting it.';
    }
  }

  function fmtLabel(iso, hourly=false) {
    const d = new Date(iso);
    if (isNaN(d)) return iso;
    return d.toLocaleString(undefined, {
      weekday: 'short',
      hour: '2-digit',
      minute: hourly ? undefined : '2-digit',
      month: 'short',
      day: '2-digit'
    }).replace(',','');
  }

  async function renderChart(mode) {
    await ensureChartLib();
    await ensureTimeAdapter();

    const hourly = mode === 'hourly';
    const unit = hourly ? 'hour' : 'minute';
    const points = pointsFromReport(mode);
    const colorFn = colorByQuantiles(points.map(p => p.y));
    const adapterReady = !!(window.Chart && Chart._adapters && Chart._adapters._date && Chart._adapters._date.parse);
    const showFeedin = feedinDays().has(selectedDayKey()) && feedinToggle.checked;

    updateFeedinNote();

    const existing = (window.Chart && Chart.getChart) ? Chart.getChart(document.getElementById('priceChart')) : null;
    if (existing) existing.destroy();

    if (points.length === 0) {
      const dayName = currentDayOffset === 0 ? 'today' : currentDayOffset === 1 ? 'tomorrow' : 'this day';
      setStatus(`No data available for ${dayName}. Try fetching data.`, 'warn');
    }

    // Time axis if the date adapter loaded, otherwise plain labels
    const xs = adapterReady ? points.map(p => p.x) : points.map(p => fmtLabel(p.x, hourly));
    const series = (key) => adapterReady
      ? points.map((p, i) => ({ x: xs[i], y: p[key] }))
      : points.map(p => p[key]);

    const datasets = [{
      type: 'bar',
      label: 'Purchase',
      data: series('y'),
      parsing: adapterReady ? false : undefined,
      backgroundColor: points.map(p => colorFn(p.y)),
      borderRadius: 4,
      order: 2,
    }];
    if (showFeedin) {
      datasets.push({
        type: 'line',
        label: 'Feed-in',
        data: series('f'),
        parsing: adapterReady ? false : undefined,
        borderColor: FEEDIN_COLOR,
        backgroundColor: FEEDIN_COLOR,
        borderWidth: 2,
        pointRadius: 0,
        pointHoverRadius: 4,
        stepped: hourly ? false : 'before',
        order: 1,
      });
    }

    const fmt = (v) => Number(v).toFixed(4);
    const xScale = adapterReady
      ? { type: 'time', time: { unit, displayFormats: { hour: 'HH:mm', minute: 'HH:mm' } },
          ticks: { source: 'data', color: '#cbd5e1', maxRotation: 0, autoSkip: true },
          grid: { color: 'rgba(148,163,184,0.15)' } }
      : { type: 'category', ticks: { color: '#cbd5e1', maxRotation: 0, autoSkip: true },
          grid: { color: 'rgba(148,163,184,0.15)' } };

    const data = adapterReady ? { datasets } : { labels: xs, datasets };
    const options = {
      responsive: true,
      maintainAspectRatio: false,
      interaction: { mode: 'index', intersect: false },
      scales: {
        x: xScale,
        y: {
          ticks: { color: '#cbd5e1' },
          grid: { color: 'rgba(148,163,184,0.15)' },
          title: { display: true, text: 'CHF/kWh', color: '#cbd5e1' }
        }
      },
      plugins: {
        legend: { display: false },
        tooltip: {
          callbacks: {
            title: (items) => {
              const p = points[items?.[0]?.dataIndex];
              if (!p) return '';
              const d = new Date(p.x);
              return isNaN(d) ? String(p.x) : d.toLocaleString(undefined,
                { hour: '2-digit', minute: '2-digit', weekday: 'short', month: 'short', day: '2-digit' });
            },
            label: (ctx) => {
              const p = points[ctx.dataIndex];
              return ctx.dataset.type === 'line'
                ? ` Feed-in: ${fmt(p.f)} CHF/kWh`
                : ` Purchase: ${fmt(p.y)} CHF/kWh`;
            },
            footer: (items) => {
              if (!showFeedin) return '';
              const p = points[items?.[0]?.dataIndex];
              return p ? `Difference: ${fmt(p.y - p.f)} CHF/kWh` : '';
            }
          }
        }
      }
    };

    chart = new Chart(ctx, { data, options });
  }

  function fillNext24Hours() {
    if (! lastReport) return;

    const now = Date.now();
    const items = (Array.isArray(lastReport.hourly) ? lastReport.hourly : [])
      .map(h => Object.assign({ _t: Date.parse(h.hour_start) }, h))
      .filter(h => !isNaN(h._t) && h._t >= now)
      .sort((a,b) => a._t - b._t)
      .slice(0, 24);

    if (items.length === 0) {
      next24Note.textContent = 'No hourly data available. Press "Fetch now".';
      next24Note.style.display = '';
      next24Table.style.display = 'none';
      return;
    }

    const days = feedinDays();
    const showFeedin = items.some(h => days.has(String(h.hour_start).slice(0, 10)));
    document.querySelectorAll('#next24h-table .feedin-col')
      .forEach(el => { el.style.display = showFeedin ? '' : 'none'; });

    next24Body.innerHTML = '';
    for (const h of items) {
      const tr = document.createElement('tr');
      const tdTime = document.createElement('td');
      const tdCost = document.createElement('td');
      const d = new Date(h.hour_start);
      tdTime.textContent = isNaN(d)
        ? h.hour_start
        : d.toLocaleString(undefined, { weekday: 'short', hour: '2-digit', minute: '2-digit', month: 'short', day: '2-digit' }).replace(',','');
      tdCost.textContent = Number(h.avg_total_chf || 0).toFixed(4);
      tdCost.className = 'cost';
      tr.appendChild(tdTime);
      tr.appendChild(tdCost);
      if (showFeedin) {
        const tdFeed = document.createElement('td');
        tdFeed.className = 'cost';
        tdFeed.textContent = days.has(String(h.hour_start).slice(0, 10))
          ? Number(h.avg_feed_in_chf_per_kwh || 0).toFixed(4) : '–';
        tr.appendChild(tdFeed);
      }
      next24Body.appendChild(tr);
    }
    next24Note.style.display = 'none';
    next24Table.style.display = '';
  }

  const SKIP_REASONS = {
    within_grace_period: 'EKZ publishes tomorrow\'s prices shortly after 19:00. Please try again in a few minutes.',
    not_published_yet:   'Tomorrow\'s prices are not published yet (after 19:00).',
    not_scheduled_now:   'Fetch skipped by the schedule.',
    already_fetched_today: 'Already fetched today.',
  };

  async function loadComputed() {
    const r = await fetch('compute_costs.cgi?nopublish=1', { cache: 'no-store' });
    if (!r.ok) throw new Error('Computing prices failed: HTTP ' + r.status);
    const rep = await r.json();
    if (rep && rep.error) throw new Error('Computing prices failed: ' + (rep.message || rep.error));
    lastReport = rep;
    updateDayNavigation();
    await renderChart(viewSel.value);
    fillNext24Hours();
  }

  // Runs the backend fetch, then redraws chart and table without leaving the page.
  async function fetchBackendAndCompute() {
    setStatus('Downloading prices from EKZ…');
    const r1 = await fetch('run_rolling_fetch.cgi?force=1', { cache: 'no-store' });
    if (!r1.ok) throw new Error('Download failed: HTTP ' + r1.status);
    let res;
    try { res = await r1.json(); } catch { throw new Error('Download failed: unexpected response from run_rolling_fetch.cgi'); }

    if (res.error === 'link_required' && res.linking_process_redirect_uri) {
      status.className = 'status warn';
      status.textContent = 'Your EMS is not linked to your EKZ account yet. ';
      const a = document.createElement('a');
      a.href = res.linking_process_redirect_uri;
      a.textContent = 'Complete linking';
      status.appendChild(a);
      return;
    }
    if (res.error === 'not_signed_in') {
      setStatus('Not signed in to EKZ. Use "Sign in (OIDC)" first.', 'warn');
      return;
    }
    if (res.error) throw new Error('Download failed: ' + (res.message || res.error));
    if (res.skipped) {
      setStatus(SKIP_REASONS[res.reason] || ('Fetch skipped: ' + res.reason), 'warn');
      return;
    }

    // Show the day that was just downloaded (after 19:00 that is tomorrow)
    const fetchedStart = Date.parse(res.from || '');
    if (!isNaN(fetchedStart)) {
      const t0 = new Date(); t0.setHours(0, 0, 0, 0);
      const f0 = new Date(fetchedStart); f0.setHours(0, 0, 0, 0);
      const off = Math.round((f0 - t0) / 86400000);
      if (off === 0 || off === 1) currentDayOffset = off;
    }

    setStatus('Updating chart…');
    await loadComputed();

    const n = res.interval_count || 0;
    const day = (res.from || '').slice(0, 10);
    const src = res.source === 'customer' ? 'your EKZ customer tariff'
              : res.source === 'public' ? 'the public EKZ tariff' : (res.source || 'EKZ');
    const at = new Date().toLocaleTimeString(undefined, { hour: '2-digit', minute: '2-digit' });
    if (n === 0) {
      setStatus(`EKZ returned no prices for ${day || 'the requested day'}. Chart shows the last stored data.`, 'warn');
    } else if (res.influx_enabled && res.influx_written === false) {
      setStatus(`Downloaded ${n} prices for ${day} at ${at}, chart updated — but writing to InfluxDB failed: `
        + `${res.influx_error || 'unknown error'}. Check the InfluxDB settings.`, 'warn');
    } else {
      setStatus(`✓ Downloaded ${n} prices for ${day} from ${src} at ${at}. Chart updated`
        + (res.influx_written ? ', InfluxDB updated.' : '.'), 'ok');
    }
  }

  async function onFetchClick(e) {
    e.preventDefault();
    if (btnFetch.disabled) return;
    btnFetch.disabled = true;
    navFetch.setAttribute('aria-disabled', 'true');
    navFetch.style.pointerEvents = 'none';
    navFetch.style.opacity = '0.6';
    status.scrollIntoView({ behavior: 'smooth', block: 'center' });
    try {
      await fetchBackendAndCompute();
    } catch (err) {
      setStatus(err.message, 'err');
    } finally {
      btnFetch.disabled = false;
      navFetch.removeAttribute('aria-disabled');
      navFetch.style.pointerEvents = '';
      navFetch.style.opacity = '';
    }
  }

  btnFetch.addEventListener('click', onFetchClick);
  navFetch.addEventListener('click', onFetchClick);

  btnPrevDay.addEventListener('click', async () => {
    if (currentDayOffset > 0) {
      currentDayOffset--;
      updateDayNavigation();
      await renderChart(viewSel.value);
    }
  });

  btnNextDay.addEventListener('click', async () => {
    currentDayOffset++;
    updateDayNavigation();
    await renderChart(viewSel.value);
  });

  viewSel.addEventListener('change', () => renderChart(viewSel.value));
  feedinToggle.addEventListener('change', () => {
    try { localStorage.setItem('ekz_show_feedin', feedinToggle.checked ? '1' : '0'); } catch {}
    renderChart(viewSel.value);
  });

  // Initial load: read stored prices only (no download, no MQTT/Influx publish)
  (async () => {
    try {
      setStatus('Loading stored prices…');
      await loadComputed();
      setStatus('Showing stored prices. Press "Fetch now" to download the latest from EKZ.');
    } catch (err) {
      console.error('Load error:', err);
      setStatus(err.message, 'err');
    }
    // "Fetch now" on the Settings or chart page links here with ?fetch=1
    const params = new URLSearchParams(location.search);
    if (params.get('fetch') === '1') {
      params.delete('fetch');
      history.replaceState(null, '', location.pathname + (params.toString() ? '?' + params : ''));
      await onFetchClick(new Event('click'));
    }
  })();
})();
JAVASCRIPT

# Tail HTML (close script and body)
print <<"HTML_TAIL";
  </script>
</body>
</html>
HTML_TAIL
