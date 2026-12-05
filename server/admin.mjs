// Админка владельца Roamly Rest (ТЗ, раздел 8.1 — минимальная админка этапа 1).
//
// Содержимого поездок здесь нет и быть не может: сервер видит только хеши поездок и шифр.
// Разделы: дашборд, функции и тарифы (галка «Добавить в Premium», аварийное отключение),
// пользователи (телефоны: поиск, Premium, блокировка, выгрузка и удаление данных),
// модерация (жалобы из приложения), система (состояние, минимальная версия приложения),
// сотрудники (роли и права галками), журнал действий.
// Вход: логин + пароль. Код из приложения-аутентификатора (TOTP) — только у тех, кому он выдан (сотрудники);
// у владельца после сброса кода нет [упрощено 02.12.2026 по просьбе владельца].
import { createHmac, randomBytes, scryptSync, timingSafeEqual } from 'node:crypto';
import { readFileSync, writeFileSync, existsSync, unlinkSync, statSync, statfsSync, readdirSync, mkdirSync } from 'node:fs';

/** Функции приложения: ключ → название. Приложение присылает свои ключи само, новые появляются здесь бесплатными. */
const KNOWN = {
  'chat.hide_photos': 'Чат: скрыть фото в ленте',
  'chat.forward': 'Чат: переслать / поделиться',
  'chat.polls': 'Чат: опросы',
  'chat.voice': 'Чат: голосовые',
  'media.video': 'Видео и кружки',
  'media.original': 'Фото-оригиналы',
  'calls.audio': 'Звонки',
  'calls.video': 'Видеозвонки',
  'map.live': 'Карта: места участников',
  'map.pins': 'Карта: метки с комментарием',
  'map.offline': 'Карта без интернета (±10 км)',
  notes: 'Мои заметки',
  avatar: 'Аватарка',
  'home.folders': 'Главная: свои папки',
  'home.favorites': 'Главная: избранное и закреп',
  groups: 'Постоянные группы',
  direct: 'Личные чаты',
};

const RIGHTS = {
  dashboard: 'Дашборд',
  features: 'Функции и тарифы',
  users: 'Пользователи',
  moderation: 'Модерация (жалобы)',
  system: 'Система',
  staff: 'Сотрудники и роли',
  log: 'Журнал действий',
};

// ---------- TOTP (RFC 6238) ----------
const B32 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
function b32encode(buf) {
  let bits = 0, val = 0, out = '';
  for (const b of buf) {
    val = (val << 8) | b;
    bits += 8;
    while (bits >= 5) {
      out += B32[(val >>> (bits - 5)) & 31];
      bits -= 5;
    }
  }
  if (bits > 0) out += B32[(val << (5 - bits)) & 31];
  return out;
}
function b32decode(s) {
  let bits = 0, val = 0;
  const out = [];
  for (const c of s.replace(/=+$/, '').toUpperCase()) {
    const i = B32.indexOf(c);
    if (i < 0) continue;
    val = (val << 5) | i;
    bits += 5;
    if (bits >= 8) {
      out.push((val >>> (bits - 8)) & 255);
      bits -= 8;
    }
  }
  return Buffer.from(out);
}
function totp(secret, step) {
  const msg = Buffer.alloc(8);
  msg.writeBigUInt64BE(BigInt(step));
  const h = createHmac('sha1', b32decode(secret)).update(msg).digest();
  const o = h[h.length - 1] & 15;
  const n = ((h[o] & 127) << 24) | (h[o + 1] << 16) | (h[o + 2] << 8) | h[o + 3];
  return String(n % 1e6).padStart(6, '0');
}
function totpOk(secret, code) {
  const step = Math.floor(Date.now() / 30000);
  const c = String(code || '').replace(/\s/g, '');
  return [-1, 0, 1].some((d) => totp(secret, step + d) === c);
}

// ---------- пароли ----------
function hashPass(p) {
  const salt = randomBytes(16);
  return `${salt.toString('hex')}:${scryptSync(p, salt, 32).toString('hex')}`;
}
function passOk(p, stored) {
  const [salt, h] = String(stored).split(':');
  if (!salt || !h) return false;
  const a = scryptSync(String(p), Buffer.from(salt, 'hex'), 32);
  const b = Buffer.from(h, 'hex');
  return a.length === b.length && timingSafeEqual(a, b);
}
const randPass = () => randomBytes(12).toString('base64url');

const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
const fmt = (ms) => (ms ? new Date(Number(ms)).toISOString().replace('T', ' ').slice(0, 16) : '—');

