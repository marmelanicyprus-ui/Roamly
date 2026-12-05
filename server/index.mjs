// Roamly Rest — «почта».
// Телефоны хранят данные сами; сервер только держит зашифрованные записи поездок,
// пока получатель не в сети, и пересылает их. Прочитать записи сервер не может:
// поездка известна ему только по хешу, содержимое зашифровано ключом поездки из QR.
//
// WebSocket /ws (JSON):
//   ← {k:"nonce", n}                          сразу после соединения: вызов для подписи (1.2)
//   → {k:"hello", dev, v, pk?, sig?}          кто я; sig = Ed25519(«roamly-ws1\n<n>\n<dev>») ключом телефона.
//                                            Телефон, чей ключ уже известен, без верной подписи не пускается.
//   → {k:"got", t, s}                         телефон обработал записи до s — сервер шлёт историю дальше
//   → {k:"sub", trips:{<hash>: <cursor>}}     на какие поездки подписан и что уже получил
//   ← {k:"ev", t:<hash>, e:[{s, b}]}          записи после cursor (s — номер на сервере, b — шифр)
//   → {k:"put", e:[{t, id, b}]}               новые записи с телефона
//   ← {k:"ack", ids:[...]}                    сохранено
//   → {k:"push", token}                       push-токен FCM этого телефона
//   → {k:"state", fg}                         приложение на экране (true) или свёрнуто (false): свёрнутым шлём push
//   ← {k:"blocked"}                           телефон заблокирован в админке
//   ← {k:"sublater", s}                       подписка принята не целиком (лимит): повторить sub через s секунд
// HTTP:
//   GET  /health
//   POST /call-token {t, room, id, name}  →  {url, token}   пропуск в звонок LiveKit
//   POST /call-active {t, room}           →  {active}       есть ли кто-то в звонке
//   POST /blob-have {t, dev, ids}          вложения получены (когда у всех — удаляются)
//   POST /trip-finished {t, at}            поездка завершена (вложения живут ещё 8 дней)
//   POST /trip-unfinished {t, at?}         «вернуть поездку»: завершения не позже at больше не считаются
//   POST /blob-check {t, n, size}          можно ли загрузить вложение (квоты, место, членство) — без передачи файла
//   GET  /rates                            курсы валют ЕЦБ (кеш 12 ч)
//   GET  /tz?lat&lng[&date=YYYY-MM-DD]     часовой пояс места {tz, off} (смещение — на эту дату, с летним временем)
//   GET  /weather?lat&lng                  прогноз по дням (open-meteo, кеш 3 ч)
//   GET  /climate?lat&lng&from&to          «обычно в эти даты» (прошлый год, кеш 7 дней)
// Запросы телефонов 1.2 подписаны: заголовки x-dev, x-ts, x-pk, x-sig (см. authReq); старые версии — по x-dev/dev,
// пока у этого телефона нет известного ключа.
//   PUT|GET /blob/<hash>/<id>              вложения (зашифрованы ключом поездки): пока не получили все,
//                                          но не дольше 8 дней после завершения поездки (без завершения — 30 дней)
//   GET  /tiles/z/x/y.png                  карта
//   POST /features {dev, keys}           →  какие функции Premium / выключены (админка)
//   POST /report {dev, t, reason, text, author, authorDev}   жалоба
//   /admin                                 админка владельца (admin.mjs)
import { createServer } from 'node:http';
import { createHmac, createSign, createHash, createPublicKey, verify as edVerify, randomBytes } from 'node:crypto';
import { readFileSync, mkdirSync } from 'node:fs';
import { readFile, writeFile, mkdir, stat, rename, unlink, readdir, rm, statfs } from 'node:fs/promises';
import { createReadStream, createWriteStream } from 'node:fs';
import { pipeline, Transform } from 'node:stream';
import { DatabaseSync } from 'node:sqlite';
import { WebSocketServer } from 'ws';
import { setupAdmin } from './admin.mjs';

const PORT = Number(process.env.PORT || 8080);
const DATA = process.env.DATA_DIR || './data';
const LK_URL = process.env.LIVEKIT_URL || '';
const LK_KEY = process.env.LIVEKIT_API_KEY || '';
const LK_SECRET = process.env.LIVEKIT_API_SECRET || '';
const FCM_FILE = process.env.FCM_SERVICE_ACCOUNT || ''; // путь к JSON сервисного аккаунта Firebase
const MAX_BLOB = 64 * 1024;
// Карта: телефоны берут тайлы у нас (/tiles/z/x/y.png), сервер — у поставщика.
// С ключом MapTiler (бесплатный тариф) — улицы MapTiler, без ключа — OpenTopoMap (с кешем на диске).
const MAPTILER_KEY = process.env.MAPTILER_KEY || '';
const TILE_UP = MAPTILER_KEY
  ? `https://api.maptiler.com/maps/streets-v2/256/{z}/{x}/{y}.png?key=${MAPTILER_KEY}`
  : 'https://{s}.tile.opentopomap.org/{z}/{x}/{y}.png';
const TILE_CACHE = !MAPTILER_KEY; // у MapTiler хранить тайлы у себя нельзя
const TILE_UA = 'RoamlyOffline/0.5 (+https://github.com/marmelanicyprus-ui/Roamly)';
const HASH_RE = /^[0-9a-f]{24}$/;
const TILES_ON = process.env.TILES === '1'; // /tiles — открытый прокси, приложение с 0.8 им не пользуется: по умолчанию выключен
const FETCH_MS = 10000; // предел ожидания чужих серверов

// Один плохой пакет не должен валить сервер для всех: ошибки пишем в лог и живём дальше.
process.on('uncaughtException', (e) => console.log('uncaughtException:', e));
process.on('unhandledRejection', (e) => console.log('unhandledRejection:', e));

mkdirSync(DATA, { recursive: true });
const db = new DatabaseSync(`${DATA}/post.db`);
db.exec(`
  PRAGMA journal_mode = WAL;
  CREATE TABLE IF NOT EXISTS events (s INTEGER PRIMARY KEY AUTOINCREMENT, trip TEXT NOT NULL, id TEXT NOT NULL UNIQUE, b TEXT NOT NULL, ts INTEGER NOT NULL);
  CREATE INDEX IF NOT EXISTS events_trip ON events (trip, s);
  CREATE TABLE IF NOT EXISTS devices (dev TEXT PRIMARY KEY, token TEXT, seen INTEGER);
  CREATE TABLE IF NOT EXISTS device_trips (dev TEXT, trip TEXT, PRIMARY KEY (dev, trip));
  CREATE TABLE IF NOT EXISTS mutes (dev TEXT, trip TEXT, PRIMARY KEY (dev, trip));
`);
/** Подключения по поездкам: hash → Set<ws>. */
const rooms = new Map();
const online = new Map(); // dev → ws

