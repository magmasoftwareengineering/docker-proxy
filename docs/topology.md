# Platform topology

How docker-proxy fits a multi-node tailnet, using the self-hosted Composer mirror as the worked example. Hostnames are placeholders.

```mermaid
flowchart LR
    subgraph tailnet["Tailnet: MagicDNS names, WireGuard between nodes"]
        subgraph dev["Dev node (laptop)"]
            app["Project containers<br/>PHP + Composer<br/>+ composer-mirror plugin"]
            devproxy["docker-proxy (Caddy)<br/>tls internal: local names"]
        end

        ci["CI containers<br/>(other nodes)"]
        gitea["Private Gitea"]

        subgraph services["Services node (Mac Mini): mini.tailnet-name.ts.net"]
            tscert["bin/tailscale-cert<br/>daily LaunchAgent"]
            svcproxy["docker-proxy (Caddy)<br/>:443, Let's Encrypt cert"]
            packeton["Packeton<br/>/ private packages<br/>/mirror/packagist proxy"]
            db[("Database<br/><small>SQLite · MySQL · PostgreSQL</small>")]
        end
    end

    subgraph internet["Public internet"]
        pubrepo["Public repo<br/>(Bitbucket / GitHub)"]
        packagist["packagist.org"]
        le["Let's Encrypt"]
    end

    app -->|"https://app.test"| devproxy
    app -->|"HTTPS, verified by<br/>the standard CA bundle"| svcproxy
    ci -->|"HTTPS, nothing<br/>to install"| svcproxy
    tscert -->|"writes cert, then<br/>caddy reload --force"| svcproxy
    svcproxy --> packeton
    packeton --- db
    gitea -->|"① private tag webhook"| packeton
    tscert -.->|"tailscale cert<br/>(DNS-01 via Tailscale)"| le
    packeton -.->|"proxies + caches"| packagist
    pubrepo -->|"② public tag webhook"| packagist

    classDef pub fill:#f3f0ea,stroke:#8a7f6e,color:#2b2620
    classDef node fill:#e8f1f7,stroke:#3d6f8e,color:#17303f
    classDef key fill:#e9f4ea,stroke:#3f7d4a,color:#17331c
    class le,pubrepo,packagist pub
    class devproxy,app,gitea,ci,db node
    class svcproxy,packeton,tscert key
    style tailnet fill:#fbfbfd,stroke:#6b7c8f,color:#1f2a36
    style dev fill:#ffffff,stroke:#9aa9b8,color:#1f2a36
    style services fill:#ffffff,stroke:#3f7d4a,color:#17331c
    style internet fill:#fdfcf9,stroke:#8a7f6e,color:#2b2620
```

## Reading it

- **Green: the mirror's path.** Composer anywhere on the tailnet reaches Packeton through the services node's docker-proxy. That proxy serves a Tailscale-issued Let's Encrypt certificate (README § "Tailscale certs for `*.ts.net` sites"), so clients verify it with the standard CA bundle and need nothing installed.
- **Certificate renewal.** `bin/tailscale-cert` runs daily from a LaunchAgent. It re-issues the certificate when under 30 days remain, then runs `caddy reload --force`. A plain reload is skipped when the config is unchanged, so the renewed certificate would never be served.
- **Local names stay private.** A dev node's own projects (`https://app.test`) still use `tls internal`, because no public certificate exists for a name that only lives on that machine. Trust for those comes from `bin/copy-ca-cert`.
- **Two webhook paths.** ① The private Gitea notifies Packeton over the tailnet, for private soak-testing. ② The public repo notifies packagist.org, for the public release. The private path never touches the internet.
- **Outbound only.** Packeton proxies and caches packagist.org, and the certificate helper talks to Let's Encrypt via Tailscale. Both connections go out from the tailnet; nothing comes in on the mirror's path.