export function setupAdmin({ db, DATA, online, kick, health }) {
  for (const sql of [
    'ALTER TABLE devices ADD COLUMN premium INTEGER DEFAULT 0',
    'ALTER TABLE devices ADD COLUMN blocked INTEGER DEFAULT 0',
    'ALTER TABLE devices ADD COLUMN ver TEXT',
    'ALTER TABLE devices ADD COLUMN first INTEGER',
    'ALTER TABLE events ADD COLUMN dev TEXT',
    'ALTER TABLE devices ADD COLUMN rich INTEGER DEFAULT 0',
  ]) {
    try {
      db.exec(sql);
    } catch {}
  }
  db.exec(`
    CREATE TABLE IF NOT EXISTS features (key TEXT PRIMARY KEY, title TEXT, premium INTEGER DEFAULT 0, off INTEGER DEFAULT 0, ts INTEGER);
    CREATE TABLE IF NOT EXISTS config (k TEXT PRIMARY KEY, v TEXT);
    CREATE TABLE IF NOT EXISTS staff (login TEXT PRIMARY KEY, pass TEXT, totp TEXT, rights TEXT, owner INTEGER DEFAULT 0, created INTEGER);
    CREATE TABLE IF NOT EXISTS sessions (token TEXT PRIMARY KEY, login TEXT, exp INTEGER);
    CREATE TABLE IF NOT EXISTS audit (id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER, login TEXT, action TEXT, detail TEXT);
    CREATE TABLE IF NOT EXISTS reports (id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER, dev TEXT, trip TEXT, reason TEXT, text TEXT,
      author TEXT, author_dev TEXT, status TEXT DEFAULT 'new', handled_by TEXT, handled_ts INTEGER);
    CREATE INDEX IF NOT EXISTS events_dev ON events (dev);
    CREATE TABLE IF NOT EXISTS staff_ips (login TEXT, ip TEXT, ts INTEGER, PRIMARY KEY (login, ip));
  `);
  const addFeature = db.prepare('INSERT OR IGNORE INTO features (key, title, ts) VALUES (?, ?, ?)');
  for (const [k, t] of Object.entries(KNOWN)) addFeature.run(k, t, Date.now());

  const cfg = (k, d = '') => db.prepare('SELECT v FROM config WHERE k = ?').get(k)?.v ?? d;
  const setCfg = (k, v) => db.prepare('INSERT INTO config (k, v) VALUES (?, ?) ON CONFLICT(k) DO UPDATE SET v = excluded.v').run(k, String(v));
  const log = (login, action, detail = '') =>
    db.prepare('INSERT INTO audit (ts, login, action, detail) VALUES (?, ?, ?, ?)').run(Date.now(), login, action, String(detail).slice(0, 500));

  // ---------- владелец: создаётся при первом запуске (или по файлу admin-reset) ----------
  const resetFile = `${DATA}/admin-reset`;
  const hasOwner = db.prepare('SELECT 1 FROM staff WHERE owner = 1').get();
  if (!hasOwner || existsSync(resetFile)) {
    // пароль владельца: тот, что ввели в консоли при сбросе (install.sh кладёт его в файл сброса), иначе случайный
    let given = '';
    try {
      given = readFileSync(resetFile, 'utf8').trim();
    } catch {}
    const pass = given.length >= 8 ? given : randPass();
    db.prepare('DELETE FROM staff WHERE owner = 1').run();
    db.prepare('DELETE FROM sessions').run();
    db.prepare('INSERT OR REPLACE INTO staff (login, pass, totp, rights, owner, created) VALUES (?, ?, ?, ?, 1, ?)').run(
      'owner', hashPass(pass), '', JSON.stringify(Object.keys(RIGHTS)), Date.now());
    const text = ['Админка Roamly Rest: https://<адрес сервера>/admin', 'Логин: owner', given.length >= 8 ? 'Пароль: тот, что вы ввели' : `Пароль: ${pass}`, ''].join('\n');
    writeFileSync(`${DATA}/admin-initial.txt`, text, { mode: 0o600 });
    try {
      unlinkSync(resetFile);
    } catch {}
    console.log('admin: вход владельца обновлён (логин owner), подробности — в data/admin-initial.txt');
  }

  // ---------- резервная копия базы и срок хранения записей ----------
  const BACKUP_DIR = `${DATA}/backup`;
  function backups() {
    try {
      return readdirSync(BACKUP_DIR).filter((f) => f.endsWith('.db')).sort().reverse();
    } catch {
      return [];
    }
  }
  function dailyJobs() {
    try {
      mkdirSync(BACKUP_DIR, { recursive: true });
      const name = `post-${new Date().toISOString().slice(0, 10)}.db`;
      if (!existsSync(`${BACKUP_DIR}/${name}`)) {
        // копия лежит на том же диске: если места меньше, чем две базы + 500 МБ, сначала убираем старые копии (оставляя две),
        // а не хватает и так — копию пропускаем (полный диск остановил бы сервер целиком)
        const size = statSync(`${DATA}/post.db`).size;
        const free = () => { const f = statfsSync(DATA); return f.bavail * f.bsize; };
        for (const f of backups().slice(2).reverse()) {
          if (free() >= size * 2 + 500 * 2 ** 20) break;
          unlinkSync(`${BACKUP_DIR}/${f}`);
        }
        if (free() >= size * 2 + 500 * 2 ** 20) db.exec(`VACUUM INTO '${BACKUP_DIR}/${name}'`);
        else console.log('!! backup: мало места на диске — резервная копия базы пропущена');
      }
      for (const f of backups().slice(7)) unlinkSync(`${BACKUP_DIR}/${f}`); // храним 7 дней
    } catch (e) {
      console.log('backup:', e.message);
    }
    const days = Number(cfg('events_days', '0')) || 0;
    if (days > 0) {
      const r = db.prepare('DELETE FROM events WHERE ts < ?').run(Date.now() - days * 864e5);
      if (r.changes) console.log(`retention: удалено записей старше ${days} дн.: ${r.changes}`);
    }
  }
  setTimeout(dailyJobs, 60e3);
  setInterval(dailyJobs, 6 * 3600e3);

  // ---------- для приложения ----------
  const devRow = db.prepare('SELECT premium, blocked FROM devices WHERE dev = ?');
  function isBlocked(dev) {
    return Boolean(dev && devRow.get(dev)?.blocked);
  }
  /** Ответ телефону: какие функции Premium, какие выключены, есть ли у него Premium, минимальная версия. */
  const newKeys = new Map(); // ip → {day, n}: сколько новых ключей функций добавлено с адреса за сутки
  const hasFeature = db.prepare('SELECT 1 FROM features WHERE key = ?');
  function featuresFor(dev, keys, ip = '') {
    if (keys && typeof keys === 'object') {
      // новые ключи приходят из приложения сами, но не больше 30 в сутки с адреса и не больше 300 всего —
      // чтобы список функций в админке нельзя было завалить мусором
      const day = Math.floor(Date.now() / 864e5);
      const lim = newKeys.get(ip)?.day === day ? newKeys.get(ip) : { day, n: 0 };
      newKeys.set(ip, lim);
      let total = db.prepare('SELECT COUNT(*) AS n FROM features').get().n;
      for (const [k, t] of Object.entries(keys).slice(0, 100)) {
        if (!/^[a-z][a-z0-9._-]{1,47}$/.test(k) || hasFeature.get(k)) continue;
        if (lim.n >= 30 || total >= 300) break;
        addFeature.run(k, typeof t === 'string' ? t.slice(0, 80) : k, Date.now());
        lim.n++;
        total++;
      }
    }
    const rows = db.prepare('SELECT key, premium, off FROM features').all();
    const me = dev ? devRow.get(dev) : null;
    return {
      premium: rows.filter((r) => r.premium).map((r) => r.key),
      off: rows.filter((r) => r.off).map((r) => r.key),
      me: { premium: Boolean(me?.premium), blocked: Boolean(me?.blocked) },
      minBuild: Number(cfg('min_build', '0')) || 0,
      notice: cfg('notice', ''),
      // тарифы (ТЗ 7): сколько телефонов в поездке
      limits: { freePhones: Number(cfg('free_phones', '4')) || 4, premiumPhones: Number(cfg('premium_phones', '10')) || 10 },
    };
  }
  function addReport(b) {
    db.prepare('INSERT INTO reports (ts, dev, trip, reason, text, author, author_dev) VALUES (?, ?, ?, ?, ?, ?, ?)').run(
      Date.now(),
      String(b.dev || '').slice(0, 64),
      String(b.t || '').slice(0, 24),
      String(b.reason || '').slice(0, 80),
      String(b.text || '').slice(0, 2000),
      String(b.author || '').slice(0, 80),
      String(b.authorDev || '').slice(0, 64),
    );
  }

  // ---------- сессии ----------
  const fails = new Map(); // 'ip:<адрес>' и 'login:<логин>' → {n, until}
  const failed = (key) => {
    const f = fails.get(key);
    return f && f.until > Date.now() ? f : null;
  };
  const addFail = (key, max) => {
    const f = failed(key);
    const n = (f ? f.n : 0) + 1;
    // после max попыток — пауза, с каждой новой неудачей длиннее (до суток)
    const wait = n >= max ? Math.min(864e5, 15 * 60e3 * 2 ** (n - max)) : 15 * 60e3;
    fails.set(key, { n, until: Date.now() + wait });
  };
  setInterval(() => {
    for (const [k, f] of fails) if (f.until < Date.now()) fails.delete(k);
  }, 3600e3);
  function session(req) {
    const m = /(?:^|;\s*)rs=([A-Za-z0-9_-]+)/.exec(req.headers.cookie || '');
    if (!m) return null;
    const s = db.prepare('SELECT s.login, s.exp, st.rights, st.owner FROM sessions s JOIN staff st ON st.login = s.login WHERE s.token = ?').get(m[1]);
    if (!s || s.exp < Date.now()) return null;
    let rights = [];
    try {
      rights = JSON.parse(s.rights || '[]');
    } catch {}
    return { login: s.login, owner: Boolean(s.owner), rights: new Set(s.owner ? Object.keys(RIGHTS) : rights), token: m[1] };
  }

  function readForm(req) {
    return new Promise((resolve) => {
      let s = '';
      req.on('data', (c) => {
        s += c;
        if (s.length > 20000) req.destroy();
      });
      req.on('end', () => resolve(Object.fromEntries(new URLSearchParams(s))));
    });
  }

  function page(res, title, s, body, code = 200) {
    const nav = s
      ? Object.entries({ '/admin': ['dashboard', 'Дашборд'], '/admin/features': ['features', 'Функции'], '/admin/users': ['users', 'Пользователи'],
          '/admin/reports': ['moderation', 'Жалобы'], '/admin/system': ['system', 'Система'], '/admin/staff': ['staff', 'Сотрудники'],
          '/admin/log': ['log', 'Журнал'] })
          .filter(([, [r]]) => s.rights.has(r))
          .map(([href, [, t]]) => `<a href="${href}">${t}</a>`)
          .join('') + `<span class="sp"></span><span class="who">${esc(s.login)}</span><a href="/admin/logout">Выйти</a>`
      : '';
    res.writeHead(code, {
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-store',
      'x-frame-options': 'DENY',
      'content-security-policy': "default-src 'self'; style-src 'unsafe-inline'; form-action 'self'",
    });
    res.end(`<!doctype html><html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${esc(title)} · Roamly админка</title><style>
:root{--bg:#F4F6F5;--card:#fff;--fg:#121A17;--mut:#5B6762;--acc:#0F766E;--line:#E1E6E4;--bad:#C62828}
@media (prefers-color-scheme:dark){:root{--bg:#0D1412;--card:#18211E;--fg:#E8EEEC;--mut:#97A7A1;--acc:#2BB3A3;--line:#26322E;--bad:#FF6B6B}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.45 system-ui,sans-serif}
nav{display:flex;flex-wrap:wrap;gap:4px 14px;align-items:center;padding:12px 16px;background:var(--card);border-bottom:1px solid var(--line)}
nav b{color:var(--acc);margin-right:10px}nav a{color:var(--fg);text-decoration:none}nav a:hover{color:var(--acc)}.sp{flex:1}.who{color:var(--mut)}
main{max-width:1100px;margin:0 auto;padding:16px}h1{font-size:22px;margin:8px 0 16px}
.card{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:16px;margin-bottom:14px;overflow-x:auto}
table{border-collapse:collapse;width:100%}td,th{padding:7px 8px;border-bottom:1px solid var(--line);text-align:left;vertical-align:top}th{color:var(--mut);font-weight:600;font-size:13px}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(160px,1fr));gap:12px}.num{font-size:28px;font-weight:700;color:var(--acc)}.lbl{color:var(--mut);font-size:13px}
input[type=text],input[type=password],input[type=number],select,textarea{font:inherit;padding:7px 9px;border:1px solid var(--line);border-radius:8px;background:var(--bg);color:var(--fg);max-width:100%}
button{font:inherit;padding:7px 14px;border-radius:8px;border:0;background:var(--acc);color:#fff;cursor:pointer}button.bad{background:var(--bad)}button.ghost{background:transparent;color:var(--acc);border:1px solid var(--acc)}
.mut{color:var(--mut);font-size:13px}.ok{color:var(--acc)}.err{color:var(--bad)}form.inl{display:inline}code{font-size:13px;word-break:break-all}
</style></head><body><nav><b>Roamly · админка</b>${nav}</nav><main><h1>${esc(title)}</h1>${body}</main></body></html>`);
  }
  const redirect = (res, to, cookie) => {
    res.writeHead(303, { location: to, ...(cookie ? { 'set-cookie': cookie } : {}) });
    res.end();
  };

  // ---------- разделы ----------
  function dashboard() {
    const one = (sql, ...a) => Object.values(db.prepare(sql).get(...a) ?? { v: 0 })[0] ?? 0;
    const day = Date.now() - 864e5, week = Date.now() - 7 * 864e5;
    let blobBytes = 0, blobTrips = 0;
    try {
      for (const t of readdirSync(`${DATA}/blobs`)) {
        blobTrips++;
        for (const f of readdirSync(`${DATA}/blobs/${t}`)) blobBytes += statSync(`${DATA}/blobs/${t}/${f}`).size;
      }
    } catch {}
    const tiles = [
      ['Телефонов всего', one('SELECT COUNT(*) FROM devices')],
      ['Были за сутки', one('SELECT COUNT(*) FROM devices WHERE seen > ?', day)],
      ['Были за неделю', one('SELECT COUNT(*) FROM devices WHERE seen > ?', week)],
      ['Сейчас на связи', online.size],
      ['Поездок и чатов', one('SELECT COUNT(DISTINCT trip) FROM device_trips')],
      ['Записей на сервере', one('SELECT COUNT(*) FROM events')],
      ['Записей за сутки', one('SELECT COUNT(*) FROM events WHERE ts > ?', day)],
      ['Вложения, МБ', Math.round(blobBytes / 1048576)],
      ['С push', one('SELECT COUNT(*) FROM devices WHERE token IS NOT NULL')],
      ['Premium', one('SELECT COUNT(*) FROM devices WHERE premium = 1')],
      ['Заблокированы', one('SELECT COUNT(*) FROM devices WHERE blocked = 1')],
      ['Новых жалоб', one("SELECT COUNT(*) FROM reports WHERE status = 'new'")],
    ];
    const vers = db.prepare("SELECT COALESCE(ver, '?') AS v, COUNT(*) AS n FROM devices WHERE seen > ? GROUP BY v ORDER BY n DESC LIMIT 10").all(week);
    return `<div class="grid">${tiles.map(([l, n]) => `<div class="card"><div class="num">${n}</div><div class="lbl">${l}</div></div>`).join('')}</div>
<div class="card"><b>Версии приложения за неделю</b><table>${vers.map((r) => `<tr><td>${esc(r.v)}</td><td>${r.n}</td></tr>`).join('') || '<tr><td class="mut">нет данных</td></tr>'}</table>
<p class="mut">Подписки и выручка будут в RevenueCat, когда подключим оплату. Содержимое поездок серверу не видно.</p></div>`;
  }

  function featuresPage() {
    const rows = db.prepare('SELECT * FROM features ORDER BY key').all();
    return `<form method="post" action="/admin/features"><div class="card"><table><tr><th>Функция</th><th>Ключ</th><th>Добавить в Premium</th><th>Аварийно выключить</th></tr>
${rows.map((r) => `<tr><td>${esc(r.title)}</td><td><code>${esc(r.key)}</code></td>
<td><input type="checkbox" name="p:${esc(r.key)}" ${r.premium ? 'checked' : ''}></td>
<td><input type="checkbox" name="o:${esc(r.key)}" ${r.off ? 'checked' : ''}></td></tr>`).join('')}
</table><p class="mut">Без галки функция бесплатна для всех. «Аварийно выключить» — функция пропадает у всех, пока галку не снимут. Телефоны узнают об изменениях при запуске и раз в час.</p>
<button>Сохранить</button></div></form>`;
  }

  function usersPage(q) {
    const term = String(q || '').trim();
    const rows = term
      ? db.prepare('SELECT * FROM devices WHERE dev LIKE ? ORDER BY seen DESC LIMIT 100').all(`%${term}%`)
      : db.prepare('SELECT * FROM devices ORDER BY seen DESC LIMIT 100').all();
    const trips = db.prepare('SELECT COUNT(*) AS n FROM device_trips WHERE dev = ?');
    return `<div class="card"><form method="get" action="/admin/users"><input type="text" name="q" value="${esc(term)}" placeholder="ID телефона (в приложении: меню → Мой ID)" size="44"> <button>Найти</button></form>
<p class="mut">Аккаунтов в Roamly нет: пользователь — это телефон (его ключ). Имён и переписки сервер не знает.</p></div>
<div class="card"><table><tr><th>Телефон</th><th>Был</th><th>Версия</th><th>Чатов</th><th>Push</th><th>Тариф</th><th></th></tr>
${rows.map((r) => `<tr><td><code>${esc(r.dev)}</code>${online.has(r.dev) ? ' <span class="ok">● на связи</span>' : ''}${r.blocked ? ' <span class="err">заблокирован</span>' : ''}${r.pk_conf ? `<br><span class="err" title="К серверу приходят с этим ID, но с другим ключом или без ключа. Если пользователь жалуется «Сервер не принял ключ» — нажмите «Сбросить ключ».">другой ключ: ${r.pk_conf} раз, последний ${fmt(r.pk_conf_ts)}</span>` : ''}</td>
<td>${fmt(r.seen)}</td><td>${esc(r.ver || '—')}</td><td>${trips.get(r.dev).n}</td><td>${r.token ? 'да' : '—'}</td><td>${r.premium ? '<b class="ok">Premium</b>' : 'Free'}</td>
<td style="white-space:nowrap"><form class="inl" method="post" action="/admin/users"><input type="hidden" name="dev" value="${esc(r.dev)}">
<button name="a" value="${r.premium ? 'free' : 'premium'}" class="ghost">${r.premium ? 'Сделать Free' : 'Дать Premium'}</button>
<button name="a" value="${r.blocked ? 'unblock' : 'block'}" class="${r.blocked ? 'ghost' : 'bad'}">${r.blocked ? 'Разблокировать' : 'Блокировать'}</button>
<button name="a" value="export" class="ghost">Выгрузить</button>
${r.pk ? '<button name="a" value="resetkey" class="ghost" title="Забыть ключ, закреплённый за этим ID: телефон войдёт заново со своим ключом. Нужно, если у пользователя «Сервер не принял ключ этого телефона».">Сбросить ключ</button>' : ''}
<button name="a" value="delete" class="bad" title="Удалить всё, что сервер хранит об этом телефоне">Удалить данные</button></form></td></tr>`).join('') || '<tr><td class="mut">никого</td></tr>'}
</table></div>`;
  }

  function reportsPage(all) {
    const rows = db.prepare(`SELECT * FROM reports ${all ? '' : "WHERE status = 'new'"} ORDER BY id DESC LIMIT 200`).all();
    return `<div class="card"><a href="/admin/reports${all ? '' : '?all=1'}">${all ? 'Только новые' : 'Показать все, включая разобранные'}</a>
<p class="mut">Жалоба приходит из приложения (долгое нажатие на сообщение → «Пожаловаться»). Текст сообщения присылает тот, кто жалуется, — сам сервер переписку прочитать не может.</p></div>
<div class="card"><table><tr><th>Когда</th><th>Причина</th><th>Текст</th><th>На кого</th><th>Кто пожаловался</th><th>Статус</th><th></th></tr>
${rows.map((r) => `<tr><td>${fmt(r.ts)}</td><td>${esc(r.reason)}</td><td>${esc(r.text)}</td><td>${esc(r.author)}<br><code>${esc(r.author_dev)}</code></td><td><code>${esc(r.dev)}</code></td>
<td>${r.status === 'new' ? '<b>новая</b>' : esc(r.status) + '<br><span class="mut">' + esc(r.handled_by || '') + '</span>'}</td>
<td style="white-space:nowrap">${r.status === 'new' ? `<form class="inl" method="post" action="/admin/reports"><input type="hidden" name="id" value="${r.id}">
${r.author_dev ? '<button name="a" value="block" class="bad">Заблокировать автора</button> ' : ''}<button name="a" value="reject" class="ghost">Отклонить</button></form>` : ''}</td></tr>`).join('') || '<tr><td class="mut">жалоб нет</td></tr>'}
</table></div>`;
  }

  function systemPage() {
    const h = health();
    return `<div class="card"><b>Состояние</b><table>
<tr><td>Сервер</td><td class="ok">работает, ${Math.round(process.uptime() / 3600)} ч без перезапуска</td></tr>
<tr><td>Звонки (LiveKit)</td><td>${h.calls ? '<span class="ok">настроены</span>' : '<span class="err">нет ключей</span>'}</td></tr>
<tr><td>Push (Firebase)</td><td>${h.push ? '<span class="ok">включён</span>' : '<span class="err">нет fcm.json</span>'}</td></tr>
<tr><td>Карта</td><td>${esc(h.map)}</td></tr><tr><td>Память</td><td>${Math.round(process.memoryUsage().rss / 1048576)} МБ</td></tr>
<tr><td>Резервные копии базы (раз в сутки, 7 дней)</td><td>${backups().map(esc).join('<br>') || '<span class="err">ещё нет</span>'}<br><span class="mut">папка /opt/roamly/server/data/backup</span></td></tr>
<tr><td>База</td><td>${(() => { try { return Math.round(statSync(`${DATA}/post.db`).size / 1048576) + ' МБ'; } catch { return '—'; } })()}</td></tr>
</table></div>
<form method="post" action="/admin/system"><div class="card"><b>Приложение</b><p>
<label>Минимальная сборка (номер после «+» в версии, например 13 для 0.11.0+13). Старее — приложение просит обновиться и не работает, пока не обновят:<br>
<input type="number" name="min_build" value="${esc(cfg('min_build', '0'))}" min="0"></label></p>
<p><label>Сколько дней сервер хранит записи (0 — всегда). Старше — удаляются; у телефонов всё остаётся, а новички получат историю от телефонов рядом:<br>
<input type="number" name="events_days" value="${esc(cfg('events_days', '0'))}" min="0"></label></p>
<p><label>Тариф Free — телефонов в поездке (у организатора без Premium):<br>
<input type="number" name="free_phones" value="${esc(cfg('free_phones', '4'))}" min="2" max="500"></label></p>
<p><label>Тариф Premium — телефонов в поездке:<br>
<input type="number" name="premium_phones" value="${esc(cfg('premium_phones', '10'))}" min="2" max="500"></label></p>
<p><label>Объявление для всех (полоска на главном экране, пусто — нет):<br><input type="text" name="notice" value="${esc(cfg('notice', ''))}" size="60" maxlength="200"></label></p>
<button>Сохранить</button></div></form>`;
  }

  function staffPage(msg = '') {
    const rows = db.prepare('SELECT login, rights, owner, created FROM staff ORDER BY owner DESC, login').all();
    const boxes = (sel, prefix = 'r') => Object.entries(RIGHTS).map(([k, t]) => `<label><input type="checkbox" name="${prefix}:${k}" ${sel.has(k) ? 'checked' : ''}> ${t}</label>`).join('<br>');
    return `${msg}<div class="card"><table><tr><th>Логин</th><th>Права</th><th></th></tr>
${rows.map((r) => {
  const sel = new Set(r.owner ? Object.keys(RIGHTS) : JSON.parse(r.rights || '[]'));
  return `<tr><td><b>${esc(r.login)}</b>${r.owner ? ' <span class="mut">владелец</span>' : ''}</td><td>${r.owner ? 'все' : `<form method="post" action="/admin/staff"><input type="hidden" name="login" value="${esc(r.login)}">${boxes(sel)}<br><button name="a" value="rights" class="ghost">Сохранить права</button></form>`}</td>
<td>${r.owner ? '' : `<form class="inl" method="post" action="/admin/staff"><input type="hidden" name="login" value="${esc(r.login)}"><button name="a" value="reset" class="ghost">Новый пароль и ключ</button> <button name="a" value="del" class="bad">Удалить</button></form>`}</td></tr>`;
}).join('')}</table></div>
<form method="post" action="/admin/staff"><div class="card"><b>Новый сотрудник</b><p><input type="text" name="login" placeholder="логин" pattern="[a-z0-9._-]{2,32}" required></p>
<p>${boxes(new Set(['dashboard', 'moderation']))}</p><button name="a" value="add">Добавить</button>
<p class="mut">Пароль и ключ для приложения-аутентификатора покажутся один раз — передайте их сотруднику сами.</p></div></form>
<form method="post" action="/admin/staff"><div class="card"><b>Мой пароль</b><p><input type="password" name="old" placeholder="старый пароль" required> <input type="password" name="new" placeholder="новый, от 10 символов" minlength="10" required></p>
<button name="a" value="pass">Сменить</button></div></form>`;
  }

  function logPage() {
    const rows = db.prepare('SELECT * FROM audit ORDER BY id DESC LIMIT 300').all();
    return `<div class="card"><table><tr><th>Когда</th><th>Кто</th><th>Что</th><th>Подробно</th></tr>
${rows.map((r) => `<tr><td>${fmt(r.ts)}</td><td>${esc(r.login)}</td><td>${esc(r.action)}</td><td>${esc(r.detail)}</td></tr>`).join('') || '<tr><td class="mut">пусто</td></tr>'}</table></div>`;
  }

  function loginPage(res, err = '') {
    page(res, 'Вход', null, `<form method="post" action="/admin/login"><div class="card" style="max-width:380px">
${err ? `<p class="err">${esc(err)}</p>` : ''}<p><input type="text" name="login" placeholder="логин" autocomplete="username" required></p>
<p><input type="password" name="pass" placeholder="пароль" autocomplete="current-password" required></p>
<p><input type="text" name="code" placeholder="код из приложения — если выдан" inputmode="numeric" autocomplete="one-time-code"></p>
<button>Войти</button></div></form>`, err ? 401 : 200);
  }

  // ---------- маршруты ----------
  async function handle(req, res) {
    const url = new URL(req.url, 'http://x');
    if (!url.pathname.startsWith('/admin')) return false;
    const ip = req.headers['x-forwarded-for']?.split(',')[0].trim() || req.socket.remoteAddress || '';
    if (url.pathname === '/admin/login') {
      if (req.method !== 'POST') return loginPage(res), true;
      const b = await readForm(req);
      const login = String(b.login || '').trim().toLowerCase().slice(0, 32);
      // перебор: с одного адреса — 5 попыток; по одному логину с любых адресов — 10 попыток, но этот общий счётчик
      // не закрывает вход с адреса, с которого этот сотрудник уже входил (иначе посторонний, ошибаясь в чужом логине,
      // по кругу запирал бы вход владельцу)
      const fi = failed(`ip:${ip}`), fl = failed(`login:${login}`);
      const knownIp = Boolean(db.prepare('SELECT 1 FROM staff_ips WHERE login = ? AND ip = ?').get(login, ip));
      if ((fi && fi.n >= 5) || (fl && fl.n >= 10 && !knownIp)) return loginPage(res, 'Слишком много попыток, попробуйте позже'), true;
      const st = db.prepare('SELECT * FROM staff WHERE login = ?').get(login);
      if (!st || !passOk(b.pass, st.pass) || (st.totp && !totpOk(st.totp, b.code))) {
        addFail(`ip:${ip}`, 5);
        if (st && !knownIp) addFail(`login:${login}`, 10); // со «своего» адреса хватает счётчика адреса
        // в журнал — только существующий логин (ввод атакующего не пишется) и не чаще раза в минуту с адреса
        const lastLog = failed(`log:${ip}`);
        if (!lastLog) {
          fails.set(`log:${ip}`, { n: 1, until: Date.now() + 60e3 });
          log(st ? st.login : '?', 'неудачный вход', ip.slice(0, 64));
        }
        return loginPage(res, 'Неверный логин или пароль'), true;
      }
      fails.delete(`ip:${ip}`);
      fails.delete(`login:${login}`);
      // адрес успешного входа — «свой» для этого логина (помним 20 последних, полгода)
      db.prepare('INSERT OR REPLACE INTO staff_ips (login, ip, ts) VALUES (?, ?, ?)').run(st.login, ip.slice(0, 64), Date.now());
      db.prepare('DELETE FROM staff_ips WHERE login = ? AND (ts < ? OR ip NOT IN (SELECT ip FROM staff_ips WHERE login = ? ORDER BY ts DESC LIMIT 20))').run(st.login, Date.now() - 180 * 864e5, st.login);
      const token = randomBytes(24).toString('base64url');
      db.prepare('INSERT INTO sessions (token, login, exp) VALUES (?, ?, ?)').run(token, st.login, Date.now() + 12 * 3600e3);
      db.prepare('DELETE FROM sessions WHERE exp < ?').run(Date.now());
      log(st.login, 'вход', ip);
      if (st.owner) {
        try {
          unlinkSync(`${DATA}/admin-initial.txt`); // владелец вошёл — файл с паролем больше не нужен
        } catch {}
      }
      return redirect(res, '/admin', `rs=${token}; Path=/admin; HttpOnly; Secure; SameSite=Strict; Max-Age=43200`), true;
    }
    const s = session(req);
    if (!s) return redirect(res, '/admin/login'), true;
    if (url.pathname === '/admin/logout') {
      db.prepare('DELETE FROM sessions WHERE token = ?').run(s.token);
      return redirect(res, '/admin/login', 'rs=; Path=/admin; Max-Age=0'), true;
    }
    const need = (r) => {
      if (s.rights.has(r)) return true;
      page(res, 'Нет доступа', s, '<div class="card">У вас нет прав на этот раздел.</div>', 403);
      return false;
    };
    const post = req.method === 'POST';
    switch (url.pathname) {
      case '/admin':
      case '/admin/':
        if (!s.rights.has('dashboard')) {
          const first = ['features', 'users', 'moderation', 'system', 'staff', 'log'].find((r) => s.rights.has(r));
          const to = { moderation: '/admin/reports' }[first] ?? (first ? `/admin/${first}` : null);
          if (to) return redirect(res, to), true;
        }
        if (!need('dashboard')) return true;
        page(res, 'Дашборд', s, dashboard());
        return true;
      case '/admin/features': {
        if (!need('features')) return true;
        if (post) {
          const b = await readForm(req);
          const changes = [];
          for (const r of db.prepare('SELECT key, premium, off FROM features').all()) {
            const p = b[`p:${r.key}`] ? 1 : 0, o = b[`o:${r.key}`] ? 1 : 0;
            if (p !== r.premium || o !== r.off) {
              db.prepare('UPDATE features SET premium = ?, off = ? WHERE key = ?').run(p, o, r.key);
              changes.push(`${r.key}: ${p ? 'Premium' : 'бесплатно'}${o ? ', выключено' : ''}`);
            }
          }
          if (changes.length) log(s.login, 'функции', changes.join('; '));
          return redirect(res, '/admin/features'), true;
        }
        page(res, 'Функции и тарифы', s, featuresPage());
        return true;
      }
      case '/admin/users': {
        if (!need('users')) return true;
        if (post) {
          const b = await readForm(req);
          const dev = String(b.dev || '');
          if (b.a === 'export') {
            const data = {
              device: db.prepare('SELECT dev, seen, ver, premium, blocked, first, token IS NOT NULL AS push FROM devices WHERE dev = ?').get(dev),
              trips: db.prepare('SELECT trip FROM device_trips WHERE dev = ?').all(dev).map((r) => r.trip),
              muted: db.prepare('SELECT trip FROM mutes WHERE dev = ?').all(dev).map((r) => r.trip),
              events: db.prepare('SELECT COUNT(*) AS n FROM events WHERE dev = ? AND own = 1').get(dev).n,
              reports: db.prepare('SELECT ts, reason FROM reports WHERE dev = ?').all(dev),
              note: 'Записи хранятся зашифрованными ключом поездки; сервер их прочитать не может.',
            };
            log(s.login, 'выгрузка данных', dev);
            res.writeHead(200, { 'content-type': 'application/json', 'content-disposition': `attachment; filename="roamly-${dev.slice(0, 8)}.json"` });
            res.end(JSON.stringify(data, null, 2));
            return true;
          }
          if (b.a === 'premium' || b.a === 'free') db.prepare('UPDATE devices SET premium = ? WHERE dev = ?').run(b.a === 'premium' ? 1 : 0, dev);
          if (b.a === 'block' || b.a === 'unblock') {
            // телефона, которого сервер ещё не видел, тоже можно заблокировать наперёд (строка создаётся)
            db.prepare('INSERT INTO devices (dev, seen, blocked) VALUES (?, ?, ?) ON CONFLICT(dev) DO UPDATE SET blocked = excluded.blocked').run(dev, Date.now(), b.a === 'block' ? 1 : 0);
            if (b.a === 'block') kick(dev);
          }
          if (b.a === 'resetkey') {
            // закреплённый ключ забывается: кто первым войдёт с этим ID — того ключ и закрепится заново
            db.prepare('UPDATE devices SET pk = NULL, pk_ts = NULL, pk_conf = 0, pk_conf_ts = NULL WHERE dev = ?').run(dev);
          }
          if (b.a === 'delete') {
            kick(dev);
            // записи — только свои (own = 1, с 1.2): пересланные этим телефоном записи других людей остаются
            for (const t of ['events WHERE dev = ? AND own = 1', 'device_trips WHERE dev = ?', 'mutes WHERE dev = ?']) db.prepare(`DELETE FROM ${t}`).run(dev);
            // блокировка переживает удаление данных; закреплённый ключ и push-токен сбрасываются (телефон сможет войти заново с новым ключом)
            if (db.prepare('SELECT blocked FROM devices WHERE dev = ?').get(dev)?.blocked) db.prepare('UPDATE devices SET pk = NULL, pk_ts = NULL, pk_conf = 0, pk_conf_ts = NULL, token = NULL, premium = 0 WHERE dev = ?').run(dev);
            else db.prepare('DELETE FROM devices WHERE dev = ?').run(dev);
          }
          log(s.login, { premium: 'дать Premium', free: 'сделать Free', block: 'блокировка', unblock: 'разблокировка', delete: 'удаление данных', resetkey: 'сброс ключа' }[b.a] ?? b.a, dev);
          return redirect(res, `/admin/users?q=${encodeURIComponent(dev)}`), true;
        }
        page(res, 'Пользователи', s, usersPage(url.searchParams.get('q')));
        return true;
      }
      case '/admin/reports': {
        if (!need('moderation')) return true;
        if (post) {
          const b = await readForm(req);
          const r = db.prepare('SELECT * FROM reports WHERE id = ?').get(Number(b.id));
          if (r) {
            if (b.a === 'block' && r.author_dev) {
              db.prepare('INSERT INTO devices (dev, seen) VALUES (?, ?) ON CONFLICT(dev) DO NOTHING').run(r.author_dev, 0);
              db.prepare('UPDATE devices SET blocked = 1 WHERE dev = ?').run(r.author_dev);
              kick(r.author_dev);
            }
            const st = b.a === 'block' ? 'автор заблокирован' : 'отклонена';
            db.prepare('UPDATE reports SET status = ?, handled_by = ?, handled_ts = ? WHERE id = ?').run(st, s.login, Date.now(), r.id);
            log(s.login, `жалоба #${r.id}`, st);
          }
          return redirect(res, '/admin/reports'), true;
        }
        page(res, 'Жалобы', s, reportsPage(url.searchParams.get('all') === '1'));
        return true;
      }
      case '/admin/system': {
        if (!need('system')) return true;
        if (post) {
          const b = await readForm(req);
          setCfg('min_build', Math.max(0, Number(b.min_build) || 0));
          setCfg('notice', String(b.notice || '').slice(0, 200));
          setCfg('events_days', Math.max(0, Number(b.events_days) || 0));
          setCfg('free_phones', Math.min(500, Math.max(2, Number(b.free_phones) || 4)));
          setCfg('premium_phones', Math.min(500, Math.max(2, Number(b.premium_phones) || 10)));
          log(s.login, 'система', `мин. сборка ${b.min_build}; телефонов Free ${b.free_phones}, Premium ${b.premium_phones}; объявление «${b.notice || ''}»`);
          return redirect(res, '/admin/system'), true;
        }
        page(res, 'Система', s, systemPage());
        return true;
      }
      case '/admin/staff': {
        if (post) {
          const b = await readForm(req);
          if (b.a === 'pass') {
            const st = db.prepare('SELECT pass FROM staff WHERE login = ?').get(s.login);
            if (!passOk(b.old, st.pass) || String(b.new || '').length < 10) {
              page(res, 'Сотрудники', s, '<div class="card err">Старый пароль неверен или новый короче 10 символов.</div>' + (s.rights.has('staff') ? staffPage() : ''));
              return true;
            }
            db.prepare('UPDATE staff SET pass = ? WHERE login = ?').run(hashPass(b.new), s.login);
            // все другие входы этого логина завершаются (украденная сессия перестаёт работать)
            db.prepare('DELETE FROM sessions WHERE login = ? AND token != ?').run(s.login, s.token);
            log(s.login, 'смена своего пароля');
            page(res, 'Сотрудники', s, '<div class="card ok">Пароль изменён.</div>' + (s.rights.has('staff') ? staffPage() : ''));
            return true;
          }
          if (!need('staff')) return true;
          const login = String(b.login || '').trim().toLowerCase();
          const rights = Object.keys(RIGHTS).filter((k) => b[`r:${k}`]);
          const target = db.prepare('SELECT owner FROM staff WHERE login = ?').get(login);
          if (target?.owner) return redirect(res, '/admin/staff'), true;
          if (b.a === 'add' || b.a === 'reset') {
            if (!/^[a-z0-9._-]{2,32}$/.test(login) || (b.a === 'add' && target)) {
              page(res, 'Сотрудники', s, '<div class="card err">Логин занят или в нём недопустимые символы.</div>' + staffPage());
              return true;
            }
            const pass = randPass(), secret = b32encode(randomBytes(20));
            if (b.a === 'add') {
              db.prepare('INSERT INTO staff (login, pass, totp, rights, owner, created) VALUES (?, ?, ?, ?, 0, ?)').run(login, hashPass(pass), secret, JSON.stringify(rights), Date.now());
            } else {
              db.prepare('UPDATE staff SET pass = ?, totp = ? WHERE login = ?').run(hashPass(pass), secret, login);
              db.prepare('DELETE FROM sessions WHERE login = ?').run(login);
            }
            log(s.login, b.a === 'add' ? 'новый сотрудник' : 'сброс пароля сотрудника', `${login}: ${rights.join(', ')}`);
            page(res, 'Сотрудники', s, `<div class="card"><b>Данные для входа ${esc(login)}</b> — покажутся один раз:<br>Пароль: <code>${esc(pass)}</code><br>
Ключ для приложения-аутентификатора: <code>${esc(secret)}</code><br><code>otpauth://totp/Roamly:${esc(login)}?secret=${esc(secret)}&amp;issuer=Roamly</code></div>` + staffPage());
            return true;
          }
          if (b.a === 'rights' && target) {
            db.prepare('UPDATE staff SET rights = ? WHERE login = ?').run(JSON.stringify(rights), login);
            log(s.login, 'права сотрудника', `${login}: ${rights.join(', ')}`);
          }
          if (b.a === 'del' && target) {
            db.prepare('DELETE FROM staff WHERE login = ?').run(login);
            db.prepare('DELETE FROM sessions WHERE login = ?').run(login);
            log(s.login, 'удаление сотрудника', login);
          }
          return redirect(res, '/admin/staff'), true;
        }
        if (!s.rights.has('staff')) {
          page(res, 'Мой пароль', s, `<form method="post" action="/admin/staff"><div class="card"><p><input type="password" name="old" placeholder="старый пароль" required>
<input type="password" name="new" placeholder="новый, от 10 символов" minlength="10" required></p><button name="a" value="pass">Сменить</button></div></form>`);
          return true;
        }
        page(res, 'Сотрудники и роли', s, staffPage());
        return true;
      }
      case '/admin/log':
        if (!need('log')) return true;
        page(res, 'Журнал действий', s, logPage());
        return true;
    }
    page(res, 'Не найдено', s, '<div class="card">Такой страницы нет.</div>', 404);
    return true;
  }

  return { handle, isBlocked, featuresFor, addReport };
}