// ---------- ключи телефонов (1.2) ----------
try { db.exec('ALTER TABLE devices ADD COLUMN pk TEXT'); } catch {}
try { db.exec('ALTER TABLE events ADD COLUMN own INTEGER'); } catch {}
const ED_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');
/** Id телефона 1.2 — из его ключа (как deviceIdFromKey в приложении). */
function devFromPk(pk) {
  const h = createHash('sha256').update(`roamly-dev:${pk}`).digest('hex');
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-e${h.slice(13, 16)}-${h.slice(16, 20)}-${h.slice(20, 32)}`;
}
const isDerived = (dev) => typeof dev === 'string' && dev.length === 36 && dev[14] === 'e' && dev[8] === '-';
function edOk(pkB64, msg, sigB64) {
  try {
    const raw = Buffer.from(String(pkB64), 'base64');
    if (raw.length !== 32) return false;
    const key = createPublicKey({ key: Buffer.concat([ED_PREFIX, raw]), format: 'der', type: 'spki' });
    return edVerify(null, Buffer.from(msg), key, Buffer.from(String(sigB64), 'base64'));
  } catch {
    return false;
  }
}
try { db.exec('ALTER TABLE devices ADD COLUMN pk_ts INTEGER'); } catch {}
try { db.exec('ALTER TABLE devices ADD COLUMN pk_conf INTEGER DEFAULT 0'); } catch {}
try { db.exec('ALTER TABLE devices ADD COLUMN pk_conf_ts INTEGER'); } catch {}
const qPk = db.prepare('SELECT pk FROM devices WHERE dev = ?');
const qSetPk = db.prepare('INSERT INTO devices (dev, seen, pk, pk_ts) VALUES (?, ?, ?, ?) ON CONFLICT(dev) DO UPDATE SET pk_ts = CASE WHEN devices.pk IS NULL THEN excluded.pk_ts ELSE devices.pk_ts END, pk = COALESCE(devices.pk, excluded.pk)');
const qPkConflict = db.prepare('UPDATE devices SET pk_conf = COALESCE(pk_conf, 0) + 1, pk_conf_ts = ? WHERE dev = ?');
/** С этим id пришли с другим ключом, чем закреплён: отметка для админки (не чаще 20 в час на телефон). */
function keyConflict(dev) {
  if (!allow(`conf:${dev}`, 20)) return;
  qPkConflict.run(Date.now(), dev);
}
/**
 * Кто прислал (только проверка, в базу ничего не пишет):
 * 'signed'   — подпись ключом телефона верна: ключ закреплён за этим id, либо id выведен из ключа (телефоны 1.2);
 * 'unpinned' — подпись верна, но id старого образца (UUID 1.0–1.1) и ключа за ним ещё нет: доверия не больше, чем к 'legacy'.
 *              Закрепить ключ можно только при hello по WebSocket (pinKey) — не HTTP-запросом;
 * 'legacy'   — старая версия без подписи (только пока у телефона нет известного ключа);
 * null       — подделка.
 */
function checkDev(dev, pk, msg, sig) {
  if (typeof dev !== 'string' || dev.length < 8 || dev.length > 64) return null;
  if (pk != null && (typeof pk !== 'string' || pk.length > 64)) return null;
  if (sig != null && (typeof sig !== 'string' || sig.length > 200)) return null;
  const known = qPk.get(dev)?.pk;
  if (sig) {
    const key = known || pk;
    if (!key) return null;
    if (known && pk && pk !== known) {
      keyConflict(dev);
      return null;
    }
    if (!known && isDerived(dev) && devFromPk(pk) !== dev) return null;
    if (!edOk(key, msg, sig)) return null;
    return known || isDerived(dev) ? 'signed' : 'unpinned';
  }
  // (без подписи конфликтом не считаем: так же выглядит свой телефон 1.2 на медленной сети, не дождавшийся вызова)
  if (known || isDerived(dev)) return null; // телефон 1.2 всегда подписывает
  return 'legacy';
}
/**
 * Закрепить ключ за телефоном (только после проверенного hello). Для id старого образца — не больше 20 в час с адреса
 * (id виден участникам поездок: массово занять чужие id нельзя) и с записью в лог; сверх лимита телефон остаётся 'legacy'.
 */
function pinKey(dev, pk, kind, ip) {
  if (kind === 'unpinned') {
    if (!allow(`pin:${ip}`, 20)) return 'legacy';
    console.log(`ключ: закреплён за id старого образца ${dev} (адрес ${ip})`);
  }
  if (!qPk.get(dev)?.pk) qSetPk.run(dev, Date.now(), pk, Date.now());
  return 'signed';
}
/** Подпись HTTP-запроса: x-dev, x-ts (±10 мин), x-pk, x-sig над «roamly-http1\n<МЕТОД> <путь>\n<dev>\n<ts>». */
function authReq(req, fallbackDev) {
  const h = req.headers;
  const path = req.url.split('?')[0];
  if (h['x-sig']) {
    const ts = Number(h['x-ts']);
    if (!Number.isFinite(ts) || Math.abs(Date.now() - ts) > 600e3) return null;
    const dev = String(h['x-dev'] || '');
    // HTTP-запрос ключ не закрепляет: 'unpinned' здесь — то же, что телефон без подписи
    const kind = checkDev(dev, h['x-pk'], `roamly-http1\n${req.method} ${path}\n${dev}\n${h['x-ts']}`, h['x-sig']);
    return kind ? { dev, kind: kind === 'unpinned' ? 'legacy' : kind } : null;
  }
  const dev = typeof h['x-dev'] === 'string' ? h['x-dev'] : fallbackDev;
  const kind = checkDev(dev, null, '', null);
  return kind ? { dev, kind } : null;
}
const qMember = db.prepare('SELECT 1 FROM device_trips WHERE dev = ? AND trip = ?');
const inTrip = (dev, trip) => Boolean(dev && qMember.get(dev, trip));

const q = {

  after: db.prepare('SELECT s, b FROM events WHERE trip = ? AND s > ? ORDER BY s LIMIT ?'),

  token: db.prepare('INSERT INTO devices (dev, token, seen) VALUES (?, ?, ?) ON CONFLICT(dev) DO UPDATE SET token = excluded.token, seen = excluded.seen'),
  subDelOne: db.prepare('DELETE FROM device_trips WHERE dev = ? AND trip = ?'),
  subsOf: db.prepare('SELECT trip FROM device_trips WHERE dev = ?'),
  subAdd: db.prepare('INSERT OR IGNORE INTO device_trips (dev, trip) VALUES (?, ?)'),
  muteDel: db.prepare('DELETE FROM mutes WHERE dev = ?'),
  muteAdd: db.prepare('INSERT OR IGNORE INTO mutes (dev, trip) VALUES (?, ?)'),
  muted: db.prepare('SELECT 1 FROM mutes WHERE dev = ? AND trip = ?'),
  tokensFor: db.prepare('SELECT d.dev, d.token FROM device_trips t JOIN devices d ON d.dev = t.dev WHERE t.trip = ? AND d.token IS NOT NULL'),
  dropToken: db.prepare('UPDATE devices SET token = NULL WHERE token = ?'),
};

const qSeen = db.prepare('SELECT seen FROM devices WHERE dev = ?');
const admin = setupAdmin({
  db,
  DATA,
  online,
  kick: (dev) => {
    const ws = online.get(dev);
    if (ws) {
      send(ws, { k: 'blocked' });
      ws.close();
    }
  },
  health: () => healthInfo(),
});
// колонки dev/ver/first добавляет admin.mjs
q.insert = db.prepare('INSERT OR IGNORE INTO events (trip, id, b, ts, dev, own) VALUES (?, ?, ?, ?, ?, ?)');
const putLimits = new Map(); // dev → {start, n, bytes}
setInterval(() => {
  for (const [k, v] of lastPush) if (Date.now() - v > 60e3) lastPush.delete(k);
}, 300e3);
setInterval(() => {
  for (const [k, v] of putLimits) if (Date.now() - v.start > 120e3) putLimits.delete(k);
}, 300e3);
q.token = db.prepare('INSERT INTO devices (dev, token, seen, rich) VALUES (?, ?, ?, ?) ON CONFLICT(dev) DO UPDATE SET token = excluded.token, seen = excluded.seen, rich = excluded.rich');
q.tokensFor = db.prepare('SELECT d.dev, d.token, d.rich FROM device_trips t JOIN devices d ON d.dev = t.dev WHERE t.trip = ? AND d.token IS NOT NULL');
q.seen = db.prepare('INSERT INTO devices (dev, seen, ver, first) VALUES (?, ?, ?, ?) ON CONFLICT(dev) DO UPDATE SET seen = excluded.seen, ver = COALESCE(excluded.ver, devices.ver)');

/** Последние места участников (только в памяти, зашифрованы): hash → Map<dev, {b, ts}>. */
const lastLoc = new Map();
const LOC_TTL = 24 * 3600 * 1000;


function leaveRoom(t, ws) {
  const r = rooms.get(t);
  if (!r) return;
  r.delete(ws);
  if (r.size === 0) rooms.delete(t);
}

function send(ws, msg) {
  if (ws.readyState === 1) ws.send(JSON.stringify(msg));
}

/**
 * История поездки после cursor: телефон 1.2 подтверждает приём (got) — следующая страница по подтверждению;
 * старые версии — по мере освобождения буфера соединения (не больше ~1 МБ в очереди).
 * Страницы помечены h:1; последняя — done:1: пока история не выдана целиком, телефон не двигает курсор по «живым» записям
 * (живая запись между страницами иначе перескочила бы пропуск). Страница не больше ~2 МБ.
 */
const PAGE_ROWS = 500;
const PAGE_BYTES = 2 << 20;
async function sendBacklog(ws, trip, cursor) {
  const pages = ws.pages ?? (ws.pages = new Map());
  pages.set(trip, cursor);
  for (let i = 0; i < 10000; i++) {
    while (ws.bufferedAmount > 1 << 20 && ws.readyState === 1) await new Promise((r) => setTimeout(r, 100));
    if (ws.readyState !== 1 || pages.get(trip) !== cursor) return; // соединение закрыто или начата новая выдача
    const all = q.after.all(trip, cursor, PAGE_ROWS);
    let bytes = 0, cut = all.length;
    for (let j = 0; j < all.length; j++) {
      bytes += all[j].b.length + 24;
      if (bytes > PAGE_BYTES && j > 0) { cut = j; break; }
    }
    const rows = all.slice(0, cut);
    const more = all.length === PAGE_ROWS || cut < all.length;
    send(ws, { k: 'ev', t: trip, e: rows, h: 1, ...(more ? {} : { done: 1 }) });
    if (rows.length === 0) return;
    cursor = rows[rows.length - 1].s;
    pages.set(trip, cursor);
    if (!more) return;
    if (ws.v >= 2) {
      // ждём подтверждения (got) до 60 с
      const ok = await new Promise((r) => {
        const t = setTimeout(() => r(false), 60e3);
        (ws.waiters ?? (ws.waiters = new Map())).set(trip, () => (clearTimeout(t), r(true)));
      });
      if (!ok) return;
    }
  }
}

/** Лимит сообщений с одного соединения: 400 за 10 с (обычному телефону хватает с большим запасом). */
function tooFast(ws) {
  const now = Date.now();
  if (!ws.rate || now - ws.rate.start > 10e3) ws.rate = { start: now, n: 0 };
  return ++ws.rate.n > 400;
}

function onMessage(ws, raw) {
  try {
    handleMessage(ws, raw);
  } catch (e) {
    // кривой пакет не должен валить процесс и рвать связь остальным
    console.log('ws: ошибка обработки', ws.dev || '-', e?.message || e);
  }
}

const qTouch = db.prepare('UPDATE devices SET seen = ? WHERE dev = ?');
const qTripsOf = db.prepare('SELECT COUNT(*) AS n FROM device_trips WHERE dev = ?');
const MAX_SUB = 300; // поездок и чатов на один телефон
const SUBS_PER_HOUR = Number(process.env.SUBS_PER_HOUR) || 20000; // новых подписок в час с одного адреса
function handleMessage(ws, raw) {
  if (tooFast(ws)) {
    ws.close(1008, 'rate');
    return;
  }
  let m;
  try {
    m = JSON.parse(raw);
  } catch {
    return;
  }
  if (!m || typeof m !== 'object') return;
  switch (m.k) {
    case 'hello': {
      if (typeof m.dev !== 'string' || m.dev.length > 64) return;
      if (ws.dev) return; // hello один раз за соединение
      // телефон 1.2 подписывает вызов сервера; чей ключ известен — без подписи не пускаем (подмена push, подписок)
      const isNew = !qSeen.get(m.dev); // до проверки: она ничего не пишет, но так нагляднее
      let kind = checkDev(m.dev, m.pk, `roamly-ws1\n${ws.nonce}\n${m.dev}`, m.sig);
      if (!kind) {
        send(ws, { k: 'auth' });
        ws.close();
        return;
      }
      if (admin.isBlocked(m.dev)) {
        send(ws, { k: 'blocked' });
        ws.close();
        return;
      }
      // новые телефоны с одного адреса — не больше 100 в час (мусорные id набивали бы базу)
      // (и для подписанных hello: строка телефона и его ключ появляются в базе только после этой проверки)
      if (isNew && !allow(`newdev:${ws.ip}`, 100)) {
        ws.close(1008, 'rate');
        return;
      }
      if (kind !== 'legacy') kind = pinKey(m.dev, m.pk, kind, ws.ip);
      ws.dev = m.dev;
      ws.v = Number(m.v) || 1;
      ws.signed = kind === 'signed';
      online.set(m.dev, ws);
      q.seen.run(m.dev, Date.now(), typeof m.app === 'string' ? m.app.slice(0, 20) : null, Date.now());
      send(ws, { k: 'welcome' }); // не заблокирован (телефон снимает пометку «заблокирован»)
      return;
    }
    case 'state': {
      ws.fg = m.fg !== false;
      if (ws.dev) qTouch.run(Date.now(), ws.dev);
      return;
    }
    case 'sub': {
      // подписка — только после hello (иначе любой без входа набивал бы комнаты) и не чаще 20 раз в минуту
      if (!ws.dev) return;
      const nowS = Date.now();
      if (!ws.subRate || nowS - ws.subRate.start > 60e3) ws.subRate = { start: nowS, n: 0 };
      if (++ws.subRate.n > 20) {
        // прежняя подписка остаётся как была; телефон 1.2.6+ повторит позже
        send(ws, { k: 'sublater', s: Math.ceil((ws.subRate.start + 60e3 - nowS) / 1000) + 1 });
        return;
      }
      const trips = m.trips && typeof m.trips === 'object' ? m.trips : {};
      const entries = Object.entries(trips).filter(([t]) => HASH_RE.test(t)).slice(0, MAX_SUB);
      // Бюджет адреса (не больше ~20 000 в час) тратят только НОВЫЕ для этого телефона беседы: повторная подписка на то же
      // (возврат приложения на экран, новая связь) бесплатна — иначе группа за одним адресом (отель, общий Wi‑Fi) выбирала
      // бы лимит за минуты. Кончился бюджет — новые беседы подождут (sublater), а те, где телефон уже состоит, остаются.
      const had = new Set(q.subsOf.all(ws.dev).map((r) => r.trip));
      let left = budgetLeft(`subs:${ws.ip}`, SUBS_PER_HOUR);
      const accepted = [];
      let fresh = 0;
      for (const e of entries) {
        if (had.has(e[0])) accepted.push(e);
        else if (left > 0) {
          left--;
          fresh++;
          accepted.push(e);
        }
      }
      if (fresh) spend(`subs:${ws.ip}`, fresh, SUBS_PER_HOUR);
      const want = new Set(accepted.map((e) => e[0]));
      for (const t of ws.trips) if (!want.has(t)) leaveRoom(t, ws);
      for (const t of had) if (!want.has(t)) q.subDelOne.run(ws.dev, t); // из этих бесед телефон вышел сам
      ws.trips = want;
      for (const [t, cur] of accepted) {
        if (!rooms.has(t)) rooms.set(t, new Set());
        rooms.get(t).add(ws);
        if (!had.has(t)) q.subAdd.run(ws.dev, t);
        sendBacklog(ws, t, Number(cur) || 0).catch((e) => console.log('backlog:', e?.message || e));
        for (const [dev, l] of lastLoc.get(t) ?? []) {
          if (dev !== ws.dev && Date.now() - l.ts < LOC_TTL) send(ws, { k: 'loc', t, b: l.b });
        }
      }
      if (accepted.length < entries.length) {
        if (allow(`subslog:${ws.ip}`, 1)) console.log(`sub: лимит новых подписок с адреса ${ws.ip} — часть бесед отложена`);
        send(ws, { k: 'sublater', s: Math.min(900, Math.max(60, budgetResetIn(`subs:${ws.ip}`))) });
      }
      // беседы без звука: push только для звонков и упоминаний
      if (ws.dev && Array.isArray(m.mute)) {
        q.muteDel.run(ws.dev);
        for (const t of m.mute.slice(0, 500)) if (typeof t === 'string' && HASH_RE.test(t)) q.muteAdd.run(ws.dev, t);
      }
      return;
    }
    case 'got': {
      // телефон обработал страницу истории — следующую
      if (typeof m.t === 'string' && HASH_RE.test(m.t)) ws.waiters?.get(m.t)?.();
      return;
    }
    case 'put': {
      if (!ws.dev) return;
      const list = Array.isArray(m.e) ? m.e.slice(0, 500) : [];
      const rej = []; // записи, которые сервер не примет никогда (слишком большие, неверные): телефон не будет слать их снова
      // лимит: не больше 3000 записей и ~16 МБ в минуту с телефона; лишнее — «пришли позже»
      const now = Date.now();
      const rl = putLimits.get(ws.dev) ?? { start: now, n: 0, bytes: 0 };
      if (now - rl.start > 60e3) Object.assign(rl, { start: now, n: 0, bytes: 0 });
      putLimits.set(ws.dev, rl);
      const later = [];
      const ids = [];
      const fresh = new Map(); // trip → [{s,b}]
      const calls = new Set(); // поездки, где начался звонок
      const callEnds = new Set(); // поездки, где звонок закончился — у остальных замолчит рингтон
      const loud = new Set(); // поездки, где есть что-то кроме служебных отметок
      const at = new Map(); // поездка → телефоны, которых упомянули (@имя)
      const last = new Map(); // поездка → последняя «громкая» запись (шифр) — телефон покажет её текст в уведомлении
      for (const e of list) {
        if (!e || typeof e.id !== 'string' || e.id.length > 64) continue;
        if (typeof e.t !== 'string' || !HASH_RE.test(e.t) || typeof e.b !== 'string' || e.b.length > MAX_BLOB) {
          rej.push(e.id); // неверный хеш или запись больше предела — сервер не примет её никогда
          continue;
        }
        if (!ws.trips.has(e.t)) {
          later.push(e.id); // не подписан на эту поездку (членство — по sub): пусть подпишется и пришлёт позже
          continue;
        }
        if (diskLow || rl.n >= 3000 || rl.bytes + e.b.length > 16 << 20) {
          later.push(e.id); // (или диск почти полон: записи подождут на телефоне)
          continue;
        }
        rl.n++;
        rl.bytes += e.b.length;
        const r = q.insert.run(e.t, e.id, e.b, Date.now(), ws.dev ?? null, e.o === 1 ? 1 : 0);
        ids.push(e.id);
        if (r.changes > 0) {
          if (!fresh.has(e.t)) fresh.set(e.t, []);
          fresh.get(e.t).push({ s: Number(r.lastInsertRowid), b: e.b });
          if (e.n === 'call') calls.add(e.t);
          if (e.n === 'callend') callEnds.add(e.t);
          if (e.n !== 'quiet' && e.n !== 'callend') {
            loud.add(e.t);
            if (e.b.length <= 3000) last.set(e.t, e.b);
            else last.delete(e.t);
          }
          if (Array.isArray(e.at)) {
            if (!at.has(e.t)) at.set(e.t, new Set());
            for (const d of e.at.slice(0, 50)) if (typeof d === 'string') at.get(e.t).add(d);
          }
        }
      }
      send(ws, { k: 'ack', ids, ...(rej.length ? { rej } : {}) });
      if (later.length) send(ws, { k: 'retry', ids: later });
      for (const [t, rows] of fresh) {
        for (const other of rooms.get(t) ?? []) if (other !== ws) send(other, { k: 'ev', t, e: rows });
        if (loud.has(t)) notifyOffline(t, ws.dev, calls.has(t), at.get(t), last.get(t));
        if (callEnds.has(t)) notifyCallEnd(t, ws.dev);
      }
      return;
    }
    case 'loc': {
      // где сейчас участник: переслать тем, кто на связи, и запомнить последнюю точку
      if (!ws.dev || typeof m.t !== 'string' || !HASH_RE.test(m.t) || !ws.trips.has(m.t) || typeof m.b !== 'string' || m.b.length > 2048) return;
      if (!lastLoc.has(m.t)) lastLoc.set(m.t, new Map());
      lastLoc.get(m.t).set(ws.dev, { b: m.b, ts: Date.now() });
      for (const other of rooms.get(m.t) ?? []) if (other !== ws) send(other, { k: 'loc', t: m.t, b: m.b });
      return;
    }
    case 'typing': {
      // «печатает…»: только тем, кто сейчас на связи в этой беседе (ничего не хранится)
      if (!ws.dev || typeof m.t !== 'string' || !HASH_RE.test(m.t) || !ws.trips.has(m.t)) return;
      for (const other of rooms.get(m.t) ?? []) if (other !== ws) send(other, { k: 'typing', t: m.t, dev: ws.dev });
      return;
    }
    case 'seen?': {
      // «в сети / был(а) в …» для телефонов собеседников (они и так знают id друг друга по беседе)
      if (!ws.dev || !Array.isArray(m.devs)) return;
      const out = {};
      for (const d of m.devs.slice(0, 50)) {
        if (typeof d !== 'string' || d.length > 64) continue;
        const o = online.get(d);
        if (o && o.fg !== false) out[d] = 0; // 0 — сейчас в сети
        else {
          const r = qSeen.get(d);
          if (r?.seen) out[d] = r.seen;
        }
      }
      send(ws, { k: 'seen', devs: out });
      return;
    }
    case 'push': {
      if (ws.dev && typeof m.token === 'string' && m.token.length < 4096) q.token.run(ws.dev, m.token, Date.now(), m.rich === true ? 1 : 0);
      return;
    }
  }
}

// ---------------- push (Firebase Cloud Messaging, HTTP v1) ----------------
// В push нет содержимого: только «есть новое в поездке <hash>» — телефон просыпается и забирает сам.

let fcm = null;
if (FCM_FILE) {
  try {
    fcm = JSON.parse(readFileSync(FCM_FILE, 'utf8'));
    console.log('push: FCM включён, проект', fcm.project_id);
  } catch (e) {
    console.log('push: не удалось прочитать', FCM_FILE, e.message);
  }
}
let fcmToken = { value: '', exp: 0 };
const b64u = (x) => Buffer.from(x).toString('base64url');

async function fcmAccessToken() {
  const now = Math.floor(Date.now() / 1000);
  if (fcmToken.value && fcmToken.exp > now + 60) return fcmToken.value;
  const head = b64u(JSON.stringify({ alg: 'RS256', typ: 'JWT' }));
  const body = b64u(JSON.stringify({
    iss: fcm.client_email,
    scope: 'https://www.googleapis.com/auth/firebase.messaging',
    aud: 'https://oauth2.googleapis.com/token',
    iat: now,
    exp: now + 3600,
  }));
  const sig = createSign('RSA-SHA256').update(`${head}.${body}`).sign(fcm.private_key, 'base64url');
  const r = await fetch('https://oauth2.googleapis.com/token', {
    signal: AbortSignal.timeout(FETCH_MS),
    method: 'POST',
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion: `${head}.${body}.${sig}` }),
  });
  const j = await r.json();
  fcmToken = { value: j.access_token, exp: now + (j.expires_in || 3600) };
  return fcmToken.value;
}

const lastPush = new Map(); // dev → ms, не чаще раза в 20 с
async function notifyOffline(trip, fromDev, isCall = false, at = undefined, b = undefined) {
  if (!fcm) return;
  const rows = q.tokensFor.all(trip);
  for (const { dev, token, rich } of rows) {
    // на связи и приложение на экране — push не нужен; свёрнуто (fg=false) — шлём, иначе уведомления нет
    if (dev === fromDev || (online.has(dev) && online.get(dev).fg !== false)) continue;
    const mention = at?.has(dev) ?? false;
    if (!isCall && !mention && q.muted.get(dev, trip)) continue;
    const now = Date.now();
    if (!isCall && now - (lastPush.get(dev) || 0) < (rich ? 3000 : 20000)) continue;
    lastPush.set(dev, now);
    // 0.12+: только данные — телефон сам расшифрует запись и покажет «Имя: текст» (сервер текст не видит)
    const message = rich
      ? {
          token,
          data: { t: trip, call: isCall ? '1' : '0', m: mention ? '1' : '0', ...(b ? { b } : {}) },
          android: { priority: 'high', ttl: isCall ? '60s' : '86400s' },
        }
      : {
      token,
      notification: isCall
        ? { title: 'Roamly Rest: входящий звонок', body: 'Вам звонят из поездки — откройте приложение' }
        : { title: 'Roamly Rest', body: mention ? 'Вас упомянули' : 'Новое в поездке' },
      data: { t: trip, call: isCall ? '1' : '0' },
      android: {
        priority: 'high',
        collapse_key: trip,
        notification: { tag: isCall ? `call-${trip}` : trip, default_sound: true, notification_priority: 'PRIORITY_HIGH' },
      },
    };
    try {
      const r = await fetch(`https://fcm.googleapis.com/v1/projects/${fcm.project_id}/messages:send`, {
        signal: AbortSignal.timeout(FETCH_MS),
        method: 'POST',
        headers: { authorization: `Bearer ${await fcmAccessToken()}`, 'content-type': 'application/json' },
        body: JSON.stringify({ message }),
      });
      if (!r.ok) console.log('push:', r.status, (await r.text()).slice(0, 200));
      if (r.status === 404 || r.status === 400) q.dropToken.run(token);
    } catch (e) {
      console.log('push: ошибка', e.message);
    }
  }
}

