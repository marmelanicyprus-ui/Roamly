// Дымовой тест сервера: `cd server && npm install && node test/smoke.mjs` (поднимает свой экземпляр на временной базе).
// Проверяет: один плохой пакет не валит процесс, кадры >4 МБ, перенос на новый телефон (удаляется только по подтверждению),
// страницы истории (h/done), «rej» для слишком больших записей, отмена завершения поездки, обрыв загрузки без утечки,
// бюджет подписок не стирает членство, квота загрузок с retry-after и /blob-check, старое завершение после возврата,
// ключ не закрепляется HTTP-запросом, «Сбросить ключ» и вход владельца в админке, имена из точек.
import { spawn } from 'node:child_process';
import { generateKeyPairSync, sign, createHash } from 'node:crypto';
import { mkdtempSync, readdirSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import net from 'node:net';
import WebSocket from 'ws';

const PORT = 18000 + Math.floor(Math.random() * 1000);
const dir = mkdtempSync(`${tmpdir()}/roamly-smoke-`);
const srv = spawn('node', ['index.mjs'], { env: { ...process.env, PORT: String(PORT), DATA_DIR: dir, SUBS_PER_HOUR: '12', PUTS_PER_DAY: '6' }, stdio: 'ignore' });
let dead = false;
srv.on('exit', () => (dead = true));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const B = `http://localhost:${PORT}`;
let fails = 0;
const ok = (c, msg) => { console.log(`${c ? 'OK  ' : 'FAIL'} ${msg}`); if (!c) fails++; };

function open() {
  return new Promise((res) => {
    const ws = new WebSocket(`ws://localhost:${PORT}/ws`);
    ws.msgs = [];
    ws.on('message', (m) => ws.msgs.push(JSON.parse(m.toString())));
    ws.on('error', () => {});
    ws.on('close', (c) => (ws.closed = c));
    ws.on('open', () => setTimeout(() => res(ws), 100));
  });
}
const newKey = () => {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  return { pk: publicKey.export({ format: 'der', type: 'spki' }).subarray(12).toString('base64'), priv: privateKey };
};
const sig = (k, msg) => sign(null, Buffer.from(msg), k.priv).toString('base64');
const devFromPk = (pk) => { const h = createHash('sha256').update(`roamly-dev:${pk}`).digest('hex'); return `${h.slice(0, 8)}-${h.slice(8, 12)}-e${h.slice(13, 16)}-${h.slice(16, 20)}-${h.slice(20, 32)}`; };
const hdr = (k, dev, method, path) => { const ts = String(Date.now()); return { 'x-dev': dev, 'x-ts': ts, 'x-pk': k.pk, 'x-sig': sig(k, `roamly-http1\n${method} ${path}\n${dev}\n${ts}`) }; };

for (let i = 0; i < 50 && !(await fetch(`${B}/health`).then((r) => r.ok).catch(() => false)); i++) await sleep(200);

// 1. pk массивом и кадр больше 4 МБ
const k = newKey();
let ws = await open();
ws.send(JSON.stringify({ k: 'hello', dev: 'attacker-0001', v: 2, pk: [k.pk], sig: sig(k, `roamly-ws1\n${ws.msgs[0].n}\nattacker-0001`) }));
await sleep(300);
ok(!dead && ws.msgs.some((m) => m.k === 'auth'), 'pk-массив: сервер жив, ответ auth');
ws = await open();
ws.send('x'.repeat(5 * 1024 * 1024));
await sleep(500);
ok(!dead && (await fetch(`${B}/health`)).ok, 'кадр >4 МБ: сервер жив');
ok(typeof (await open()).msgs[0].t === 'number', 'nonce несёт время сервера');

// 2. история страницами, rej и «нет подписки»
const T = 'a'.repeat(24);
const A = await open();
A.send(JSON.stringify({ k: 'hello', dev: 'legacy-A-000001', v: 1 }));
A.send(JSON.stringify({ k: 'sub', trips: { [T]: 0 } }));
await sleep(200);
for (let i = 0; i < 3; i++) A.send(JSON.stringify({ k: 'put', e: Array.from({ length: 400 }, (_, j) => ({ t: T, id: `e${i}-${j}`, b: 'x'.repeat(50) })) }));
A.send(JSON.stringify({ k: 'put', e: [{ t: T, id: 'big', b: 'z'.repeat(70000) }, { t: 'a'.repeat(24).replace(/a/g, 'b'), id: 'nosub', b: 'a' }] }));
await sleep(500);
const last = A.msgs.filter((m) => m.k === 'ack').pop();
ok(last.rej?.includes('big'), 'слишком большая запись — в rej');
ok(A.msgs.some((m) => m.k === 'retry' && m.ids.includes('nosub')), 'запись в поездку без sub — retry');
const Bws = await open();
Bws.send(JSON.stringify({ k: 'hello', dev: 'legacy-B-000001', v: 2 }));
Bws.send(JSON.stringify({ k: 'sub', trips: { [T]: 0 } }));
await sleep(300);
A.send(JSON.stringify({ k: 'put', e: [{ t: T, id: 'live1', b: 'y' }] }));
await sleep(300);
const evs = Bws.msgs.filter((m) => m.k === 'ev');
ok(evs[0].h === 1 && evs[0].done == null, 'первая страница истории: h, не done');
ok(evs.some((m) => m.h == null && m.e.length === 1), 'живая запись без h');
Bws.send(JSON.stringify({ k: 'got', t: T, s: 500 }));
await sleep(200);
Bws.send(JSON.stringify({ k: 'got', t: T, s: 1000 }));
await sleep(400);
ok(Bws.msgs.filter((m) => m.k === 'ev' && m.done === 1).length === 1, 'последняя страница истории: done');

// 3. перенос: файл переживает отдачу, удаляется по подтверждению, старый телефон видит x-xfer: done
const X = 'd'.repeat(24);
const body = Buffer.alloc(1 << 20, 1);
ok((await fetch(`${B}/blob/${X}/xfer-1`, { method: 'PUT', headers: { 'x-dev': 'old-phone-0001' }, body })).status === 200, 'xfer PUT');
await (await fetch(`${B}/blob/${X}/xfer-1`)).arrayBuffer();
ok((await fetch(`${B}/blob/${X}/xfer-1`, { method: 'HEAD' })).status === 200, 'после скачивания файл на месте (HEAD 200)');
ok((await fetch(`${B}/blob/${X}/xfer-1`)).status === 200, 'повторное скачивание работает');
await fetch(`${B}/blob-have`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ t: X, dev: 'new-1', ids: ['xfer-1'] }) });
const h = await fetch(`${B}/blob/${X}/xfer-1`, { method: 'HEAD' });
ok(h.status === 404 && h.headers.get('x-xfer') === 'done', 'после подтверждения: 404 + x-xfer: done');
const h2 = await fetch(`${B}/blob/${X}/xfer-never`, { method: 'HEAD' });
ok(h2.status === 404 && h2.headers.get('x-xfer') == null, 'файла не было: просто 404 (не «забрали»)');

