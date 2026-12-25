# Samples

## Prerequisites

Create a kubernetes cluster and install flux

```shell
# deploy flux
helm upgrade flux --install --create-namespace --namespace sre service/flux

# update flux
kubectl apply -f hack/samples/repository.yaml
kubectl apply -f hack/samples/flux.yaml

# namespaces
kubectl create namespace cicd
kubectl create namespace ucp
```

## Core Services

```shell
kubectl apply -f hack/samples/core/operator.yaml

kubectl apply -f hack/samples/core/envoy.yaml
kubectl apply -f hack/samples/core/eso.yaml
kubectl apply -f hack/samples/core/certmanager.yaml
kubectl apply -f hack/samples/core/trust.yaml

envsubst < hack/samples/core/gateway.yaml | kubectl apply -f -
```

## Identity Services

### Keycloak

Keycloak runs in the `iam` namespace under the Keycloak operator. `harbor/keycloak.yaml` installs the
operator in `operators`, then the Keycloak server, a Percona PostgreSQL cluster, the realm import
named by `KEYCLOAK_REALM_NAME` and the gateway route. External Secrets generates the bootstrap `admin`
password from the `password-generator` ClusterGenerator, so no credential is committed.

Set the realm variables from `hack/samples/example.env` in `hack/samples/.env` (git-ignored). The
Vault and MinIO samples read the same variables:

| Variable                      | Purpose                                 |
| ----------------------------- | --------------------------------------- |
| `KEYCLOAK_REALM_NAME`         | Realm id and name shared by the clients |
| `KEYCLOAK_REALM_DISPLAY_NAME` | Realm display name                      |

```shell
set -a && source hack/samples/.env && set +a

envsubst < hack/samples/harbor/keycloak.yaml | kubectl apply -f -

kubectl -n iam get keycloak,keycloakrealmimport,externalsecret
```

Read the bootstrap admin password:

```shell
kubectl -n iam get secret keycloak-admin-password -o jsonpath='{.data.password}' | base64 -d; echo
```

> [!IMPORTANT]
> Keycloak creates the bootstrap admin only when it creates the master realm. If the database
> already holds a master realm that was created without `bootstrapAdmin`, sign-in fails with
> `user_not_found` and the Keycloak log shows only a `temp-admin` user whose password is gone.

To recover on a fresh install, reset the Keycloak schema and restart the pod so that Keycloak
bootstraps again with the generated admin:

> [!CAUTION]
> The reset below drops every realm, user and client in the Keycloak database. Run it only on a
> fresh install, before anything else depends on this Keycloak.

```shell
kubectl -n iam exec "$(kubectl -n iam get pod -l postgres-operator.crunchydata.com/role=primary -o name)" \
  -c database -- psql -d keycloak \
  -c 'DROP SCHEMA keycloak CASCADE; CREATE SCHEMA keycloak AUTHORIZATION keycloak;'

kubectl -n iam delete pod keycloak-0
```

The database user and name are `keycloak`, not the Percona default `keycloak-postgres`. Keycloak runs
an unquoted `SET SEARCH_PATH TO <user>` at startup, which fails on a name with a hyphen.

#### OIDC clients

Applications register with Keycloak through `KeycloakOIDCClient` resources, rendered by the
`clients` list of the `keycloak` chart. A client resource must live in the same namespace as the
Keycloak resource, so each `*-keycloak-client` release uses `targetNamespace: iam`. The client secret
is generated in `iam` and synced into the application's namespace by a ClusterSecretStore:

| Application | Sample                   | Client release          | Secret in the application namespace       |
| ----------- | ------------------------ | ----------------------- | ----------------------------------------- |
| Coder       | `harbor/coder.yaml`      | `coder-oidc-client`     | `coder-oidc-credential` in `cicd`         |
| Gitea       | `harbor/gitea.yaml`      | `gitea-oidc-client`     | `gitea-oidc-credential` in `cicd`         |
| MinIO       | `optional/minio.yaml`    | `minio-keycloak-client` | `minio-oidc-client` in `minio`            |
| MSR         | `harbor/msr.yaml`        | `msr-oidc-client`       | `msr-oidc-credential` in `cicd`           |
| NetBox      | `ucp/netbox.yaml`        | `netbox-oidc-client`    | `netbox-oidc-credential` in `ucp`         |
| Pinniped    | `harbor/supervisor.yaml` | `pinniped-oidc-client`  | `pinniped-oidc-client` in `iam` (no sync) |
| Temporal    | `harbor/temporal.yaml`   | `temporal-oidc-client`  | `temporal-oidc-credential` in `temporal`  |
| Vault       | `ucp/vault.yaml`         | `vault-keycloak-client` | `vault-oidc-client` in `ucp`              |

