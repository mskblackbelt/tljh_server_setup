# DMZ reverse proxy (nginx)

Public HTTPS reaches each hub like this: the campus gateway (which ends public TLS) → our nginx proxy on a RedHat (RHEL 8) VM in the DMZ → the hub's TLJH on port 443. nginx picks the hub by hostname, so one proxy can serve several hubs.

## Files

| Repo file | On the proxy |
| --- | --- |
| [`config/nginx/nginx.conf.example`](../config/nginx/nginx.conf.example) | `/etc/nginx/nginx.conf`, once filled in |
| [`config/nginx/jupyterhub_proxy.conf`](../config/nginx/jupyterhub_proxy.conf) | `/etc/nginx/jupyterhub_proxy.conf` (headers and timeouts, included by each hub) |

`nginx.conf.example` sets up one hub (`hub1.example.edu`, backend `HUB1_IP`) and has a commented-out second hub. Copy it to `config/nginx/local/nginx.conf` and fill in the real hostnames and IP addresses there. `config/nginx/local/` is gitignored, so real addresses and site notes (such as a rollout plan) stay out of the repo.

Syntax checked with `nginx -t` on nginx 1.24. Nothing version-specific is used.

## 1. Ask the network team

1. Each hub's public hostname resolves to the **gateway**, not to the proxy VM.
2. The gateway forwards each hostname to the proxy on 443 and **keeps the original `Host` header** (ideally SNI too). Routing by name depends on it.
3. The internal ACL allows proxy → each hub on TCP 443.

Fallback if the gateway can't keep `Host`: have it send the extra hub to a different proxy port, for example 8443. Use `listen 8443 ssl;` in that hub's block, then `sudo firewall-cmd --permanent --add-port=8443/tcp && sudo firewall-cmd --reload`. Check `semanage port -l | grep http_port_t`; if 8443 isn't listed, add it with `sudo semanage port -a -t http_port_t -p tcp 8443`.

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

From the proxy (skips the gateway):

```bash
curl -kI --resolve hub1.example.edu:443:127.0.0.1 https://hub1.example.edu/hub/login
curl -kI https://<HUB1_IP>/hub/login                       # hub reachable (ACL open)
```

From off campus: log in, start a kernel and run a cell (confirms WebSockets), then leave a terminal idle for more than 2 minutes. Logs: `/var/log/nginx/error.log`. SELinux denials: `sudo ausearch -m avc -ts recent`.

## Adding a hub

Uncomment the second `upstream` line and `server` block in your local `nginx.conf` and fill them in, add the hostname to the proxy certificate's SANs (step 3), ask the network team for steps 1.1–1.3 for the new name, set up HTTPS on the hub (step 2), then apply and test (steps 4–5).

## Changes vs. the old single-server config

The old setup (until 2026) had one `server` block with a hard-coded `Host` and an `/etc/nginx/proxy.conf`, which is no longer used.

- `server_name` routing plus a `default_server` that drops unknown hosts.
- `Host $host` instead of a hard-coded name.
- `Connection` uses the `$connection_upgrade` map from the JupyterHub docs.
- `proxy_read_timeout` goes from 90 s to 1 h, so idle kernel and terminal sockets aren't cut.
- `client_max_body_size` goes from 20m to 100m.
- **Fixed a latent bug.** The old `location` set its own `proxy_set_header` lines, so nginx ignored all of `proxy.conf`'s headers, including X-Real-IP and X-Forwarded-For. nginx inherits `proxy_set_header` only when the current level defines none.
- Dropped the buffer tuning (`proxy_buffers`, `proxy_busy_buffers_size`, `proxy_temp_file_write_size`, `proxy_buffer_size`, `client_body_buffer_size`) and set `proxy_buffering off` instead, so responses stream straight through. nginx's defaults cover the rest: response headers still fit `proxy_buffer_size`'s default, and uploads bigger than `client_body_buffer_size` go to a temporary file.
- Dropped the copies of `origin`, `Sec-WebSocket-*` and `X-Forwarded-User` (Authorization). nginx passes client headers through by default, so copying `Authorization` was redundant.

## First-time proxy setup (done once)

- Install and start nginx: `sudo dnf install nginx`, then `sudo systemctl enable --now nginx` (check with `curl localhost`).
- SELinux: nginx must be allowed to connect out to the hubs. The setting that matters is `sudo setsebool -P httpd_can_network_connect on`. After copying certificates in, run `sudo restorecon -v <files>` so nginx can read them.
- Our proxy's local SELinux settings were originally applied with the `semanage import` below (an export of its customizations). The `-D` lines first delete all existing local customizations, so don't re-run it on a VM that has others.

```bash
semanage import <<EOF
boolean -D
login -D
interface -D
user -D
port -D
node -D
fcontext -D
module -D
ibendport -D
ibpkey -D
permissive -D
boolean -m -1 httpd_can_network_connect
boolean -m -1 httpd_can_network_relay
boolean -m -1 httpd_graceful_shutdown
boolean -m -1 httpd_read_user_content
boolean -m -1 nis_enabled
boolean -m -1 virt_sandbox_use_all_caps
boolean -m -1 virt_use_nfs
EOF
```

Guide used at the time: <https://www.redhat.com/sysadmin/setting-reverse-proxies-nginx>.

## Background: ICIT's request

The DMZ layout comes from ICIT's original request:

> Our gateway server in the DMZ will be handling the initial traffic requests and will be the initial HTTPS component of the routing. The gateway is built to communicate with other servers on the DMZ, so we'll be setting up a virtual server in the DMZ for you. That server will be managed by you and you'll need to install and configure a load balancer/rev. proxy (e.g. nginx/traefik/apache) to accept traffic from the gateway and proxy on to your lab system.
>
> The communication on the DMZ should be encrypted, so you'll need to generate a self-signed cert to install on whatever reverse proxy you intend to use. The communication between your DMZ virtual server and the lab machine should also be encrypted, so you'll need a self-signed cert or a Let's Encrypt cert on the lab machine and configure Traefik to use it.
>
> For the public address, we need a hostname to apply to this service (somehostname.hunter.cuny.edu) - do you have something in mind?
>
> Also, the communication between the DMZ virtual server and your lab machine is normally blocked and will need to be enabled. What we'll need to know is what port you need to connect to on the lab machine. If you configure Traefik with the SSL cert by following the TLJH guide, then that would be 443. But if you change it to something else, we'll need to know that. Just confirm when you have decided and the traffic can be enabled between the two systems.
>
> We'll let you know as soon as the virtual server is ready for you, along with the credentials to access it.
>
> Thank you,

## Sources

[JupyterHub reverse-proxy docs](https://jupyterhub.readthedocs.io/en/latest/howto/configuration/config-proxy.html), [TLJH Enable HTTPS](https://tljh.jupyter.org/en/latest/howto/admin/https.html), [nginx proxy module](https://nginx.org/en/docs/http/ngx_http_proxy_module.html), [nginx server_name](https://nginx.org/en/docs/http/server_names.html), [nginx WebSocket proxying](https://nginx.org/en/docs/http/websocket.html).
