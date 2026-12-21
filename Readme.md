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
| `console-rps` | Console + RPS in console mode | started |

#### Adding RPS to Console

`DEPLOYMENT_MODE=console-rps` starts the `rps` service next to Console, with `RPS_CONSOLE_MODE=true`. In this mode:

- RPS reads and writes Console's PostgreSQL database (`consoledb`) and reads the encryption key Console keeps in Vault (same Vault address, token and secrets path as Console). It makes no call to MPS or to Console's API.
- RPS waits for Console to report healthy before it starts, so Console's migrations have created the schema.
- The admin REST API of RPS is off. RPS serves only its websocket endpoints (`/activate`, `/deactivate`, `/maintenance` through Kong) and a health route. Profiles, CIRA configs, domains and wireless configs are managed in Console.
- Proxy configs and 802.1x identities are not available through RPS in this mode.
- Console's CIRA must stay enabled (`APP_DISABLE_CIRA: "false"`, as this compose file sets it). RPS signs the TLS certificates it gives devices with Console's root certificate, and Console creates that certificate only when CIRA is enabled.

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

`make down` stops whichever mode is running, RPS included if it was started. `make clean` (or `docker compose --profile '*' -f docker-compose.yml -f docker-compose.keycloak.yml down -v; Remove-Item -Recurse generated`) also wipes volumes and generated material — switching modes is cleanest after a `make clean`. In Keycloak mode an `init` container generates a per-deployment TLS cert + RSA token-signing keypair into `./generated/` (gitignored) before Keycloak starts.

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
| **Console / sample-web-ui** (the app) | `https://<MPS_COMMON_NAME>/` | `console` | value of `CONSOLE_USER_NAME` in `.env` (default `standalone`) / value of `CONSOLE_USER_PASSWORD` |
| **Keycloak admin console** | `https://<MPS_COMMON_NAME>:8443/admin/` | `master` | `admin` / value of `KEYCLOAK_ADMIN_PASSWORD` in `.env` |

The `admin` user only exists in the `master` realm. Using it on the app's login screen will fail — the app sends you to the `console` realm, which only contains the user named by `CONSOLE_USER_NAME` (default `standalone`). If you set `CONSOLE_USER_NAME=admin`, that is a separate user in the `console` realm and does not use the Keycloak admin password.

### RPC-Go with Keycloak (reference only)

RPC-Go cannot sign in through a browser, and Console's own login always rejects credentials when Keycloak is enabled, so RPC-Go needs a Keycloak access token. One way to get one is the OAuth password grant, which is off by default. The steps below are for reference only, not a recommended production setup.

1. Set `KEYCLOAK_DIRECT_ACCESS_GRANTS=true` in `.env`.
2. Apply it. The realm is generated once, so remove the generated Keycloak and Kong files, run `make up-keycloak`, then recreate the services:

   ```bash
   docker run --rm -v "$PWD/generated:/g" alpine sh -c 'rm -rf /g/keycloak /g/kong'
   make up-keycloak
   docker compose -f docker-compose.yml -f docker-compose.keycloak.yml up -d --force-recreate keycloak kong
   ```

3. Sign in to the app once in a browser as the `CONSOLE_USER_NAME` user and complete the profile Keycloak asks for (email, first name, last name). Keycloak 26 refuses a password grant for an account without it. Repeat this step after each realm import.
4. Request a token and give it to RPC-Go in `AUTH_TOKEN`:

   ```bash
   TOKEN=$(curl -sk -d grant_type=password -d client_id=device-management-toolkit \
     --data-urlencode "username=<CONSOLE_USER_NAME>" --data-urlencode "password=<CONSOLE_USER_PASSWORD>" \
     https://<MPS_COMMON_NAME>:8443/realms/console/protocol/openid-connect/token | jq -r .access_token)
   AUTH_TOKEN="$TOKEN" sudo --preserve-env=AUTH_TOKEN rpc activate \
     --url "https://<MPS_COMMON_NAME>/api/v1/admin/profiles/export/<profile>?domainName=<domain>" -n --skip-amt-cert-check
   ```

