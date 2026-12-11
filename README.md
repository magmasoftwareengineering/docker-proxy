# docker-proxy

Local-dev reverse proxy. Listens on `:80` + `:443` and routes by `Host:` header
to per-project Docker containers that share the `caddy-proxy` external network.

## Why

Multiple local projects all want `https://*` on port 443 without juggling
host port allocations or fighting macOS's lack of port mapping in `/etc/hosts`.
A single Caddy container fronts everything; each project's web service drops
its host-port binding and joins the shared network instead.

Bonus: app-generated URLs no longer carry `:8445` or similar dev-only ports,
which keeps email templates / asset URLs / iframe sources working consistently
between local and prod.

## First-time setup

```bash
git clone https://github.com/magmasoftwareengineering/docker-proxy.git
cd docker-proxy

# The tracked docker-compose.yml publishes no ports; the host-specific
# override does. Copy the template and adjust it for this machine.
cp docker-compose.override.yml.dist docker-compose.override.yml
docker compose up -d

# Wait ~5 seconds for Caddy to generate its local root CA, then install it
# into the host trust store. The helper auto-detects the host OS
# (macOS / Linux; Windows is untested) and is SHA-1 idempotent, so safe to
# re-run after rebuilds; it'll no-op when the cert hasn't changed.
./bin/copy-ca-cert
```

The CA persists in the `caddy_data/` directory so the trust survives
container rebuilds, and the script's SHA-1 dedup keeps the keychain clean.

### Deployment-specific files: `host.local/`

Anything that describes one particular deployment, rather than the project,
lives in `host.local/` at the repo root, which is gitignored. Tracked templates
sit in `host.local.example/` with the same layout:

```bash
cp -R host.local.example host.local
```

`host.local/manifest` lists the gitignored files (site blocks, global options)
a host needs before it can serve, in the form `<phase> <path> <mode> <owner>`,
so deployment tooling can copy them from a host that already serves the stack.

### Who can reach it: this machine only, by default

The template publishes the ports on `127.0.0.1`, so only this machine can reach
your dev sites. On a host that serves other machines, such as a staging box or
a node reached over a tailnet, publish on every interface instead, in
`docker-compose.override.yml`:

```yaml
services:
  caddy:
    ports:
      - '80:80'
      - '443:443'
```

Then `docker compose up -d` to recreate the container. Don't do this on a laptop:
anyone on the same Wi-Fi could reach every site behind the proxy by sending the
right `Host:` header. On Linux, Docker's published ports also bypass firewalls such
as ufw.

## Topology: one Caddy CA per node