`harbor/keycloak.yaml` also creates the `external-secrets-store-iam` store and the read-only
`oidc-client-reader` RBAC. The Role names each readable Secret, so add the Secret of any new client to
its `resourceNames`. The client releases reconcile only once Keycloak and the `KEYCLOAK_REALM_NAME`
realm exist, and the Vault release depends on `vault-keycloak-client`, so apply
`harbor/keycloak.yaml` before `ucp/vault.yaml`.

#### Groups claim

Vault, NetBox, MSR, Gitea and Coder take admin rights from the `groups` claim of the token. `KeycloakOIDCClient`
has no client-scope or mapper fields, so the realm import creates a `groups` client scope instead (a
Group Membership mapper with token claim name `groups` and full group path off, in the ID token,
access token and userinfo) and makes it a realm default scope. The import creates the groups too, and
both happen only when it creates a new realm.

| Application | Admin groups              | How the application uses the claim                                                                                                                                                                                                    |
| ----------- | ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Coder       | `admins`, `coder-admins`  | `harbor/coder.yaml` maps both groups to the `owner` role (`CODER_OIDC_USER_ROLE_MAPPING`). Role sync is a Coder Premium/Enterprise feature; without a licence the mapping is ignored and the first user to sign in becomes the owner. |
| Gitea       | `gitea-admins` (only)     | `harbor/gitea.yaml` sets the OAuth source's `adminGroup`. Gitea accepts a single admin group, so, as with MSR, membership of `admins` alone gives no Gitea admin.                                                                     |
| MSR         | `msr-admins` (only)       | `harbor/msr.yaml` sets `oidc_admin_group`. Harbor accepts a single admin group and matches it exactly, and Keycloak lists only the groups a user belongs to directly, so membership of `admins` alone gives no Harbor admin.          |
| NetBox      | `admins`, `netbox-admins` | `ucp/netbox.yaml` adds a last pipeline step, `netbox_sso.set_admin_from_groups`, that sets superuser on every login for these groups and clears it for everyone else. A token without a `groups` claim loses superuser.               |
| Pinniped    | none enforced             | `harbor/supervisor.yaml` maps the `email` claim to the username and passes `groups` through. The concierge `rbac` list (`optional/concierge.yaml`) decides what each group may do in the cluster.                                     |
| Temporal    | none enforced             | `harbor/temporal.yaml` only signs users in to the Web UI, so every realm user has full access. The realm import creates `temporal-admins` for a future JWT setup (see Temporal, Authentication).                                      |
| Vault       | `admins`, `vault-admins`  | The `admin` role accepts only users with one of these groups and grants the `superuser` policy. The `default` role lets any realm user in with the `default` policy. Sign in with `bao login -method=oidc role=admin`.                |

1. The realm import creates the `groups` scope. On a realm that already existed, create it by hand:
   under Client scopes, create a scope `groups` of type Default and add a mapper of type Group
   Membership with token claim name `groups` and full group path turned off, adding the claim to
   the ID token and to userinfo.
2. Under Clients, open `vault`, `netbox`, `msr`, `gitea` or `coder`, then Client scopes, and check that `groups` is a
   Default scope. On a realm that already existed, add it. A client recreated on such a realm needs
   this step again.
3. Under Groups, add your users to the groups of the table. `vault-admins`, `netbox-admins`,
   `gitea-admins`, `coder-admins`, `msr-admins` and `temporal-admins` are subgroups of `admins`, which the import creates. On a realm that already existed,
   create the missing subgroup under `admins`. Membership of `admins` grants admin on Vault,
   NetBox and Coder at once, but not on Gitea or MSR, which need `admins/gitea-admins` and `admins/msr-admins`. MinIO needs `admins/consoleAdmin`
   on top (see MinIO policy mapping).
