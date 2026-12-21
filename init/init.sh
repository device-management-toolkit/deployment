#!/bin/sh
set -e

GEN=/generated
TPL=/templates
HOST=${MPS_COMMON_NAME:-localhost}
REALM_EXPORT_PATH=$GEN/keycloak/realm-export.json
KONG_CONFIG_PATH=$GEN/kong/kong.yaml

mkdir -p "$GEN/keycloak/tls" "$GEN/keycloak" "$GEN/kong"

normalize_output_path() {
  output_path=$1

  if [ -d "$output_path" ]; then
    rmdir "$output_path" 2>/dev/null || rm -rf "$output_path"
  fi
}

normalize_output_path "$REALM_EXPORT_PATH"
normalize_output_path "$KONG_CONFIG_PATH"

if [ ! -f "$GEN/keycloak/tls/tls.crt" ]; then
  # An IPv4 literal must go in an IP SAN, not a DNS SAN — and the auto-detected
  # MPS_COMMON_NAME is usually a LAN IP.
  case "$HOST" in
    *[!0-9.]*) HOST_SAN="DNS:$HOST" ;;
    *)         HOST_SAN="IP:$HOST" ;;
  esac
  echo "[init] generating Keycloak TLS cert (CN=$HOST)"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -subj "/CN=$HOST" \
    -addext "subjectAltName=$HOST_SAN,DNS:keycloak,DNS:localhost,IP:127.0.0.1" \
    -keyout "$GEN/keycloak/tls/tls.key" \
    -out "$GEN/keycloak/tls/tls.crt" 2>/dev/null
fi

chmod 644 "$GEN/keycloak/tls/tls.key" "$GEN/keycloak/tls/tls.crt"