// 4. отмена завершения поездки
const dk = newKey(), dev = devFromPk(dk.pk);
const S = await open();
S.send(JSON.stringify({ k: 'hello', dev, v: 2, pk: dk.pk, sig: sig(dk, `roamly-ws1\n${S.msgs[0].n}\n${dev}`) }));
S.send(JSON.stringify({ k: 'sub', trips: { [X]: 0 } }));
await sleep(300);
const post = (path, o) => fetch(B + path, { method: 'POST', headers: { 'content-type': 'application/json', ...hdr(dk, dev, 'POST', path) }, body: JSON.stringify(o) }).then((r) => r.status);
ok((await post('/trip-finished', { t: X, at: Date.now() })) === 200, 'trip-finished');
ok((await post('/trip-unfinished', { t: X })) === 200, 'trip-unfinished (подписанный участник)');
ok((await fetch(`${B}/trip-unfinished`, { method: 'POST', body: JSON.stringify({ t: X }) })).status === 401, 'trip-unfinished без подписи — 401');

// 5. оборванная загрузка не оставляет .part, chunked без длины не принимается
for (let i = 0; i < 10; i++) {
  const s = net.connect(PORT, 'localhost');
  s.write(`PUT /blob/${T}/leak${i}.p HTTP/1.1\r\nHost: x\r\nx-dev: legacy-A-000001\r\ncontent-length: 1000000\r\n\r\n` + 'a'.repeat(1000));
  await sleep(30);
  s.destroy();
}
await sleep(500);
const parts = (() => { try { return readdirSync(`${dir}/blobs/${T}`).filter((f) => f.endsWith('.part')); } catch { return []; } })();
ok(parts.length === 0, 'обрыв PUT: файлов .part нет');
const c = await new Promise((res) => { const s = net.connect(PORT, 'localhost'); s.write(`PUT /blob/${T}/c.p HTTP/1.1\r\nHost: x\r\nx-dev: legacy-A-000001\r\ntransfer-encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n`); s.on('data', (d) => res(d.toString().split('\r\n')[0])); });
ok(c.includes('411'), 'chunked без Content-Length — 411');