Run `docker-proxy` on more than one machine (e.g. a laptop for work projects and
a Mac Mini hosting shared services (a Composer mirror, etc.) reachable over a
[Tailscale](https://tailscale.com/) tailnet) and you have **one Caddy CA per
node**. Nodes don't trust each other's certificates by default, so anything
crossing the tailnet (a browser, or Composer resolving a mirror behind the other
node's proxy) fails with `unable to get local issuer certificate` until you
install the peer's root.

```
Tailnet:  [ Mini: Caddy CA_A -> mirror ]  <- laptop trusts CA_A -  [ Laptop: Caddy CA_B -> projects ]
```

Trust is per-pair and directional: install only the roots you actually need.

For the whole picture (which TLS mode serves which name, and how a Composer
mirror fits) see [docs/topology.md](docs/topology.md).
The next section is the mechanism.

## Trusting a remote proxy's CA from another Mac

Each Caddy instance mints its **own** unique local CA, so a second machine,
even one with this repo checked out and running its own proxy, won't trust the
certificates a *different* host's proxy serves. To browse another box's hosted
sites (e.g. across a Tailnet) without warnings, install that box's root CA into
this Mac's trust store with:

```bash
# Run ON the Mac that needs the trust; pulls the CA from the source host.
./bin/copy-ca-cert-from user@proxyhost.tailnet-name.ts.net
# or, with an ~/.ssh/config alias:
./bin/copy-ca-cert-from proxyhost
```

It SSHes to the source, reads the root CA out of its running `caddy-proxy`
container (`docker exec caddy-proxy cat …`), and installs it into this machine's
System keychain as a trusted root. Only the root CA travels, never a private
key. SHA-1 idempotent, so re-runs are a no-op once trusted. macOS-only target.

**Run it from a Terminal in the logged-in desktop session, not over SSH into
this Mac.** Installing a System-keychain trusted root is gated by the macOS
authorisation dialog, and that dialog is only shown to a process inside the
console/desktop session. Over SSH the request is denied outright, with a bare
`NO (-60005)` or *"authorization was denied since no user interaction was
possible"*, and there is no shell-only bypass on current macOS (even flipping
the authorization DB needs the same agent). Fetching the cert over SSH is fine;
it's only the local keychain write that needs the desktop session. Quick check:
`$SSH_TTY` is empty in a desktop Terminal, non-empty over SSH.

The source host just needs its `caddy-proxy` container running and to be SSH
reachable with an account that can run `docker`. Override the container name or
in-container cert path with `--container` / `--cert-path` if they differ.

## Trusting the proxy CA inside dev containers (Composer, PHP)

The host-side trust above covers browsers and the Homebrew OpenSSL bundle, but a
dev **container** that talks to a proxied service over TLS (e.g. a self-hosted
Composer/Packagist mirror served *through* this proxy) has its own trust store
(Debian's `ca-certificates`) which doesn't include Caddy's local root. Composer
or PHP inside the container then fails with `unable to get local issuer
certificate`.

`copy-ca-cert-from --homebrew` already appends the proxy root to the Homebrew CA
bundle (`/opt/homebrew/etc/ca-certificates/cert.pem`, a full
Mozilla-plus-proxy-root bundle). Mount that bundle into the container and point
tools at it. Lightest option (one env var, no rebuild), in the project's
**gitignored** `docker-compose.override.yml`:

```yaml
services:
  php:
    environment:
      SSL_CERT_FILE: /opt/homebrew/etc/ca-certificates/cert.pem
    volumes:
      - /opt/homebrew/etc/ca-certificates:/opt/homebrew/etc/ca-certificates:ro
```

OpenSSL honours `SSL_CERT_FILE` as its default CA file (all SAPIs), and
Composer's `composer/ca-bundle` checks `SSL_CERT_FILE` *first*, so Composer and
any PHP `curl`/`openssl` TLS trust the proxy CA with no `update-ca-certificates`,
no image rebuild, and nothing in the tracked repo (the override is gitignored).
The bundle is complete, so public hosts and proxied hosts both verify. An env
change needs a container **recreate** (`docker compose up -d <svc>`), not just a
restart.

Two alternatives:

- **System trust store (universal, also fixes container `curl`/`git`):** mount
  the single proxy **root** (`caddy_data/caddy/pki/authorities/local/root.crt`,
  *not* the ~200-cert bundle) to `/usr/local/share/ca-certificates/proxy-ca.crt`
  and run `update-ca-certificates` at container start or build.
  `bin/copy-ca-cert --os linux` performs exactly this dance on a Linux host.
- **PHP-only:** a mounted `conf.d/*.ini` setting `openssl.cafile` → the bundle.

Gotchas:

- Use `SSL_CERT_FILE` / `openssl.cafile` (a combined bundle **file**), never
  `openssl.capath`: OpenSSL 3.6's hashed-directory lookup won't match Caddy's
  root by name even with a correct `subject_hash` symlink (see the
  `copy-ca-cert-from` header), and `/usr/local/share/ca-certificates/` isn't a
  capath dir anyway; that's `/etc/ssl/certs/`, rebuilt by
  `update-ca-certificates`.
- Never point `cafile`/`SSL_CERT_FILE` at the lone `root.crt`: it replaces the
  default store and drops the Mozilla roots, breaking TLS to public hosts.

## Tailscale certs for `*.ts.net` sites

The CA-distribution dance above (`copy-ca-cert`, bundle mounts) is the answer
when a **local** name is served with `tls internal`. But for a service exposed
on a **`*.ts.net`** name and reached **over the tailnet** (e.g. a self-hosted
Composer/Packagist mirror that other nodes' CI containers pull from), it's the
wrong tool: you'd have to install this node's Caddy root into every peer host
*and* every ephemeral CI container's trust store, and re-do it on each yearly
root rotation.

Tailscale issues **real, publicly-trusted Let's Encrypt certs** for `ts.net`
names. Point Caddy at one of those instead of `tls internal` and the site
verifies everywhere against the standard CA bundle: **zero root
distribution**. This is the preferred approach for any tailnet-reached
upstream.

**Prerequisite:** enable HTTPS certificates for the tailnet once, in the
Tailscale admin console (DNS → *Enable HTTPS…*; requires MagicDNS). Without it
`tailscale cert` won't issue.

**Site block**: reference the fetched files instead of `tls internal`:

```caddy
myservice.tailnet-name.ts.net {
    tls /etc/caddy/tailscale-certs/myservice.tailnet-name.ts.net.crt /etc/caddy/tailscale-certs/myservice.tailnet-name.ts.net.key
    reverse_proxy myservice:80 {
        header_up Host {http.request.host}
    }
}
```

The cert/key live in `tailscale-certs/` at the project root (gitignored, as they
include a private key). That dir is already inside the container's
`./:/etc/caddy` bind mount, so no extra volume or container recreate is needed,
just a graceful reload.

**Fetch / renew** with the helper:

```bash
./bin/tailscale-cert
```

It auto-discovers which `ts.net` domains to manage by scanning the
`tls .../tailscale-certs/<domain>.crt` directives in `sites/*.caddy`, so it's
zero-config per host and **no-ops on boxes with no ts.net sites**. It:

- fetches cert + key in a single `tailscale cert` call, splitting the PEM
  stream with `awk`. The macOS Tailscale CLI is **sandboxed** and can't write
  cert files to arbitrary paths, but it *can* stream to stdout (`-`), which the
  (non-sandboxed) shell captures; the private key goes straight to its file,
  never through a shell variable or the terminal;
- passes `--min-validity 720h`, forcing a re-issue whenever the cached cert has
  under 30 days left (so it self-heals rather than waiting to expire);
- runs under `umask 077`, so `tailscale-certs/` is created `0700` and the key
  is never world-readable, not even briefly while it is being written;
- validates the fetched cert/key before promoting them (a failed fetch leaves
  the existing good files untouched and exits non-zero);
- reloads Caddy **only if the cert actually changed**, using
  `caddy reload --force`: a plain reload is a no-op when the Caddyfile is
  unchanged, and a renewal changes only the cert file behind it, so without
  `--force` the renewed cert would sit on disk unserved.

### Daily renewal via a LaunchAgent

`tailscale cert` doesn't renew on its own, so schedule the helper. On macOS use
a **LaunchAgent** (runs in the logged-in user session, needed because the
sandboxed Tailscale CLI is only reachable there; a root LaunchDaemon can't see
it). Create
`~/Library/LaunchAgents/com.example.docker-proxy.tailscale-cert.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.example.docker-proxy.tailscale-cert</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Users/you/Developer/workspace/docker-proxy/bin/tailscale-cert</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key><integer>4</integer>
        <key>Minute</key><integer>30</integer>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/Users/you/Library/Logs/docker-proxy-tailscale-cert.log</string>
    <key>StandardErrorPath</key>
    <string>/Users/you/Library/Logs/docker-proxy-tailscale-cert.log</string>
</dict>
</plist>
```

Adjust the two `/Users/you/…` paths for the box. Load it (idempotent:
`bootout` first so re-running picks up edits):

```bash
PLIST=~/Library/LaunchAgents/com.example.docker-proxy.tailscale-cert.plist
plutil -lint "$PLIST"                                   # sanity-check the XML
launchctl bootout   gui/$(id -u) "$PLIST" 2>/dev/null || true
launchctl bootstrap gui/$(id -u) "$PLIST"
launchctl list | grep tailscale-cert                    # LastExitStatus should be 0
```

`RunAtLoad` fires it once on load; thereafter it runs daily at 04:30 and logs to
`~/Library/Logs/docker-proxy-tailscale-cert.log`. Verify the served cert is the
Let's Encrypt one (not `Caddy Local Authority`) from any machine:

```bash
echo | openssl s_client -connect myservice.tailnet-name.ts.net:443 \
    -servername myservice.tailnet-name.ts.net 2>/dev/null \
  | openssl x509 -noout -issuer -dates
```

## Cloudflare DNS-01 certs for real domains on tailnet-only hosts

The two approaches above cover a **local** name (`tls internal` + CA
distribution) and a **`*.ts.net`** name (Tailscale-issued Let's Encrypt). Neither
covers the third case: a **real public domain**, say `app.example.com`,
served from a host that is **only reachable over the tailnet**.

Tailscale can't help: `tailscale cert` only issues for `ts.net` names it
controls, so pointing `app.example.com` at a node's `100.x` address and
letting Tailscale terminate TLS yields a certificate for the wrong name.

Neither can the usual ACME challenges. HTTP-01 and TLS-ALPN-01 both require
Let's Encrypt to *connect to the site*, and a `100.64.0.0/10` CGNAT address is
unroutable from the public internet. The validation can never arrive.

**DNS-01 is the one that works.** Caddy proves control of the name by writing a
TXT record through the Cloudflare API, with no inbound connection at any point. The
host stays entirely off the public internet and still gets a publicly-trusted
certificate.

### Why this image is built, not pulled

The stock `caddy:2-alpine` ships **no DNS provider modules**, so it physically
cannot solve DNS-01. The tracked `Dockerfile` builds Caddy with
`github.com/caddy-dns/cloudflare` via `xcaddy`, and `docker-compose.yml` uses
`build: .` rather than an upstream tag. The module is pinned to a release
(`@v0.2.4`), so `--pull` picks up a new Caddy but never new plugin code; bump
the pin in the `Dockerfile` deliberately.

```bash
docker compose build --pull caddy   # after a Caddy release
docker compose up -d caddy
```

Confirm the module survived a rebuild:

```bash
docker exec caddy-proxy caddy list-modules | grep dns.providers.cloudflare
```

### Token

Create a Cloudflare API token with **two** permissions, scoped to the specific
zone:

| Permission | Why |
|---|---|
| `Zone → Zone → Read` | resolve the zone ID from the domain name |
| `Zone → DNS → Edit`  | write the `_acme-challenge` TXT record |

**Both are required.** `Zone.DNS:Edit` alone fails: the module looks the zone up
by name before it can write anything, so issuance dies at the first step with an
error that does not obviously point at a missing permission. This is what
caddy-dns/cloudflare documents as the recommended single-token setup.

Set **Zone Resources → Include → Specific zone**, not all zones. Nothing beyond
those two permissions is needed, and this is standing authority sitting on a
host that by design is not publicly reachable and therefore rarely looked at.

Put it in a local `.env` beside the compose file (gitignored, never committed):

```
CLOUDFLARE_API_TOKEN=…
```

`docker-compose.yml` passes it through as an environment variable, defaulting to
empty so hosts with no DNS-01 sites still start cleanly.

### Site block

```caddy
app.example.com {
    log
    tls {
        dns cloudflare {env.CLOUDFLARE_API_TOKEN}
    }
    reverse_proxy http://my-app:80 {
        header_up Host {http.request.host}
    }
}
```

The upstream stays plain HTTP on the container network: Caddy owns TLS, and the
application never needs to know a certificate exists.

### No renewal machinery

Unlike the `tailscale-certs` path, there is **nothing to schedule**. Caddy
issues and renews on its own and stores the material in `./caddy_data`. There is
no cert file on disk to fetch, validate or promote, and no LaunchAgent to drift.

The DNS record for such a site must be **DNS-only, not proxied**. Cloudflare
cannot proxy to CGNAT space in any case.

## Per-project wiring

Each project's `docker-compose.override.yml` (or equivalent) needs three changes
on its web/Apache service:

1. Drop the host-port binding (`'8445:443'`, `'80:80'`, etc.); Caddy fronts.
   Worth leaving commented as a fallback for when you need to bypass Caddy.
2. Add `container_name: <project>-web` (or similar) so the Caddyfile can
   resolve it by name on the shared network.
3. Attach to the shared external network using **long-form** (mapping) syntax,
   not short-form (list). See the gotcha below.

```yaml
services:
  apache:                  # or web, nginx, whatever
    container_name: my-project-web
    # ports:               # leave commented for fallback
    #   - '80:80'
    #   - '8445:443'
    networks:
      caddy-proxy: {}      # long-form mapping, see below

networks:
  caddy-proxy:
    external: true
```

### Networks long-form vs short-form (important if the base has aliases)

Some upstream projects declare their `default:` network in **long-form**
with a list of `aliases:` (one per vhost), so
internal services can reach each other by domain name. Compose merges
networks across files **by matching shape**: if the base is long-form
(mapping) and the override is short-form (list), the override *replaces*
the base's network config rather than merging, and you silently lose all
the aliases: every cross-service hostname call inside the stack breaks.

To merge correctly, the override must also use long-form. Adding
`caddy-proxy: {}` (empty mapping, "join this network with no extra config")
in long-form is enough: the base's `default:` with all its aliases merges
in cleanly without needing to be re-declared in the override.

Verify after editing with `docker compose config | grep -A 20 '<service-name>:'`;
the rendered merged config should show all the aliases still present
under `default:`.

Then drop a routing file into `sites/`:

```bash
cp sites/example.caddy sites/your-project.caddy
$EDITOR sites/your-project.caddy
```

Routing files matching `sites/*.caddy` are glob-imported by the parent
`Caddyfile`. Real per-project files are gitignored so this repo can be
distributed without leaking local routing; only `sites/example.caddy` is
tracked, as a template documenting the three common patterns (standard
HTTPS upstream, plain HTTP, Caddy-as-upstream with SNI). A typical block
looks like:

```caddy
your-host.example, www.your-host.example {
    log
    tls internal
    reverse_proxy https://your-project-web:443 {
        import https_upstream
    }
}
```

The `(https_upstream)` snippet defined in the parent Caddyfile sets
`header_up Host {http.request.host}` and TLS-insecure-skip-verify on the
transport. **The Host preservation is load-bearing**: Caddy's default
`reverse_proxy` rewrites the outbound Host to match the upstream's
hostport (e.g. `your-project-web`), and most backends (Apache
NameVirtualHost, nginx server_name) use Host header to pick which
vhost serves. Without preservation, the request lands on the backend's
default catch-all vhost and serves the wrong DocumentRoot (typically
empty 403/404 pages). Forcing the original host through fixes it.

And reload Caddy:

```bash
./bin/reload          # convenience wrapper
# equivalent to:
# docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile
```

### Why split `sites/*.caddy` instead of one big Caddyfile

- **Distributable repo**: every real per-project block is gitignored, so a
  clone of this repo never leaks your local routing. Contributors get only
  the generic scaffold + `sites/example.caddy` template.
- **Per-project diffs**: `rm sites/foo.caddy` cleanly removes a project,
  and routing edits show up in a per-project file's diff instead of one
  large `Caddyfile`.
- **Glob safety**: Caddy's `import sites/*.caddy` doesn't error when zero
  files match, so a fresh clone with only the example still loads.
- **diagnose follows imports**: `./bin/diagnose` (and `--all`) recursively
  inline path-style `import` directives, so every routed hostname is
  reachable from the parser regardless of which `sites/*.caddy` it lives in.

## /etc/hosts

The proxy expects local hostnames to resolve to `127.0.0.1`. Existing entries
for each project's domain keep working unchanged; drop the `:PORT` suffix from
URLs everywhere (browser bar, app env vars, etc.) since Caddy now serves the
standard `:443`.

## Operating

| Action                       | Command                                                  |
|------------------------------|----------------------------------------------------------|
| Start                        | `docker compose up -d`                                   |
| Stop                         | `docker compose down`                                    |
| Reload after routing edit    | `./bin/reload` (after editing `Caddyfile` or `sites/*.caddy`) |
| Fetch/renew ts.net certs     | `./bin/tailscale-cert` (auto-discovers `*.ts.net` sites; daily via LaunchAgent) |
| Tidy Caddyfile formatting    | `docker run --rm -v "$PWD":/w -w /w caddy:2-alpine caddy fmt --overwrite Caddyfile` (one-off container: caddy-proxy mounts the project read-only) |
| Diagnose a broken hostname   | `./bin/diagnose <hostname>` (add `--verbose` for detail) |
| Sweep every routed hostname  | `./bin/diagnose --all`                                   |
| Logs                         | `docker compose logs -f caddy`                           |
| Inspect generated certs      | `docker compose exec caddy ls /data/caddy/certificates/` |

## Diagnosing problems

`./bin/diagnose <hostname>` walks the request pipeline stage by stage and
reports `PASS` / `FAIL` / `SKIP` per check, with a targeted remediation hint
for each failure. Useful when a new project's hostname doesn't resolve, the
upstream container isn't reachable, the upstream rejects the TLS handshake on
SNI grounds (typical when the upstream is itself Caddy with auto-HTTPS), or
the host doesn't trust the local CA.

Stages checked:

| # | What                                                                |
|---|---------------------------------------------------------------------|
| 1 | `/etc/hosts` maps the hostname to `127.0.0.1`                       |
| 2 | `caddy-proxy` container is running with `:80` + `:443` bound        |
| 3 | The `Caddyfile` (or an imported `sites/*.caddy`) has a block routing this hostname |
| 4 | The Caddyfile is visible inside the container and the live config matches it |
| 5 | The upstream container exists and is running                        |
| 6 | The upstream is attached to the `caddy-proxy` network               |
| 7 | Caddy can resolve the upstream by name via Docker DNS               |
| 8 | Caddy can reach the upstream (TLS handshake with configured SNI, or plain HTTP) |
| 9 | The upstream serves the right vhost (catches 403/404 catch-all + double-TLS redirect loops) |
| 10 | End-to-end `curl` via Caddy from the host (HTTP or HTTPS per the Caddyfile site address) |
| 11 | Same as 10 without `-k` (catches a missing local CA install; skipped for HTTP-only routes) |

After stage 5, if the upstream container isn't running the script **bails
out**: none of the remaining stages can give useful information until the
upstream is up. Run with `--verbose` to see the underlying probe output for
each stage.

### Sweeping every hostname (`--all`)

`./bin/diagnose --all` iterates every site address in the Caddyfile (HTTP and
HTTPS, all schemes / aliases / regional variants) and runs the full diagnostic
on each, then prints a one-line summary at the end:

```
══════════════════════════════════════════════════════════
Summary across 8 hostname(s):
  PASS (5): example.test admin.example.test cms.example.test api.example.test cdn.example.test
  UPSTREAM-DOWN (1): another-project.example.test
  FAIL (2): missing-from-etc-hosts.example.test catch-all.example.test
```

Hostnames whose upstream container isn't running are bucketed separately as
`UPSTREAM-DOWN`; that's expected when you haven't started every per-project
stack and doesn't count as a failure.

### Exit codes

The script exits with a distinct code per outcome so it composes cleanly in
scripts and CI checks:

| Mode     | Exit | Meaning                                                          |
|----------|------|------------------------------------------------------------------|
| single   | 0    | all stages PASS (SKIPs are OK, e.g. CA-trust on an HTTP target)  |
| single   | 1    | one or more real failures                                        |
| single   | 2    | upstream container down, bailed at stage 5                       |
| `--all`  | 0    | no real failures across the sweep (`UPSTREAM-DOWN` doesn't count)|
| `--all`  | 1    | at least one hostname failed                                     |

### Upstream-is-Caddy gotcha (SNI selection)

When the upstream is *itself* Caddy with auto-HTTPS managing certs per
hostname, it selects the cert by **TLS SNI**, not by Host header. Caddy's
`reverse_proxy` defaults to setting SNI from the upstream's dial hostname
(e.g. `my-project-caddy`), so the upstream rejects the handshake with a TLS
internal error (alert 80). Fix by adding `tls_server_name <hostname>`
inside the transport block. Placeholders aren't allowed there, so it has
to be one Caddyfile block per upstream hostname. See the Caddy-upstream
block in `sites/example.caddy` for the pattern.

## Re-trusting after a Caddy data wipe

If you ever delete `caddy_data/`, Caddy generates a fresh CA on next start.
Re-run `./bin/copy-ca-cert` to add the new certificate to the system trust
store. (`docker compose down -v` does not delete it: `caddy_data/` is an ordinary
directory, not a Docker volume.)

## Removing trust later

If you ever uninstall this proxy, do both halves. `caddy_data/` holds the CA's
**private key**, and anyone who gets hold of it can impersonate any website to a
machine that still trusts that CA.

```bash
# 1. Stop trusting the CA (macOS), here and on any machine you copied it to
sudo security delete-certificate -c "Caddy Local Authority" \
    /Library/Keychains/System.keychain

# 2. Stop Caddy and delete its CA and certificates
docker compose down
sudo rm -rf caddy_data caddy_config
```

If you used `copy-ca-cert-from --homebrew`, also remove the CA from the Homebrew
bundle. On Linux, delete the certificate from your system's trusted
certificates and refresh them (`update-ca-certificates` or `update-ca-trust`).

## Tailscale Funnel: enabling it per machine

Funnel is not just a tailnet-level capability: **each node must be enabled
individually in the Tailscale admin panel**. Having it working on one host says
nothing about another; one host funnelling happily did not mean the next would.

The failure mode is confusing. `tailscale funnel --bg <port>` prints an
approval URL and then **blocks**, waiting for it. Over SSH that is
indistinguishable from a hung command, and meanwhile `tailscale serve status`
keeps reporting `No serve config`, so the natural conclusion is that the
command failed silently, when in fact it is waiting for you.

Run it from a terminal where you can see the URL, approve the node in the admin
panel, and the command completes with `Success.`

Expect this too, when two attempts overlap:

```
Another client is changing the serve config; please try again.
sending serve config: Preconditions failed: etag mismatch
```

Harmless. The serve config is guarded by an etag, so a second invocation while
the first is still settling is rejected rather than racing. Re-check
`tailscale funnel status` before concluding anything failed.

**Verify a Funnel from outside the tailnet, not just locally.** A tailnet
client reaches the same URL over a direct WireGuard path, so it succeeds
whether Funnel is configured or not, and proves nothing about public
reachability. A phone on mobile data, with Tailscale off, is an easy way to test.

### Caddy behind a Funnel

When Funnel fronts a Caddy site, **Funnel terminates TLS** and forwards plain
HTTP to a local port. That changes two things in the site block:

```caddy
http://node.tailnet-name.ts.net {
	reverse_proxy http://upstream:80 {
		header_up Host {http.request.host}
		header_up X-Forwarded-Proto https
	}
}
```

* The **`http://` scheme is load-bearing**. Without it Caddy assumes HTTPS,
  binds :443 (which Funnel traffic never reaches) and tries to obtain a
  certificate for a `ts.net` name it cannot validate, failing on a loop.
  Tailscale already holds that certificate.
* **Set `X-Forwarded-Proto https` explicitly.** Caddy sees a plain HTTP
  connection and would otherwise advertise `http`, which is a lie about how the
  client actually connected and will cause redirect loops in anything doing
  scheme-based redirection.

Publish the proxy on **loopback only** (`127.0.0.1:8080:80`) so nothing on the
LAN can reach it directly and bypass Funnel, and so Caddy never contends with
Funnel for :443.
