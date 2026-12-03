# Firewall (firewall)

Controls outgoing (egress) and incoming (ingress) connections of a dev container by IP, CIDR and domain. Built for AI coding agents: the agent runs as the remote user and cannot switch the firewall off, as long as `lockSudo` is on, the remote user is not root, is not in the `docker` group and has no other route to root (see [Limitations](#limitations)).

- Filtering uses [nftables](https://wiki.nftables.org/). [dnsmasq](https://thekelleys.org.uk/dnsmasq/doc.html) is the container's DNS resolver: it blocks denied domains and records the IPs of allowed domains in nftables sets, so rotating CDN IPs keep working.
- Two typical uses: allow everything and block a few targets, or block everything and allow a few.
- The feature adds the `NET_ADMIN` capability to the container.

## Example usage

Defaults: allow everything, block nothing, remove passwordless sudo of the remote user:

```jsonc
"features": {
  "ghcr.io/kingofkalk/devcontainer-features/firewall:1": {}
}
```

See [Usage](#usage) for the three common set-ups.

## Options

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `egressPolicy` | `allow` \| `deny` | `allow` | Default for outgoing connections that match no list entry. |
| `egressAllow` | string | `""` | IPs, CIDRs and domains allowed out. With policy `deny` this is the allow list. With policy `allow` it carves exceptions out of denied entries (see [Rules](#rules)). |
| `egressDeny` | string | `""` | IPs, CIDRs and domains blocked out. |
| `ingressPolicy` | `allow` \| `deny` | `allow` | Default for incoming connections that match no list entry. |
| `ingressAllow` | string | `""` | Source IPs and CIDRs allowed in. No domains. |
| `ingressDeny` | string | `""` | Source IPs and CIDRs blocked. No domains. |
| `lockSudo` | boolean | `true` | Remove passwordless sudo of the remote user, so the firewall can be a hard boundary (it holds only under the conditions in [Limitations](#limitations)). With `false` the user can switch the firewall off with `sudo`. |

### List format

- Entries are separated by commas or newlines. Spaces around entries and empty entries are ignored. Entries are case-insensitive; duplicates are merged.
- Entry types:

| Type | Examples | Notes |
|------|----------|-------|
| IPv4 | `203.0.113.7` | Four decimal octets, no leading zeros (`010.0.0.1` is rejected). |
| IPv4 CIDR | `10.0.0.0/8` | Prefix `0` to `32`, no leading zeros. Host bits are ignored: write the network address. |
| IPv6 | `2001:db8::7` | Hex groups with at most one `::`. No zone index (`%eth0`), no embedded IPv4 (`::ffff:1.2.3.4`). |
| IPv6 CIDR | `2001:db8::/32` | Prefix `0` to `128`. Host bits are ignored, as for IPv4. |
| Domain | `npmjs.org` | Covers the domain and all its subdomains. Letters, digits and `-` in labels of at most 63 characters; no wildcards (`*.example.com`), no trailing dot, no underscores. Write internationalized names in punycode (`xn--...`). |

- Host bits of a CIDR are masked off, not rejected: `10.1.2.3/8` is the same as `10.0.0.0/8` and blocks or allows the whole `/8`; `2001:db8::1/32` is `2001:db8::/32`.
- Ingress lists accept only IPs and CIDRs.
- An invalid entry fails the image build, not the container start.
- Option values must not contain `"`, `$`, `` ` `` or `\`. The devcontainer CLI passes option values to the installer unescaped. Valid entries never need these characters.

## Rules

- **The most specific entry wins.**
  - Domains: the most specific matching domain decides at DNS level. With `egressDeny: example.com` and `egressAllow: this.example.com`, `this.example.com` and its subdomains work; `example.com` and its other subdomains do not.
  - IPs and CIDRs: the longer prefix wins. With `egressDeny: 10.0.0.0/8` and `egressAllow: 10.1.2.3`, `10.1.2.3` works.
- The identical entry on both lists is denied.
- An explicit IP or CIDR deny beats IPs learned from an allowed domain.
- Denied domains get `NXDOMAIN` in both policies. A denied domain has no IP rule; it is blocked at DNS level only (see [Limitations](#limitations)).
- With `egressPolicy: deny`, DNS answers only allowed domains (and their subdomains) and unqualified names such as compose service names (forwarded to the container's original resolver). Everything else gets `NXDOMAIN`. So names the container needs, such as `host.docker.internal`, must be on `egressAllow` (as a domain, or as its IP if it resolves via `/etc/hosts`, see [Common allow entries](#common-allow-entries-for-deny-mode)).
- Compose service names resolve in deny mode, but their IPs are not added to the allow sets, so the services cannot be reached. Allow the compose network's subnet in `egressAllow` (for example `172.18.0.0/16`; check with `docker network inspect`).
- With `egressPolicy: allow`, DNS forwards every name except denied domains.

### Always allowed

Both policies:

- Loopback (`lo`), in and out, except DNS ports and Docker's resolver `127.0.0.11` (see below).
- Replies to connections that were allowed (established and related packets).
- DNS to the local dnsmasq, and dnsmasq's own queries to the container's original resolvers.
- IPv6 neighbor discovery (needed for IPv6 to work).
- Outgoing traffic to the Docker bridges of docker-in-docker (see [docker-in-docker](#docker-in-docker)).

Other DNS (port 53, and DoT port 853, also on loopback) and any traffic to `127.0.0.11` (except from dnsmasq) are blocked, so a program cannot use another resolver on the standard DNS ports to dodge the domain rules. Exception: root may send DNS on port 53 to any IP (Docker's DNS forwarding needs it). In policy `allow`, a resolver on another port (for example `5353`) or DNS-over-HTTPS still works; see [Limitations](#limitations).

## Usage

### Deny all, allow only npmjs.org

```jsonc
{
  "image": "mcr.microsoft.com/devcontainers/base:ubuntu-24.04",
  "features": {
    "ghcr.io/kingofkalk/devcontainer-features/firewall:1": {
      "egressPolicy": "deny",
      "egressAllow": "npmjs.org"
    }
  }
}
```

- `registry.npmjs.org` works. Other names do not resolve (`NXDOMAIN`) and other IPs cannot be reached.
- Add what your tools need, see [Common allow entries](#common-allow-entries-for-deny-mode).

### Allow all, restrict example.com

```jsonc
{
  "image": "mcr.microsoft.com/devcontainers/base:ubuntu-24.04",
  "features": {
    "ghcr.io/kingofkalk/devcontainer-features/firewall:1": {
      "egressDeny": "example.com"
    }
  }
}
```

- `example.com` and all its subdomains do not resolve. Everything else works.

### Exception inside a denied domain

```jsonc
{
  "image": "mcr.microsoft.com/devcontainers/base:ubuntu-24.04",
  "features": {
    "ghcr.io/kingofkalk/devcontainer-features/firewall:1": {
      "egressDeny": "example.com",
      "egressAllow": "this.example.com"
    }
  }
}
```

- `this.example.com` and its subdomains work. `example.com` and its other subdomains do not.

### Block IPs and restrict who can connect in

```jsonc
"features": {
  "ghcr.io/kingofkalk/devcontainer-features/firewall:1": {
    "egressDeny": "169.254.169.254, 10.0.0.0/8",
    "egressAllow": "10.1.2.3",
    "ingressPolicy": "deny",
    "ingressAllow": "172.18.0.0/16"
  }
}
```

- `10.1.2.3` is reachable although `10.0.0.0/8` is blocked (longer prefix wins).
- Only sources in `172.18.0.0/16` (for example a compose network) can connect in.

### Common allow entries for deny mode

A starting point, not a complete list. Add what your tools need and trim what they do not.

| Need | Entries |
|------|---------|
| VS Code server and updates ([VS Code network docs](https://code.visualstudio.com/docs/setup/network)) | `update.code.visualstudio.com`, `vscode.download.prss.microsoft.com` |
| VS Code extensions (marketplace) | `marketplace.visualstudio.com`, `vsassets.io` |
| GitHub (git, API, `gh`) | `github.com`, `githubusercontent.com` |
| Docker host from the container | `host.docker.internal`, or its IP (see below) |
| Docker Hub (pulls, for example with docker-in-docker) | `docker.io`, `docker.com`, `docker-images-prod.s3.dualstack.us-east-1.amazonaws.com` |
| npm | `npmjs.org` |
| Python | `pypi.org`, `pythonhosted.org` |
| Rust | `crates.io`, `rust-lang.org` |
| Go | `golang.org`, `go.dev` |
| Your AI provider's API | for example `anthropic.com` |

- Allow only what you need. Every allowed domain (`github.com`, `npmjs.org`, ...) is a possible data path for an agent.
- A domain entry also covers all subdomains, so `github.com` covers `api.github.com`.
- `host.docker.internal`: allow the domain, or its IP if the name resolves via `/etc/hosts` (for example with `--add-host=host.docker.internal:host-gateway`) and not through DNS. Domain entries only take effect for names resolved through DNS. Check with `getent hosts host.docker.internal`.
- VS Code may download its server from the first two hosts inside the container. Allow them, or preinstall the server in the image.
- Docker Hub serves some image blobs from that S3 host (as of 2026-12), so pulls can fail without it. Allow that exact host, not `amazonaws.com` (see [Limitations](#limitations)).

## Localhost and MCP servers

- Loopback is always open, except DNS (ports 53 and 853) to anything but the firewall's resolver, and Docker's resolver `127.0.0.11` (see [Rules](#rules)). A service inside the container, for example an MCP server on `localhost:3000`, works in every policy.
- `localhost` resolves through `/etc/hosts`, not through dnsmasq.
- The outbound calls of such a server are filtered like any other process. In deny mode, allow the API domains it calls.
- A server on the host is not `localhost`. Reach it via `host.docker.internal` and, in deny mode, allow that entry (see above).
- VS Code talks to the container over Docker, not over the network, so the firewall does not filter that channel. It is a way out to the host, see [Limitations](#limitations). Extensions running in the container are filtered.

## Container start

- The firewall loads at every container start (the feature's entrypoint, as root). Rules come from the options at build time.
- The devcontainer CLI does not wait for entrypoints. The feature's `postStartCommand` waits (up to 30 s) until the firewall is ready, so `postStartCommand`s of later features and of your `devcontainer.json` (for example starting an agent) run after it. Terminals opened in the first moments are not gated.
  - To change the wait, set `FW_READY_TIMEOUT` (whole seconds, 0 to 99999, default 30; 0 checks once) in `containerEnv` or `remoteEnv`. Other values fall back to 30.
- Only `postStartCommand` is gated. On the first create, `onCreateCommand`, `updateContentCommand` and `postCreateCommand` run before the gate (`wait-ready.sh`, the feature's `postStartCommand`) and are not gated. Entrypoints of features installed before `firewall` also run before the rules load. Start agents from `postStartCommand`.
- Connections opened before the rules loaded are dropped.
- The container fails closed. Errors go to the container log as `(!) firewall: ...`.
  - The entrypoint does not run as root, or `NET_ADMIN` is missing: no ruleset can be loaded, so the container stops.
  - Other errors (dnsmasq or nftables error, `lockSudo` cannot be verified): the entrypoint loads a lock-down ruleset. Only loopback works and the container stays debuggable (`docker exec`). If even that fails, the container stops. After a lock-down, the feature's `postStartCommand` times out and fails.
- dnsmasq runs as the user `dnsmasq`, so a non-root remote user cannot stop it. If it dies anyway (a crash, a root process), DNS stops (fails closed: nothing reaches `127.0.0.11`), IPs learned so far stay allowed and the ready marker stays. Nothing restarts it. Recover by restarting the container, or from the host without a restart: `docker exec -u root <container> /usr/local/share/firewall/entrypoint.sh`. That reloads the rules, so learned IPs and open connections are dropped. See also [Limitations](#limitations).
- DNS upstreams: dnsmasq forwards to the nameservers of Docker's `/etc/resolv.conf`. Docker writes a new file at every container start, also after the container's networks changed, so every start re-reads the upstreams (the log says `firewall: upstream nameservers from /etc/resolv.conf`). The firewall saves them in `/usr/local/share/firewall/upstream-resolv.conf` and reuses that copy only if `/etc/resolv.conf` already points to dnsmasq: on a second run of the entrypoint within one start, or with a shared network namespace (`network_mode: service:<x>` in compose, `--network container:<id>`), where the file belongs to the other container (the log says `using the upstream nameservers saved in`).
  - Shared network namespace: if you connect or disconnect networks of the other container while it runs, restart it, then this container, so both get a new `/etc/resolv.conf`. Until then the saved upstreams can be stale: DNS fails, and in deny mode nothing gets out (fail closed).
  - Root in the other container can write the shared `/etc/resolv.conf` and so choose the upstreams of the next start. Their answers fill the allow sets. That container is inside the trust boundary, as is anything that can run as root in this one (see [Limitations](#limitations)).
- With `lockSudo`, passwordless sudo is removed at build time and again at every start, then checked. The start-time pass also removes grants added after the `firewall` install: by features installed after it, or by anything else that ran as root before the start. If sudo cannot be locked, the build fails, or at start the container fails closed.
- With `lockSudo`, the remote user must not have an empty password (`passwd -d`) or the hash of an empty string, because sudo accepts both. The check is skipped when sudo is not installed or the remote user is root. If it finds one at build time, the build fails with a message; a password emptied after the build makes the container start fail closed instead (lock-down ruleset, no ready marker). Set or lock the password (`passwd -l <user>`) in the image. Only the empty password is checked, not weak ones. The hash check needs `perl`, which every supported Debian and Ubuntu image has (`perl-base`); without it, or if `perl` fails, that check is skipped with a note in the log.
- At start, a warning is printed if the remote user is root or in the `docker` group: there is no hard boundary then.
- The container must start as root (no non-root `containerUser`), because the entrypoint needs root.

## docker-in-docker

With [docker-in-docker](https://github.com/devcontainers/features/tree/main/src/docker-in-docker), nested containers are filtered too:

- Their DNS goes through dnsmasq, so the domain rules apply.
- Their outgoing traffic follows the egress rules.
- Inbound connections to their published ports follow the ingress rules.
- Traffic between the dev container and its nested containers, and between nested containers on the same network, is local and not filtered. It goes over the Docker bridges (`docker0`, `br-*`). Connections from a nested container to the dev container itself follow the ingress rules.
- docker-in-docker adds the remote user to the `docker` group. Such a user can switch the firewall off (for example `docker run --privileged --net=host`), so the firewall is then no hard boundary; see [Limitations](#limitations).

## Supported platforms

- Debian (bookworm, trixie) and Ubuntu (24.04, 26.04) based images. The installer checks for Debian or Ubuntu, `apt-get` and the architecture; other images fail with `(!) firewall: ...`.
- `x86_64` and `aarch64`.
- The image build needs network access (`apt-get install nftables dnsmasq-base conntrack`). The installer checks that dnsmasq supports `nftset`.

## Limitations

- **Shared CDN IPs.** Allowing `npmjs.org` also allows other sites that use the same IPs. The same applies to an allowed child of a denied parent: if `example.com` is denied and `this.example.com` allowed, a program that connects by IP to an address both share reaches `example.com`. IPs learned for allowed domains stay allowed until the next container start; there is no timeout.
- **Allowed domains whose DNS anyone can control.** Every A and AAAA answer for an allowed domain (also via CNAME targets) goes into the allow sets until the next start. Under domains such as `nip.io`, `sslip.io`, `amazonaws.com`, `azurewebsites.net`, `vercel.app` or `ngrok-free.app`, anyone can make a name resolve to any IP, so an agent can reach any address through them. Allow only domains whose DNS you trust; below such domains, allow only specific hosts.
- **Host channels outside the network filter.** VS Code connects the container to the host over Docker, not over the network. Its IPC sockets in the container (`$BROWSER`, `code --openExternal` open URLs in the host's browser), forwarded git credential helpers, and forwarded ssh-agent or gpg-agent sockets reach the host without passing the firewall. An agent can use them as a way out.
- **The agent can edit `.devcontainer/`.** Changes to the workspace's dev container config (feature options, `lockSudo`, `privileged`, even `initializeCommand`, which runs on the host) take effect at your next rebuild. Review changes to `.devcontainer/` before rebuilding.
- **Domain deny can be bypassed.** A denied domain is blocked only at DNS level. DNS-over-HTTPS, a resolver on a non-standard port or a hardcoded IP gets around it. IP and CIDR denies always hold.
- **Root, the `docker` group or any other route to root: no hard boundary.** A root remote user, one in the `docker` group (for example `docker run --privileged --net=host` with docker-in-docker) or one with another way to become root (a setuid binary, a sudo rule `lockSudo` does not understand) can switch the firewall off. Root may also send DNS on port 53 to any IP.
- **After dnsmasq dies, port 53 on loopback is free.** Docker lets unprivileged users bind low ports in containers, so until the container restarts or the entrypoint runs again (see [Container start](#container-start)), any user can bind `127.0.0.1:53` and answer the container's lookups. This does not open egress: only dnsmasq fills the allow sets, and other resolvers stay blocked.
- **`lockSudo` removes `sudo apt-get`.** Install packages at build time.
- **Published ports.** Connections to ports published with `-p` or `appPort` arrive from the Docker gateway, not from the real client, so ingress rules cannot filter real external clients. With `ingressPolicy: deny` these connections are blocked unless the gateway address is in `ingressAllow`.
- **Terminals in the first moments after start** are not gated, and neither are `onCreateCommand`, `updateContentCommand` and `postCreateCommand` on the first create (see [Container start](#container-start)). Start agents from `postStartCommand`.
- **DNS leaks.** With `egressPolicy: allow`, lookups of any name that is not denied leave the container. In deny mode, queries for allowed domains (and their subdomains) and unqualified names are still forwarded.
- **Rule changes need a rebuild.** The rules are generated at build time.
- **`--pid=host`** weakens the start gate: the start time of PID 1 is then not specific to the container. A `/proc` mounted with `hidepid` makes the gate always time out.
- **`--network host`** or a custom interface name: `docker0` and `br-*` then match interfaces of the host, which are treated as local. The ruleset would also be loaded in the host's network namespace. Not supported.
- **Nested bridges with custom interface names** (not `docker0` or `br-*`) get no DNS (fail closed).
- Requires the `NET_ADMIN` capability (the feature adds it).
