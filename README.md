# devcontainer-features

A collection of my personal [devcontainer features](https://containers.dev/implementors/features/) for tools I could not find on [containers.dev/features](https://containers.dev/features).

> **Note:** GitHub shows this collection README on every package page. Usage and options of a feature are documented in **its own README**, linked in the table below.

## Features

| Feature | Description | Releases | Changelog |
|---------|-------------|----------|-----------|
| [fastcrw](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/fastcrw/README.md) | fastCRW (`crw`) web scraper CLI with embedded MCP stdio server | [releases](https://github.com/KingOfKalk/devcontainer-features/releases?q=fastcrw-v&expanded=true) | [CHANGELOG](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/fastcrw/CHANGELOG.md) |
| [firewall](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/firewall/README.md) | Egress and ingress firewall by IP, CIDR and domain (nftables, dnsmasq), a hard boundary for AI agents | [releases](https://github.com/KingOfKalk/devcontainer-features/releases?q=firewall-v&expanded=true) | [CHANGELOG](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/firewall/CHANGELOG.md) |
| [gitlab-cli](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/gitlab-cli/README.md) | GitLab CLI (`glab`), telemetry off by default | [releases](https://github.com/KingOfKalk/devcontainer-features/releases?q=gitlab-cli-v&expanded=true) | [CHANGELOG](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/gitlab-cli/CHANGELOG.md) |
| [home-persistence](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/home-persistence/README.md) | Persists selected directories and files in `~` across rebuilds (named volume per dev container) | [releases](https://github.com/KingOfKalk/devcontainer-features/releases?q=home-persistence-v&expanded=true) | [CHANGELOG](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/home-persistence/CHANGELOG.md) |
| [lightpanda](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/lightpanda/README.md) | Lightpanda headless browser (CDP, fetch, MCP), telemetry off by default | [releases](https://github.com/KingOfKalk/devcontainer-features/releases?q=lightpanda-v&expanded=true) | [CHANGELOG](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/lightpanda/CHANGELOG.md) |
| [openshell](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/openshell/README.md) | NVIDIA OpenShell CLI and gateway (Docker compute driver), telemetry off by default | [releases](https://github.com/KingOfKalk/devcontainer-features/releases?q=openshell-v&expanded=true) | [CHANGELOG](https://github.com/KingOfKalk/devcontainer-features/blob/main/src/openshell/CHANGELOG.md) |

## Usage

Reference a feature in `devcontainer.json` by `ghcr.io/kingofkalk/devcontainer-features/<feature>:<major>`:

```jsonc
{
  "image": "mcr.microsoft.com/devcontainers/base:bookworm",
  "features": {
    "ghcr.io/kingofkalk/devcontainer-features/lightpanda:1": {},
    "ghcr.io/kingofkalk/devcontainer-features/fastcrw:1": {
      "version": "latest"
    },
    "ghcr.io/kingofkalk/devcontainer-features/home-persistence:1": {
      "directories": "~/.claude",
      "files": "~/.claude.json"
    },
    "ghcr.io/devcontainers/features/docker-in-docker:4": {},
    "ghcr.io/kingofkalk/devcontainer-features/openshell:1": {},
    "ghcr.io/kingofkalk/devcontainer-features/firewall:1": {
      "egressDeny": "example.com"
    }
  }
}
```

Each feature has its own version and major tag, so `:1` of one feature is independent of the others. Each feature's README documents its options.

## Packages

Each feature is published as its own package `ghcr.io/kingofkalk/devcontainer-features/<feature>`.

The package `ghcr.io/kingofkalk/devcontainer-features` without a feature name is not a feature. It holds the collection metadata (`devcontainer-collection.json`) that the [Features distribution spec](https://containers.dev/implementors/features-distribution/) requires, so tools can discover all features of this collection. It is published automatically with the features.

## Development

See [CONTRIBUTING.md](https://github.com/KingOfKalk/devcontainer-features/blob/main/CONTRIBUTING.md) for layout, conventions, testing and releasing.

## License

[MIT](https://github.com/KingOfKalk/devcontainer-features/blob/main/LICENSE)