4. Check the result under Clients, the client, Client scopes, Evaluate. Pick a user and open the
   generated ID token: it must contain the expected `groups`, for example `"groups": ["msr-admins"]`.

Harbor also refuses `oidc_auth` once local users other than `admin` exist.

#### MinIO policy mapping

MinIO reads the policy names of a user from the `policy` claim of the token. A user without that
claim cannot sign in. The claim comes from a `policy` group attribute, whose values are built-in
MinIO policy names. The realm import sets it: `admins/consoleAdmin` carries `consoleAdmin`, so only
its members are MinIO administrators. The attribute is not on `admins` itself, because subgroups
inherit a parent's attributes and members of `vault-admins` and `netbox-admins` would become MinIO
administrators too. A member of `admins` therefore needs `admins/consoleAdmin` as well for MinIO.
`users` carries
`consolereadonly` and `readonly`, so every member of it or of a subgroup can browse and read, and
`users/devs/readwrite` adds `readwrite`. Keycloak must emit the claim, which again takes a one-time
step in the realm's admin console:

1. Under Clients, open `minio`, then Client scopes, then `minio-dedicated`, and add a mapper by
   configuration of type User Attribute. Set the user attribute and the token claim name to
   `policy`, turn Multivalued and Aggregate attribute values on, and add the claim to the ID token
   and to userinfo. Aggregation is what includes the attribute of the groups and of their parent
   groups. The `groups` scope (see Groups claim) does not help here, because it emits a claim named
   `groups`, not `policy`.
2. Under Groups, add your users to `admins/consoleAdmin`. For other access levels, add them to
   `users` or one of its subgroups (read-only), or to `users/devs/readwrite` (adds write). Policy
   names are case-sensitive: check the exact spelling under Access, IAM Policies in the MinIO
   Console. On a realm that already existed, set the `policy` attribute on
   `admins/consoleAdmin` (`consoleAdmin`), `users` (`consolereadonly` and `readonly`) and
   `users/devs/readwrite` (`readwrite`) by hand, and leave `admins` without the attribute.
3. Check the result under Clients, `minio`, Client scopes, Evaluate. Pick a user and open the
   generated ID token: it must contain `"policy": ["consoleAdmin"]`.

A user who belongs to none of these groups has no `policy` claim, and the Console reports a bare
`Error from IDP` after the Keycloak sign-in. That is expected: add the user to a group.

The mapper is not declarative: the `KeycloakOIDCClient` CRD has no field for protocol mappers or
client scopes. Whenever the `minio` client is recreated, for example by renaming or reinstalling
its `minio-oidc-client` release, the mapper is lost and the Console shows the same bare
`Error from IDP` again. Re-add the mapper (step 1) and check the token under Evaluate (step 3).

#### SAML scope on an existing realm

The realm import creates the `saml` client scope, shared by every SAML client (SonarQube today), and the
`sonar-administrators` group. On a realm that already existed, create them by hand in the Keycloak admin console:

1. Under Client scopes, create a scope `saml` with protocol SAML and type Default. Turn on Display on consent
   screen and turn off Include in token scope, as on `groups`.
2. Open the scope, Mappers, Configure a new mapper, and add four mappers. The attribute name format is
   Basic for all of them.

   | Name       | Mapper type   | Setting                                         | SAML attribute name                              |
   | ---------- | ------------- | ----------------------------------------------- | ------------------------------------------------ |
   | `username` | User Property | Property `username`                             | `username`                                       |
   | `name`     | User Property | Property `firstName`                            | `name`                                           |
   | `email`    | User Property | Property `email`                                | `email`                                          |
   | `groups`   | Group list    | Single Group Attribute off, Full group path off | Group attribute name `groups` (default `member`) |

3. On the Client scopes list, set the Assigned type of `saml` to Default, so that every new SAML client
   gets it. A client that already exists, such as `sonarqube`, needs it under Clients, the client, Client
   scopes, Add client scope, Default. Keycloak's built-in `saml_organization` scope can stay as it is.