/** Звонок закончился: телефонам, где он ещё звонит (приложение свёрнуто или закрыто), — убрать звонок. */
async function notifyCallEnd(trip, fromDev) {
  if (!fcm) return;
  for (const { dev, token, rich } of q.tokensFor.all(trip)) {
    if (!rich || dev === fromDev || (online.has(dev) && online.get(dev).fg !== false)) continue;
    try {
      await fetch(`https://fcm.googleapis.com/v1/projects/${fcm.project_id}/messages:send`, {
        signal: AbortSignal.timeout(FETCH_MS),
        method: 'POST',
        headers: { authorization: `Bearer ${await fcmAccessToken()}`, 'content-type': 'application/json' },
        body: JSON.stringify({ message: { token, data: { t: trip, end: '1' }, android: { priority: 'high', ttl: '60s' } } }),
      });
    } catch (e) {
      console.log('push: ошибка', e.message);
    }
  }
}

// ---------------- звонки: пропуск в комнату LiveKit ----------------

/** Сколько человек сейчас в комнате (LiveKit RoomService). null — не удалось узнать. */
async function roomParticipants(room) {
  if (!LK_KEY || !LK_SECRET || !LK_URL) return null;
  const now = Math.floor(Date.now() / 1000);
  const head = b64u(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const body = b64u(JSON.stringify({ iss: LK_KEY, nbf: now - 10, exp: now + 60, video: { roomAdmin: true, room } }));
  const sig = createHmac('sha256', LK_SECRET).update(`${head}.${body}`).digest('base64url');
  try {
    const r = await fetch(`${LK_URL.replace(/^ws/, 'http')}/twirp/livekit.RoomService/ListParticipants`, {
      method: 'POST',
      signal: AbortSignal.timeout(FETCH_MS),
      headers: { authorization: `Bearer ${head}.${body}.${sig}`, 'content-type': 'application/json' },
      body: JSON.stringify({ room }),
    });
    if (r.status === 404) return 0; // комнаты нет — значит, пусто
    if (!r.ok) return null;
    const j = await r.json();
    return Array.isArray(j.participants) ? j.participants.length : 0;
  } catch {
    return null;
  }
}

function livekitToken({ room, id, name }) {
  const now = Math.floor(Date.now() / 1000);
  const head = b64u(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const body = b64u(JSON.stringify({
    iss: LK_KEY,
    sub: id,
    name,
    nbf: now - 10,
    exp: now + 6 * 3600,
    video: { room, roomJoin: true, canPublish: true, canSubscribe: true, canPublishData: true },
  }));
  const sig = createHmac('sha256', LK_SECRET).update(`${head}.${body}`).digest('base64url');
  return `${head}.${body}.${sig}`;
}

// Ограничение частоты: не больше [max] запросов в час с одного адреса.
const hits = new Map();
function allow(key, max) {
  const now = Date.now();
  const h = hits.get(key);
  if (!h || now - h.start > 3600e3) {
    hits.set(key, { start: now, n: 1 });
    return true;
  }
  return ++h.n <= max;
}
/** Как allow, но запрос «весит» amount (например, число подписок). */
function spend(key, amount, max) {
  const now = Date.now();
  let h = hits.get(key);
  if (!h || now - h.start > 3600e3) hits.set(key, (h = { start: now, n: 0 }));
  h.n += amount;
  return h.n <= max;
}
/** Сколько ещё можно потратить по ключу в этом часе (ничего не списывает). */
function budgetLeft(key, max) {
  const h = hits.get(key);
  return !h || Date.now() - h.start > 3600e3 ? max : Math.max(0, max - h.n);
}
/** Через сколько секунд счётчик по ключу начнётся заново. */
function budgetResetIn(key) {
  const h = hits.get(key);
  return h ? Math.max(0, Math.ceil((h.start + 3600e3 - Date.now()) / 1000)) : 0;
}
setInterval(() => {
  for (const [k, h] of hits) if (Date.now() - h.start > 3600e3) hits.delete(k);
}, 600e3);

// Курсы валют ЕЦБ (frankfurter.app, запасной — open.er-api.com): кеш 12 ч, телефоны берут у нас.
let ratesCache = { at: 0, data: { date: '', base: 'EUR', rates: {} } };
let ratesBusy = null;
async function getRates() {
  if (Date.now() - ratesCache.at < 12 * 3600e3 && ratesCache.data.date) return ratesCache.data;
  // при простое кеша все запросы ждут один и тот же поход к ЕЦБ; неудача — повтор не чаще раза в минуту
  if (!ratesBusy) ratesBusy = loadRates().finally(() => setTimeout(() => (ratesBusy = null), Date.now() - ratesCache.at < 12 * 3600e3 ? 0 : 60e3));
  return ratesBusy;
}
async function loadRates() {
  try {
    const r = await fetch('https://api.frankfurter.app/latest?from=EUR', { signal: AbortSignal.timeout(FETCH_MS) });
    if (r.ok) {
      const j = await r.json();
      if (j.rates) ratesCache = { at: Date.now(), data: { date: j.date, base: 'EUR', rates: j.rates } };
      return ratesCache.data;
    }
  } catch {}
  try {
    const r = await fetch('https://open.er-api.com/v6/latest/EUR', { signal: AbortSignal.timeout(FETCH_MS) });
    if (r.ok) {
      const j = await r.json();
      if (j.rates) ratesCache = { at: Date.now(), data: { date: (j.time_last_update_utc || '').slice(5, 16), base: 'EUR', rates: j.rates } };
    }
  } catch {}
  return ratesCache.data;
}

// Погода и часовой пояс (open-meteo, без ключей): телефоны не ходят на чужие сайты, сервер кеширует.
// Общий предел обращений к open-meteo (бесплатный тариф ~10 000 в сутки): не больше 300 в час на весь сервер
// и не больше 60 в час с одного адреса — один человек не выжжет общий запас.
let upstream = { start: 0, n: 0 };
function upstreamOk(ip = '') {
  if (ip && !allow(`up:${ip}`, 60)) return false;
  const now = Date.now();
  if (now - upstream.start > 3600e3) upstream = { start: now, n: 0 };
  return ++upstream.n <= 300;
}
const wxCache = new Map(); // ключ → {at, data}
async function cached(key, ttl, fn) {
  const c = wxCache.get(key);
  if (c && Date.now() - c.at < ttl) return c.data;
  const data = await fn();
  if (data) {
    wxCache.set(key, { at: Date.now(), data });
    if (wxCache.size > 5000) wxCache.delete(wxCache.keys().next().value);
  }
  return data || (c && c.data) || null;
}
function coord(u) {
  const lat = Number(u.searchParams.get('lat')), lng = Number(u.searchParams.get('lng'));
  if (!Number.isFinite(lat) || !Number.isFinite(lng) || Math.abs(lat) > 90 || Math.abs(lng) > 180) return null;
  return [Math.round(lat * 100) / 100, Math.round(lng * 100) / 100];
}
/** Смещение пояса (в секундах) на дату YYYY-MM-DD, на 12:00 UTC: по базе часовых поясов самого Node (летнее время учитывается). */
function offsetAt(tz, date) {
  try {
    const t = new Date(`${date}T12:00:00Z`);
    const parts = Object.fromEntries(new Intl.DateTimeFormat('en-US', {
      timeZone: tz, hourCycle: 'h23', year: 'numeric', month: 'numeric', day: 'numeric', hour: 'numeric', minute: 'numeric', second: 'numeric',
    }).formatToParts(t).map((p) => [p.type, p.value]));
    const asUtc = Date.UTC(+parts.year, +parts.month - 1, +parts.day, +parts.hour, +parts.minute, +parts.second);
    return Math.round((asUtc - t.getTime()) / 1000);
  } catch {
    return null;
  }
}
const FORECAST_DAYS = 14; // open-meteo отдаёт прогноз на ~16 суток; берём с запасом — дальше считаем смещение сами
async function getTz(lat, lng, date = '', ip = '') {
  // date — смещение на этот день (летнее время); без даты — на сегодня
  const today = new Date().toISOString().slice(0, 10);
  const far = date && Date.parse(date) > Date.now() + FORECAST_DAYS * 864e5;
  if (far || !date) {
    // Название пояса у места не меняется — его держим в кеше 30 дней; смещение считаем сами на нужный день
    // (дальше горизонта прогноза open-meteo дал бы 400, а смещение «на сегодня» из кеша устарело бы после перевода часов).
    const base = await cached(`tz:${lat},${lng},`, 30 * 86400e3, () => fetchTz(lat, lng, '', ip));
    if (!base?.tz) return null;
    const off = offsetAt(base.tz, date || today);
    return off == null ? base : { tz: base.tz, off };
  }
  return cached(`tz:${lat},${lng},${date}`, 30 * 86400e3, () => fetchTz(lat, lng, date, ip));
}
async function fetchTz(lat, lng, date, ip) {
  const range = date ? `&start_date=${date}&end_date=${date}` : '&forecast_days=1';
  const host = date && date < new Date(Date.now() - 2 * 864e5).toISOString().slice(0, 10) ? 'archive-api.open-meteo.com/v1/archive' : 'api.open-meteo.com/v1/forecast';
  if (!upstreamOk(ip)) return null;
  const r = await fetch(`https://${host}?latitude=${lat}&longitude=${lng}&timezone=auto${range}&daily=sunrise`, { signal: AbortSignal.timeout(FETCH_MS) });
  if (!r.ok) return null;
  const j = await r.json();
  return { tz: j.timezone, off: j.utc_offset_seconds };
}
async function getWeather(lat, lng, ip = '') {
  return cached(`wx:${lat},${lng}`, 3 * 3600e3, async () => {
    if (!upstreamOk(ip)) return null;
    const r = await fetch(`https://api.open-meteo.com/v1/forecast?latitude=${lat}&longitude=${lng}&timezone=auto&forecast_days=16` +
      '&daily=temperature_2m_min,temperature_2m_max,wind_speed_10m_max,precipitation_probability_max,weather_code', { signal: AbortSignal.timeout(FETCH_MS) });
    if (!r.ok) return null;
    const j = await r.json();
    const d = j.daily || {};
    return { tz: j.timezone, days: (d.time || []).map((t, i) => ({ d: t, min: d.temperature_2m_min[i], max: d.temperature_2m_max[i],
      wind: d.wind_speed_10m_max[i], rain: d.precipitation_probability_max[i], code: d.weather_code[i] })) };
  });
}
async function getClimate(lat, lng, from, to, ip = '') {
  const y = (s) => { const d = new Date(s); d.setFullYear(d.getFullYear() - 1); return d.toISOString().slice(0, 10); };
  return cached(`cl:${lat},${lng},${from},${to}`, 7 * 86400e3, async () => {
    if (!upstreamOk(ip)) return null;
    const r = await fetch(`https://archive-api.open-meteo.com/v1/archive?latitude=${lat}&longitude=${lng}&start_date=${y(from)}&end_date=${y(to)}` +
      '&daily=temperature_2m_min,temperature_2m_max,wind_speed_10m_max,precipitation_sum&timezone=auto', { signal: AbortSignal.timeout(FETCH_MS) });
    if (!r.ok) return null;
    const d = (await r.json()).daily || {};
    const mn = Math.round(Math.min(...d.temperature_2m_min)), mx = Math.round(Math.max(...d.temperature_2m_max));
    const wind = Math.round(Math.max(...d.wind_speed_10m_max));
    const rainy = (d.precipitation_sum || []).filter((x) => x > 1).length;
    if (!Number.isFinite(mn)) return null;
    return { min: mn, max: mx, wind, rainy, n: d.time.length };
  });
}

function healthInfo() {
  return { ok: true, calls: Boolean(LK_KEY && LK_SECRET), push: Boolean(fcm), online: online.size, map: MAPTILER_KEY ? 'maptiler' : 'opentopomap', admin: true };
}

function readJson(req, limit = 4096) {
  return new Promise((resolve) => {
    let s = '';
    req.on('data', (c) => {
      s += c;
      if (s.length > limit) {
        s = '';
        req.destroy();
        resolve(null); // слишком большой запрос: обработчик получает null и отвечает 400, а не висит
      }
    });
    req.on('error', () => resolve(null));
    req.on('close', () => resolve(null));
    req.on('end', () => {
      try {
        resolve(JSON.parse(s));
      } catch {
        resolve(null);
      }
    });
  });
}

const http = createServer(async (req, res) => {
  const json = (code, obj) => {
    res.writeHead(code, { 'content-type': 'application/json' });
    res.end(JSON.stringify(obj));
  };
  if (req.method === 'GET' && (req.url === '/j' || req.url.startsWith('/j?'))) {
    res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'public, max-age=3600' });
    return res.end(INVITE_PAGE);
  }
  if (req.method === 'GET' && req.url === '/health') return json(200, healthInfo());
  if (req.url.startsWith('/admin')) {
    try {
      if (await admin.handle(req, res)) return;
    } catch (e) {
      console.log('admin:', e);
      if (!res.headersSent) return json(500, { error: 'admin error' });
      return;
    }
  }
  const ip = req.headers['x-forwarded-for']?.split(',')[0].trim() || req.socket.remoteAddress || '';
  if (req.method === 'POST' && (req.url === '/features' || req.url === '/report') && !allow(`${req.url}:${ip}`, req.url === '/report' ? 20 : 120)) {
    return json(429, { error: 'too many requests' });
  }
  if (req.method === 'POST' && req.url === '/features') {
    const b = await readJson(req, 16384);
    return json(200, admin.featuresFor(typeof b?.dev === 'string' ? b.dev : '', b?.keys, ip));
  }
  if (req.method === 'POST' && req.url === '/report') {
    const b = await readJson(req, 8192);
    if (!b || typeof b.dev !== 'string') return json(400, { error: 'bad request' });
    admin.addReport(b);
    return json(200, { ok: true });
  }
  if (req.method === 'POST' && req.url === '/call-token') {
    if (!LK_KEY || !LK_SECRET || !LK_URL) return json(503, { error: 'calls not configured' });
    const b = await readJson(req);
    if (!b || !HASH_RE.test(b.t) || typeof b.room !== 'string' || !/^[A-Za-z0-9-]{1,64}$/.test(b.room)) return json(400, { error: 'bad request' });
    if (typeof b.id !== 'string' || b.id.length > 64) return json(400, { error: 'bad id' });
    // кто звонит — по подписи (старые версии — по id, пока у телефона нет известного ключа); только участник поездки
    const who = authReq(req, b.id);
    if (!who) return json(401, { error: 'auth', now: Date.now() });
    if (admin.isBlocked(who.dev)) return json(403, { error: 'blocked' });
    if (!allow(`call:${ip}`, 120) || !allow(`call:${who.dev}`, 60)) return json(429, { error: 'too many requests' });
    if (!inTrip(who.dev, b.t)) return json(403, { error: 'not a member' });
    const name = typeof b.name === 'string' ? b.name.slice(0, 60) : '';
    // Комната всегда привязана к поездке: чужую комнату по хешу другой поездки не открыть.
    return json(200, { url: LK_URL, token: livekitToken({ room: `${b.t}-${b.room}`, id: who.dev, name }) });
  }
  if (req.method === 'GET' && req.url === '/rates') return json(200, await getRates());
  if (req.method === 'GET' && /^\/(tz|weather|climate)\?/.test(req.url)) {
    if (!allow(`wx:${ip}`, 600)) return json(429, { error: 'too many' });
    const u = new URL(req.url, 'http://x');
    const c = coord(u);
    if (!c) return json(400, { error: 'bad coords' });
    try {
      if (u.pathname === '/tz') {
        const date = u.searchParams.get('date') || '';
        if (date && !/^\d{4}-\d\d-\d\d$/.test(date)) return json(400, { error: 'bad date' });
        const r = await getTz(...c, date, ip);
        return json(r ? 200 : 502, r || { error: 'no data' });
      }
      if (u.pathname === '/weather') { const r = await getWeather(...c, ip); return json(r ? 200 : 502, r || { error: 'no data' }); }
      const from = u.searchParams.get('from') || '', to = u.searchParams.get('to') || '';
      if (!/^\d{4}-\d\d-\d\d$/.test(from) || !/^\d{4}-\d\d-\d\d$/.test(to)) return json(400, { error: 'bad dates' });
      const span = (Date.parse(to) - Date.parse(from)) / 864e5;
      if (!(span >= 0 && span <= 60)) return json(400, { error: 'range: up to 60 days' });
      const cl = await getClimate(...c, from, to, ip);
      return json(cl ? 200 : 502, cl || { error: 'no data' });
    } catch (e) {
      console.log('weather:', e?.message || e);
      return json(502, { error: 'upstream' });
    }
  }
  if (req.method === 'POST' && req.url === '/blob-have') {
    // телефон получил вложения (с сервера или рядом): когда получили все — удаляем
    const b = await readJson(req, 32768);
    if (!b || !HASH_RE.test(b.t) || typeof b.dev !== 'string' || b.dev.length > 64 || !Array.isArray(b.ids)) return json(400, { error: 'bad request' });
    if (!allow(`have:${ip}`, 2000)) return json(429, { error: 'too many requests' });
    // перенос на новый телефон (xfer-): получатель ещё без id — достаточно знать случайное имя
    const xfer = b.ids.length === 1 && typeof b.ids[0] === 'string' && b.ids[0].startsWith('xfer-');
    const who = xfer ? { dev: b.dev } : authReq(req, b.dev);
    if (!who) return json(401, { error: 'auth', now: Date.now() });
    if (!xfer && !inTrip(who.dev, b.t)) return json(403, { error: 'not a member' });
    for (const n of b.ids.slice(0, 200)) {
      if (typeof n !== 'string' || !nameOk(n)) continue;
      if (xfer !== n.startsWith('xfer-')) continue;
      if (xfer && !qb.ownerOf.get(b.t, n)) {
        // Копии для переноса уже нет (прошли сутки), а новый телефон подтверждает только сейчас: он её скачал и применил —
        // иначе не знал бы случайного имени. Запоминаем «перенесено», чтобы старый телефон не показал «копия пропала».
        if (!(await stat(`${BLOB_DIR}/${b.t}/${n}`).catch(() => null)) && !qb.xferDoneAt.get(b.t, n) && allow(`xferlate:${ip}`, 20)) qb.xferDone.run(b.t, n, Date.now());
        continue;
      }
      qb.have.run(b.t, n, who.dev);
      await maybeDropBlob(b.t, n);
    }
    return json(200, { ok: true });
  }
  if (req.method === 'POST' && req.url === '/trip-finished') {
    // поездка завершена: вложения хранятся ещё 8 дней (ТЗ 6.12)
    const b = await readJson(req);
    let at = Number(b?.at);
    if (!b || !HASH_RE.test(b.t) || !Number.isFinite(at) || at <= 0 || at > Date.now() + 864e5) return json(400, { error: 'bad request' });
    // только участник поездки (подписанный запрос); старое время не стирает вложения сразу — не раньше чем через сутки
    const who = authReq(req, b.dev);
    if (!who || who.kind !== 'signed') return json(401, { error: 'auth', now: Date.now() });
    if (!inTrip(who.dev, b.t)) return json(403, { error: 'not a member' });
    // поездку вернули («Вернуть поездку»), а этот телефон об этом ещё не знает и шлёт прежнее завершение — не считается
    const un = qb.unfinishedAt.get(b.t)?.at;
    if (un && Math.round(at) <= un) return json(200, { ok: true, ignored: true });
    at = Math.max(Math.round(at), Date.now() - AFTER_FINISH + 864e5);
    qb.finished.run(b.t, at);
    return json(200, { ok: true, until: qb.finishedAt.get(b.t).at + AFTER_FINISH });
  }
  if (req.method === 'POST' && req.url === '/trip-unfinished') {
    // «Вернуть поездку»: снять завершение — вложения снова живут по обычному сроку (подпись и членство, как у /trip-finished).
    // at — время завершения, которое отменяют (1.2.6+; без него — «всё, что было до этой минуты»): сервер помнит его,
    // и более старое завершение от телефона, не успевшего узнать о возврате, потом не примет.
    const b = await readJson(req);
    if (!b || !HASH_RE.test(b.t)) return json(400, { error: 'bad request' });
    const who = authReq(req, b.dev);
    if (!who || who.kind !== 'signed') return json(401, { error: 'auth', now: Date.now() });
    if (!inTrip(who.dev, b.t)) return json(403, { error: 'not a member' });
    const at = Number(b.at);
    const un = Number.isFinite(at) && at > 0 ? Math.min(Math.round(at), Date.now() + 864e5) : Date.now();
    qb.unfinished.run(b.t, un);
    const cut = qb.unfinishedAt.get(b.t).at;
    qb.unfinish.run(b.t, cut); // завершение новее отмены (поездку уже завершили снова) остаётся
    return json(200, { ok: true });
  }
  if (req.method === 'POST' && req.url === '/blob-check') {
    // «можно ли загрузить?» — те же проверки, что у PUT /blob, но без передачи файла: телефон не тратит трафик на отказ
    const b = await readJson(req);
    if (!b || !HASH_RE.test(b.t) || typeof b.n !== 'string' || !nameOk(b.n)) return json(400, { error: 'bad request' });
    if (!allow(`chk:${ip}`, 6000)) return json(429, { error: 'too many requests' });
    const g = await blobGate(req, b.t, b.n, Number(b.size), ip);
    if (g.code !== 200) {
      res.writeHead(g.code, { 'content-type': 'application/json', ...(g.retry ? { 'retry-after': String(g.retry) } : {}) });
      return res.end(JSON.stringify({ error: g.error || 'no', ...(g.retry ? { retry: g.retry } : {}) }));
    }
    return json(200, { ok: true, ...(g.exists ? { exists: true } : {}) });
  }
  if (req.method === 'POST' && req.url === '/call-active') {
    // есть ли кто-то в звонке — чтобы не входить в пустую комнату давно закончившегося звонка
    const b = await readJson(req);
    if (!b || !HASH_RE.test(b.t) || typeof b.room !== 'string' || !/^[A-Za-z0-9-]{1,64}$/.test(b.room)) return json(400, { error: 'bad request' });
    // каждый запрос идёт в LiveKit Cloud (квота): не чаще 300 в час с адреса и 3000 в час на сервер
    if (!allow(`active:${ip}`, 300) || !allow('active:all', 3000)) return json(429, { error: 'too many requests' });
    const n = await roomParticipants(`${b.t}-${b.room}`);
    return json(200, { active: n === null ? null : n > 0, participants: n });
  }
  const bm = /^\/blob\/([0-9a-f]{24})\/([A-Za-z0-9._-]{1,80})$/.exec(req.url);
  if (bm && nameOk(bm[2]) && (req.method === 'PUT' || req.method === 'GET' || req.method === 'HEAD')) return blob(req, res, bm[1], bm[2]);
  const tm = TILES_ON && req.method === 'GET' && /^\/tiles\/(\d{1,2})\/(\d{1,7})\/(\d{1,7})\.png$/.exec(req.url);
  if (tm && !allow(`tile:${ip}`, 3000)) return json(429, { error: 'too many requests' });
  if (tm) return tile(res, Number(tm[1]), Number(tm[2]), Number(tm[3]));
  json(404, { error: 'not found' });
});

