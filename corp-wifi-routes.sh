#!/bin/sh

# Маршрутизация корп. трафика при подключении к корп. Wi-Fi (192.168.128.0/24).
# Работает параллельно с corp-vpn-routes.sh (для L2TP VPN).
# Задачи:
#   1) pin VPN_SERVERS (публичные IP корп. L2TP/IPSec) через шлюз Wi-Fi, чтобы
#      VPN мог установиться в обход Karing (utun11);
#   2) pin КОРП. СЕРВЕРОВ, лежащих в той же /24, что Wi-Fi (sup5 = 192.168.128.123):
#      macOS шлёт их on-link на ARP-proxy шлюза и они гаснут, реальный путь —
#      через шлюз 192.168.128.1 (см. CORP_GATEWAY_HOSTS).
#
# ИСТОРИЯ: раньше скрипт привязывал корп. хосты (0.210, 0.33, 0.232 и резолвы
# DOMAINS/SITE_DOMAINS) к en0 через on-link/АРП-пины. Проверено 2026-09-08: пины
# 0.33/0.232 (b24, servicedesk) НЕ доставляются — TCP гаснет, Arp-proxy шлюза
# (b6:be:c:d5:9a:24) не форвардит. Такой же мёртвый пин давал и
# `add_host_route_en0 192.168.0.210` (корп. DNS): он существовал с 12:23 и ломал
# DNS-резолв fake-IP-доменов (aprice72 -> HTTP 000 вместо 302) — выяснено
# сравнением с демоном f25000c (11:40, aprice72 = 302 без пина). Пин 0.210 УБРАН
# повторно (08.09.2026). Доступ к корп. ресурсам даёт правило Karing
# «На прямую» (ip_cidr 192.168.0.0/16, direct_out через реальный шлюз).

CONF=/usr/local/etc/corp-networks.conf
STATE=/var/run/corp-wifi-routes.state
LOG=/var/log/corp-wifi-routes.log

# Корп. Wi-Fi подсеть
CORP_WIFI_SUBNET="192.168.128.0"
CORP_WIFI_MASK="255.255.255.0"

# Корп. DNS и ключевые серверы (справочно; больше не пинуются к en0 — см. шапку)
CORP_DNS="192.168.0.210"
CORP_DNS_SECONDARY="192.168.0.33"
CORP_PROBE="192.168.0.232"

# VPN-серверы корп. L2TP/IPSec (внешние публичные IP).
# Их трафик должен идти напрямую через en0, НЕ через Karing (utun11).
# Иначе IPSec/L2TP (UDP 500/4500, ESP) не может установиться — см. анализ
# «почему корп VPN не подключается при корп. Wi-Fi».
VPN_SERVERS="109.194.204.122 178.141.80.30 109.194.204.125"

# Корп. серверы, лежащие в той же /24, что Wi-Fi (192.168.128.0/24).
# macOS считает их on-link и шлёт напрямую -> пакеты идут на ARP-proxy шлюза
# (b6:be:c:d5:9a:24) и гаснут (sup5: HTTP 000). Реальный путь — ЧЕРЕЗ шлюз
# 192.168.128.1, как для корп. ресурсов из 192.168.0.0/16 через Karing-direct.
# Проверено 08.09.2026: `route add -host <ip> -gateway 192.168.128.1` даёт 200.
# Пока только sup5 (это host-маршрут, новый сервер добавляем сюда же списком).
CORP_GATEWAY_HOSTS="192.168.128.123"