4. Under Groups, open `admins`, create the subgroup `sonar-administrators`, and add the SonarQube
   administrators to it. SonarQube treats that exact name as its admin group.
5. Check the result under Clients, `sonarqube`, Client scopes, Evaluate. Pick a user and generate the SAML
   assertion: it must contain `username`, `name`, `email` and `groups`.

## Infra Services

Vault (OpenBao) auto-unseals with a NetHSM through PKCS#11 and initializes itself from the
`initialize` stanzas in its config, which create the `admin` userpass user. No recovery key or
root token is generated. It also registers Keycloak as an OIDC login, so apply the Identity
Services section first. Set the NetHSM variables from `hack/samples/example.env` in
`hack/samples/.env` (git-ignored) before applying anything below:

| Variable                     | Purpose                                               |
| ---------------------------- | ----------------------------------------------------- |
| `NETHSM_ADDRESS`             | NetHSM host or `host:port` reachable from the cluster |
| `NETHSM_OPERATOR_USERNAME`   | NetHSM user with the Operator role                    |
| `NETHSM_OPERATOR_PASSPHRASE` | That user's passphrase, used as the seal `pin`        |

The NetHSM must be version 5.0 or later and hold the key `bao-root-rsa`
(`RSA_Decryption_OAEP_SHA256`) with a `label` set to `bao-root-rsa`. The PKCS#11 library matches
the seal's `key_label` against that label, so a key with only an id is never found.

```shell
set -a && source hack/samples/.env && set +a

# optional: local NetHSM test instance (NETHSM_ADDRESS=<host-ip>:8443, operator/OperatorOperator)
docker compose -f hack/samples/compose.yml --profile nethsm-only up -d

kubectl -n ucp create configmap p11nethsm \
  -o=yaml \
  --dry-run=client \
  --from-literal=p11nethsm.conf="$(envsubst < hack/samples/p11nethsm.conf)" | kubectl apply -f -

kubectl apply -f hack/samples/ucp/ldap.yaml

envsubst < hack/samples/ucp/vault.yaml | kubectl apply -f -
envsubst < hack/samples/ucp/netbox.yaml | kubectl apply -f -
```

### Local HSM scenarios (compose profiles)

`hack/samples/compose.yml` runs the HSM side of the vault seal locally, selected by a profile.
`COMPOSE_PROFILES` in `example.env` defaults to `softhsm`. Pick one profile at a time; the Cosmian
profiles publish the same ports.

| Profile       | Runs                                    | Platforms    | Status                         |
| ------------- | --------------------------------------- | ------------ | ------------------------------ |
| `softhsm`     | Cosmian KMS with SoftHSM2 behind it     | arm64, amd64 | Same steps as the tested setup |
| `nethsm`      | Cosmian KMS with a NetHSM test instance | amd64 only   | Untested                       |
| `nethsm-only` | The NetHSM test instance, no Cosmian    | amd64 only   | Existing service               |

```shell
docker compose -f hack/samples/compose.yml --profile softhsm up -d --build
```

Cosmian serves KMIP on 5696 (mutual TLS) and HTTPS on 9998, which also serves its web UI at `https://localhost:9998/ui` (login with a client certificate: copy `/pki/client.p12` out of the `softhsm-pki` volume, password `cosmian-dev`, import it into the browser and trust `/pki/ca.pem`). The `nethsm` profiles add a Swagger UI for the NetHSM REST API at `http://localhost:8081`. In the `softhsm` profile it initialises a
SoftHSM2 token, creates an AES key-encryption key inside it, and starts with that key as its
`key_encryption_key`, so every key it stores is wrapped at rest by the HSM. The seal key is then an
ordinary KMS AES-256 key; OpenBao's `kmip` seal cannot use a key held inside the HSM (Cosmian rejects the
AES-GCM IV for HSM keys, and RSA-OAEP fails on SoftHSM and on the missing public-key link). Create the
seal key once the stack is up (the entrypoint does not create it, so the UI's Locate page lists only the
`hsm::<slot>::master-kek` key until you do). The probe is in the image; it creates an AES-256 key,
activates it and prints its UID:

```shell
docker compose -f hack/samples/compose.yml exec cosmian-softhsm \
  env KMIP_HOST=127.0.0.1 KMIP_PORT=5696 \
      KMIP_CLIENT_CERT=/pki/client.pem KMIP_CLIENT_KEY=/pki/client.key KMIP_CA_CERT=/pki/ca.pem \
  /opt/venv/bin/python /opt/kmip_probe.py create
```

Set that UID as `kms_key_id` in the commented `kmip` seal of `ucp/vault.yaml`, with
`encrypt_alg = "AES_GCM"`. The new key shows as `Active` in the UI, not `HSM`. The UI's Symmetric section
can also create an AES-256 key; this has not been tried here.

A development PKI is generated into the `softhsm-pki` volume on first start (`ca.pem`, `client.pem`,
`client.key`; copy it out with `docker compose cp cosmian-softhsm:/pki .`). The client certificate has the
user name `admin`, which is the KMS's HSM admin, so use it for development only.

The `nethsm` profile builds the image for amd64, installs the NetHSM PKCS#11 library as the KMS's
`other` HSM library, and reaches the NetHSM container over the compose network. Two parts are
unconfirmed: the release asset name of the x86_64 library (in `ucp/cosmian/Dockerfile`) and whether
Cosmian can use an RSA key on the NetHSM as its key-encryption key. NetHSM has no AES-GCM or AES key wrap,
so the key would be the `cosmian-kek` RSA key that the provisioner creates; set `COSMIAN_KEK` to its
Cosmian id to try it. Without `COSMIAN_KEK` the KMS starts without a key-encryption key.

To run Cosmian in Kubernetes against a NetHSM over the network, use the `nethsm-only` profile for a
test NetHSM, or point `NETHSM_ADDRESS` at a real one. The Cosmian side of that setup, from the
Cosmian Helm chart and KMS provider docs, is not part of these samples yet.

## Shared Services

```shell
envsubst < hack/samples/harbor/msr.yaml | kubectl apply -f -
envsubst < hack/samples/harbor/temporal.yaml | kubectl apply -f -
```

### Temporal

`harbor/temporal.yaml` installs the Temporal server and Web UI in the `temporal` namespace. It needs
`harbor/keycloak.yaml` and `optional/minio.yaml` applied first.

| Part     | Wiring                                                                                                                             |
| -------- | ---------------------------------------------------------------------------------------------------------------------------------- |
| Database | The `data` subchart creates Postgres (`temporal-postgres`) with the `temporal` and `temporal_visibility` databases.                |
| Archival | History and visibility are archived to the `temporal` bucket in MinIO. The defaults apply to namespaces created after the install. |
| Web UI   | `https://temporal.${DOMAIN_NAME}`, signed in through Keycloak. Every realm user has full access.                                   |
| gRPC     | `temporal-grpc.${DOMAIN_NAME}:443`, a `TLSRoute` on the gateway's `tls` passthrough listener.                                      |
| Proxy    | `temporal-proxy.${DOMAIN_NAME}:443` (`carrier/temporalproxy.yaml`), also a `TLSRoute`.                                             |
| Worker   | `optional/temporalworker.yaml` connects to the server directly; the proxy address is commented out in the file.                    |

The proxy and worker samples reach the server at `temporal-grpc.${DOMAIN_NAME}:443`. Payload
encryption in the proxy is off.

#### Authentication

The sandbox uses mutual TLS: the frontend and the proxy accept only clients with a certificate signed
by `temporal-ca`, a CA whose `Issuer` lives in the `temporal` namespace. `temporal-server` issues
every certificate, and External Secrets copies the worker's certificate to `default`. The routes are
`TLSRoute`s because Temporal must terminate TLS itself to check the client certificate. Any valid
certificate has full admin access.

For production, prefer JWT authorization with `GRPCRoute`s. The token travels inside each request, so
the gateway can terminate TLS and route gRPC. This needs an identity provider that issues the claims
Temporal expects, tokens for the workers, proxy and system jobs, and TLS on every hop. It is not
wired in these samples.