// 6. страница-приглашение не принимает чужие параметры
ok((await fetch(`${B}/j`).then((r) => r.text())).includes("/^[A-Za-z0-9_-]+$/.test(d)"), 'страница приглашения проверяет код');

// 7. бюджет подписок с адреса (в тесте — 12 новых в час; три уже потрачены выше): членство не стирается
const hash = (i) => i.toString(16).padStart(24, '0');
async function phone() {
  const key = newKey(), id = devFromPk(key.pk), w = await open();
  w.send(JSON.stringify({ k: 'hello', dev: id, v: 2, pk: key.pk, sig: sig(key, `roamly-ws1\n${w.msgs[0].n}\n${id}`) }));
  w.key = key; w.id = id;
  w.sub = (list) => w.send(JSON.stringify({ k: 'sub', trips: Object.fromEntries(list.map((x) => [x, 0])) }));
  w.put = (t, name, body = 'abc') => fetch(`${B}/blob/${t}/${name}`, { method: 'PUT', headers: hdr(key, id, 'PUT', `/blob/${t}/${name}`), body });
  w.post = (path, o) => fetch(B + path, { method: 'POST', headers: { 'content-type': 'application/json', ...hdr(key, id, 'POST', path) }, body: JSON.stringify(o) });
  await sleep(100);
  return w;
}
const mine = [1, 2, 3, 4, 5].map(hash);
const P1 = await phone();
P1.sub(mine);
await sleep(150);
for (let i = 0; i < 12; i++) P1.sub(mine); // возврат приложения на экран: тот же набор бюджет не тратит
await sleep(300);
ok(!P1.msgs.some((m) => m.k === 'sublater'), 'повторная подписка на тот же набор не тратит бюджет адреса');
const P2 = await phone();
P2.sub([11, 12, 13, 14, 15, 16].map(hash)); // бюджета осталось на 4 из 6
await sleep(300);
ok(P2.msgs.some((m) => m.k === 'sublater' && m.s >= 60), 'бюджет исчерпан: телефону сказано повторить позже (sublater)');
ok((await P2.put(hash(11), 'a.p')).status === 200 && (await P2.put(hash(16), 'a.p')).status === 403, 'бюджет исчерпан: принято столько новых бесед, сколько было в запасе');
P1.sub([...mine, hash(21)]); // бюджета нет: новая беседа подождёт, прежние остаются
await sleep(300);
const before = P1.msgs.length;
P1.send(JSON.stringify({ k: 'put', e: [{ t: mine[4], id: 'budget-probe', b: 'x' }] }));
await sleep(200);
ok(P1.msgs.slice(before).some((m) => m.k === 'ack' && m.ids.includes('budget-probe')), 'бюджет исчерпан: прежняя подписка остаётся (put принят)');
ok((await P1.put(mine[0], 'keep.p')).status === 200, 'бюджет исчерпан: членство в прежних беседах цело (PUT /blob 200)');
ok((await P1.put(hash(21), 'new.p')).status === 403, 'бюджет исчерпан: новая беседа не добавлена');
P1.sub(mine.slice(0, 2)); // вышел из трёх бесед
await sleep(200);
ok((await P1.put(mine[4], 'gone.p')).status === 403, 'беседа, от которой телефон отписался, снимается');