# Если в corp-networks.conf задан свой VPN_SERVERS — используем его (централизованно)
if [ -f "$CONF" ]; then
  cfg_vpn=$(grep -E '^VPN_SERVERS=' "$CONF" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"')
  if [ -n "$cfg_vpn" ]; then
    VPN_SERVERS="$cfg_vpn"
  fi
  # Корп. домены/серверы для sweep уten-пинов (refresh_corp_ips): их публичные
  # IP после сна Karing перехватывает в utun, «На прямую» подхватывает поздно.
  for v in SITE_DOMAINS SITE_CRITICAL MYSQL_HOSTS; do
    val=$(grep -E "^$v=" "$CONF" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"')
    [ -n "$val" ] && eval "$v=\"$val\""
  done
fi

# --- пробуждение после сна -----------------------------------------------------
# Маркер ставит ~/.wakeup: одна строка с epoch. Гасить файл нельзя — его читают
# несколько root-демонов, поэтому каждый помнит последнее увиденное значение.
WAKE_MARKER=${CORP_WAKE_MARKER:-/Users/aleksei/Library/Logs/corp-vpn/wake}
# Тик цикла 10–30с; пауза больше порога = машина спала.
WAKE_GAP_SEC=${CORP_WAKE_GAP_SEC:-60}

wake_marker_epoch() {
  [ -r "$WAKE_MARKER" ] || return 0
  sed -n '1p' "$WAKE_MARKER" 2>/dev/null | tr -cd '0-9'
}

wake_by_gap() { # <prev_epoch> <now_epoch> <порог>
  case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac
  case "${2:-}" in ''|*[!0-9]*) return 1 ;; esac
  [ "${3:-0}" -gt 0 ] 2>/dev/null || return 1
  [ $(( $2 - $1 )) -ge "$3" ]
}

wake_marker_newer() { # <seen_epoch> <marker_epoch>
  case "${2:-}" in ''|*[!0-9]*) return 1 ;; esac
  [ "$2" -gt "${1:-0}" ]
}

log() {
  echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"
  # Ограничиваем размер лога 1000 строк
  if [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt 1000 ]; then
    tail -500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  fi
}

# Предохранитель: удаляет осиротевшие /32-маршруты, оставшиеся от СТАРОЙ
# версии скрипта (которая добавляла SITE_DOMAINS/DOMAINS/DNS через
# `route add -host <ip> -interface en0`). Вне on-link (192.168.128.0/24) такие
# маршруты macOS превращает в `UHS <ip> 192.168.0.6 en0` через ARP-proxy шлюза
# (MAC b6:be:c:d5:9a:24) — они ведут трафик сайтов в никуда (HTTP 000).
# Удаляем любую UHS-запись, чей gateway 192.168.0.6 и интерфейс физический (en*),
# кроме самого host-маршрута до 192.168.0.6. Вызывается на каждом цикле, пока
# корп. VPN (ppp0) не активен.
clean_dead_gw_routes() {
  netstat -rn -f inet 2>/dev/null |
    awk '$2=="192.168.0.6" && $1!="192.168.0.6" && $NF ~ /^en/{print $1}' |
    while read -r ip; do
      [ -n "$ip" ] || continue
      route -n delete -host "$ip" >/dev/null 2>&1 && log "cleaned dead /32 $ip (gw 192.168.0.6)"
    done
}

# Проверяет, подключён ли к корп. Wi-Fi (en0 в подсети 192.168.128.0/24).
# Критерий по IP en0: корп. Wi-Fi единственный выдаёт подсеть 192.168.128.0/24.
# SSID/ассоциацию через networksetup здесь получить НЕЛЬЗЯ (отдаёт "not associated"
# даже при рабочей сети без DHCP), поэтому IP-детект — основной. ДОПОЛНИТЕЛЬНО
# (08.09): приватный MAC en0 per-network отличается (корп b6:be:0c:d5:9a:24 vs
# хотспот 3e:e9:15:74:f3:be) — см. CORP_WIFI_EN0_MACS в конфиге.
#
# ПИЛОТ (сбор данных): хотспот телефона тоже раздаёт 192.168.128.0/24, поэтому
# по IP сети не различить. Решение оставляем прежним (по IP), а рядом логируем
# ARP-MAC реального шлюза и приватный MAC en0 (corp-vpn: pilot [verdict]
# gw_mac=... mac_en0=...) через logger — раз в log-запись при смене. Решение
# НЕ меняется, пока CORP_WIFI_GATEWAY_MACS/CORP_WIFI_EN0_MACS не задействованы.