## CI Service

```shell
envsubst < hack/samples/harbor/coder.yaml | kubectl apply -f -
envsubst < hack/samples/harbor/gitea.yaml | kubectl apply -f -
envsubst < hack/samples/harbor/sonarqube.yaml | kubectl apply -f -
```

### Coder

`harbor/coder.yaml` installs Coder in `cicd`. The `coder` chart wraps the upstream chart of the same name, so
upstream settings sit one level deeper than usual (`coder.coder.*`).

| Part     | Wiring                                                                                                                                                                                                                                   |
| -------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| OIDC     | `coder-oidc-client` (in `iam`) registers the Keycloak client `coder`. Redirect URI: `/api/v2/users/oidc/callback`. The `CODER_OIDC_*` variables read the client ID and secret from `coder-oidc-credential`. No email domain is enforced. |
| Admins   | Members of `admins` or `coder-admins` become owners (see Groups claim).                                                                                                                                                                  |
| Database | The `data` subchart creates Postgres (`coder-postgres-primary`); `CODER_PG_CONNECTION_URL` is built from `coder-postgres-pguser-coder-postgres`, with `search_path` set to the schema the operator creates.                              |
| Route    | The chart's own HTTPRoute (`coder.coder.httproute`) attaches to the shared ListenerSet. The Service is `ClusterIP`.                                                                                                                      |

Workspace apps on subdomains are not set up: they need `CODER_WILDCARD_ACCESS_URL`, `httproute.wildcardHost`
and a wildcard listener on the ListenerSet.

### Gitea

`harbor/gitea.yaml` installs the `gitea` chart twice: `gitea` (the server) and `gitea-runner`
(`gitea.enabled: false`, `runner.enabled: true`). Both sit in `cicd`; the runner depends on the server.
Apply `harbor/keycloak.yaml`, `ucp/vault.yaml` and `optional/minio.yaml` first.

| Part         | How it is wired                                                                                                                                                                                                           |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| OIDC         | `gitea-oidc-client` (in `iam`) registers the Keycloak client `gitea`. The server registers an OAuth source `keycloak` with `admin-group gitea-admins` (see Groups claim). Redirect URI: `/user/oauth2/keycloak/callback`. |
| Database     | The `data` subchart creates Postgres (`gitea-postgres-primary`) and Redis (`giteacache-master`). The password comes from `gitea-postgres-pguser-gitea-postgres`.                                                          |
| S3 (MinIO)   | `gitea-credentials` and `gitea-object-store` (in `minio`) create the `gitea` bucket and user. Gitea stores attachments, LFS, avatars, packages and Actions data there; repositories stay on the PVC.                      |
| Runner token | `gitea-runner-token` is a UUID from `uuid-generator`. The server reads it as `GITEA_RUNNER_REGISTRATION_TOKEN` and the runner uses it to register. If runners do not register, check this first.                          |
| Runner CA    | The runner, its Docker-in-Docker sidecar and the job containers mount `ca.crt` from the `ca-issuer` secret, so jobs trust the private CA. The runner pod is privileged: `cicd` must allow it.                             |

#### Commit signing key

Gitea signs its own commits with a GPG key that the `gitea-signing-key` ExternalSecret reads from Vault
at `secret/gitea/gpg`, property `key`. Create a passphrase-less sandbox key once and store it:

```shell
export GNUPGHOME="$(mktemp -d)"
gpg --batch --pinentry-mode loopback --passphrase '' \
  --quick-generate-key "Gitea Sandbox <gitea@sandbox.local>" ed25519 sign never
gpg --armor --export-secret-keys gitea@sandbox.local > private.asc
bao kv put secret/gitea/gpg key=@private.asc
rm -rf private.asc "$GNUPGHOME"
```

The key has no passphrase because the init container cannot prompt. Do not reuse it outside a sandbox.
The `external-secrets` Vault policy already covers `secret/data/*`, and the
`external-secrets-store-vault` ClusterSecretStore allows every namespace unless you restrict its
`conditions` (then add `cicd`).

### SonarQube

`harbor/sonarqube.yaml` installs SonarQube Server Enterprise in `cicd`. It needs a licence (entered in the
UI) for the agentic features.