// 8. квота загрузок (в тесте — 6 в сутки): 429 с retry-after, /blob-check отвечает без передачи файла
const chk = (w, t, n, size) => w.post('/blob-check', { t, n, size });
ok((await (await chk(P1, mine[0], 'keep.p', 3)).json()).exists === true, 'blob-check: свой файл уже на сервере — exists');
ok((await chk(P2, mine[0], 'x.p', 3)).status === 403, 'blob-check: не участник — 403');
ok((await chk(P1, mine[0], 'big.v', 61 * 1024 * 1024)).status === 413, 'blob-check: больше предела — 413');
ok((await chk(P2, mine[0], 'keep.p', 3)).status === 403 && (await fetch(`${B}/blob-check`, { method: 'POST', body: JSON.stringify({ t: mine[0], n: 'x.p', size: 3 }) })).status === 401, 'blob-check: без подписи — 401');
let codes = [];
for (let i = 0; i < 8; i++) codes.push((await P1.put(mine[0], `q${i}.p`)).status);
ok(codes.filter((c) => c === 200).length === 5 && codes[7] === 429, 'квота: после 6 загрузок в сутки — 429'); // одна уже была (keep.p)
const over = await P1.put(mine[0], 'q9.p');
ok(over.status === 429 && Number(over.headers.get('retry-after')) > 0 && Number(over.headers.get('retry-after')) <= 86405, '429 несёт retry-after до конца суток');
const overChk = await chk(P1, mine[0], 'q10.p', 3);
ok(overChk.status === 429 && Number(overChk.headers.get('retry-after')) > 0, 'blob-check при исчерпанной квоте — 429 с retry-after');
ok((await P1.put(mine[0], 'q0.p')).status === 200, 'повтор уже загруженного файла квоту не тратит (exists)');

// 9. имена из точек
ok((await P1.put(mine[0], '..')).status === 404 && (await fetch(`${B}/blob/${mine[0]}/.`)).status === 404, 'имена «.» и «..» не принимаются');

// 10. «Вернуть поездку»: старое завершение от телефона, не знающего о возврате, не считается; новое — принимается
const F = Date.now() - 3600e3;
ok((await P1.post('/trip-finished', { t: mine[0], at: F })).status === 200, 'завершение принято');
ok((await P1.post('/trip-unfinished', { t: mine[0], at: F })).status === 200, 'возврат принят');
const stale = await (await P1.post('/trip-finished', { t: mine[0], at: F })).json();
ok(stale.ignored === true && stale.until == null, 'прежнее завершение после возврата игнорируется');
const again = await (await P1.post('/trip-finished', { t: mine[0], at: F + 60e3 })).json();
ok(again.until > Date.now(), 'новое завершение (позже возврата) принимается');
ok((await P1.post('/trip-unfinished', { t: mine[1] })).status === 200 && (await (await P1.post('/trip-finished', { t: mine[1], at: Date.now() - 5000 })).json()).ignored === true, 'возврат без at (1.2.2–1.2.5): всё, что было до него, не считается');

