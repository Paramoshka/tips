# NaiveProxy: server (Caddy) + client on OpenWrt

Goal: run a NaiveProxy server on a VPS (systemd) and a client on OpenWrt (procd): install, configs, autostart, updates.

Requirements:
- A VPS (Debian/Ubuntu) and a domain with an A record pointing to the server IP. Ports 80/443 open (80 is needed for the ACME certificate).
- OpenWrt on a supported architecture: [support table](https://github.com/klzgrad/naiveproxy/wiki/OpenWrt-Support). Big-endian MIPS (ath79 etc.) is not supported.

> Versions in this example are current as of 12.2026. Latest releases: [forwardproxy](https://github.com/klzgrad/forwardproxy/releases/latest) (server), [naiveproxy](https://github.com/klzgrad/naiveproxy/releases/latest) (client). Always keep the client up to date — its TLS signatures must match Chrome.

## 1) Server: install Caddy

The server is Caddy with the naive fork of forwardproxy (a padding layer on top of HTTP/2 CONNECT).

```sh
VER="v2.11.7-naive2"   # see releases/latest
mkdir -p ~/naiveproxy-build && cd ~/naiveproxy-build
curl -fL --retry 3 -o caddy-forwardproxy-naive.tar.xz \
  "https://github.com/klzgrad/forwardproxy/releases/download/${VER}/caddy-forwardproxy-naive.tar.xz"
tar -xJf caddy-forwardproxy-naive.tar.xz

sudo install -d /opt/naiveproxy/bin
sudo install -m755 caddy-forwardproxy-naive/caddy /opt/naiveproxy/bin/caddy
/opt/naiveproxy/bin/caddy version
```

## 2) Server: Caddyfile

`/opt/naiveproxy/Caddyfile` (replace the domain, email, user/pass; generate a password with `openssl rand -base64 16`):

```
{
  order forward_proxy before file_server
  log {
    exclude http.log.error   # avoid logging user activity and error noise (http2: stream closed etc.)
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

- `:443` must appear first in the address list.
- Caddy obtains the certificate automatically (needs the domain A record and open port 80).
- `probe_resistance` + `basic_auth`: without valid credentials the server looks like a regular website (active-probing defense).
- Masquerade site — put something into `/var/www/html`:

```sh
sudo mkdir -p /var/www/html
echo '<h1>It works</h1>' | sudo tee /var/www/html/index.html
```

## 3) Server: systemd and autostart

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

- Apply config changes without downtime: `sudo systemctl reload naiveproxy`.
- The unit above runs as root. For a dedicated user with `AmbientCapabilities=CAP_NET_BIND_SERVICE` see the [wiki](https://github.com/klzgrad/naiveproxy/wiki/Run-Caddy-as-a-daemon).

## 4) Server: update

```sh
VER="v2.11.7-naive2"   # new version from releases/latest
cd ~/naiveproxy-build
curl -fL --retry 3 -o caddy-forwardproxy-naive.tar.xz \
  "https://github.com/klzgrad/forwardproxy/releases/download/${VER}/caddy-forwardproxy-naive.tar.xz"
tar -xJf caddy-forwardproxy-naive.tar.xz

sudo systemctl stop naiveproxy   # a running binary cannot be overwritten (ETXTBSY)
sudo install -m755 caddy-forwardproxy-naive/caddy /opt/naiveproxy/bin/caddy
sudo systemctl start naiveproxy
```

Config and certificates are not touched.

## 5) OpenWrt: install the client

```sh
. /etc/openwrt_release; echo "$DISTRIB_ARCH"   # e.g. x86_64

VER="v154.0.8037.49-5"
ARCH="x86_64"   # your architecture from DISTRIB_ARCH
cd /tmp
wget -O naive.tar.xz \
  "https://github.com/klzgrad/naiveproxy/releases/download/${VER}/naiveproxy-${VER}-openwrt-${ARCH}.tar.xz"

opkg update && opkg install tar xz-utils   # busybox tar may not support xz
tar -xJf naive.tar.xz
cp "naiveproxy-${VER}-openwrt-${ARCH}/naive" /usr/bin/naive
chmod +x /usr/bin/naive
mkdir -p /etc/naive
```

> Some targets also have `-static` builds — use them if the dynamic one fails to start. OpenWrt builds use musl and will not run on a glibc distro (use the `linux-x64` etc. archive there).

## 6) OpenWrt: client config

`/etc/naive/config.json` — same user/pass/domain as in the Caddyfile:

```json
{
  "listen": ["socks://127.0.0.1:1080", "http://127.0.0.1:8080"],
  "proxy": "https://user:pass@example.com",
  "log": ""
}
```

- `quic://user:pass@example.com` instead of `https://` if UDP/443 works better (HTTP/3).
- Proxy for LAN devices: `socks://0.0.0.0:1080` + the firewall rule from step 9. Local listeners have no authentication — never expose them to WAN.
- Transparent mode for the whole LAN without configuring a proxy on each device — `redir://0.0.0.0:1081` (step 8).

## 7) OpenWrt: procd and autostart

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

## 8) Transparent mode (redir)

The `redir` listener accepts TCP connections redirected by a `redirect to :1081` rule (the iptables `REDIRECT --to-ports` equivalent) and recovers the original destination from conntrack. No authentication — LAN only. Add it to `/etc/naive/config.json`:

```json
{
  "listen": ["socks://127.0.0.1:1080", "redir://0.0.0.0:1081"],
  "proxy": "https://user:pass@example.com",
  "log": ""
}
```

Two variants for which traffic gets redirected.

### A. Selective, by mark (pbr)

Traffic is marked (by pbr policies matching IP/MAC/domain, or by your own rules) and the redirect only catches marked packets. This way part of the traffic goes through naive while the rest goes direct or into another tunnel.

`/etc/naiveproxy/pbr-redirect.nft` — bare rules, fw4 inserts them into its own table:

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

The `ip daddr != 192.168.1.0/24` line (your LAN) is essential protection: otherwise marked traffic to the router and LAN hosts also goes into naive, and the server-side forwardproxy denies private networks by default (`10/8`, `127/8`, `172.16/12`, `192.168/16`) — the device would lose access to router management and the local network. An alternative is a pbr policy that excludes local destinations.

Include in `/etc/config/firewall` — the rule lands at the top of the `dstnat` chain of table `inet fw4`, before fw4's own rules:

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
nft list chain inet fw4 dstnat   # the rule should be first
```

About the marks:
- `0x00ff0000` is the pbr mask (`option fw_mask` in `/etc/config/pbr`), `0x00020000` is the mark of the interface selected by the pbr policy. Find your interface marks in pbr's nft rules (`nft list table inet fw4`, file `/usr/share/nftables.d/ruleset-post/30-pbr.nft`); uplink/wan defaults to `0x00010000` (`option uplink_mark`).
- Without pbr you can mark traffic yourself — add a marking rule to the same include file before the redirect, e.g. by device IP:

```
iifname "br-lan" ip saddr 192.168.1.50 meta mark set (meta mark & 0xff00ffff) | 0x00020000
```

- Client DNS stays normal (the router's dnsmasq); for domain policies pbr populates nft sets via dnsmasq itself. The built-in `redir` DNS resolver (artificial IPs from `100.64.0.0/10`, `--resolver-range`) is only needed if you also redirect UDP/53 to 1081; its records are not persisted — after a naive restart clients may have stale DNS caches.

### B. Blanket redirect of all LAN traffic (no marks)

Simpler, but redirects all TCP from LAN. On fw4 (22.03+) first `opkg install iptables-nft`:

```sh
cat > /etc/naive-redir.sh <<'SH'
SRV_IP="203.0.113.10"      # VPS IP
LAN_NET="192.168.1.0/24"   # your LAN
LAN_IF="br-lan"
PORT=1081

# -C || -A: rules are not duplicated on firewall restarts
r() { iptables -t nat -C "$@" 2>/dev/null || iptables -t nat -A "$@"; }
r PREROUTING -i "$LAN_IF" -d "$SRV_IP" -j RETURN   # direct to the server, no loop
r PREROUTING -i "$LAN_IF" -p udp --dport 53 -j REDIRECT --to-ports "$PORT"
r PREROUTING -i "$LAN_IF" -d "$LAN_NET" -j RETURN  # leave LAN -> LAN/router alone
r PREROUTING -i "$LAN_IF" -p tcp -j REDIRECT --to-ports "$PORT"
SH

# run once:
uci add firewall include
uci set firewall.@include[-1].type='script'
uci set firewall.@include[-1].path='/etc/naive-redir.sh'
uci commit firewall
/etc/init.d/firewall restart
```

On fw3 (21.02) put the same lines into `/etc/firewall.user` instead of an include.

Note: the udp/53 redirect also intercepts queries to the router's dnsmasq — local names (`router.lan`, DHCP hosts) will not resolve and dnsmasq filters are bypassed. That is the price of remote resolution; if you need local DNS, add a RETURN for udp/53 to the router's address before it (those queries then go the normal way, outside the proxy).

Notes (both variants):
- IPv4 only. The router's own traffic (OUTPUT chain) is not redirected — see USAGE.txt for examples.
- redirect makes packets addressed to the router itself, so they pass through INPUT, not FORWARD: accepted from LAN (default input ACCEPT), dropped from WAN. Never expose port 1081 to WAN.
- Verify: on a device covered by the redirect, `curl https://ifconfig.me` with no proxy configured should return the VPS IP.

## 9) Verify and allow LAN access

On the router (if curl is missing: `opkg install curl`):

```sh
curl --socks5-hostname 127.0.0.1:1080 https://ifconfig.me   # should return the VPS IP
```

Optional — open the proxy ports for LAN (listener already on `0.0.0.0`):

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

## 10) OpenWrt: update the client

Download and extract the new archive (as in step 5), then:

```sh
/etc/init.d/naive stop
cp "naiveproxy-${VER}-openwrt-${ARCH}/naive" /usr/bin/naive
chmod +x /usr/bin/naive
/etc/init.d/naive start
```

## Links

- [NaiveProxy](https://github.com/klzgrad/naiveproxy) — client, README with Caddyfile and config.json examples.
- [forwardproxy (naive)](https://github.com/klzgrad/forwardproxy/tree/naive) — server plugin, `forward_proxy` syntax.
- [OpenWrt support status](https://github.com/klzgrad/naiveproxy/wiki/OpenWrt-Support) — supported architectures.
- [Run Caddy as a daemon](https://github.com/klzgrad/naiveproxy/wiki/Run-Caddy-as-a-daemon) — systemd unit with a dedicated user.