| Part        | Wiring                                                                                                                                                                                                                                  |
| ----------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| SSO         | SonarQube has no OIDC provider, so it uses SAML. `sonarqube-saml-client` (in `iam`) registers the Keycloak client `sonarqube`; the generic `saml` client scope in `keycloak.yaml` maps the attributes (reusable by other SAML clients). |
| Admins      | Members of the Keycloak group `sonar-administrators` (child of `admins`) become SonarQube administrators through the `groups` attribute.                                                                                                |
| Database    | The `data` subchart creates Postgres (`sonarqube-postgres-primary`); the password comes from `sonarqube-postgres-pguser-sonarqube-postgres`.                                                                                            |
| S3 (MinIO)  | `sonarqube-credentials` and `sonarqube-object-store` (in `minio`) create the `sonarqube` bucket and user for Vortex context storage and the orchestrator job store.                                                                     |
| Route       | `sonarqube-http-route` (the `gateway` chart with only a route) attaches an HTTPRoute to the ListenerSet; the SonarQube chart's own HTTPRoute is off because it can only attach to a `Gateway`.                                          |
| MCP, agents | The hosted MCP server, Vortex, the Agent Orchestrator and the Hunter agent are on. The Remediation agent is off: it needs a GitHub App integration.                                                                                     |

On a realm that already existed, create the `saml` scope by hand first (see Keycloak, SAML scope on an
existing realm). The SAML login needs the public certificate of the Keycloak realm, which the `sonarqube-saml` ExternalSecret
reads from Vault at `secret/sonarqube/saml`, property `certificate`. Store the base64 body without the
`BEGIN`/`END` lines (Keycloak: Realm settings, Keys, RS256, Certificate):

```shell
bao kv put secret/sonarqube/saml certificate="<base64 certificate>"
```

## Workload

```shell
envsubst < hack/samples/demo.yaml | kubectl apply -f -
```

## Optional

### MinIO AIStor

`optional/minio.yaml` holds three Flux releases, each in the namespace that owns it:

| Release                 | Namespace   | Purpose                                                                  |
| ----------------------- | ----------- | ------------------------------------------------------------------------ |
| `minio-keycloak-client` | `iam`       | `KeycloakOIDCClient` for MinIO and its generated client secret           |
| `minio-operator`        | `operators` | AIStor operator, its CRDs and the `minio-license` Secret                 |
| `minio`                 | `minio`     | ObjectStore with KES, the ExternalSecrets, the gateway routes and policy |

MinIO runs with KES as its key manager, using Vault (OpenBao) as the KES keystore, and signs users
in through Keycloak. Before applying the file:

1. Apply `ucp/vault.yaml`. The `ca-issuer` Secret, which MinIO needs to trust Keycloak
   for its OIDC login and KES needs to trust Vault, comes from the trust-manager Bundle in
   `core/trust.yaml`.
2. Put the AIStor license in Vault at `secret/minio`, property `license`.
3. Apply `harbor/keycloak.yaml`, which the `minio-keycloak-client` release depends on. It creates
   the `external-secrets-store-iam` store that syncs the `minio-oidc-client` secret into the `minio`
   namespace.
4. Create the KES policy and Kubernetes auth role in OpenBao. KES authenticates as the
   operator-created `minio-sa` service account:

```shell
bao policy write minio-kes hack/samples/minio-kes.hcl

bao write auth/kubernetes/role/minio-kes \
  bound_service_account_names=minio-sa \
  bound_service_account_namespaces=minio \
  policies=minio-kes ttl=1h
```

The file reads these variables from `hack/samples/.env`:

| Variable              | Purpose                                              |
| --------------------- | ---------------------------------------------------- |
| `DOMAIN_NAME`         | Base domain of the `minio`, `s3` and `iam` hostnames |
| `KEYCLOAK_REALM_NAME` | Keycloak realm that the `minio` client is created in |
| `MINIO_SITE_NAME`     | Site name reported by the object store               |
| `MINIO_SITE_REGION`   | Site region reported by the object store             |