// ---------- страница-приглашение ----------
// https://<сервер>/j#<код> — ссылка, которую можно отправить в любом мессенджере (roamly:// там не нажимается).
// Код поездки — после «#»: браузер не отправляет его на сервер, сервер приглашение не видит.
const INVITE_PAGE = `<!doctype html><html lang="ru"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Приглашение в Roamly Rest</title>
<meta property="og:title" content="Приглашение в Roamly Rest"><meta property="og:description" content="Поездка, группа или чат — работает даже без интернета">
<style>body{font-family:system-ui,-apple-system,Roboto,sans-serif;margin:0;background:#f4f7f6;color:#10201e}
.c{max-width:440px;margin:0 auto;padding:28px 20px}h1{font-size:22px;margin:8px 0}p{color:#4a5a58;line-height:1.45}
a.b{display:block;text-align:center;padding:15px;border-radius:14px;margin:12px 0;text-decoration:none;font-weight:600;font-size:17px}
.p{background:#0F766E;color:#fff}.s{background:#fff;color:#0F766E;border:2px solid #0F766E}.n{font-size:13px;color:#6b7a78}
.step{font-weight:600;margin-top:22px}@media(prefers-color-scheme:dark){body{background:#0e1514;color:#e6efed}p{color:#a9b8b5}.s{background:#0e1514;color:#2BB3A3;border-color:#2BB3A3}.p{background:#2BB3A3;color:#06201c}}</style></head>
<body><div class="c"><div style="font-size:44px">⛵</div><h1 id="t">Вас приглашают в Roamly Rest</h1>
<p id="d">Поездки, группы и чаты — сообщения, звонки, траты и карта. Рядом работает даже без интернета.</p>
<div class="step">Roamly уже установлен?</div><a class="b p" id="open" href="#">Открыть приглашение</a>
<div class="step">Ещё нет приложения?</div>
<a class="b s dl" id="and" href="https://github.com/marmelanicyprus-ui/Roamly/releases/download/android/roamly.apk">Скачать для Android</a>
<a class="b s dl" href="https://github.com/marmelanicyprus-ui/Roamly/releases/download/android/roamly-ios-unsigned.ipa">iPhone (тестовая версия)</a>
<a class="b s" id="copy" href="#">Скопировать ссылку приглашения</a>
<p class="n" id="copied" style="display:none">Ссылка скопирована. Установите Roamly и откройте его — приглашение подхватится само. Если нет: Roamly → главный экран → «Присоединиться» → «Вставить ссылку-приглашение».</p>
<p class="n">Кнопки «Скачать» тоже копируют ссылку. После установки откройте Roamly — приглашение найдётся в буфере обмена. Если не нашлось, вернитесь на эту страницу и нажмите «Открыть приглашение».</p>
<p class="n" id="bad" style="display:none;color:#b42318">В ссылке нет кода приглашения — попросите прислать её ещё раз.</p></div>
<script>
var d=location.hash.slice(1);if(!/^[A-Za-z0-9_-]+$/.test(d))d='';var app='roamly://join?d='+d;
if(!d){document.getElementById('bad').style.display='block';document.getElementById('open').style.display='none'}
try{var j=JSON.parse(decodeURIComponent(escape(atob(d.replace(/-/g,'+').replace(/_/g,'/')))));var n=j.t[1],k=j.k||0;
document.getElementById('t').textContent=(k==2?'Приглашение в группу «':k==1?'Приглашение в чат «':'Приглашение в поездку «')+n+'»';
document.title=document.getElementById('t').textContent}catch(e){}
function copyLink(){var u=location.href,ok=false;try{navigator.clipboard.writeText(u);ok=true}catch(e){}
try{var t=document.createElement('textarea');t.value=u;t.style.position='fixed';t.style.opacity='0';document.body.appendChild(t);t.select();ok=document.execCommand('copy')||ok;document.body.removeChild(t)}catch(e){}
if(ok)document.getElementById('copied').style.display='block';return ok}
document.getElementById('copy').addEventListener('click',function(e){e.preventDefault();copyLink()});
Array.prototype.forEach.call(document.querySelectorAll('a.dl'),function(a){a.addEventListener('click',function(){if(d)copyLink()})});
if(!d)document.getElementById('copy').style.display='none';
var ua=navigator.userAgent;var o=document.getElementById('open');
if(/Android/i.test(ua)){o.href='intent://join?d='+d+'#Intent;scheme=roamly;package=com.roamlyoffline.roamly;S.browser_fallback_url='+encodeURIComponent(document.getElementById('and').href)+';end'}else{o.href=app}
</script></body></html>`;

