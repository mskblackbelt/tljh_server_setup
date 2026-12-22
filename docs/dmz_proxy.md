# DMZ reverse proxy (nginx)

Public HTTPS reaches each hub like this: the campus gateway (which ends public TLS) → our nginx proxy on a RedHat (RHEL 8) VM in the DMZ → the hub's TLJH on port 443. nginx picks the hub by hostname, so one proxy can serve several hubs.

## Files

| Repo file | On the proxy |
| --- | --- |
| [`config/nginx/nginx.conf.example`](../config/nginx/nginx.conf.example) | `/etc/nginx/nginx.conf`, once filled in |
| [`config/nginx/jupyterhub_proxy.conf`](../config/nginx/jupyterhub_proxy.conf) | `/etc/nginx/jupyterhub_proxy.conf` (headers and timeouts, included by each hub) |

`nginx.conf.example` sets up one hub (`hub1.example.edu`, backend `HUB1_IP`) and has a commented-out second hub. Copy it to `config/nginx/local/nginx.conf` and fill in the real hostnames and IP addresses there. `config/nginx/local/` is gitignored, so real addresses and site notes (such as a rollout plan) stay out of the repo.

Syntax checked with `nginx -t` on nginx 1.24. Nothing version-specific is used.

The campus network team (ICIT) set the layout: their gateway takes public traffic, we manage the proxy VM, and every hop is encrypted (self-signed certificates are fine behind the gateway). Traffic from the proxy to a hub is blocked until they open it.

**Known limitation:** the hubs' public names don't resolve while connected to the campus VPN (GlobalProtect). Few hub users have VPN access, so this is accepted.

## First-time proxy setup

Only for a new proxy VM:

```bash
sudo dnf install nginx
sudo systemctl enable --now nginx                    # check with: curl localhost
sudo setsebool -P httpd_can_network_connect on       # SELinux: let nginx connect out to the hubs
```

## 1. What the network team has to set up

1. Each hub's public hostname resolves to the **gateway**, not to the proxy VM.
2. The gateway forwards each hostname to the proxy on 443 and **keeps the original `Host` header** (ideally SNI too). Routing by name depends on it.
3. The internal ACL allows proxy → each hub on TCP 443.

If the gateway can't keep `Host` for a hub, have it send that hub to another proxy port instead (`listen 8443 ssl;` in its block), and open that port in `firewalld` and SELinux (`http_port_t`).

## 2. HTTPS on each hub (TLJH)

```bash
HUB=hub1.example.edu
sudo openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
  -subj "/CN=$HUB" -addext "subjectAltName=DNS:$HUB" \
  -keyout /etc/ssl/private/hub.key -out /etc/ssl/certs/hub.crt
sudo tljh-config set https.enabled true
sudo tljh-config set https.tls.key /etc/ssl/private/hub.key
sudo tljh-config set https.tls.cert /etc/ssl/certs/hub.crt
sudo tljh-config reload proxy
```

If `ufw` is on: `sudo ufw allow from <PROXY_IP> to any port 443 proto tcp`.

## 3. Proxy certificate (gateway → proxy hop)

One self-signed certificate with every hub's hostname as a SAN:

```bash
sudo openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
  -subj "/CN=hub1.example.edu" \
  -addext "subjectAltName=DNS:hub1.example.edu,DNS:hub2.example.edu" \
  -keyout /etc/pki/tls/private/jupyter-dmz.key -out /etc/pki/tls/certs/jupyter-dmz.crt
sudo chmod 600 /etc/pki/tls/private/jupyter-dmz.key
sudo restorecon -v /etc/pki/tls/certs/jupyter-dmz.crt /etc/pki/tls/private/jupyter-dmz.key
```

If the gateway pins an existing certificate, keep that one for its hub and add a separate certificate for the new hub.

## 4. Apply on the proxy

```bash
sudo cp -a /etc/nginx /etc/nginx.bak-$(date +%F)          # backup
# copy in config/nginx/local/nginx.conf as nginx.conf, and jupyterhub_proxy.conf
getsebool httpd_can_network_connect                        # expect: on (see "First-time proxy setup")
sudo firewall-cmd --list-services                          # expect https; no change needed for 443
sudo nginx -t && sudo systemctl reload nginx               # reload only if -t passes
```

Rollback: `sudo rm -rf /etc/nginx && sudo cp -a /etc/nginx.bak-<date> /etc/nginx && sudo systemctl reload nginx`.

