# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Commands

```bash
# Enter the dev shell (provides age, sops, nixfmt-rfc-style, nixos-rebuild)
nix develop

# Format all Nix files
nix fmt

# Build the system configuration (dry-run check)
nix build .#nixosConfigurations.router.config.system.build.toplevel

# Check a module for evaluation errors
nix eval .#nixosConfigurations.router.config.system.build.toplevel

# Build the installer ISO
cd iso && ./build-iso.sh

# Apply an update on the router itself
sudo ./scripts/update-router.sh
```

## Architecture

This is a declarative NixOS router configuration. The entry point is `configuration.nix`, which imports `router-config.nix` and all modules. The intended customization flow is:

1. **`router-config.nix`** — the only file users are expected to edit. It defines a `routerConfig` attribute set consumed by all modules.
2. **`modules/`** — self-contained NixOS modules, each reading from `routerConfig`. They import nothing from `config/`; `configuration.nix` imports both.
3. **`config/`** — concrete per-deployment values (DNS records, DHCP reservations, port forwarding, blocklists) imported directly by `configuration.nix` and passed into module options.

### Module responsibilities

| Module | Responsibility |
|---|---|
| `modules/router.nix` | WAN/LAN bridging, nftables firewall, NAT, port forwarding, per-device traffic counters and blocking, MSS clamping, hardware offloading |
| `modules/dns.nix` | One dnsmasq instance per LAN bridge; DNS records, DHCP, static leases, ad-blocking (daily blocklist fetches), wildcard DNS |
| `modules/secrets.nix` | sops-nix wiring; generates age key on first boot at `/var/lib/sops-nix/key.txt`; exposes decrypted secrets as files |
| `modules/users.nix` | Admin user, passwordless sudo, console auto-login, SSH keys |
| `modules/webui.nix` | FastAPI backend + React/TypeScript frontend served via nginx on port 8080; PostgreSQL for history; Celery+Redis workers; PAM+JWT auth |
| `modules/cake.nix` | CAKE qdisc traffic shaping on WAN; auto/conservative/moderate/aggressive modes |
| `modules/linode-dyndns.nix` | Polls public IP every 5 min and updates Linode DNS records when it changes |
| `modules/apprise.nix` | Apprise notification API wired into the WebUI backend |
| `modules/dashboard.nix` | Legacy Grafana+Prometheus stack (superseded by webui.nix) |

### Type system in router.nix

`modules/router.nix` defines reusable NixOS option types used in `router-config.nix`:
- `portRangeType` — single port or `"start:end"` range string
- `portSpecType` — port + protocol
- `bridgeModule` — full LAN bridge definition (IP, DHCP, DNS config, isolation exceptions, etc.)
- `portForwardModule` — destination IP, ports, protocol

When extending port forwarding or adding LAN segments, follow the existing type definitions rather than adding ad-hoc options.

### Secrets flow

Secrets live in `secrets/` as sops-encrypted files. `modules/secrets.nix` decrypts them at activation time using the age key. Conditional secrets (PPPoE credentials, Linode token, Apprise URLs) are only wired when their corresponding feature is enabled in `routerConfig`. Never hardcode credentials — always add them as sops secrets and reference them via `config.sops.secrets.<name>.path`.

### DNS/DHCP per-network pattern

Each LAN bridge gets its own dnsmasq instance. `modules/dns.nix` iterates over `routerConfig.lans` and generates one systemd service + config file per bridge. The per-network DNS/DHCP settings (records, leases, blocklists, whitelists) come from the `dnsmasq` subattributes on each bridge definition, which are populated from the `config/dnsmasq/` files in `router-config.nix`.

### WebUI integration

The WebUI (`modules/webui.nix`) is a separate upstream project pulled in via the `router-webui` flake input. It connects to a local PostgreSQL instance. Historical metric retention and aggregation windows are configured in `config/webui.nix`. The `scripts/sync-dnsmasq-to-webui.sh` script seeds the WebUI database from the current dnsmasq configuration.

## NixOS version

The flake targets **NixOS 25.11** (`nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11"`). The system state version in `configuration.nix` is `"25.11"`. Do not change the state version unless performing a deliberate upgrade.