Apply the file with `envsubst` and an explicit variable list. A bare `envsubst` blanks
`${MINIO_KES_IDENTITY}`, which KES expands itself at startup from the identity the operator injects.
Flux then orders the releases: `minio` waits for `minio-operator`, the gateway and the External
Secrets generators, and `minio-keycloak-client` waits for Keycloak.

```shell
set -a && source hack/samples/.env && set +a

envsubst '${DOMAIN_NAME} ${KEYCLOAK_REALM_NAME} ${MINIO_SITE_NAME} ${MINIO_SITE_REGION}' \
  < hack/samples/optional/minio.yaml | kubectl apply -f -
```

Check that the releases and the object store are healthy:

```shell
kubectl get helmrelease -A | grep minio
kubectl -n operators get pods,externalsecret
kubectl -n minio get objectstore,pods,externalsecret
kubectl -n iam get keycloakoidcclient minio
```

`minio-pool-0-0` and `minio-kes` should be `2/2 Running`, and the `minio-env-configuration`,
`minio-oidc-client` ExternalSecret should be `SecretSynced`, and the `ca-issuer` Secret
should exist in `minio`.
The operator reads the AIStor license from its own namespace, so `minio-license` is in `operators`
and must be `SecretSynced` there. Without it the operator logs `error checking license` and never
reconciles the ObjectStore. The `minio` client should report no errors.

To sign in through Keycloak, add the `policy` claim mapper and the `admins/consoleAdmin` group
membership described under Identity Services (MinIO policy mapping). The Console login page then offers a
Keycloak sign-in.

### Pinniped Supervisor

`harbor/supervisor.yaml` installs two releases in `iam`. `pinniped-oidc-client` registers the `pinniped`
client in Keycloak and generates its secret in the format Pinniped reads (type
`secrets.pinniped.dev/oidc-client`, keys `clientID` and `clientSecret`). `pinniped-supervisor` runs the
supervisor and creates a `FederationDomain` with an `OIDCIdentityProvider` that points at the Keycloak
realm. Users sign in to Keycloak and receive a token whose issuer is the supervisor.

The issuer is `https://pinniped.${DOMAIN_NAME}/default`, which must match the HTTPRoute host and the
Keycloak redirect URI. Pinniped serves HTTP only on loopback, so the gateway re-encrypts to the
supervisor: a `ca-issuer` certificate for the issuer host is served by the supervisor, and a
`BackendTLSPolicy` verifies it against `ca-issuer`. The supervisor also verifies Keycloak with
`ca-issuer`, so the trust bundle in `core/trust.yaml` must include the `iam` namespace.

```shell
set -a && source hack/samples/.env && set +a

envsubst < hack/samples/harbor/supervisor.yaml | kubectl apply -f -

kubectl -n iam get federationdomain,oidcidentityprovider
curl -s https://pinniped.${DOMAIN_NAME}/default/.well-known/openid-configuration
```

The identity provider requests the `groups` scope, so the realm needs the `groups` client scope (see
Groups claim).

### Pinniped Concierge

The concierge turns a supervisor token into cluster access. It needs the supervisor, because its
`JWTAuthenticator` trusts the supervisor issuer, which must equal the `FederationDomain` issuer. The
impersonation proxy is disabled, so no LoadBalancer Service is created.

The authenticator only identifies users (username is the email, groups come from Keycloak). Grant access
with the `rbac` list of `optional/concierge.yaml`: an entry creates a RoleBinding in `namespace`, or in
`default` when it is omitted, and `clusterWide: true` creates a ClusterRoleBinding instead.

```shell
set -a && source hack/samples/.env && set +a

envsubst < hack/samples/optional/concierge.yaml | kubectl apply -f -

kubectl get jwtauthenticator
```

### Other

```shell
envsubst < hack/samples/optional/cloudflare.yaml | kubectl apply -f -
envsubst < hack/samples/optional/netbird.yaml | kubectl apply -f -

envsubst < hack/samples/carrier/temporalproxy.yaml | kubectl apply -f -
envsubst < hack/samples/optional/temporalworker.yaml | kubectl apply -f -

kubectl apply -f hack/samples/carrier/kubevirt.yaml
```
