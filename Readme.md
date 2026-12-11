# Device Management Toolkit — Deployment

[![Discord](https://img.shields.io/discord/1063200098680582154?style=for-the-badge&label=Discord&logo=discord&logoColor=white&labelColor=%235865F2&link=https%3A%2F%2Fdiscord.gg%2FDKHeUNEWVH)](https://discord.gg/DKHeUNEWVH)

> **Disclaimer:** The main branch contains v3, which is in active development and **not ready for production use**. For production-ready deployments, see [tagged releases](../../releases). If you are using v2, see the [`v2`](../../tree/v2) branch.

**This repository** provides cloud and on-premises deployment configurations for v3 components including Console, mps-router, and related services. Use this README to try out the currently supported deployment options. Documentation for v3 will be updated as planned features are completed.

## 📌 Version Information

**This branch contains v3 (in development).** 

- **Using v2?** See the [`v2`](../../tree/v2) branch for all v2 maintenance and updates. v2 receives security updates, critical fixes, and minor improvements while v3 is being built.
- **v3 Status:** The replacement for the historical MPS+RPS split. Not yet ready for production.
- **Production Releases:** Check [tagged releases](../../releases) for production-ready versions. All other commits are in-development.

## Clone

```bash
git clone --recursive https://github.com/device-management-toolkit/deployment.git
```

The `--recursive` flag is required — this repository uses git submodules under `services/`.

## Get Started

### Local development with Docker Compose

There are two auth modes. **Simple** (the default) uses Console's built-in login. **Keycloak** swaps in a bundled Keycloak OIDC IdP (a stand-in for a 3rd-party IdP like Auth0 / Entra). The Keycloak stack is layered on top of the simple one via `docker-compose.keycloak.yml`.

Which Cloud-v3 deployment model runs is set by `DEPLOYMENT_MODE` in `.env`, read automatically by `make up`:

| `DEPLOYMENT_MODE` | Model | RPS |
| --- | --- | --- |
| `console` (default) | Console + RPC-Go only | not started |
| `console-rps` | Console + RPS, secrets in the database | started |
| `console-rps-vault` | Console + RPS, secrets in Vault | started |

RPS has Vault access in both `console-rps` and `console-rps-vault` — which one it actually stores secrets in is a `DEPLOYMENT_MODE` check in RPS's own code, not an infra-level difference.

**Linux / macOS / WSL**:

```bash
make up            # simple console auth (default)
make up-keycloak   # bundled Keycloak OIDC
```

**Windows (PowerShell)**:

```powershell
./scripts/bootstrap-env.ps1
# simple (default):
docker compose up -d --build
# keycloak:
docker compose -f docker-compose.yml -f docker-compose.keycloak.yml up -d --build
```

The bootstrap step (run automatically by `make`, or `./scripts/bootstrap-env.ps1` on Windows) creates `.env` from `.env.template` if missing, auto-detects your host's LAN IP for `MPS_COMMON_NAME` (so AMT devices reach this host over CIRA and TLS certs match — getting this wrong is a common gotcha), fills any blank password fields with random values, and translates `DEPLOYMENT_MODE` into the Compose profile that actually starts or skips RPS. Override `MPS_COMMON_NAME` in `.env` if you have a DNS name or want a different IP.

When upgrading an existing stack to use MPS-Router, Compose recreates Kong once to load the updated upstream. This briefly interrupts traffic and CIRA connections; subsequent starts do not recreate Kong unless its configuration changes.

### MPS-Router (local)

MPS-Router is included in the Docker Compose stack. Kong sends Console REST requests through MPS-Router, which looks up a device's `mpsInstance` in PostgreSQL and forwards the request to that Console instance. CIRA traffic on port 4433 continues to go directly to Console.

Start the stack using the authentication mode you are running: `make up` for simple authentication or `make up-keycloak` for Keycloak. Then check the router health:

```bash
docker compose ps mpsrouter
docker compose exec mpsrouter /app --health
MPS_COMMON_NAME=$(sed -n 's/^MPS_COMMON_NAME=//p' .env)
curl -k -i "https://${MPS_COMMON_NAME}/healthz"
```

The health command checks the router's database connection. The `/healthz` request verifies the Kong-to-router-to-Console path.

To run multiple Console containers locally, use the same Compose files as the currently running stack. The Keycloak command must include the overlay; a base-only `up` would switch the recreated services back to simple authentication.

```bash
# Simple authentication
docker compose -f docker-compose.yml up -d --build --scale console=2

# Keycloak authentication
docker compose -f docker-compose.yml -f docker-compose.keycloak.yml up -d --build --scale console=2

docker compose ps console
for container in $(docker compose ps -q console); do
  docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$container"
done
```

For a temporary routing test, update a test device's `mpsInstance` to one of the printed Console container IPs (replace the example values):

```bash
docker compose exec -T db sh -c 'exec psql -U "$POSTGRES_USER" -d consoledb "$@"' sh \
  -c "UPDATE devices SET mpsinstance='CONSOLE_IP' WHERE guid='DEVICE_GUID';"
curl -k -H "Authorization: Bearer JWT" \
  "https://${MPS_COMMON_NAME}/api/v1/devices/DEVICE_GUID"
```

Confirm that the request reaches the selected replica; repeat with the other replica's address. The router uses the recorded `mpsInstance` as the destination host, so the value must be reachable from the Compose network.

**Limitation:** the current Console code does not automatically register a distinct reachable `mpsInstance` for each Compose replica. The manual mapping above tests the router's lookup and forwarding, but automatic multi-instance affinity requires Console-side instance registration; scaling `console` alone does not satisfy that behavior.

`make down` stops either mode. `make clean` (or `docker compose --profile '*' -f docker-compose.yml -f docker-compose.keycloak.yml down -v; Remove-Item -Recurse generated`) also wipes volumes and generated material — switching modes is cleanest after a `make clean`. In Keycloak mode an `init` container generates a per-deployment TLS cert + RSA token-signing keypair into `./generated/` (gitignored) before Keycloak starts.
Once the stack is up, `make` opens your browser at `https://<MPS_COMMON_NAME>/` (the app is served over HTTPS via Kong with a self-signed cert, so accept the browser warning). On Windows, open that URL manually after `docker compose up`.

If you'd rather configure manually: copy `.env.template` to `.env`, fill the fields yourself, then run the compose command for your mode.

### Login

#### Simple mode (default)

Console handles authentication itself. Log in at `https://<MPS_COMMON_NAME>/` (accept the self-signed cert warning) with `standalone` / the value of `AUTH_ADMIN_PASSWORD` in `.env` (auto-generated by bootstrap).

#### Keycloak mode

Authentication is handled by the bundled Keycloak instance. On first start it imports a realm export and creates a `console` realm.

Two distinct logins, two different realms — don't mix them up:

| Where | URL | Realm | Credentials |
| --- | --- | --- | --- |
| **Console / sample-web-ui** (the app) | `https://<MPS_COMMON_NAME>/` | `console` | `standalone` / value of `CONSOLE_USER_PASSWORD` in `.env` |
| **Keycloak admin console** | `https://<MPS_COMMON_NAME>:8443/admin/` | `master` | `admin` / value of `KEYCLOAK_ADMIN_PASSWORD` in `.env` |

The `admin` user only exists in the `master` realm. Using it on the app's login screen will fail — the app sends you to the `console` realm, which only contains the `standalone` user.

Keycloak mode serves **two** self-signed certs — accept **both**, or login will hang:

1. `https://<MPS_COMMON_NAME>:8443/` — Keycloak. Login redirects here and the SPA makes silent token fetches to it; until the cert is accepted those fail and the page appears to stall. `make up-keycloak` opens this URL first for that reason.
2. `https://<MPS_COMMON_NAME>/` — the app, via Kong.

Each cert is unique per clone. Console's server-side OIDC discovery skips TLS verification (`AUTH_TLS_SKIP_VERIFY=true`) so it doesn't need the cert trusted; the browser still does. Don't reuse this skip-verify behavior in production.

### Cloud deployment (Azure)

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fdevice-management-toolkit%2Fcloud-deployment%2Fmain%2FazureDeploy.json)

Alternatively, use Azure CLI:

```bash
az group create --name dmt-console --location eastus
az deployment group create --resource-group dmt-console --template-file azureDeploy.json
```

> ARM template retained for compatibility. Migration to Bicep is planned.

### Cloud Kubernetes (AKS, GKE, EKS)

```bash
helm install console ./charts -f ./charts/values-cloud.yaml
```

Enables headless Console + sample-web-ui + kong API gateway + mps-router.

### On-premises Kubernetes

```bash
helm install console ./charts -f ./charts/values-onprem.yaml
```

Console with built-in UI; no kong, no sample-web-ui, no mps-router.

### On-premises native (macOS, Linux, Windows)

See [`installers/`](./installers) for native installer status.

## Repository Layout

- `services/` — git submodules (Console, RPS, sample-web-ui, mps-router).
- `azureDeploy.json` — Azure ARM deployment.
- `charts/` — Helm chart with `values-cloud.yaml` and `values-onprem.yaml` overlays.
- `installers/` — Console native installers (on-prem).
- `docker-compose.yml` — local-dev / cloud-style stack.

## Branches

- `main` (this branch) — v3, active development. Replaces the historical MPS+RPS split.
- `v2` — Previous release. Receives security updates, critical fixes, and minor improvements.

## Additional Resources

- Documentation for v3 will be updated as planned features are completed. For v2 documentation, see the [docs site][docs]
- [Open a new issue](./issues)
- [Security policy](SECURITY.md)
- [Discord](https://discord.gg/DKHeUNEWVH)

[docs]: https://device-management-toolkit.github.io/docs
