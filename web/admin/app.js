/* Homelab Admin dashboard — static, dependency-free, no external CDN. */
(function () {
  'use strict';

  var API_BASE = 'api/';
  try {
    API_BASE = new URL('api/', document.baseURI).pathname;
  } catch (e) {
    API_BASE = 'api/';
  }

  var APP_RE = /^[a-z0-9][a-z0-9_-]{0,57}$/;
  var IMAGE_RE = /^[A-Za-z0-9][A-Za-z0-9._\/:@-]*$/;
  var MEM_RE = /^[0-9]{1,6}[bBkKmMgG]?$/;
  var CPU_RE = /^[0-9]{1,2}(\.[0-9]{1,2})?$/;
  var PORT_RE = /^[0-9]{1,5}$/;
  var SESSION_KEY = 'homelab_admin_token';

  var state = {
    token: '',
    activeTab: 'overview'
  };
  var toastTimer = null;

  // -- tiny DOM helper (textContent only; untrusted data never parsed as HTML)
  function $(id) {
    return document.getElementById(id);
  }

  function el(tag, opts, children) {
    var node = document.createElement(tag);
    if (opts) {
      Object.keys(opts).forEach(function (key) {
        var value = opts[key];
        if (key === 'text') {
          node.textContent = value == null ? '' : String(value);
        } else if (key === 'class') {
          node.className = value;
        } else if (key.indexOf('on') === 0 && typeof value === 'function') {
          node.addEventListener(key.slice(2).toLowerCase(), value);
        } else if (value === true) {
          node.setAttribute(key, '');
        } else if (value !== false && value != null) {
          node.setAttribute(key, value);
        }
      });
    }
    if (children != null) {
      if (Array.isArray(children)) {
        children.forEach(function (child) {
          if (child == null) return;
          node.appendChild(
            typeof child === 'string' ? document.createTextNode(child) : child
          );
        });
      } else if (typeof children === 'string') {
        node.textContent = children;
      } else {
        node.appendChild(children);
      }
    }
    return node;
  }

  function text(value, fallback) {
    if (value === undefined || value === null || value === '') {
      return fallback === undefined ? '' : fallback;
    }
    return String(value);
  }

  function toast(message, kind) {
    var box = $('toast');
    box.textContent = message;
    box.className = 'toast ' + (kind || 'info');
    box.hidden = false;
    if (toastTimer) window.clearTimeout(toastTimer);
    toastTimer = window.setTimeout(function () {
      box.hidden = true;
      box.className = 'toast';
    }, 6000);
  }

  function handleError(err) {
    if (err && err.status === 401) {
      toast('Unauthorized: enter a valid admin token.', 'error');
    } else {
      toast((err && err.message) || 'Request failed', 'error');
    }
  }

  // -- token handling: sessionStorage only (never localStorage)
  function readStoredToken() {
    try {
      return window.sessionStorage.getItem(SESSION_KEY) || '';
    } catch (e) {
      return '';
    }
  }

  function storeToken(token) {
    try {
      if (token) {
        window.sessionStorage.setItem(SESSION_KEY, token);
      } else {
        window.sessionStorage.removeItem(SESSION_KEY);
      }
    } catch (e) {
      /* storage may be unavailable; keep token in memory only */
    }
  }

  function setToken(token) {
    state.token = token || '';
    storeToken(state.token);
    $('token-input').value = state.token;
    $('lock-btn').hidden = !state.token;
  }

  function showLockedState() {
    var cards = $('overview-cards');
    cards.textContent = '';
    cards.appendChild(
      cardEl(
        'Locked',
        'Enter the admin token above',
        'The token is kept in sessionStorage for this tab only (never localStorage).'
      )
    );
    ['images-body', 'containers-body', 'audit-body', 'database-body'].forEach(function (id) {
      $(id).textContent = '';
    });
    ['services-list', 'limits-list', 'budget-indicator', 'database-summary'].forEach(function (id) {
      $(id).textContent = '';
    });
  }

  function clearToken() {
    state.token = '';
    storeToken('');
    $('lock-btn').hidden = true;
    $('token-input').value = '';
    showLockedState();
  }

  // -- API wrapper
  async function api(path, opts) {
    opts = opts || {};
    var headers = { Accept: 'application/json' };
    if (opts.headers) {
      Object.keys(opts.headers).forEach(function (k) {
        headers[k] = opts.headers[k];
      });
    }
    if (state.token) {
      headers.Authorization = 'Bearer ' + state.token;
    }
    var body;
    if (opts.body !== undefined) {
      headers['Content-Type'] = 'application/json';
      body = JSON.stringify(opts.body);
    }
    var response = await fetch(API_BASE + String(path).replace(/^\/+/, ''), {
      method: opts.method || 'GET',
      headers: headers,
      body: body,
      cache: 'no-store',
      credentials: 'omit'
    });
    var data = null;
    try {
      data = await response.json();
    } catch (e) {
      data = null;
    }
    if (response.status === 401) {
      clearToken();
      var authErr = new Error(
        (data && (data.message || data.error)) || 'Unauthorized'
      );
      authErr.status = 401;
      throw authErr;
    }
    if (!response.ok || (data && data.ok === false)) {
      var err = new Error(
        (data && (data.message || data.error)) || 'HTTP ' + response.status
      );
      err.status = response.status;
      err.data = data;
      throw err;
    }
    if (data === null) {
      throw new Error('Invalid JSON response from wrapper');
    }
    return data;
  }

  // -- small formatting helpers
  function humanUptime(seconds) {
    var s = Number(seconds) || 0;
    var d = Math.floor(s / 86400);
    var h = Math.floor((s % 86400) / 3600);
    var m = Math.floor((s % 3600) / 60);
    if (d > 0) return d + 'd ' + h + 'h ' + m + 'm';
    if (h > 0) return h + 'h ' + m + 'm';
    return m + 'm';
  }

  function cardEl(title, value, detail, extras) {
    var card = el('div', { class: 'card' });
    card.appendChild(el('h2', { text: title }));
    if (value) card.appendChild(el('div', { class: 'value', text: value }));
    if (detail) card.appendChild(el('div', { class: 'detail', text: detail }));
    if (extras) {
      extras.forEach(function (node) {
        if (node) card.appendChild(node);
      });
    }
    return card;
  }

  function makeBar(pct, warn) {
    var fill = el('div', { class: 'bar-fill' + (warn ? ' warn' : '') });
    var clamped = Math.max(0, Math.min(100, Number(pct) || 0));
    fill.style.width = clamped + '%';
    return el('div', { class: 'bar' }, fill);
  }

  function containerName(c) {
    return String((c && (c.Names || c.Name)) || '').replace(/^\//, '');
  }

  function emptyRow(tbody, colspan, message) {
    tbody.appendChild(
      el('tr', null, el('td', { colspan: String(colspan), class: 'muted', text: message }))
    );
  }

  // -- overview
  async function loadOverview() {
    var results = await Promise.all([api('sysinfo'), api('docker/status')]);
    renderOverview(results[0].data || {}, results[1].data || {});
  }

  function renderOverview(sys, st) {
    var cards = $('overview-cards');
    cards.textContent = '';

    cards.appendChild(
      cardEl(
        'Host',
        text(sys.hostname, '-'),
        text(sys.os, '-') + ' · kernel ' + text(sys.kernel, '-') + ' · ' + text(sys.arch, '-')
      )
    );
    cards.appendChild(
      cardEl(
        'Uptime / versions',
        humanUptime(sys.uptime_seconds),
        'Python ' + text(sys.python_version, '-') + ' · Docker ' + text(sys.docker_version, '-')
      )
    );

    var memUsed = Number(sys.mem_used_mb) || 0;
    var memTotal = Number(sys.mem_total_mb) || 0;
    var memPct = memTotal ? Math.round((memUsed * 100) / memTotal) : 0;
    cards.appendChild(
      cardEl(
        'Host RAM',
        memUsed + ' / ' + memTotal + ' MB (' + memPct + '%)',
        'Swap ' + text(sys.swap_used_mb, '0') + ' / ' + text(sys.swap_total_mb, '0') + ' MB',
        [makeBar(memPct, memPct >= 85)]
      )
    );

    var budget = Number(st.ram_budget_mb) || 0;
    var budgetUsed = Number(st.ram_budget_used_mb) || 0;
    var budgetRemaining = Math.max(0, budget - budgetUsed);
    var budgetPct = budget ? Math.round((budgetUsed * 100) / budget) : 0;
    cards.appendChild(
      cardEl(
        'App RAM budget',
        budgetUsed + ' / ' + budget + ' MB',
        'Remaining ' + budgetRemaining + ' MB of app limits',
        [makeBar(budgetPct, budgetPct >= 90)]
      )
    );

    var diskFree = Number(st.disk_free_gb) || 0;
    var diskTotal = Number(st.disk_total_gb) || 0;
    var diskPct = Number(st.disk_used_pct) || 0;
    var warnPct = Number(st.disk_warn_pct) || 80;
    var diskWarn = st.disk_warn === true || diskPct >= warnPct;
    var diskCard = cardEl(
      'Disk /',
      diskFree + ' GB free of ' + diskTotal + ' GB',
      diskPct + '% used · warning >= ' + warnPct + '%',
      [makeBar(diskPct, diskWarn)]
    );
    if (diskWarn) diskCard.classList.add('warn');
    cards.appendChild(diskCard);

    var dockerCard = cardEl(
      'Docker',
      text(st.containers_running, '0') + ' running / ' + text(st.containers_total, '0') + ' total',
      text(st.images, '0') + ' images · daemon ' + (st.docker_available ? 'available' : 'unavailable')
    );
    if (!st.docker_available) dockerCard.classList.add('warn');
    cards.appendChild(dockerCard);

    var services = sys.services || {};
    var box = $('services-list');
    box.textContent = '';
    ['ssh', 'tailscaled', 'caddy', 'docker', 'ufw'].forEach(function (name) {
      var status = services[name] || 'unknown';
      var cls = status === 'active' ? 'active' : (status === 'unknown' ? 'unknown' : 'inactive');
      box.appendChild(el('span', { class: 'badge ' + cls, text: name + ': ' + status }));
    });
  }

  // -- images
  async function loadImages() {
    var res = await api('docker/images');
    renderImages(res.data || []);
  }

  function renderImages(rows) {
    var tbody = $('images-body');
    tbody.textContent = '';
    if (!rows.length) {
      emptyRow(tbody, 5, 'No images found.');
      return;
    }
    rows.forEach(function (img) {
      var repo = text(img.Repository, '<none>');
      var tag = text(img.Tag, '<none>');
      var name = repo + ':' + tag;
      var delBtn = el('button', {
        type: 'button',
        class: 'danger small',
        text: 'Delete',
        onclick: function () {
          removeImage(name);
        }
      });
      tbody.appendChild(
        el('tr', null, [
          el('td', { class: 'mono', text: name }),
          el('td', { class: 'mono', text: text(img.ID, '').slice(0, 12) }),
          el('td', { text: text(img.Size, '-') }),
          el('td', { text: text(img.CreatedSince, text(img.CreatedAt, '-')) }),
          el('td', null, delBtn)
        ])
      );
    });
  }

  async function onPullSubmit(ev) {
    ev.preventDefault();
    var input = $('pull-image');
    var image = input.value.trim();
    if (!IMAGE_RE.test(image)) {
      toast('Invalid image reference (allowed: letters, digits, . _ / : @ -).', 'error');
      return;
    }
    try {
      var res = await api('docker/images/pull', {
        method: 'POST',
        body: { image: image }
      });
      toast(res.message || 'Pulled ' + image, 'ok');
      input.value = '';
      await loadImages();
    } catch (err) {
      handleError(err);
    }
  }

  async function removeImage(image) {
    if (!window.confirm(
      'Delete image "' + image + '"?\n\n' +
      'Deletion is refused if a container still uses it. Volumes are never removed.'
    )) {
      return;
    }
    try {
      var res = await api('docker/images', {
        method: 'DELETE',
        body: { image: image, confirm: true }
      });
      toast(res.message || 'Removed ' + image, 'ok');
      await loadImages();
    } catch (err) {
      handleError(err);
    }
  }

  async function onPrune() {
    if (!window.confirm(
      'Prune dangling images?\n\nOnly unused dangling images/build cache are affected. Data volumes are never removed.'
    )) {
      return;
    }
    try {
      var res = await api('docker/images/prune', {
        method: 'POST',
        body: { confirm: true }
      });
      toast(res.message || 'Prune requested', 'ok');
      await loadImages();
    } catch (err) {
      handleError(err);
    }
  }

  // -- containers
  async function loadContainers() {
    var res = await api('docker/containers');
    renderContainers(res.data || []);
  }

  function renderContainers(rows) {
    var tbody = $('containers-body');
    tbody.textContent = '';
    if (!rows.length) {
      emptyRow(tbody, 6, 'No containers found.');
      return;
    }
    rows.forEach(function (c) {
      var name = containerName(c) || '-';
      var state = String(c.State || '').toLowerCase();
      var actions = el('div', { class: 'actions' });
      if (state === 'running') {
        actions.appendChild(el('button', {
          type: 'button', class: 'secondary small', text: 'Stop',
          onclick: function () { containerAction(name, 'stop'); }
        }));
        actions.appendChild(el('button', {
          type: 'button', class: 'secondary small', text: 'Restart',
          onclick: function () { containerAction(name, 'restart'); }
        }));
      } else {
        actions.appendChild(el('button', {
          type: 'button', class: 'secondary small', text: 'Start',
          onclick: function () { containerAction(name, 'start'); }
        }));
      }
      actions.appendChild(el('button', {
        type: 'button', class: 'danger small', text: 'Remove',
        onclick: function () { removeContainer(name); }
      }));
      tbody.appendChild(
        el('tr', null, [
          el('td', { class: 'mono', text: name }),
          el('td', { class: 'mono', text: text(c.Image, '-') }),
          el('td', { text: state || '-' }),
          el('td', { text: text(c.Status, '-') }),
          el('td', { class: 'mono', text: text(c.Ports, '-') }),
          el('td', null, actions)
        ])
      );
    });
  }

  async function containerAction(name, action) {
    try {
      var res = await api(
        'docker/containers/' + encodeURIComponent(name) + '/' + action,
        { method: 'POST' }
      );
      toast(res.message || (action + ' ' + name + ' ok'), 'ok');
      await loadContainers();
    } catch (err) {
      handleError(err);
    }
  }

  async function removeContainer(name) {
    if (!window.confirm(
      'Remove container "' + name + '"?\n\n' +
      'Data volumes in /opt/homelab/data are NOT deleted. Only the container is removed.'
    )) {
      return;
    }
    try {
      var res = await api('docker/containers/' + encodeURIComponent(name), {
        method: 'DELETE',
        body: { confirm: true }
      });
      toast(res.message || 'Removed container ' + name, 'ok');
      await loadContainers();
    } catch (err) {
      handleError(err);
    }
  }

  // -- limits
  async function loadLimits() {
    var results = await Promise.all([api('docker/status'), api('docker/containers')]);
    renderBudget(results[0].data || {});
    renderLimits(results[1].data || []);
  }

  function renderBudget(st) {
    var budget = Number(st.ram_budget_mb) || 0;
    var used = Number(st.ram_budget_used_mb) || 0;
    var remaining = Math.max(0, budget - used);
    var pct = budget ? Math.min(100, Math.round((used * 100) / budget)) : 0;
    var wrap = $('budget-indicator');
    wrap.textContent = '';
    wrap.appendChild(
      el('div', { class: 'budget-head' }, [
        el('strong', {
          text: 'RAM budget: ' + used + ' / ' + budget + ' MB (remaining ' + remaining + ' MB)'
        }),
        el('span', {
          class: 'muted',
          text: 'Applies to runtime and syncs apps/<name>/.env (MEM_LIMIT / CPU_LIMIT)'
        })
      ])
    );
    wrap.appendChild(makeBar(pct, pct >= 90));
  }

  function renderLimits(rows) {
    var list = $('limits-list');
    list.textContent = '';
    if (!rows.length) {
      list.appendChild(el('p', { class: 'muted', text: 'No containers to configure.' }));
      return;
    }
    rows.forEach(function (c) {
      var name = containerName(c) || '-';
      var memInput = el('input', {
        type: 'text', placeholder: 'e.g. 256m', spellcheck: 'false', autocapitalize: 'off'
      });
      var cpuInput = el('input', {
        type: 'text', placeholder: 'e.g. 0.50', spellcheck: 'false', autocapitalize: 'off'
      });
      var applyBtn = el('button', {
        type: 'button', text: 'Apply limits',
        onclick: function () {
          applyLimits(name, memInput.value.trim(), cpuInput.value.trim());
        }
      });
      var card = el('div', { class: 'limit-card' }, [
        el('div', { class: 'limit-title mono', text: name }),
        el('div', { class: 'limit-row' }, [
          el('label', null, ['mem_limit', memInput]),
          el('label', null, ['cpus', cpuInput]),
          applyBtn
        ])
      ]);
      list.appendChild(card);
    });
  }

  async function applyLimits(name, mem, cpus) {
    if (!MEM_RE.test(mem) || /^0+[bBkKmMgG]?$/.test(mem)) {
      toast('Invalid mem_limit (examples: 64m, 256m, 1g).', 'error');
      return;
    }
    var cpuVal = Number(cpus);
    if (!CPU_RE.test(cpus) || !(cpuVal > 0) || cpuVal > 16) {
      toast('Invalid cpus (0 < cpus <= 16, e.g. 0.50).', 'error');
      return;
    }
    try {
      var res = await api(
        'docker/containers/' + encodeURIComponent(name) + '/limits',
        { method: 'PATCH', body: { mem_limit: mem, cpus: cpus } }
      );
      toast(res.message || 'Limits updated for ' + name, 'ok');
      await loadLimits();
    } catch (err) {
      handleError(err);
    }
  }

  // -- create app
  async function onCreateSubmit(ev) {
    ev.preventDefault();
    var app = $('create-app').value.trim();
    var image = $('create-image').value.trim();
    var portRaw = $('create-port').value.trim();
    var cportRaw = $('create-container-port').value.trim();
    var mem = $('create-mem').value.trim();
    var cpus = $('create-cpus').value.trim();
    var tier = $('create-tier').value;
    var dbMode = $('create-db-mode').value;
    var deploy = $('create-deploy').checked;

    if (!APP_RE.test(app)) {
      toast('Invalid app name (use ^[a-z0-9][a-z0-9_-]*$, max 58 chars).', 'error');
      return;
    }
    if (!IMAGE_RE.test(image)) {
      toast('Invalid image reference.', 'error');
      return;
    }
    if (!PORT_RE.test(portRaw)) {
      toast('Host port must be an integer 1..65535.', 'error');
      return;
    }
    var port = parseInt(portRaw, 10);
    if (!(port >= 1 && port <= 65535)) {
      toast('Host port must be an integer 1..65535.', 'error');
      return;
    }
    if (!PORT_RE.test(cportRaw)) {
      toast('Container port must be an integer 1..65535.', 'error');
      return;
    }
    var cport = parseInt(cportRaw, 10);
    if (!(cport >= 1 && cport <= 65535)) {
      toast('Container port must be an integer 1..65535.', 'error');
      return;
    }
    if (!MEM_RE.test(mem) || /^0+[bBkKmMgG]?$/.test(mem)) {
      toast('Invalid mem_limit (examples: 64m, 256m, 1g).', 'error');
      return;
    }
    var cpuVal = Number(cpus);
    if (!CPU_RE.test(cpus) || !(cpuVal > 0) || cpuVal > 16) {
      toast('Invalid cpus (0 < cpus <= 16).', 'error');
      return;
    }
    try {
      var res = await api('docker/apps', {
        method: 'POST',
        body: {
          app: app,
          image: image,
          port: port,
          container_port: cport,
          mem_limit: mem,
          cpus: cpus,
          tier: tier,
          db_mode: dbMode,
          deploy: deploy
        }
      });
      toast(res.message || 'Created ' + app, 'ok');
      $('create-form').reset();
      $('create-port').value = '3010';
      $('create-container-port').value = '80';
      $('create-mem').value = '256m';
      $('create-cpus').value = '0.50';
      $('create-db-mode').value = 'sqlite';
      activateTab('containers');
    } catch (err) {
      handleError(err);
    }
  }

  // -- audit
  async function loadAudit() {
    var raw = $('audit-lines').value.trim() || '50';
    if (!PORT_RE.test(raw)) {
      toast('Lines must be an integer 1..500.', 'error');
      return;
    }
    var n = parseInt(raw, 10);
    if (!(n >= 1 && n <= 500)) {
      toast('Lines must be an integer 1..500.', 'error');
      return;
    }
    var res = await api('docker/audit?lines=' + encodeURIComponent(String(n)));
    var entries = (res.data || []).slice().reverse();
    var tbody = $('audit-body');
    tbody.textContent = '';
    if (!entries.length) {
      emptyRow(tbody, 6, 'Audit log is empty.');
      return;
    }
    entries.forEach(function (entry) {
      var ok = entry.ok === true;
      tbody.appendChild(
        el('tr', null, [
          el('td', { class: 'mono', text: text(entry.ts, '-') }),
          el('td', { text: text(entry.actor, '-') }),
          el('td', { class: 'mono', text: text(entry.action, '-') }),
          el('td', { class: 'mono', text: text(entry.target, '-') }),
          el('td', null, el('span', {
            class: 'badge ' + (ok ? 'active' : 'inactive'),
            text: ok ? 'ok' : 'fail'
          })),
          el('td', { text: text(entry.message, '') })
        ])
      );
    });
  }

  // -- shared PostgreSQL database
  async function runDatabaseAction(app, action) {
    var rotate = action === 'rotate';
    var message = rotate
      ? 'Rotate the database password for ' + app + '? The app must be restarted/redeployed to use it.'
      : 'Provision or re-sync the PostgreSQL role/database for ' + app + '? This sets DB_MODE=postgres in apps/' + app + '/.env.';
    if (!window.confirm(message)) return;
    try {
      var path = rotate ? 'database/rotate' : 'database/ensure';
      var body = rotate ? { app: app, confirm: true } : { app: app };
      var res = await api(path, { method: 'POST', body: body });
      toast(res.message || 'Database updated for ' + app, 'ok');
      await loadDatabase();
    } catch (err) {
      handleError(err);
    }
  }

  async function loadDatabase() {
    var res = await api('database/status');
    var db = res.data || {};
    var roles = Array.isArray(db.roles) ? db.roles : [];
    var databases = Array.isArray(db.databases) ? db.databases : [];
    var apps = Array.isArray(db.apps) ? db.apps : [];

    var summary = $('database-summary');
    summary.textContent = '';
    var stateCard = cardEl(
      'Container',
      text(db.container, 'homelab-postgres'),
      'state ' + text(db.state, 'unknown') + ' · health ' + text(db.health, 'unknown') + ' · PostgreSQL ' + text(db.version, '-'),
      [el('div', null, el('span', {
        class: 'badge ' + (db.available ? 'active' : 'unknown'),
        text: db.available ? 'ready' : 'not ready'
      }))]
    );
    if (!db.available) stateCard.classList.add('warn');
    summary.appendChild(stateCard);
    summary.appendChild(cardEl(
      'Admin / isolation',
      text(db.admin_database, '-') + ' · ' + text(db.admin_user, '-'),
      'superuser ' + (db.admin_superuser ? 'yes' : 'no') + ' · ' + roles.length + ' app roles · ' + databases.length + ' app databases'
    ));
    summary.appendChild(cardEl(
      'Apps',
      String(apps.length),
      apps.filter(function (a) { return a.db_mode === 'postgres'; }).length + ' postgres · ' +
        apps.filter(function (a) { return a.db_mode !== 'postgres'; }).length + ' sqlite'
    ));

    var tbody = $('database-body');
    tbody.textContent = '';
    if (!apps.length) {
      emptyRow(tbody, 5, 'No apps found.');
      return;
    }
    apps.forEach(function (item) {
      var mode = text(item.db_mode, 'sqlite');
      var isPg = mode === 'postgres';
      var target = isPg ? text(item.db_name, '-') + ' / ' + text(item.db_user, '-') : '-';
      var actions = el('div', { class: 'actions' });
      actions.appendChild(el('button', {
        type: 'button',
        class: 'small secondary',
        text: isPg ? 'Re-sync' : 'Use PostgreSQL',
        disabled: !db.available,
        onclick: function () { runDatabaseAction(text(item.app, ''), 'ensure'); }
      }));
      if (isPg) {
        actions.appendChild(el('button', {
          type: 'button',
          class: 'small danger',
          text: 'Rotate password',
          disabled: !db.available,
          onclick: function () { runDatabaseAction(text(item.app, ''), 'rotate'); }
        }));
      }
      tbody.appendChild(
        el('tr', null, [
          el('td', { class: 'mono', text: text(item.app, '-') }),
          el('td', null, el('span', {
            class: 'badge ' + (isPg ? 'active' : 'unknown'),
            text: mode
          })),
          el('td', { class: 'mono', text: target }),
          el('td', { class: 'mono', text: text(item.sqlite_path, '/data/app.db') }),
          el('td', null, actions)
        ])
      );
    });
  }

  // -- tabs / boot
  async function loadTab(tab) {
    if (tab === 'overview') await loadOverview();
    else if (tab === 'images') await loadImages();
    else if (tab === 'containers') await loadContainers();
    else if (tab === 'limits') await loadLimits();
    else if (tab === 'database') await loadDatabase();
    else if (tab === 'audit') await loadAudit();
  }

  function activateTab(tab) {
    state.activeTab = tab;
    document.querySelectorAll('.tab').forEach(function (btn) {
      var on = btn.getAttribute('data-tab') === tab;
      btn.classList.toggle('active', on);
      btn.setAttribute('aria-selected', on ? 'true' : 'false');
    });
    document.querySelectorAll('.panel').forEach(function (panel) {
      panel.classList.toggle('active', panel.id === 'panel-' + tab);
    });
    if (!state.token) {
      if (tab !== 'overview') {
        toast('Enter the admin token to load data.', 'warn');
      }
      return;
    }
    loadTab(tab).catch(handleError);
  }

  async function onAuthSubmit(ev) {
    ev.preventDefault();
    var token = $('token-input').value.trim();
    if (!token) {
      toast('Enter the admin token.', 'warn');
      return;
    }
    state.token = token;
    try {
      await api('docker/status');
      setToken(token);
      toast('Unlocked.', 'ok');
      activateTab(state.activeTab || 'overview');
    } catch (err) {
      clearToken();
      handleError(err);
    }
  }

  document.addEventListener('DOMContentLoaded', function () {
    document.querySelectorAll('.tab').forEach(function (btn) {
      btn.addEventListener('click', function () {
        activateTab(btn.getAttribute('data-tab'));
      });
    });
    $('auth-form').addEventListener('submit', onAuthSubmit);
    $('lock-btn').addEventListener('click', function () {
      clearToken();
      activateTab('overview');
      toast('Token cleared from this tab.', 'info');
    });
    $('images-refresh').addEventListener('click', function () {
      loadImages().catch(handleError);
    });
    $('pull-form').addEventListener('submit', onPullSubmit);
    $('prune-btn').addEventListener('click', onPrune);
    $('containers-refresh').addEventListener('click', function () {
      loadContainers().catch(handleError);
    });
    $('limits-refresh').addEventListener('click', function () {
      loadLimits().catch(handleError);
    });
    $('database-refresh').addEventListener('click', function () {
      loadDatabase().catch(handleError);
    });
    $('create-form').addEventListener('submit', onCreateSubmit);
    $('audit-form').addEventListener('submit', function (ev) {
      ev.preventDefault();
      loadAudit().catch(handleError);
    });

    var saved = readStoredToken();
    if (saved) {
      setToken(saved);
      activateTab('overview');
    } else {
      showLockedState();
    }
  });
})();