## 5. Test

From the proxy (skips the gateway). Both should print 200:

```bash
curl -sk -o /dev/null -w '%{http_code}\n' --resolve hub1.example.edu:443:127.0.0.1 https://hub1.example.edu/hub/login
curl -sk -o /dev/null -w '%{http_code}\n' https://<HUB1_IP>/hub/login      # hub reachable (ACL open)
```

(With `curl -I`, the hub answers 405, because the login page doesn't accept HEAD requests.)

From off campus: log in, start a kernel and run a cell (confirms WebSockets), then leave a terminal idle for more than 2 minutes. Logs: `/var/log/nginx/error.log`. SELinux denials: `sudo ausearch -m avc -ts recent`.

## 6. Login rate limit and client addresses

`nginx.conf` limits **POSTs** to `/hub/login` and `/hub/signup`, per client address: 30 a minute sustained, with the first 60 let through at once (`burst=60 nodelay`). Anything over that gets HTTP **429** and an `[error] ... limiting requests ... zone "hub_login"` line in `error.log`. Page loads, kernels, WebSockets and the API are not counted. The limit is generous on purpose: a class of about 50 can log in at the same moment from one campus NAT address. It slows password guessing across many usernames; NativeAuthenticator's per-username lockout still works behind it.

**Client addresses.** The campus gateway ends TLS and opens its own connection to the proxy. As of December 2026, nginx sees the gateway's address for every outside visitor, and the gateway sends no X-Forwarded-For header. So everyone shares one bucket, and a guessing script off campus could use up a class's logins. We have asked the network team to add X-Forwarded-For. If shared logins cause trouble before then, loosen the limit or comment out the `limit_req` line.

To see what arrives, on the proxy:

```bash
# Who nginx thinks the clients are ($remote_addr, first field)
sudo awk '{print $1}' /var/log/nginx/access_log | sort | uniq -c | sort -rn | head
# What the gateway passes along in X-Forwarded-For
sudo grep -o 'xff:"[^"]*"' /var/log/nginx/access_log | sort | uniq -c | sort -rn | head
```

Once real client addresses show up in `xff:`, uncomment the `set_real_ip_from` / `real_ip_header` / `real_ip_recursive` lines in your local `nginx.conf` and put the gateway's address or subnet in `set_real_ip_from` (ask the network team for the full range if the gateway has several). nginx then uses the last address in X-Forwarded-For that isn't the gateway, for the rate limit, the access log and the `X-Real-IP` header sent to the hub. Never trust a wider range than the gateway's: anyone who can reach the proxy from a trusted address could then pick their own address.

After a change: `sudo nginx -t && sudo systemctl reload nginx`, then run the first command again. RHEL's nginx package includes the realip module; confirm with `nginx -V 2>&1 | grep -o http_realip_module`.

To test the limit from the proxy (about 9 of 70 should come back 429; wait a few minutes afterwards for the bucket to drain, since these come from the proxy's own address):

```bash
for i in $(seq 70); do curl -sk -o /dev/null -w '%{http_code}\n' -X POST \
  --resolve hub1.example.edu:443:127.0.0.1 https://hub1.example.edu/hub/login; done | sort | uniq -c
```

To change the numbers, edit `rate=` on `limit_req_zone` and `burst=` on `limit_req`. If a class does hit it, students see a plain 429 page; waiting a minute and trying again works.

## Adding a hub

Uncomment the second `upstream` line and `server` block in your local `nginx.conf` and fill them in, add the hostname to the proxy certificate's SANs (step 3), ask the network team for the three points in step 1 for the new name, set up HTTPS on the hub (step 2), then apply and test (steps 4–5). The login rate limit covers every hub automatically.

## Sources

[JupyterHub reverse-proxy docs](https://jupyterhub.readthedocs.io/en/latest/howto/configuration/config-proxy.html), [TLJH Enable HTTPS](https://tljh.jupyter.org/en/latest/howto/admin/https.html), [nginx proxy module](https://nginx.org/en/docs/http/ngx_http_proxy_module.html), [nginx server_name](https://nginx.org/en/docs/http/server_names.html), [nginx WebSocket proxying](https://nginx.org/en/docs/http/websocket.html), [nginx limit_req](https://nginx.org/en/docs/http/ngx_http_limit_req_module.html), [nginx realip](https://nginx.org/en/docs/http/ngx_http_realip_module.html).