// ---------- вложения ----------
const BLOB_DIR = `${DATA}/blobs`;
const BLOB_MAX = 60 * 1024 * 1024;
const BLOB_TTL = 30 * 24 * 3600 * 1000; // предел для поездок, о завершении которых сервер не узнал
const AFTER_FINISH = 8 * 24 * 3600 * 1000; // ТЗ 6.12: день на фото + 7 дней на скачивание
// Кто загрузил вложение и кто его уже получил: когда получили все участники — файл удаляется сразу (как в WhatsApp).
db.exec(`
  CREATE TABLE IF NOT EXISTS blob_owner (trip TEXT, name TEXT, dev TEXT, PRIMARY KEY (trip, name));
  CREATE TABLE IF NOT EXISTS blob_have (trip TEXT, name TEXT, dev TEXT, PRIMARY KEY (trip, name, dev));
  CREATE TABLE IF NOT EXISTS trip_finished (trip TEXT PRIMARY KEY, at INTEGER);
  CREATE TABLE IF NOT EXISTS xfer_done (trip TEXT, name TEXT, at INTEGER, PRIMARY KEY (trip, name));
  CREATE TABLE IF NOT EXISTS trip_unfinished (trip TEXT PRIMARY KEY, at INTEGER);
`);
/** Имя вложения: буквы, цифры, «.», «_», «-»; из одних точек («.», «..») — нельзя. */
function nameOk(n) {
  return /^[A-Za-z0-9._-]{1,80}$/.test(n) && !/^\.+$/.test(n);
}
const ACTIVE_MS = 21 * 864e5; // телефон «живой», если выходил на связь за последние 21 день [Решено 05.12.2026]
// Суточные квоты загрузок (сутки — по UTC). 2000 файлов с телефона: автоальбом кладёт все фото за даты поездки
// (сотни в день), а объём всё равно ограничен 2 ГБ; 25 ГБ с адреса — группа за одним Wi‑Fi (отель).
const PUTS_PER_DAY = Number(process.env.PUTS_PER_DAY) || 2000;
const BYTES_PER_DAY = 2 * 2 ** 30;
const IP_BYTES_PER_DAY = 25 * 2 ** 30; // [Решено 05.12.2026]
try { db.exec('ALTER TABLE blob_owner ADD COLUMN need INTEGER'); } catch {}
const qb = {
  owner: db.prepare('INSERT OR REPLACE INTO blob_owner (trip, name, dev, need) VALUES (?, ?, ?, ?)'),
  have: db.prepare('INSERT OR IGNORE INTO blob_have (trip, name, dev) VALUES (?, ?, ?)'),
  ownerOf: db.prepare('SELECT dev, need FROM blob_owner WHERE trip = ? AND name = ?'),
  haveCount: db.prepare('SELECT COUNT(DISTINCT dev) AS n FROM blob_have WHERE trip = ? AND name = ? AND dev != ?'),
  // «призраки» (старый id после переустановки, телефон, которого давно нет) не должны держать файл до конца срока:
  // считаем только телефоны, выходившие на связь за последние 7 дней; остальных учитывает x-need загрузившего
  members: db.prepare('SELECT COUNT(*) AS n FROM device_trips t JOIN devices d ON d.dev = t.dev WHERE t.trip = ? AND d.seen > ?'),
  owned: db.prepare('SELECT rowid AS r, trip, name FROM blob_owner WHERE need IS NOT NULL AND rowid > ? ORDER BY rowid LIMIT 2000'),
  ownedMax: db.prepare('SELECT MAX(rowid) AS m FROM blob_owner'),
  forget: db.prepare('DELETE FROM blob_have WHERE trip = ? AND name = ?'),
  forgetOwner: db.prepare('DELETE FROM blob_owner WHERE trip = ? AND name = ?'),
  finished: db.prepare('INSERT INTO trip_finished (trip, at) VALUES (?, ?) ON CONFLICT(trip) DO UPDATE SET at = MIN(at, excluded.at)'),
  finishedAt: db.prepare('SELECT at FROM trip_finished WHERE trip = ?'),
  unfinish: db.prepare('DELETE FROM trip_finished WHERE trip = ? AND at <= ?'),
  unfinished: db.prepare('INSERT INTO trip_unfinished (trip, at) VALUES (?, ?) ON CONFLICT(trip) DO UPDATE SET at = MAX(at, excluded.at)'),
  unfinishedAt: db.prepare('SELECT at FROM trip_unfinished WHERE trip = ?'),
  xferDone: db.prepare('INSERT OR REPLACE INTO xfer_done (trip, name, at) VALUES (?, ?, ?)'),
  xferDoneAt: db.prepare('SELECT at FROM xfer_done WHERE trip = ? AND name = ?'),
  xferClean: db.prepare('DELETE FROM xfer_done WHERE at < ?'),
  dropTrip: db.prepare('DELETE FROM blob_have WHERE trip = ?'),
  dropTripOwner: db.prepare('DELETE FROM blob_owner WHERE trip = ?'),
};