# ARP-MAC реального шлюза (default через НЕ-туннельный интерфейс).
gw_mac() {
  local gw ifs
  ifs=$(netstat -rn -f inet 2>/dev/null | awk '$1=="default"{print}')
  [ -n "$ifs" ] || return 1
  gw=$(echo "$ifs" | awk '$NF!~/^utun/{print $2; exit}')
  [ -n "$gw" ] || gw=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2; exit}')
  [ -n "$gw" ] && [ "$gw" != "0.0.0.0" ] && [ "$gw" != "default" ] || return 1
  arp -n "$gw" 2>/dev/null | awk '{print $4; exit}'
}

PILOT_STATE=/tmp/corp-vpn-diagd/pilot-wifi.last

# Приватный MAC en0 — per-network признак (стабилен в рамках сети/SSID).
en0_mac() { ifconfig en0 2>/dev/null | awk '/ether/{print $2; exit}'; }

pilot_log_verdict() {
  local gm line
  gm=$(gw_mac)
  line="$1 gw_mac=${gm:-?} mac_en0=$(en0_mac)"
  if [ ! -f "$PILOT_STATE" ] || [ "$(cat "$PILOT_STATE" 2>/dev/null)" != "$line" ]; then
    logger "corp-vpn: pilot $line"
    echo "$line" > "$PILOT_STATE"
  fi
}

CORP_WIFI_EN0_MACS_DEFAULT="b6:be:0c:d5:9a:24"
CORP_WIFI_GATEWAY_MACS_DEFAULT="54:b8:a:cf:80:0"

# Эталоны из corp-networks.conf (если заданы) имеют приоритет.
for v in CORP_WIFI_EN0_MACS CORP_WIFI_GATEWAY_MACS; do
  if [ -f "$CONF" ] && grep -qE "^$v=" "$CONF"; then
    val=$(grep -E "^$v=" "$CONF" | head -1 | cut -d= -f2- | tr -d '"' | tr -d '\n')
    case "$v" in
      CORP_WIFI_EN0_MACS)   CORP_WIFI_EN0_MACS_DEFAULT="$val" ;;
      CORP_WIFI_GATEWAY_MACS) CORP_WIFI_GATEWAY_MACS_DEFAULT="$val" ;;
    esac
  fi
done

# Вердикт «корп. сеть»: совпадение приватного MAC en0 ИЛИ ARP-MAC шлюза с эталоном.
is_corp_wifi() {
  local ip mac gm verdict
  ip=$(ipconfig getifaddr en0 2>/dev/null)
  mac=$(en0_mac)
  gm=$(gw_mac)
  if [ -n "$ip" ] && [ -n "$mac" ]; then
    case " $CORP_WIFI_EN0_MACS_DEFAULT $CORP_WIFI_GATEWAY_MACS_DEFAULT " in
      *" $mac "*|*" $gm "*) verdict="corp" ;;
      *) verdict="not-corp" ;;
    esac
  else
    verdict="no-ip"
  fi
  pilot_log_verdict "$verdict"
  [ "$verdict" = "corp" ]
}

# Проверяет, есть ли уже маршрут через en0 для данного хоста
route_via_en0() {
  route -n get "$1" 2>/dev/null | grep -q 'interface: en0'
}

# Проверяет, является ли IP внутренним корп. адресом (10/8 или 192.168/16)
is_corp_ip() {
  case "$1" in
    10.*) return 0 ;;
    192.168.*) return 0 ;;
  esac
  return 1
}

# Fake-IP зона Karing (198.20.0.0/15, см. CORP-VPN-SETUP §3.4). На корп. Wi-Fi
# запрос resolve_corp_dns уходит на 192.168.0.210 через utun, Karing перехватывает
# его и отвечает fake-IP. Такие адреса — не публичные IP корп. сайтов: в кэш они
# попадать не должны, иначе sweep_karing_pins сносит пин самого Karing, который
# тот немедленно ставит обратно (бесконечный churn раз в 30 с) и рвёт активные
# соединения к этому корп. сайту.
is_fake_ip() {
  case "$1" in
    198.2[01].*.*) return 0 ;;
  esac
  return 1
}

