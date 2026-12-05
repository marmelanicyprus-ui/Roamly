#!/usr/bin/env bash
# Установка «почты» Roamly Rest на чистый Ubuntu-сервер.
# Запуск (на сервере, под root):  bash <(curl -fsSL https://raw.githubusercontent.com/marmelanicyprus-ui/Roamly/main/server/install.sh)
# Повторный запуск обновляет сервер до последней версии из GitHub; ключи спрашиваются только один раз.
set -euo pipefail
DIR=/opt/roamly
REPO=https://github.com/marmelanicyprus-ui/Roamly.git

echo "== Roamly: установка сервера =="
if ! command -v docker >/dev/null; then
  echo "-- ставлю Docker"
  curl -fsSL https://get.docker.com | sh
fi
command -v git >/dev/null || (apt-get update -qq && apt-get install -y -qq git)

if [ -d "$DIR/.git" ]; then
  git -C "$DIR" fetch -q origin main && git -C "$DIR" reset -q --hard origin/main
else
  git clone -q --depth 1 "$REPO" "$DIR"
fi
cd "$DIR/server"
mkdir -p data secrets caddy/sites

# Адрес <ip>.sslip.io — по внешнему IP. Узнать его не удалось (сбой api.ipify.org) — оставляем прежний адрес,
# а не подставляем что попало (при смене адреса Caddy перестал бы отвечать по старому).
IP=$(curl -4 -fsS --max-time 10 https://api.ipify.org || true)
PREV=$( (cat .env compose.env 2>/dev/null || true) | (grep '^DOMAIN=' || true) | head -n 1 | cut -d= -f2- | cut -d, -f1 | tr -d ' "')
if [[ "$IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  DOMAIN="${IP//./-}.sslip.io"
elif [ -n "$PREV" ]; then
  DOMAIN="$PREV"
else
  IP=$(hostname -I | awk '{print $1}')
  DOMAIN="${IP//./-}.sslip.io"
fi
# свой домен (DNS: A api → IP сервера); сертификат Caddy получит сам
API_DOMAIN="${ROAMLY_API_DOMAIN:-api.roamly.rest}"

if [ ! -f .env ]; then
  echo
  echo "Ключи LiveKit (LiveKit Cloud → Settings → API keys). Секрет при вводе не показывается."
  read -rp "LiveKit API Key: " LK_KEY
  read -rsp "LiveKit API Secret: " LK_SECRET; echo
  read -rp "LiveKit URL [wss://roamly-4v5w8ej5.livekit.cloud]: " LK_URL
  LK_URL=${LK_URL:-wss://roamly-4v5w8ej5.livekit.cloud}
  umask 077
  cat > .env <<ENV
LIVEKIT_URL=$LK_URL
LIVEKIT_API_KEY=$LK_KEY
LIVEKIT_API_SECRET=$LK_SECRET
FCM_SERVICE_ACCOUNT=/secrets/fcm.json
ENV
  umask 022
fi
# Карта: ключ MapTiler (бесплатный тариф, maptiler.com → Account → API keys). Без ключа — OpenTopoMap.
# Приложение с 0.8 берёт карту у OpenFreeMap без ключа, поэтому спрашиваем только при ручном запуске с терминалом
# (при `ssh хост 'команда'` терминала нет — вопрос был бы невидим и установка «висела» бы).
if ! grep -q '^MAPTILER_KEY=' .env; then
  MT_KEY=""
  if [ -t 0 ]; then
    echo
    read -rp "Ключ MapTiler (не обязателен, Enter — пропустить): " MT_KEY || MT_KEY=""
  fi
  echo "MAPTILER_KEY=$MT_KEY" >> .env
fi
# Адреса для Caddy — в .env: его docker compose читает сам, и ручной `docker compose up -d` не оставит Caddy без адреса.
# Остальные строки .env (ключи) не трогаем. compose.env — для тех, кто по привычке запускает с --env-file.
[ -z "$(tail -c 1 .env)" ] || echo >> .env
sed -i '/^DOMAIN=/d' .env
echo "DOMAIN=$DOMAIN, $API_DOMAIN" >> .env
echo "DOMAIN=$DOMAIN, $API_DOMAIN" > compose.env

if command -v ufw >/dev/null && ufw status | grep -q active; then ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null; fi

# Сбросить вход владельца в админку: ROAMLY_RESET_ADMIN=1 bash install.sh
# (с терминалом — спросит новый пароль; без терминала — придумает случайный и покажет в конце)
if [ "${ROAMLY_RESET_ADMIN:-}" = "1" ]; then
  NEWPASS=""
  if [ -t 0 ]; then
    while :; do
      read -rsp "Новый пароль для админки (от 8 символов, Enter — случайный): " NEWPASS; echo
      [ -z "$NEWPASS" ] && break
      [ ${#NEWPASS} -lt 8 ] && { echo "Короче 8 символов"; continue; }
      read -rsp "Ещё раз: " P2; echo
      [ "$NEWPASS" = "$P2" ] && break
      echo "Не совпадает, ещё раз"
    done
  fi
  umask 077; printf '%s' "$NEWPASS" > data/admin-reset; umask 022
fi

# Общий Caddy для всех проектов сервера (docs/server-shared.md): сеть web, папка сайтов, проверка и перезагрузка
docker network inspect web >/dev/null 2>&1 || docker network create web >/dev/null
mkdir -p /opt/caddy/sites
cat > /opt/caddy/reload.sh <<'SH'
#!/usr/bin/env bash
# Проверить и применить /opt/caddy/sites/*.caddy. При ошибке ничего не меняется — исправьте свой файл.
set -e
if ! docker exec caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/tmp/caddy-validate.log 2>&1; then
  grep -i 'error' /tmp/caddy-validate.log || cat /tmp/caddy-validate.log
  echo "ОШИБКА в /opt/caddy/sites — не применено, пока работает прежняя конфигурация."
  echo "Исправьте файл сейчас: при следующем перезапуске Caddy файл с ошибкой будет отключён (переименован в *.caddy.broken)."
  exit 1
fi
docker exec caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
echo "Caddy: применено"
if ls /opt/caddy/sites/*.broken >/dev/null 2>&1; then
  echo "Внимание, отключённые файлы с ошибкой (исправить, убрать «.broken» из имени и запустить ещё раз):"
  ls /opt/caddy/sites/*.broken
fi
SH
chmod +x /opt/caddy/reload.sh

echo "-- запускаю (адрес: https://$DOMAIN)"
docker compose up -d --build
# Общий Caddy: start.sh при запуске контейнера сам отключает чужие файлы с ошибкой. Здесь — то же для уже работающего
# контейнера, и перечитать Caddyfile (он мог измениться в этом обновлении; контейнер из-за этого не пересоздаётся).
for _ in $(seq 1 20); do [ "$(docker inspect -f '{{.State.Running}}' caddy 2>/dev/null)" = "true" ] && break; sleep 1; done
if docker exec caddy sh /etc/caddy/start.sh --fix; then :; else
  echo "!! Caddy: в /opt/caddy/sites были файлы с ошибкой — они отключены (см. выше). Roamly работает."
fi
docker exec caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 \
  || echo "!! Caddy не перечитал настройки. Смотрите: docker logs --tail 30 caddy"
if [ "${ROAMLY_RESET_ADMIN:-}" = "1" ]; then
  # файл сброса читается только при старте программы, а `up` не перезапускает контейнер, если образ не изменился:
  # перезапускаем «почту» явно и ждём, пока она заберёт файл (пароль не должен лежать на диске)
  docker compose up -d --force-recreate --no-deps post
  for _ in $(seq 1 30); do [ -f data/admin-reset ] || break; sleep 1; done
  if [ -f data/admin-reset ]; then
    shred -u data/admin-reset 2>/dev/null || rm -f data/admin-reset
    echo "!! Сброс пароля админки не сработал: сервер не запустился. Файл с паролем удалён. Смотрите: docker compose logs post"
  fi
fi
sleep 8
echo
if curl -fsS "https://$DOMAIN/health"; then
  echo; echo "== Готово: https://$DOMAIN работает =="
else
  echo; echo "Сервер запущен, сертификат HTTPS ещё получается. Проверьте через минуту: curl https://$DOMAIN/health"
fi
# Первый запуск админки (или сброс): показать данные для входа владельца один раз
sleep 2
if [ -f data/admin-initial.txt ]; then
  echo
  echo "== Вход в админку https://$DOMAIN/admin — сохраните, файл удалится после первого входа =="
  sed "s#https://<адрес сервера>#https://$DOMAIN#" data/admin-initial.txt
fi
