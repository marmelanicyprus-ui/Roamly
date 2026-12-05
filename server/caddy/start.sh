#!/bin/sh
# Запуск общего Caddy (команда контейнера `caddy`) и проверка чужих сайтов.
#
# Сайты других проектов лежат в /etc/caddy/sites/*.caddy (на сервере — /opt/caddy/sites). Ошибка в любом из них
# не даёт Caddy запуститься вовсе — тогда лежали бы все проекты, и Roamly тоже. Поэтому перед запуском конфигурация
# проверяется; файл, с которым она не собирается, переименовывается в <имя>.caddy.broken и не подключается.
#
#   start.sh          проверить, отключить битые файлы, запустить Caddy
#   start.sh --fix    только проверить и отключить битые файлы (для install.sh; код 3 — что-то отключено)
#
# Для проверки вне контейнера: CADDY_ETC=<папка с Caddyfile и sites> CADDY_BIN=<caddy> sh start.sh --fix
ETC="${CADDY_ETC:-/etc/caddy}"
CADDY="${CADDY_BIN:-caddy}"
CFG="$ETC/Caddyfile"
SITES="$ETC/sites"
TRY="${TMPDIR:-/tmp}/caddy-try.$$"
LOG="$TRY/validate.log"

check() { "$CADDY" validate --config "$1" --adapter caddyfile >"$LOG" 2>&1; }
why() { grep -i 'error' "$LOG" | tail -n 3 | sed 's/^/      /'; }

# DOMAIN задан, но пуст (ручной запуск без .env) — пусть сработает адрес по умолчанию из Caddyfile
[ -n "$DOMAIN" ] || unset DOMAIN
RUN="$CFG"
BROKEN=0
mkdir -p "$TRY/sites"
if ! check "$CFG"; then
  echo "ОШИБКА: конфигурация Caddy не собирается — ищу файл, который её ломает"
  why
  # та же конфигурация, но сайты берутся из временной папки: добавляем файлы по одному
  sed "s#$SITES/#$TRY/sites/#g" "$CFG" >"$TRY/Caddyfile"
  # «сторож» — заведомо верный сайт, который читается последним: файл с незакрытой скобкой сам по себе проходит проверку,
  # но ломает следующий за ним — со сторожем ошибка достаётся виновнику, а не соседу
  printf 'http://sentinel.invalid:65080 {\n\trespond 204\n}\n' >"$TRY/sites/~~~~sentinel.caddy"
  if ! check "$TRY/Caddyfile"; then
    echo "ОШИБКА: не собирается основной файл $CFG (без чужих сайтов) — это ошибка Roamly, а не файлов в sites:"
    why
  else
    for f in "$SITES"/*.caddy; do
      [ -e "$f" ] || continue
      n=$(basename "$f")
      cp "$f" "$TRY/sites/$n"
      if check "$TRY/Caddyfile"; then continue; fi
      rm -f "$TRY/sites/$n"
      BROKEN=3
      echo "ОШИБКА: сайт $n отключён — в файле ошибка (или он повторяет адрес другого сайта):"
      why
      if mv "$f" "$f.broken" 2>/dev/null; then
        echo "      Файл переименован в $n.broken. Исправьте его, переименуйте обратно в $n и выполните /opt/caddy/reload.sh"
      else
        # папка только для чтения: запускаемся на проверенной копии остальных сайтов
        echo "      Переименовать файл не удалось — Caddy запущен без него. Исправьте файл и выполните /opt/caddy/reload.sh"
        RUN="$TRY/Caddyfile"
      fi
    done
  fi
fi
rm -f "$TRY/sites/~~~~sentinel.caddy"
if [ "$1" = "--fix" ]; then
  rm -rf "$TRY"
  exit $BROKEN
fi
[ "$RUN" = "$CFG" ] && rm -rf "$TRY"
exec "$CADDY" run --config "$RUN" --adapter caddyfile