# Добавляет host-маршрут через en0, даже если уже есть маршрут через utun
# Добавляет ТОЛЬКО внутренние корп. IP (10/8, 192.168/16)
add_host_route_en0() {
  local ip="$1"
  # Пропускаем внешние IP (не корп. подсети)
  if ! is_corp_ip "$ip"; then
    return 0
  fi
  if route_via_en0 "$ip"; then
    return 0
  fi
  # Удаляем существующий маршрут через utun (если есть)
  if ! route_via_en0 "$ip"; then
    route -n delete -host "$ip" >/dev/null 2>&1
  fi
  if route -n add -host "$ip" -interface en0 >/dev/null 2>&1; then
    log "Added route $ip via en0"
    echo "$ip" >> "$STATE"
    return 0
  fi
  log "Failed to add route $ip via en0"
  return 1
}

# Шлюз Wi-Fi из default-маршрута через НЕ-туннельный интерфейс (en0/wlan).
# При активной system-extension Karing default уходит в utun10 (без gateway),
# но параллельно сеть держит default через физический интерфейс с реальным
# шлюзом. Исключаем utun*, чтобы гарантированно взять шлюз Wi-Fi.
wifi_gateway() {
  netstat -rn -f inet | awk '$1=="default" && $NF!~/^utun/{print $2; exit}'
}

# Добавляет IP в STATE, если его там ещё нет. Без проверки файл пухнет дублями:
# add_vpn_server_routes вызывается каждый цикл (30 с), и каждый вызов дописывал
# по строке на каждый VPN-сервер. С уникальностью del_routes остаётся
# предсказуемым (было +720 строк/час).
state_add() {
  local ip="$1"
  [ -f "$STATE" ] || : > "$STATE"
  grep -qxF "$ip" "$STATE" 2>/dev/null || echo "$ip" >> "$STATE"
}

# Добавляет host-маршрут до VPN-сервера через шлюз корп. Wi-Fi (внешний публичный IP,
# минуя is_corp_ip). Публичный IP не лежит на локальном линке, поэтому его НЕЛЬЗЯ
# привязывать через "-interface en0" (on-link -> ARP на чужой IP -> пакеты гаснут).
# Правильно: маршрут через шлюз (-gateway), который форвардит на реальный интернет.
# Нужно для установки L2TP/IPSec в обход Karing (utun11).
add_vpn_server_route_en0() {
  local ip="$1"
  local gw
  local all
  all=$(netstat -rn -f inet | awk '$1=="default" {print}')
  if [ -z "$all" ]; then
    return 1
  fi
  gw=$(echo "$all" | awk '$NF!~/^utun/{print $2; exit}')
  if [ -z "$gw" ]; then
    gw=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2; exit}')
  fi
  [ -n "$gw" ] && [ "$gw" != "0.0.0.0" ] && [ "$gw" != "default" ] || return 1
  # Уже через нужный шлюз — НЕ переустанавливаем: безусловный delete+add на
  # каждом цикле создавал окно без маршрута (мигание) и раздувал STATE.
  # В STATE IP всё равно вносим, иначе del_routes не уберёт его при смене сети.
  if route -n get "$ip" 2>/dev/null | grep -q "gateway: $gw"; then
    state_add "$ip"
    return 0
  fi
  # Удаляем конфликтующий маршрут через utun/Karing или on-link, если есть
  route -n delete -host "$ip" >/dev/null 2>&1
  if route -n add -host "$ip" -gateway "$gw" >/dev/null 2>&1; then
    log "Added VPN server route $ip via gateway $gw"
    state_add "$ip"
    return 0
  fi
  log "Failed to add VPN server route $ip via gateway $gw"
  return 1
}

# Добавляет маршруты до всех VPN-серверов напрямую через en0
add_vpn_server_routes() {
  for ip in $VPN_SERVERS; do
    add_vpn_server_route_en0 "$ip"
  done
}