/** Все участники (кроме загрузившего) получили вложение — удалить с сервера. */
async function maybeDropBlob(trip, name) {
  const o = qb.ownerOf.get(trip, name);
  const owner = o?.dev;
  if (!owner) return; // не знаем, кто загрузил (до 0.15) — удалится по сроку
  const members = qb.members.get(trip, Date.now() - ACTIVE_MS).n;
  // документ для гида (ТЗ 6.13) — получатель один: удаляем, как только он скачал
  // перенос на новый телефон (xfer-) — тоже один получатель, но он должен ЯВНО подтвердить (blob-have после применения копии):
  // от этого зависит, сотрёт ли старый телефон свои данные.
  // Остальное — когда получили все телефоны беседы: сколько их, говорит загрузивший (x-need, 1.2) — участник,
  // ни разу не бывший на связи, тоже считается. Без x-need (старые версии) — только по сроку.
  if (!name.startsWith('doc-') && !name.startsWith('xfer-') && o.need == null) return;
  const need = name.startsWith('doc-') || name.startsWith('xfer-') ? 1 : Math.max(members - 1, Number(o.need) || 0);
  if (need < 1) return;
  if (qb.haveCount.get(trip, name, owner).n >= need) {
    await unlink(`${BLOB_DIR}/${trip}/${name}`).catch(() => {});
    qb.forget.run(trip, name);
    qb.forgetOwner.run(trip, name);
    if (name.startsWith('xfer-')) qb.xferDone.run(trip, name, Date.now()); // старый телефон спросит HEAD-ом: «забрали и применили?»
  }
}
const quotas = new Map(); // ключ → {day, used}
function quotaRow(key) {
  const day = Math.floor(Date.now() / 864e5);
  const q0 = quotas.get(key);
  const qq = q0 && q0.day === day ? q0 : { day, used: 0 };
  quotas.set(key, qq);
  return qq;
}
/** Хватит ли суточной квоты (ничего не списывает). */
const quotaFits = (key, amount, max) => quotaRow(key).used + amount <= max;
/** Списать из квоты (когда загрузка состоялась). */
const quotaTake = (key, amount) => { quotaRow(key).used += amount; };
setInterval(() => {
  const day = Math.floor(Date.now() / 864e5);
  for (const [k, v] of quotas) if (v.day !== day) quotas.delete(k);
}, 3600e3);

