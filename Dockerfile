# Caddy with the Cloudflare DNS provider, for ACME DNS-01.
#
# The stock caddy:2-alpine image carries no DNS provider modules, so it can
# only solve HTTP-01 / TLS-ALPN-01 challenges, both of which need the site to
# be reachable from the public internet on :80 / :443.
#
# That rules them out for tailnet-only sites: a name like app.example.com
# resolving to a 100.x CGNAT address is unroutable from outside the tailnet, so
# Let's Encrypt can never reach it. DNS-01 sidesteps the problem entirely:
# Caddy proves control by writing a TXT record via the Cloudflare API, and
# never needs an inbound connection at all.
#
# Unlike the tailscale-certs path (see README), nothing here needs a helper
# script or a scheduled renewal: Caddy issues AND renews on its own, storing
# certs in ./caddy_data. There is no cert file on disk to manage.
#
# Rebuild after a Caddy release:  docker compose build --pull caddy
# Two modules, and they are not the same thing. caddy-dns/cloudflare solves
# ACME DNS-01 (above). caddy-cloudflare-ip provides `trusted_proxies
# cloudflare`, without which Caddy treats the Cloudflare edge as the client: it
# appends that edge address to X-Forwarded-For, and any backend reading the
# header right-to-left (Apache's mod_remoteip, most frameworks) then reports
# every visitor as a Cloudflare IP. Observed on example.com, where the wiki's
# rendered footer showed 172.70.85.21 for a real visitor.
#
# With it, Caddy fetches Cloudflare's published ranges, recognises the edge as
# a proxy and resolves the real client, so there is no hard-coded IP list to go
# stale. Note it is untagged (the Go proxy reports only a pseudo-version dated
# November 2023), so it is small and lightly maintained; that trade is accepted
# for not maintaining the list by hand.
# Host-specific modules are supplied per deployment rather than committed here,
# so the tracked image stays generic and a fresh clone builds without needing to
# know what any one host sits behind. Set CADDY_EXTRA_MODULES in
# docker-compose.override.yml (gitignored) as a space-separated module list:
#
#   build:
#     context: .
#     args:
#       CADDY_EXTRA_MODULES: github.com/WeidiDeng/caddy-cloudflare-ip@v0.0.0-20231130002422-f53b62aa13cb
#
# A module and the Caddyfile directive it enables must be added together: a
# directive without its module is a config PARSE FAILURE, which takes the whole
# ingress down rather than degrading. Keep both host-local: the directive goes
# in sites/*.caddy.global, which is imported inside the global options block and
# is already gitignored.
#
# Modules are pinned so a rebuild produces the same plugin code; `--pull`
# refreshes Caddy itself but not these. Bump a pin deliberately: the current
# release is `curl -s https://proxy.golang.org/<module>/@latest` (upper-case
# letters in the path are escaped as `!` plus the lower-case letter). Pin
# extra modules the same way, `module@version`, in CADDY_EXTRA_MODULES.
ARG CADDY_EXTRA_MODULES=""

FROM caddy:2-builder AS builder
ARG CADDY_EXTRA_MODULES

RUN xcaddy build \
    --with github.com/caddy-dns/cloudflare@v0.2.4 \
    $(for m in $CADDY_EXTRA_MODULES; do printf -- '--with %s ' "$m"; done)

FROM caddy:2-alpine

COPY --from=builder /usr/bin/caddy /usr/bin/caddy