# Добавляет host-маршруты до корп. серверов, лежащих в той же /24, что Wi-Fi
# (см. CORP_GATEWAY_HOSTS). macOS считает их on-link и шлёт напрямую на
# ARP-proxy шлюза (гаснут); реальный путь — через шлюз Wi-Fi.
add_gateway_host_routes() {
  local gw
  gw=$(wifi_gateway)
  [ -n "$gw" ] && [ "$gw" != "0.0.0.0" ] && [ "$gw" != "default" ] || return 1
  local ip
  for ip in $CORP_GATEWAY_HOSTS; do
    [ -z "$ip" ] && continue
    # Уже через нужный шлюз — не трогаем, но IP вносим в STATE, иначе
    # del_routes не уберёт этот маршрут при уходе с корп. Wi-Fi.
    if route -n get "$ip" 2>/dev/null | grep -q "gateway: $gw"; then
      state_add "$ip"
      continue
    fi
    # Удаляем on-link/utun-маршрут и ставим через шлюз
    route -n delete -host "$ip" >/dev/null 2>&1
    if route -n add -host "$ip" -gateway "$gw" >/dev/null 2>&1; then
      log "Added corp gw-host route $ip via gateway $gw"
      state_add "$ip"
    else
      log "Failed to add corp gw-host route $ip via gateway $gw"
    fi
  done
}

# Удаляет все добавленные маршруты
del_routes() {
  if [ -f "$STATE" ]; then
    while IFS= read -r ip; do
      [ -z "$ip" ] && continue
      route -n delete -host "$ip" >/dev/null 2>&1
      log "Deleted route $ip"
    done < "$STATE"
    rm -f "$STATE"
  fi
}

# Резолвит домен через корп. DNS напрямую (в обход Karing DNS)
resolve_corp_dns() {
  dig @"$CORP_DNS" +short +time=2 +tries=1 "$1" A 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
}

# Кэш публичных IP корп. доменов (SITE_DOMAINS/SITE_CRITICAL/MYSQL_HOSTS,
# резолв через корп. DNS). Используется sweep'ом, чтобы снимать utun-пины
# Karing с этих адресов на корп. Wi-Fi (после сна правила Karing могут
# перехватывать их, пока «На прямую» ещё не подхватил).
CORP_IP_CACHE=/var/run/corp-wifi-corp-ip.state
CORP_IP_REFRESH_SEC=300
_corp_ip_last=0
sleep_start=""
# Текущее значение маркера на старте считаем уже виденным: иначе рестарт
# демона (KeepAlive/install) давал бы лишнюю «пробуждённую» пересборку по
# старому маркеру с прошлого wake.
wake_seen=$(wake_marker_epoch)

# Пересобирает кэш публичных IP корп. доменов. Только публичные адреса:
# внутренние (10/8, 192.168/16) и VPN_SERVERS исключаем — их пины держит
# корп. маршрутизация, а не Karing-direct. Fake-IP Karing (198.20.0.0/15)
# тоже исключаем: на корп. Wi-Fi корп. DNS резолвится через Karing и отдаёт
# именно их (см. is_fake_ip).
refresh_corp_ips() {
  cache=""
  dropped=0
  for h in $SITE_DOMAINS $SITE_CRITICAL $MYSQL_HOSTS; do
    for ip in $(resolve_corp_dns "$h"); do
      is_corp_ip "$ip" && continue
      if is_fake_ip "$ip"; then
        dropped=$((dropped + 1))
        continue
      fi
      cache="$cache $ip"
    done
  done
  # Сохраняем уникальные IP (sort -u), чтобы sweep не гадал по вхождениям.
  printf '%s\n' $cache | sort -u > "$CORP_IP_CACHE.tmp" 2>/dev/null
  mv "$CORP_IP_CACHE.tmp" "$CORP_IP_CACHE" 2>/dev/null
  log "refreshed corp-ip cache: $(wc -l < "$CORP_IP_CACHE" 2>/dev/null || echo 0) public IPs, dropped fake-IP: $dropped"
}

# Снимает utun-пины Karing с публичных IP корп. доменов (после сна/переинициализации
# Karing они перехватываются в utun, «На прямую» может не подхватиться сразу).
# Удаляем ТОЛЬКО те /32, чей адрес есть в кэше корп. доменов — чужие пины не трогаем.
sweep_karing_pins() {
  [ -f "$CORP_IP_CACHE" ] || return 0
  corp_ips=$(grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' "$CORP_IP_CACHE" 2>/dev/null | tr '\n' ' ')
  rem=""
  for dest in $(netstat -rn -f inet 2>/dev/null |
                awk '$1~/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ &&
                     !/\/32/ && $NF~/^utun/ {print $1}'); do
    case " $corp_ips " in
      *" $dest "*) ;;
      *) continue ;;
    esac
    # Не трогаем VPN_SERVERS и внутренние адреса (их пины ставим мы).
    is_corp_ip "$dest" && continue
    # Страховка от кэша, собранного старой версией (в нём могли остаться
    # fake-IP Karing — их пины удалять нельзя, см. is_fake_ip).
    is_fake_ip "$dest" && continue
    if route -n delete -host "$dest" >/dev/null 2>&1; then
      rem="$rem $dest"
    fi
  done
  [ -n "$rem" ] && log "swept karing utun-pins:$rem"
}