/** Ограничитель размера потока: больше max байт — ошибка (загрузка прерывается, файл удаляется). */
class LimitStream extends Transform {
  constructor(max) {
    super();
    this.max = max;
    this.size = 0;
  }
  _transform(chunk, _enc, cb) {
    this.size += chunk.length;
    if (this.size > this.max) return cb(Object.assign(new Error('too big'), { code: 'TOO_BIG' }));
    cb(null, chunk);
  }
}

/** Секунд до конца суток по UTC (когда обнулятся суточные квоты). */
const untilUtcDay = () => Math.ceil((864e5 - (Date.now() % 864e5)) / 1000) + 5;
/**
 * Можно ли этому телефону загрузить вложение такого размера: {code: 200, who, exists?} или {code, error, retry?}.
 * Общая проверка для PUT /blob и POST /blob-check.
 */
async function blobGate(req, trip, id, len, ip) {
  if (!Number.isFinite(len) || len < 0) return { code: 400, error: 'bad size' };
  if (len > BLOB_MAX) return { code: 413, error: 'too big' };
  // кто загружает: подпись (старые версии — x-dev); участник этой поездки (перенос xfer- — любой, имя случайное)
  const who = authReq(req, undefined);
  if (!who) return { code: 401, error: 'auth' };
  if (admin.isBlocked(who.dev)) return { code: 403, error: 'blocked' };
  if (!id.startsWith('xfer-') && !inTrip(who.dev, trip)) return { code: 403, error: 'not a member', retry: 60 };
  // чужой файл не перезаписывается; свой повтор — «уже есть» (квоту не тратит)
  const prev = qb.ownerOf.get(trip, id);
  if (await stat(`${BLOB_DIR}/${trip}/${id}`).catch(() => null)) {
    if (prev?.dev && prev.dev !== who.dev) return { code: 409, error: 'exists' };
    return { code: 200, who, exists: true };
  }
  // квоты в сутки (списываются, когда файл принят): файлов и байт с телефона, байт с адреса
  if (!quotaFits(`n:${who.dev}`, 1, PUTS_PER_DAY) || !quotaFits(`b:${who.dev}`, len, BYTES_PER_DAY) || !quotaFits(`ip:${ip}`, len, IP_BYTES_PER_DAY)) {
    return { code: 429, error: 'quota', retry: untilUtcDay() };
  }
  // место на диске: оставляем запас 1 ГБ
  try {
    const fsx = await statfs(DATA);
    if (fsx.bavail * fsx.bsize < len + 2 ** 30) return { code: 507, error: 'disk', retry: 3600 };
  } catch {}
  return { code: 200, who };
}