// 11. ключ за id старого образца закрепляется только при hello; «Сбросить ключ» в админке
const uuid = '123e4567-e89b-42d3-a456-426614174000';
const thief = newKey(), owner = newKey();
const viaHttp = await fetch(`${B}/trip-unfinished`, { method: 'POST', headers: { 'content-type': 'application/json', ...hdr(thief, uuid, 'POST', '/trip-unfinished') }, body: JSON.stringify({ t: mine[0] }) });
const hello = async (id, key) => { const w = await open(); const m = { k: 'hello', dev: id, v: key ? 2 : 1 }; if (key) { m.pk = key.pk; m.sig = sig(key, `roamly-ws1\n${w.msgs[0].n}\n${id}`); } w.send(JSON.stringify(m)); await sleep(150); return w.msgs.map((x) => x.k).join(','); };
ok(viaHttp.status === 401 && (await hello(uuid, null)) === 'nonce,welcome', 'HTTP-запрос с чужим ключом не закрепляет его за id телефона 1.1');
ok((await hello(uuid, thief)) === 'nonce,welcome' && (await hello(uuid, owner)) === 'nonce,auth', 'ключ закреплён при hello: другой ключ — auth');
const pass = /Пароль: (\S+)/.exec(readFileSync(`${dir}/admin-initial.txt`, 'utf8'))[1];
const login = (p, ip) => fetch(`${B}/admin/login`, { method: 'POST', redirect: 'manual', headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-forwarded-for': ip }, body: new URLSearchParams({ login: 'owner', pass: p }) });
const lg = await login(pass, '10.0.0.1');
const cookie = (lg.headers.get('set-cookie') || '').split(';')[0];
ok(lg.status === 303 && cookie.startsWith('rs='), 'вход владельца в админку');
const usersPage = await fetch(`${B}/admin/users?q=${uuid}`, { headers: { cookie } }).then((r) => r.text());
ok(usersPage.includes('другой ключ') && usersPage.includes('value="resetkey"'), 'админка: видно «другой ключ» и кнопку «Сбросить ключ»');
await fetch(`${B}/admin/users`, { method: 'POST', redirect: 'manual', headers: { cookie, 'content-type': 'application/x-www-form-urlencoded' }, body: new URLSearchParams({ dev: uuid, a: 'resetkey' }) });
ok((await hello(uuid, owner)) === 'nonce,welcome', 'после «Сбросить ключ» телефон входит со своим ключом');

// 12. чужие ошибки в пароле владельца не запирают ему вход со «своего» адреса
for (let i = 0; i < 12; i++) await login('wrong-password', `10.9.${i}.1`);
ok((await login(pass, '10.8.0.1')).status !== 303, 'перебор пароля владельца: с нового адреса вход закрыт');
ok((await login(pass, '10.0.0.1')).status === 303, 'перебор пароля владельца: с адреса, откуда он уже входил, вход работает');

// 13. перенос: подтверждение нового телефона пришло, когда копии на сервере уже нет, — «перенесено», а не «пропала»
await fetch(`${B}/blob-have`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ t: X, dev: 'new-2', ids: ['xfer-late'] }) });
const late = await fetch(`${B}/blob/${X}/xfer-late`, { method: 'HEAD' });
ok(late.status === 404 && late.headers.get('x-xfer') === 'done', 'позднее подтверждение переноса: x-xfer: done');

// 14. /tz без даты не отдаёт вчерашнее смещение из кеша (название пояса — из кеша, смещение — на сегодня); без сети — 502
const tz = await fetch(`${B}/tz?lat=35.17&lng=33.36`);
ok(tz.status === 200 ? typeof (await tz.json()).off === 'number' : tz.status === 502, `/tz отвечает (${tz.status})`);

srv.kill();
console.log(fails ? `ПРОВАЛЕНО: ${fails}` : 'Всё хорошо');
process.exit(fails ? 1 : 0);