# Пинит публичные IP корп. доменов через шлюз Wi-Fi. На корп. Wi-Fi они должны
# идти напрямую, но Karing (direct_out/ts-network) постоянно возвращает utun-пины
# после sweep. Явный host-маршрут через шлюз выигрывает гонку, как для VPN_SERVERS.
pin_corp_public_routes() {
  [ -f "$CORP_IP_CACHE" ] || return 0
  local gw
  gw=$(wifi_gateway)
  [ -n "$gw" ] && [ "$gw" != "0.0.0.0" ] && [ "$gw" != "default" ] || return 0
  local ip
  while IFS= read -r ip; do
    [ -z "$ip" ] && continue
    is_corp_ip "$ip" && continue
    is_fake_ip "$ip" && continue
    add_vpn_server_route_en0 "$ip"
  done < "$CORP_IP_CACHE"
}

# --- selftest: чистые функции пробуждения (без root, без сети, без правок) ----
# Класс багов: «проснулись, но демон решил, что ничего не произошло» (кэш
# corp-IP живёт до 5 мин, пины Karing остаются с до-сонного состояния), либо
# «старт демона приняли за пробуждение».
case "${1:-}" in
  --selftest|--self-test)
    st_pass=0; st_fail=0
    st_tmp=$(mktemp -d 2>/dev/null) || st_tmp="/tmp/corp-wifi-routes-selftest.$$"
    mkdir -p "$st_tmp" 2>/dev/null
    t() { # t <описание> <0=ok/иное=fail>
      if [ "$2" = "0" ]; then
        printf '[PASS] %s\n' "$1"; st_pass=$((st_pass + 1))
      else
        printf '[FAIL] %s\n' "$1"; st_fail=$((st_fail + 1))
      fi
    }
    teq() { # teq <описание> <ожидаемое> <фактическое>
      if [ "$2" = "$3" ]; then t "$1" 0
      else t "$1 — ожидалось [$2], получено [$3]" 1; fi
    }
    expect() { # expect <описание> <ожидаемый rc> <фактический rc>
      if [ "$2" = "$3" ]; then t "$1" 0
      else t "$1 — ожидался rc=$2, получен rc=$3" 1; fi
    }

    WAKE_MARKER="$st_tmp/wake"
    WAKE_GAP_SEC=60

    wake_by_gap 1000 1005 60; expect "wake/gap: штатный тик 10с — не пробуждение" 1 $?
    wake_by_gap 1000 1060 60; expect "wake/gap: ровно порог 60с — пробуждение" 0 $?
    wake_by_gap 1000 1300 60; expect "wake/gap: разрыв 300с — пробуждение" 0 $?
    wake_by_gap "" 1300 60;   expect "wake/gap: нет предыдущего тика (старт) — тишина" 1 $?
    wake_by_gap 1300 1000 60; expect "wake/gap: часы назад — не пробуждение" 1 $?

    printf '1700000000\n' > "$WAKE_MARKER"
    teq "wake/marker: epoch читается из файла" "1700000000" "$(wake_marker_epoch)"
    wake_marker_newer 1699999999 1700000000
    expect "wake/marker: новый маркер — пробуждение" 0 $?
    wake_marker_newer 1700000000 1700000000
    expect "wake/marker: уже виденный маркер повторно не срабатывает" 1 $?
    wake_marker_newer "" ""
    expect "wake/marker: маркера нет — пробуждения нет" 1 $?
    printf 'мусор\n' > "$WAKE_MARKER"
    wake_marker_newer 0 "$(wake_marker_epoch)"
    expect "wake/marker: мусор в файле — пробуждения нет" 1 $?
    rm -f "$WAKE_MARKER"

    rm -rf "$st_tmp"
    printf 'selftest: %s passed, %s failed (rc=%s)\n' "$st_pass" "$st_fail" \
      "$([ "$st_fail" -gt 0 ] && echo 1 || echo 0)"
    [ "$st_fail" -gt 0 ] && exit 1
    exit 0
    ;;