async function blob(req, res, trip, id) {
  const dir = `${BLOB_DIR}/${trip}`;
  const file = `${dir}/${id}`;
  if (req.method !== 'PUT') {
    try {
      const st = await stat(file);
      res.writeHead(200, { 'content-type': 'application/octet-stream', 'content-length': st.size });
      if (req.method === 'HEAD') return res.end();
      // файл переноса (xfer-) не удаляется при отдаче: обрыв сети у нового телефона не должен его терять —
      // он исчезает, когда новый телефон подтвердит (/blob-have), или через сутки
      pipeline(createReadStream(file), res, () => {}); // клиент оборвал — поток файла закроется сам
      return;
    } catch {
      const done = id.startsWith('xfer-') && qb.xferDoneAt.get(trip, id);
      res.writeHead(404, done ? { 'x-xfer': 'done' } : {});
      return res.end();
    }
  }
  const ip = req.headers['x-forwarded-for']?.split(',')[0].trim() || req.socket.remoteAddress || '';
  const fail = (code, retry = 0) => {
    // retry-after: через сколько секунд есть смысл пробовать снова (телефон 1.2.6+ до тех пор не шлёт файл заново)
    res.writeHead(code, retry ? { 'retry-after': String(retry) } : {});
    res.end();
    req.resume();
  };
  // размер должен быть известен заранее (квоты считаются по нему); chunked без длины не принимаем
  if (req.headers['content-length'] == null) return fail(411);
  const len = Number(req.headers['content-length']);
  const g = await blobGate(req, trip, id, len, ip);
  if (g.code !== 200) return fail(g.code, g.retry);
  const who = g.who;
  if (g.exists) {
    req.resume();
    res.writeHead(200, { 'content-type': 'application/json' });
    return res.end('{"ok":true,"exists":true}');
  }
  await mkdir(dir, { recursive: true });
  const tmp = `${file}.${Date.now()}.${randomBytes(3).toString('hex')}.part`;
  const out = createWriteStream(tmp);
  const limit = new LimitStream(BLOB_MAX);
  pipeline(req, limit, out, async (err) => {
    // обрыв загрузки, превышение размера, ошибка диска: pipeline сам закрыл потоки — остаётся убрать .part и ответить
    if (err || req.aborted || limit.size !== len) {
      await unlink(tmp).catch(() => {});
      if (!res.headersSent && !res.destroyed) {
        res.writeHead(err?.code === 'TOO_BIG' ? 413 : 400);
        res.end();
      }
      return;
    }
    try {
      await rename(tmp, file);
      quotaTake(`n:${who.dev}`, 1);
      quotaTake(`b:${who.dev}`, limit.size);
      quotaTake(`ip:${ip}`, limit.size);
      const need = Number(req.headers['x-need']);
      qb.owner.run(trip, id, who.dev, Number.isFinite(need) && need >= 0 && need < 1000 ? Math.round(need) : null);
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end('{"ok":true}');
    } catch (e) {
      await unlink(tmp).catch(() => {});
      if (!res.headersSent) {
        res.writeHead(500);
        res.end();
      }
    }
  });
}

async function cleanBlobs() {
  try {
    for (const t of await readdir(BLOB_DIR)) {
      const dir = `${BLOB_DIR}/${t}`;
      const fin = qb.finishedAt.get(t)?.at;
      // поездка завершена больше 8 дней назад — всё её с сервера
      if (fin && Date.now() - fin > AFTER_FINISH) {
        await rm(dir, { recursive: true, force: true });
        qb.dropTrip.run(t);
        qb.dropTripOwner.run(t);
        continue;
      }
      let left = 0;
      for (const f of await readdir(dir)) {
        const st = await stat(`${dir}/${f}`).catch(() => null);
        if (!st) continue;
        // перенос и документы гида, которые не забрали за сутки / 10 дней, — удалить
        const ttl = f.endsWith('.part') ? 3600e3 : f.startsWith('xfer-') ? 864e5 : f.startsWith('doc-') ? 10 * 864e5 : BLOB_TTL;
        if (Date.now() - st.mtimeMs > ttl) {
          await unlink(`${dir}/${f}`).catch(() => {});
          if (!f.endsWith('.part')) {
            qb.forget.run(t, f); // строки о файле, которого больше нет, не копим
            qb.forgetOwner.run(t, f);
          }
        } else left++;
      }
      if (left === 0) await rm(dir, { recursive: true, force: true });
    }
    qb.xferClean.run(Date.now() - 3 * 864e5);
  } catch (e) {
    if (e?.code !== 'ENOENT') console.log('cleanBlobs:', e?.message || e);
  }
  // «Получили все» пересчитывается и без нового /blob-have: телефон-«призрак» перестал считаться живым — файл можно убрать.
  try {
    // (по 2000 файлов за проход, дальше — в следующий час)
    if (recheckFrom >= (qb.ownedMax.get().m || 0)) recheckFrom = 0;
    const rows = qb.owned.all(recheckFrom);
    for (const r of rows) await maybeDropBlob(r.trip, r.name);
    recheckFrom = rows.length ? Number(rows[rows.length - 1].r) : 0;
  } catch (e) {
    console.log('cleanBlobs (получили все):', e?.message || e);
  }
}
let recheckFrom = 0;
// Диск почти полон (меньше 300 МБ): новые записи не принимаем («пришли позже») — иначе база упрётся в диск и встанет всё.
let diskLow = false;
async function checkDisk() {
  try {
    const fsx = await statfs(DATA);
    const low = fsx.bavail * fsx.bsize < 300 * 2 ** 20;
    if (low !== diskLow) console.log(low ? '!! диск почти полон: записи и вложения временно не принимаются' : 'диск: место появилось, приём возобновлён');
    diskLow = low;
  } catch {}
}
setInterval(checkDisk, 60e3);
checkDisk();
setInterval(cleanBlobs, 3600 * 1000);
setInterval(() => {
  for (const [t, m] of lastLoc) {
    for (const [d, l] of m) if (Date.now() - l.ts > LOC_TTL) m.delete(d);
    if (m.size === 0) lastLoc.delete(t);
  }
}, 3600 * 1000);
cleanBlobs();

const TILE_DIR = `${DATA}/tiles`;
const TILE_TTL = 30 * 24 * 3600 * 1000;
async function tile(res, z, x, y) {
  const n = 2 ** z;
  if (z > 17 || x >= n || y >= n) {
    res.writeHead(404);
    return res.end();
  }
  const file = `${TILE_DIR}/${z}/${x}/${y}.png`;
  const ok = (buf, hit) => {
    res.writeHead(200, { 'content-type': 'image/png', 'cache-control': 'public, max-age=604800', 'x-cache': hit ? 'hit' : 'miss' });
    res.end(buf);
  };
  try {
    if (TILE_CACHE && Date.now() - (await stat(file)).mtimeMs < TILE_TTL) return ok(await readFile(file), true);
  } catch {}
  try {
    const url = TILE_UP.replace('{s}', 'abc'[(x + y) % 3]).replace('{z}', z).replace('{x}', x).replace('{y}', y);
    const r = await fetch(url, { headers: { 'user-agent': TILE_UA }, signal: AbortSignal.timeout(FETCH_MS) });
    if (!r.ok) throw new Error(`upstream ${r.status}`);
    const buf = Buffer.from(await r.arrayBuffer());
    ok(buf, false);
    if (TILE_CACHE) mkdir(`${TILE_DIR}/${z}/${x}`, { recursive: true }).then(() => writeFile(file, buf)).catch(() => {});
  } catch (e) {
    res.writeHead(502, { 'content-type': 'text/plain' });
    res.end('upstream error');
  }
}

const wsErr = (e) => console.log('ws:', e?.message || e);
const wss = new WebSocketServer({ server: http, path: '/ws', maxPayload: 4 * 1024 * 1024 });
wss.on('error', wsErr);
http.on('error', wsErr);
wss.on('connection', (ws, req) => {
  ws.ip = req.headers['x-forwarded-for']?.split(',')[0].trim() || req.socket.remoteAddress || '';
  ws.trips = new Set();
  ws.nonce = randomBytes(18).toString('base64');
  send(ws, { k: 'nonce', n: ws.nonce, t: Date.now() }); // t — время сервера: телефон с неверными часами поправит подпись запросов
  ws.alive = true;
  ws.on('pong', () => (ws.alive = true));
  ws.on('error', () => {}); // кадр больше maxPayload, обрыв: без обработчика событие error валило бы процесс
  ws.on('message', (raw) => onMessage(ws, raw.toString()));
  ws.on('close', () => {
    for (const t of ws.trips) leaveRoom(t, ws);
    for (const w of ws.waiters?.values() ?? []) w();
    if (ws.dev && online.get(ws.dev) === ws) {
      online.delete(ws.dev);
      qTouch.run(Date.now(), ws.dev);
    }
  });
});
// Пинг раз в 30 с: мёртвые соединения (телефон уснул, сменил сеть) закрываются.
setInterval(() => {
  for (const ws of wss.clients) {
    if (!ws.alive) {
      ws.terminate();
      continue;
    }
    ws.alive = false;
    ws.ping();
  }
}, 30000);

// Node по умолчанию обрывает запрос, который принимается дольше 5 минут: 50 МБ на слабой связи (меньше ~170 КБ/с)
// не загрузились бы никогда. Даём 30 минут; заголовки по-прежнему должны прийти за минуту (headersTimeout).
http.requestTimeout = 30 * 60e3;
http.listen(PORT, () => console.log(`roamly-post слушает :${PORT}; звонки: ${LK_KEY ? 'да' : 'нет'}; push: ${fcm ? 'да' : 'нет'}`));
