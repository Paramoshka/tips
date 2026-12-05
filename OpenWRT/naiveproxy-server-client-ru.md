# NaiveProxy: сервер (Caddy) + клиент на OpenWrt

Цель: поднять сервер NaiveProxy на VPS (systemd) и клиент на OpenWrt (procd): установка, конфиги, автозапуск, обновление.

Что нужно:
- VPS (Debian/Ubuntu) и домен с A-записью на IP сервера. Порты 80/443 открыты (80 — для ACME-сертификата).
- OpenWrt с поддерживаемой архитектурой: [таблица поддержки](https://github.com/klzgrad/naiveproxy/wiki/OpenWrt-Support). Big-endian MIPS (ath79 и др.) не поддерживается.

> Версии в примере актуальны на 12.2026. Свежие релизы: [forwardproxy](https://github.com/klzgrad/forwardproxy/releases/latest) (сервер), [naiveproxy](https://github.com/klzgrad/naiveproxy/releases/latest) (клиент). Клиент всегда держите последним — его TLS-сигнатуры должны совпадать с Chrome.

## 1) Сервер: установка Caddy

Сервер — это Caddy с naive-форком forwardproxy (padding-слой поверх HTTP/2 CONNECT).

```sh
VER="v2.11.7-naive2"   # см. releases/latest
mkdir -p ~/naiveproxy-build && cd ~/naiveproxy-build
curl -fL --retry 3 -o caddy-forwardproxy-naive.tar.xz \
  "https://github.com/klzgrad/forwardproxy/releases/download/${VER}/caddy-forwardproxy-naive.tar.xz"
tar -xJf caddy-forwardproxy-naive.tar.xz

sudo install -d /opt/naiveproxy/bin
sudo install -m755 caddy-forwardproxy-naive/caddy /opt/naiveproxy/bin/caddy
/opt/naiveproxy/bin/caddy version
```

## 2) Сервер: Caddyfile

`/opt/naiveproxy/Caddyfile` (замените домен, email, user/pass; пароль: `openssl rand -base64 16`):

```
{
  order forward_proxy before file_server
  log {
    exclude http.log.error   # не логировать активность и шум ошибок (http2: stream closed и т.п.)
  }
}
:443, example.com {
  tls me@example.com
  encode
  forward_proxy {
    basic_auth user pass
    hide_ip
    hide_via
    probe_resistance
  }
  file_server {
    root /var/www/html
  }
}
```

- `:443` обязательно стоит первым в списке адресов.
- Сертификат Caddy получит сам (нужны A-запись домена и открытый порт 80).
- `probe_resistance` + `basic_auth`: без верных credentials сервер выглядит как обычный сайт (защита от active probing).
- Сайт-маскировка — положите что-нибудь в `/var/www/html`:

```sh
sudo mkdir -p /var/www/html
echo '<h1>It works</h1>' | sudo tee /var/www/html/index.html
```

## 3) Сервер: systemd и автозапуск

`/etc/systemd/system/naiveproxy.service`:

```ini
[Unit]
Description=NaiveProxy Server (Caddy)
Documentation=https://github.com/klzgrad/naiveproxy
After=network.target network-online.target
Wants=network-online.target

[Service]
ExecStart=/opt/naiveproxy/bin/caddy run --config /opt/naiveproxy/Caddyfile
ExecReload=/opt/naiveproxy/bin/caddy reload --config /opt/naiveproxy/Caddyfile --force
Restart=on-failure
TimeoutStopSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
```

```sh
sudo systemctl daemon-reload
sudo systemctl enable --now naiveproxy
systemctl status naiveproxy
journalctl -u naiveproxy -f
```

- Правка конфига без даунтайма: `sudo systemctl reload naiveproxy`.
- Юнит выше работает от root. Вариант с отдельным пользователем и `AmbientCapabilities=CAP_NET_BIND_SERVICE` — в [wiki](https://github.com/klzgrad/naiveproxy/wiki/Run-Caddy-as-a-daemon).

## 4) Сервер: обновление

```sh
VER="v2.11.7-naive2"   # новая версия из releases/latest
cd ~/naiveproxy-build
curl -fL --retry 3 -o caddy-forwardproxy-naive.tar.xz \
  "https://github.com/klzgrad/forwardproxy/releases/download/${VER}/caddy-forwardproxy-naive.tar.xz"
tar -xJf caddy-forwardproxy-naive.tar.xz

sudo systemctl stop naiveproxy   # работающий бинарь перезаписать нельзя (ETXTBSY)
sudo install -m755 caddy-forwardproxy-naive/caddy /opt/naiveproxy/bin/caddy
sudo systemctl start naiveproxy
```

Конфиг и сертификаты не затрагиваются.

## 5) OpenWrt: установка клиента

```sh
. /etc/openwrt_release; echo "$DISTRIB_ARCH"   # напр. x86_64

VER="v154.0.8037.49-5"
ARCH="x86_64"   # ваша архитектура из DISTRIB_ARCH
cd /tmp
wget -O naive.tar.xz \
  "https://github.com/klzgrad/naiveproxy/releases/download/${VER}/naiveproxy-${VER}-openwrt-${ARCH}.tar.xz"

opkg update && opkg install tar xz-utils   # busybox tar может не уметь xz
tar -xJf naive.tar.xz
cp "naiveproxy-${VER}-openwrt-${ARCH}/naive" /usr/bin/naive
chmod +x /usr/bin/naive
mkdir -p /etc/naive
```

> Для части таргетов есть `-static`-сборки — берите их, если динамическая не стартует. OpenWrt-сборки используют musl и не запустятся на glibc-дистрибутиве (туда нужен архив `linux-x64` и т.п.).

## 6) OpenWrt: конфиг клиента

`/etc/naive/config.json` — user/pass/домен те же, что в Caddyfile:

```json
{
  "listen": ["socks://127.0.0.1:1080", "http://127.0.0.1:8080"],
  "proxy": "https://user:pass@example.com",
  "log": ""
}
```

- `quic://user:pass@example.com` вместо `https://` — если UDP/443 проходит лучше (HTTP/3).
- Прокси для устройств LAN: `socks://0.0.0.0:1080` + правило firewall из п. 9. Локальные листенеры без аутентификации — в WAN не открывать.
- Прозрачный режим для всего LAN без настройки прокси на устройствах — `redir://0.0.0.0:1081` (п. 8).

## 7) OpenWrt: procd и автозапуск

```sh
cat > /etc/init.d/naive <<'SH'
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1

start_service() {
  procd_open_instance
  procd_set_param command /usr/bin/naive /etc/naive/config.json
  procd_set_param respawn
  procd_set_param stdout 1
  procd_set_param stderr 1
  procd_close_instance
}
SH

chmod +x /etc/init.d/naive
/etc/init.d/naive enable
/etc/init.d/naive start
logread -e naive
```

## 8) Прозрачный режим (redir)

`redir`-листенер принимает TCP-соединения, перенаправленные правилом `redirect to :1081` (аналог iptables `REDIRECT --to-ports`), и восстанавливает исходный адрес назначения из conntrack. Аутентификации нет — только для LAN. Добавь в `/etc/naive/config.json`:

```json
{
  "listen": ["socks://127.0.0.1:1080", "redir://0.0.0.0:1081"],
  "proxy": "https://user:pass@example.com",
  "log": ""
}
```

Какой трафик заворачивать — два варианта.

### А. Селективно, по метке (pbr)

Трафик маркируется (pbr-политиками по IP/MAC/доменам или своими правилами), а редирект ловит только маркированные пакеты. Так часть трафика идёт через naive, остальное — напрямую или в другой туннель.

`/etc/naiveproxy/pbr-redirect.nft` — голые правила, fw4 вставит их внутрь своей таблицы:

```sh
mkdir -p /etc/naiveproxy
cat > /etc/naiveproxy/pbr-redirect.nft <<'NFT'
iifname "br-lan" \
meta nfproto ipv4 \
meta mark & 0x00ff0000 == 0x00020000 \
ip daddr != 192.168.1.0/24 \
meta l4proto tcp \
counter redirect to :1081 \
comment "naive_pbr_redirect"
NFT
```

Строка `ip daddr != 192.168.1.0/24` (ваша LAN) — обязательная защита: иначе маркированный трафик к роутеру и LAN-хостам тоже уйдёт в naive, а серверный forwardproxy по умолчанию запрещает приватные сети (`10/8`, `127/8`, `172.16/12`, `192.168/16`) — устройство потеряет доступ к управлению роутером и локальной сети. Альтернатива — политика pbr, исключающая локальные назначения.

Include в `/etc/config/firewall` — правило встаёт в начало цепочки `dstnat` таблицы `inet fw4`, до правил самого fw4:

```
config include 'naive_pbr'
        option type 'nftables'
        option path '/etc/naiveproxy/pbr-redirect.nft'
        option position 'chain-pre'
        option chain 'dstnat'
        option enabled '1'
```

```sh
/etc/init.d/firewall restart
nft list chain inet fw4 dstnat   # правило должно быть первым
```

Про метки:
- `0x00ff0000` — маска pbr (`option fw_mask` в `/etc/config/pbr`), `0x00020000` — метка интерфейса, выбранного политикой pbr. Метки своих интерфейсов смотри в nft-правилах pbr (`nft list table inet fw4`, файл `/usr/share/nftables.d/ruleset-post/30-pbr.nft`); uplink/wan по умолчанию `0x00010000` (`option uplink_mark`).
- Без pbr можно маркировать самому — добавь в тот же include-файл правило перед редиректом, например по IP устройства:

```
iifname "br-lan" ip saddr 192.168.1.50 meta mark set (meta mark & 0xff00ffff) | 0x00020000
```

- DNS клиентов при этом остаётся обычным (dnsmasq роутера); для доменных политик pbr сам наполняет nft-сеты через dnsmasq. Встроенный DNS-резолвер `redir` (искусственные IP из `100.64.0.0/10`, `--resolver-range`) нужен, только если редиректить ещё и UDP/53 на 1081; его записи не сохраняются — после перезапуска naive возможен устаревший DNS-кэш у клиентов.

### Б. Сплошной редирект всего LAN (без меток)

Проще, но заворачивает весь TCP из LAN. На fw4 (22.03+) сначала `opkg install iptables-nft`:

```sh
cat > /etc/naive-redir.sh <<'SH'
SRV_IP="203.0.113.10"      # IP VPS
LAN_NET="192.168.1.0/24"   # ваша LAN
LAN_IF="br-lan"
PORT=1081

# -C || -A: правила не дублируются при рестартах firewall
r() { iptables -t nat -C "$@" 2>/dev/null || iptables -t nat -A "$@"; }
r PREROUTING -i "$LAN_IF" -d "$SRV_IP" -j RETURN   # к серверу напрямую, без петли
r PREROUTING -i "$LAN_IF" -p udp --dport 53 -j REDIRECT --to-ports "$PORT"
r PREROUTING -i "$LAN_IF" -d "$LAN_NET" -j RETURN  # LAN -> LAN/роутер не трогаем
r PREROUTING -i "$LAN_IF" -p tcp -j REDIRECT --to-ports "$PORT"
SH

# выполнить один раз:
uci add firewall include
uci set firewall.@include[-1].type='script'
uci set firewall.@include[-1].path='/etc/naive-redir.sh'
uci commit firewall
/etc/init.d/firewall restart
```

На fw3 (21.02) вместо include — те же строки в `/etc/firewall.user`.

Учти: редирект udp/53 перехватывает и запросы к dnsmasq роутера — локальные имена (`router.lan`, DHCP-хосты) резолвиться не будут, фильтры dnsmasq обходятся. Это цена удалённого резолвинга; если локальный DNS нужен, добавь перед ним RETURN для udp/53 к адресу роутера (тогда эти запросы пойдут обычным путём, мимо прокси).

Заметки (оба варианта):
- Правила только для IPv4. Трафик самого роутера (цепочка OUTPUT) не заворачивается — примеры есть в USAGE.txt.
- redirect делает пакет адресованным самому роутеру, поэтому он проходит через INPUT, а не FORWARD: из LAN принимается (input ACCEPT по умолчанию), из WAN отсекается. Порт 1081 в WAN не открывать.
- Проверка: на устройстве, попавшем под редирект, `curl https://ifconfig.me` без настройки прокси должен вернуть IP VPS.

## 9) Проверка и доступ из LAN

На роутере (если нет curl: `opkg install curl`):

```sh
curl --socks5-hostname 127.0.0.1:1080 https://ifconfig.me   # должен вернуть IP VPS
```

Опционально — открыть порты прокси для LAN (листенер уже на `0.0.0.0`):

```sh
uci add firewall rule
uci set firewall.@rule[-1].name='Allow-Naive-LAN'
uci set firewall.@rule[-1].src='lan'
uci set firewall.@rule[-1].proto='tcp'
uci set firewall.@rule[-1].dest_port='1080 8080'
uci set firewall.@rule[-1].target='ACCEPT'
uci commit firewall
/etc/init.d/firewall restart
```

## 10) OpenWrt: обновление клиента

Скачайте и распакуйте новый архив (как в п. 5), затем:

```sh
/etc/init.d/naive stop
cp "naiveproxy-${VER}-openwrt-${ARCH}/naive" /usr/bin/naive
chmod +x /usr/bin/naive
/etc/init.d/naive start
```

## Ссылки

- [NaiveProxy](https://github.com/klzgrad/naiveproxy) — клиент, README с примерами Caddyfile и config.json.
- [forwardproxy (naive)](https://github.com/klzgrad/forwardproxy/tree/naive) — серверный плагин, синтаксис `forward_proxy`.
- [OpenWrt support status](https://github.com/klzgrad/naiveproxy/wiki/OpenWrt-Support) — какие архитектуры поддерживаются.
- [Run Caddy as a daemon](https://github.com/klzgrad/naiveproxy/wiki/Run-Caddy-as-a-daemon) — systemd-юнит с отдельным пользователем.