if [ ! -f "$REALM_EXPORT_PATH" ] || [ ! -f "$KONG_CONFIG_PATH" ]; then
  echo "[init] generating token signing keypair and templating configs"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -subj "/CN=keycloak-token-signer" \
    -keyout /tmp/sign.key -out /tmp/sign.crt 2>/dev/null

  PRIV=$(openssl pkcs8 -topk8 -nocrypt -in /tmp/sign.key -outform DER | base64 | tr -d '\n')
  CERT=$(openssl x509 -in /tmp/sign.crt -outform DER | base64 | tr -d '\n')
  PUB_INDENTED=$(openssl x509 -in /tmp/sign.crt -pubkey -noout | sed 's/^/      /')

  PASS=${CONSOLE_USER_PASSWORD:-}
  USER_NAME=${CONSOLE_USER_NAME:-standalone}
  # Only the literal "true" turns the password grant on; anything else leaves it off.
  case "${KEYCLOAK_DIRECT_ACCESS_GRANTS:-false}" in
    true) DIRECT_GRANTS=true ;;
    *)    DIRECT_GRANTS=false ;;
  esac
  [ -z "$PASS" ] && echo "[init] WARNING: CONSOLE_USER_PASSWORD is empty; run scripts/bootstrap-env.sh or set it in .env"

  # Multi-tenancy. TENANCY_ENABLED turns on the Kong tenant header logic, TENANT_CLAIM names the access
  # token claim that carries the tenant, TENANCY_DEMO_USERS adds two demo users (tenant-a, tenant-b).
  case "${TENANCY_ENABLED:-false}" in true) TENANCY=true ;; *) TENANCY=false ;; esac
  case "${TENANCY_DEMO_USERS:-false}" in true) DEMO_USERS=true ;; *) DEMO_USERS=false ;; esac
  TENANT_CLAIM_NAME=${TENANT_CLAIM:-tenantid}
  case "$TENANT_CLAIM_NAME" in
    ""|*[!A-Za-z0-9_-]*) echo "[init] ERROR: TENANT_CLAIM must contain only letters, digits, _ or -"; exit 1 ;;
  esac

  # Optional tenant for the main app user (CONSOLE_USER_NAME). Without it the user has no tenant claim, and
  # Kong rejects its requests while tenant mode is on.
  USER_TENANT_ATTR=""
  if [ -n "${CONSOLE_USER_TENANT:-}" ]; then
    case "$CONSOLE_USER_TENANT" in
      [A-Za-z0-9]*) ;;
      *) echo "[init] ERROR: CONSOLE_USER_TENANT must start with a letter or digit"; exit 1 ;;
    esac
    case "$CONSOLE_USER_TENANT" in
      *[!A-Za-z0-9_-]*) echo "[init] ERROR: CONSOLE_USER_TENANT must contain only letters, digits, _ or -"; exit 1 ;;
    esac
    [ ${#CONSOLE_USER_TENANT} -le 64 ] || { echo "[init] ERROR: CONSOLE_USER_TENANT is longer than 64 characters"; exit 1; }
    USER_TENANT_ATTR=" \"attributes\": { \"tenant_id\": [\"$CONSOLE_USER_TENANT\"] },"
  fi

  : > /tmp/demo-users.json
  if [ "$DEMO_USERS" = true ]; then
    for t in a b; do
      cat >> /tmp/demo-users.json <<DEMO
,
    {
      "username": "tenant-$t-user",
      "enabled": true,
      "emailVerified": true,
      "firstName": "Tenant",
      "lastName": "$t",
      "email": "tenant-$t-user@example.com",
      "attributes": { "tenant_id": ["tenant-$t"] },
      "credentials": [ { "type": "password", "value": "__CONSOLE_USER_PASSWORD__", "temporary": false } ],
      "realmRoles": [ "default-roles-console" ]
    }
DEMO
    done
  fi

  # Kong: with tenant mode on, the verified token decides the tenant. Any x-tenant-id header sent by the
  # client is removed on every Console route, then set from the claim on the routes that verify the token.
  : > /tmp/tenant-plugins.yaml
  if [ "$TENANCY" = true ]; then
    cat > /tmp/tenant-set.lua <<LUA
-- The jwt plugin has already verified the token on this route.
local claim = "$TENANT_CLAIM_NAME"
kong.service.request.clear_header("x-tenant-id")
local auth = kong.request.get_header("authorization")
local token = auth and auth:match("^[Bb]earer%s+(.+)\$")
local payload = token and token:match("^[^.]+%.([^.]+)%.")
local tenant
if payload then
  payload = payload:gsub("%-", "+"):gsub("_", "/")
  payload = payload .. string.rep("=", (4 - #payload % 4) % 4)
  local decoded = ngx.decode_base64(payload)
  local claims = decoded and require("cjson.safe").decode(decoded)
  local value = type(claims) == "table" and claims[claim]
  if type(value) == "string" and #value <= 64 and value:match("^[A-Za-z0-9][A-Za-z0-9_%-]*\$") then
    tenant = value
  end
end
if not tenant then
  return kong.response.exit(403, { message = "tenant claim missing or invalid" })
end
kong.service.request.set_header("x-tenant-id", tenant)
LUA
    echo 'kong.service.request.clear_header("x-tenant-id")' > /tmp/tenant-clear.lua
    for r in console-api-route console-redirection-route; do
      { printf '%s\n' "- name: post-function" "  route: $r" "  config:" "    access:" "    - |"; sed 's/^/      /' /tmp/tenant-set.lua; } >> /tmp/tenant-plugins.yaml
    done
    for r in console-login-route console-health-route console-version-route console-relay-route; do
      { printf '%s\n' "- name: post-function" "  route: $r" "  config:" "    access:" "    - |"; sed 's/^/      /' /tmp/tenant-clear.lua; } >> /tmp/tenant-plugins.yaml
    done
  fi

  awk -v priv="$PRIV" -v cert="$CERT" -v host="$HOST" -v pass="$PASS" -v user="$USER_NAME" -v grants="$DIRECT_GRANTS" -v claim="$TENANT_CLAIM_NAME" -v demofile=/tmp/demo-users.json -v usertenant="$USER_TENANT_ATTR" '
    BEGIN { while ((getline l < demofile) > 0) demo = demo (demo == "" ? "" : "\n") l }
    { sub(/__TENANT_DEMO_USERS__/, demo);
      gsub(/__TENANT_CLAIM__/, claim);
      sub(/__CONSOLE_USER_TENANT__/, usertenant);
      gsub(/__SIGNING_PRIVATE_KEY__/, priv);
      gsub(/__SIGNING_CERTIFICATE__/, cert);
      gsub(/__CONSOLE_USER_NAME__/, user);
      gsub(/__KEYCLOAK_DIRECT_ACCESS_GRANTS__/, grants);
      gsub(/__CONSOLE_USER_PASSWORD__/, pass);
      gsub(/__MPS_COMMON_NAME__/, host);
      print }
  ' "$TPL/realm-export.json.tpl" > "$REALM_EXPORT_PATH"

  awk -v pub="$PUB_INDENTED" -v host="$HOST" -v pluginfile=/tmp/tenant-plugins.yaml '
    /^__TENANT_PLUGINS__$/ { while ((getline l < pluginfile) > 0) print l; next }
    { gsub(/__KEYCLOAK_PUBKEY__/, pub);
      gsub(/__MPS_COMMON_NAME__/, host);
      print }
  ' "$TPL/kong.yaml.tpl" > "$KONG_CONFIG_PATH"

  rm -f /tmp/sign.key /tmp/sign.crt /tmp/demo-users.json /tmp/tenant-plugins.yaml /tmp/tenant-set.lua /tmp/tenant-clear.lua
fi

echo "[init] done"