Tokens last about an hour. Set the value back to `false` when you no longer need it: the password grant lets any client that knows a user's password obtain a token.

Keycloak mode serves **two** self-signed certs — accept **both**, or login will hang:

1. `https://<MPS_COMMON_NAME>:8443/` — Keycloak. Login redirects here and the SPA makes silent token fetches to it; until the cert is accepted those fail and the page appears to stall. `make up-keycloak` opens this URL first for that reason.
2. `https://<MPS_COMMON_NAME>/` — the app, via Kong.

Each cert is unique per clone. Console's server-side OIDC discovery skips TLS verification (`AUTH_TLS_SKIP_VERIFY=true`) so it doesn't need the cert trusted; the browser still does. Don't reuse this skip-verify behavior in production.

### Multi-tenancy (Keycloak mode)

With `make up-keycloak` you can host several tenants on one deployment. Each user's tenant is declared in Keycloak and carried as a claim in the signed access token. Kong verifies the token, removes any `x-tenant-id` header the client sent, and sets `x-tenant-id` from the claim before the request reaches Console. A client cannot choose its own tenant. Console keeps reading `x-tenant-id` as before, so it must only be reachable through Kong (its ports are not published to the host).

**Settings in `.env`** (all off or default unless you change them):

| Setting | Default | Meaning |
|---|---|---|
| `TENANCY_ENABLED` | `false` | `true` turns on the Kong tenant logic. A token without a valid tenant claim is then rejected with 403. With `false`, Kong leaves the header alone, as before. |
| `TENANT_CLAIM` | `tenantid` | Name of the access token claim that carries the tenant. Letters, digits, `_` and `-`. |
| `CONSOLE_USER_TENANT` | empty | Tenant for the main app user (`CONSOLE_USER_NAME`). Set it so that user keeps working when `TENANCY_ENABLED=true`, otherwise Kong rejects its requests. |
| `TENANCY_DEMO_USERS` | `false` | `true` adds two demo users, `tenant-a-user` and `tenant-b-user`, with the `CONSOLE_USER_PASSWORD` password. |

These are rendered into `generated/`, so apply a change the same way as the other realm settings: remove the generated Keycloak and Kong files, run `make up-keycloak`, then recreate the services:

```bash
docker run --rm -v "$PWD/generated:/g" alpine sh -c 'rm -rf /g/keycloak /g/kong'
make up-keycloak
docker compose -f docker-compose.yml -f docker-compose.keycloak.yml up -d --force-recreate keycloak kong
```

**Declaring the tenant in Keycloak** (done for you in the generated realm):

1. Give each user a `tenant_id` attribute. Use letters, digits, `_` and `-`, up to 64 characters, starting with a letter or digit. Only an administrator can set it. The realm declares the attribute in its user profile so that Keycloak keeps it.
2. The client `device-management-toolkit` has a mapper named `tenant-claim` that copies the attribute into the **access token** under the claim named by `TENANT_CLAIM`.
3. Check by decoding an access token: it shows the claim next to `iss` and `aud`.

To add a tenant, create users in the `console` realm and set their `tenant_id` attribute.

**Try it** with `TENANCY_ENABLED=true` and `TENANCY_DEMO_USERS=true`. The two demo users can request a token with the password grant (see the RPC-Go section for the request and for `KEYCLOAK_DIRECT_ACCESS_GRANTS`):
- A request with `tenant-a-user`'s token creates and lists data only for `tenant-a`. `tenant-b-user` sees none of it, and the same name can exist in both tenants.
- Sending `x-tenant-id: tenant-b` with `tenant-a-user`'s token changes nothing. Kong replaces the header.
- A token without the claim, such as the main app user's, gets `403 {"message":"tenant claim missing or invalid"}`.

Data created before tenant mode is on has an empty tenant and is not visible to tenant users.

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