esac

# Главный цикл
log "Starting corp-wifi-routes.sh"
: > "$STATE"

while true; do
  # Пробуждение после сна: разрыв тика / маркер ~/.wakeup. После сна Karing
  # переинициализируется и перехватывает публичные IP корп. доменов в utun,
  # «На прямую» подхватывается поздно; кэш corp-IP и пины надо обновить сразу,
  # а не через 5 минут (CORP_IP_REFRESH_SEC).
  now_w=$(date +%s)
  wake=""
  if wake_by_gap "$sleep_start" "$now_w" "$WAKE_GAP_SEC"; then
    wake="gap=$((now_w - sleep_start))s"
  fi
  marker_now=$(wake_marker_epoch)
  if wake_marker_newer "$wake_seen" "$marker_now"; then
    wake_seen=$marker_now
    wake="${wake:+$wake,}marker"
  fi
  if [ -n "$wake" ]; then
    log "wake detected ($wake) — forced resync"
    _corp_ip_last=0
    # Свои пины снимаем и ставим заново: после сна шлюз/интерфейс могли
    # смениться, а add_* не переписывают существующую запись.
    [ -f "$STATE" ] && del_routes
  fi

  # Предохранитель от осиротевших /32 -> 192.168.0.6 (см. clean_dead_gw_routes).
  # Чистим на любой сети, пока корп. VPN не активен (при активном ppp маршруты
  # через ppp и их не трогаем).
  if ! ifconfig ppp0 >/dev/null 2>&1; then
    clean_dead_gw_routes
  fi

  # VPN активен — удаляем свои маршруты через en0 (ppp0 берёт управление)
  if ifconfig ppp0 >/dev/null 2>&1; then
    if [ -f "$STATE" ]; then
      del_routes
      log "VPN connected, cleaned wifi-routes"
    fi
    sleep_start=$(date +%s)
    sleep 10
    continue
  fi

  if is_corp_wifi; then
    # Маршруты до VPN-серверов напрямую через шлюз Wi-Fi — чтобы L2TP/IPSec мог
    # установиться в обход Karing (utun11), который иначе перехватывает их.
    add_vpn_server_routes

    # Корп. серверы в той же /24 (sup5 192.168.128.123): через шлюз, не on-link
    add_gateway_host_routes

    # Снимаем utun-пины Karing с публичных IP корп. доменов. После сна/переинициализации
    # Karing перехватывает их в utun, а «На прямую» подхватывается не сразу — это даёт
    # окно, когда корп. сайт/админка (например partpro.admin) идёт не через корп. сеть.
    # Кэш пересобираем редко (раз в 5 мин), sweep — каждый цикл.
    now_w=$(date +%s)
    if [ $((now_w - _corp_ip_last)) -ge "$CORP_IP_REFRESH_SEC" ]; then
      refresh_corp_ips
      _corp_ip_last=$now_w
    fi
    sweep_karing_pins
    # Пины держим сами: Karing возвращает utun-маршруты, sweep+pin разрывает сессию.
    pin_corp_public_routes

    sleep_start=$(date +%s)
    sleep 30
  else
    # Не корп. Wi-Fi: держим только VPN_SERVERS (нужны для подъёма L2TP на
    # любой сети, пока VPN не активен), корп. DNS/site-маршруты не трогаем —
    # они тут не нужны. Если до этого держались корп. DNS-маршруты, сносим их.
    if [ -f "$STATE" ]; then
      del_routes
      log "Corp Wi-Fi disconnected, routes cleaned"
    fi
    # VPN-серверы возвращаем всегда (после del_routes они снесены)
    add_vpn_server_routes
    sleep_start=$(date +%s)
    sleep 10
  fi
done
