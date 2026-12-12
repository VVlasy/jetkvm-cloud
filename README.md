# jetkvm-cloud

Self-hosted [JetKVM](https://jetkvm.com) cloud on Kubernetes: `cloud-api` (Node/Express/Prisma),
the web UI from `jetkvm/kvm` served by nginx, and an optional single-node PostgreSQL.

Upstream ships only a `compose.yaml`. This repo adds:

| Path | What |
|---|---|
| `build/cloud-api/` | Dockerfile: pinned `jetkvm/cloud-api` commit on Node 22.23.4 |
| `build/cloud-ui/` | Dockerfile: `jetkvm/kvm` `ui/` built in cloud mode, served by nginx; API URL set at container start |
| `charts/jetkvm-cloud/` | Helm chart |
| `values-vvlasy.yaml` | Values matching the existing `jetkvm` namespace |
| `adopt.sh` | Labels the hand-rolled resources so Helm takes them over |
| `fleet.yaml`, `.fleetignore` | Fleet bundle: the chart + `values-vvlasy.yaml` + `deploy/images.yaml` |
| `deploy/images.yaml` | Deployed image tags and digests, written by CI |
| `deploy/fleet-gitrepo.yaml` | The Fleet GitRepo that watches `main` (applied once) |
| `tests/` | bats tests for the UI start script, image smoke tests; chart tests in `charts/jetkvm-cloud/tests/` |
| `.github/workflows/ci.yml` | Tests on every PR; with `publish` it also pushes the tested images |
| `.github/workflows/build-images.yml` | "Build and deploy": CI with publish, then pins the digests on `main` |

## Tests and deployment

`CI` runs on every pull request and is the only gate Dependabot auto-merge waits for:

- **chart**: `helm lint`, [helm-unittest](https://github.com/helm-unittest/helm-unittest) suites
  (`charts/jetkvm-cloud/tests/`: the live release's names, selectors, PVC template, secret handling,
  envFrom order, image pinning; and the chart defaults), `kubeconform -strict` on the live render,
  on the defaults with every optional object, and on what `fleet test` renders from `fleet.yaml`.
- **scripts**: shellcheck, and bats tests of `40-cloud-api-url.sh` under busybox sh as in the image.
- **cloud-api**: builds the image, runs jetkvm/cloud-api's own vitest suite inside it against
  PostgreSQL, then a smoke test run like the chart runs it (migrations twice, uid 1000, all caps
  dropped): health, auth rejection, a DB-backed route, CORS.
- **cloud-ui**: builds the image and checks URL substitution, SPA fallback, cache headers, and that
  the container refuses to start without `CLOUD_API_URL`.

Run locally: `helm unittest charts/jetkvm-cloud`, `bats tests/ui-entrypoint.bats`,
`tests/smoke/cloud-ui.sh <image>`, `tests/smoke/cloud-api.sh <image>`,
`tests/smoke/cloud-api-upstream-tests.sh <image>`.

Deployment is GitOps through Rancher Fleet:

1. A change to `build/**` lands on `main` (a push, or a Dependabot merge, after which the auto-merge
   workflow dispatches "Build and deploy").
2. "Build and deploy" runs all of `CI`, pushes the images that passed, and commits their tags and
   digests to `deploy/images.yaml` on `main`.
3. Fleet (GitRepo `fleet-local/jetkvm-cloud`) sees the commit and upgrades Helm release `jetkvm`
   with `values-vvlasy.yaml` + `deploy/images.yaml`, waits up to 10 minutes and rolls back if the
   pods do not become ready (`atomic`).

Chart or `values-vvlasy.yaml` changes merged to `main` are applied by Fleet directly. Images are
pulled by digest, so a rebuilt tag (e.g. a new Node base image under the same upstream commit)
always reaches the pods. Do not edit `deploy/images.yaml` by hand; dispatch "Build and deploy".

Pause deployments: `kubectl -n fleet-local patch gitrepo jetkvm-cloud --type merge -p '{"spec":{"paused":true}}'`.
Status: Rancher → Continuous Delivery → Git Repos, or `kubectl -n fleet-local get gitrepo,bundle`.

## Why not the init-container clone

The previous manifests cloned upstream `main` and ran `npm install` on every pod start, on Node 21
(EOL June 2024), and never ran Prisma migrations. Any restart was an unreviewed upgrade. Here the
upstream ref is a build arg, the image is immutable, migrations run before the API starts, and the
UI tracks the firmware release line (`release/0.5.12`).

## Local patches

`build/cloud-api/patches/` holds changes not (yet) upstream, applied at build time:

- `0001-refresh-google-id-token.patch`: sessions kept the Google ID token and both the API and the
  device firmware reject it after its 1-hour `exp`, so users were signed out (and could not open a
  KVM session) an hour after login. Login now requests a refresh token (`access_type=offline`,
  `prompt=consent`), stores it AES-GCM-encrypted in the session cookie (key derived from
  `COOKIE_SECRET`), and swaps in a fresh ID token shortly before expiry. Sessions are capped at 30
  days after login; the cookie's 24 h `maxAge` stays the idle timeout. Upstream PR
  jetkvm/cloud-api#65 only stops the API check, which leaves the device rejecting the stale token.
  Needs the Google OAuth consent screen in **In production**: in **Testing**, Google expires
  refresh tokens after 7 days.

## Images

```bash
# cloud-api, pinned commit (default = main @ 2026-11-06, a96f7d4) plus build/cloud-api/patches/*.patch.
# CI tags patched builds <short-sha>-p<first 7 hex of sha256 over the patches>.
docker build build/cloud-api -t ghcr.io/vvlasy/jetkvm-cloud-api:a96f7d4-p6b6c3a4 \
  --build-arg CLOUD_API_REF=a96f7d4706e75d557f7c5b383caa722e69ac77bb

# cloud-ui, tracks the kvm release line your devices run
docker build build/cloud-ui -t ghcr.io/vvlasy/jetkvm-cloud-ui:0.5.12 \
  --build-arg KVM_REF=release/0.5.12
```

Or run the `Build and deploy` workflow (`workflow_dispatch` takes the refs); it tests, pushes and
deploys. Both packages are public, so the cluster pulls them without `imagePullSecrets`.

The UI image bakes in a placeholder API URL; `/docker-entrypoint.d/40-cloud-api-url.sh` replaces it
with `CLOUD_API_URL` at start, so one image serves any hostname. Pass `--build-arg VITE_CLOUD_API=…`
to bake a real URL instead.

## Fresh install

```bash
helm upgrade --install jetkvm charts/jetkvm-cloud -n jetkvm --create-namespace \
  --set api.config.API_HOSTNAME=https://api.jetkvm.example.com \
  --set api.config.APP_HOSTNAME=https://jetkvm.example.com \
  --set api.config.CORS_ORIGINS=https://jetkvm.example.com \
  --set api.secret.GOOGLE_CLIENT_ID=… \
  --set api.secret.GOOGLE_CLIENT_SECRET=… \
  --set api.secret.COOKIE_SECRET="$(openssl rand -hex 32)" \
  --set postgres.auth.password="$(openssl rand -hex 24)" \
  --set api.ingress.enabled=true --set api.ingress.host=api.jetkvm.example.com \
  --set ui.ingress.enabled=true --set ui.ingress.host=jetkvm.example.com
```

Register `https://api.jetkvm.example.com/oidc/callback` as the OAuth redirect URI in Google Cloud.

`helm lint charts/jetkvm-cloud -f values-vvlasy.yaml` and `helm template … | kubeconform -strict`
are worth running before the first apply; this chart was written without a `helm` binary at hand.

## Adopting the existing `jetkvm` namespace

The live resources are named `cloud-api`, `cloud-ui`, `postgres`, use selector `app=<name>`, and
the StatefulSet claims volume `data` (5Gi, longhorn, RWO). `values-vvlasy.yaml` reproduces exactly
that, and keeps the existing Secrets (`cloud-api`, `postgres`) untouched, so nothing is recreated:

```bash
# 0. backup
kubectl -n jetkvm exec postgres-0 -- sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' > jetkvm-$(date +%F).sql

# 1. make sure the two images exist in ghcr and are pullable from the cluster

# 2. hand ownership to Helm (labels + annotations only, no restarts)
./adopt.sh jetkvm jetkvm

# 3. see what would change
helm diff upgrade jetkvm charts/jetkvm-cloud -n jetkvm -f values-vvlasy.yaml   # helm-diff plugin
#   or: helm template jetkvm charts/jetkvm-cloud -n jetkvm -f values-vvlasy.yaml > rendered.yaml

# 4. apply (from the checkout, or from the packaged chart in dist/)
helm upgrade --install jetkvm charts/jetkvm-cloud -n jetkvm -f values-vvlasy.yaml
#   helm upgrade --install jetkvm https://raw.githubusercontent.com/VVlasy/jetkvm-cloud/main/dist/jetkvm-cloud-0.1.0.tgz -n jetkvm -f values-vvlasy.yaml

# 5. watch the migration, then the API
kubectl -n jetkvm logs deploy/cloud-api -c migrate -f
kubectl -n jetkvm rollout status deploy/cloud-api deploy/cloud-ui
```

What the upgrade does on first apply:

- `cloud-api`: replaces the Node 21 clone-and-build pod with the image; the `migrate` init container
  applies `20260427143200_add_release_artifacts` (the running code already contains it; the DB does
  not). Expect one API restart (strategy `Recreate`).
- `cloud-ui`: rolls to the 0.5.9 build. The old `cloud-ui-nginx` ConfigMap is no longer mounted and
  can be deleted afterwards (`kubectl -n jetkvm delete configmap cloud-ui-nginx`).
- `REAL_IP_HEADER` changes from `X-Real-IP` to `x-real-ip`. The API looks the header up by exact
  name in Node's lowercased header map, so the old value never matched and device IPs were logged
  as Traefik's pod IP.
- `postgres`: pod template changes (probes read the user from env, resource requests), so the
  StatefulSet rolls `postgres-0` once. The PVC `data-postgres-0` is reused. The
  `volumeClaimTemplates` block is immutable; if the apply is rejected on that field, the live
  template differs from `values-vvlasy.yaml` and the values must be corrected, not the StatefulSet.

The old `cloud-api` Secret still contains config keys (`API_HOSTNAME`, `CORS_ORIGINS`, …). The chart
loads its ConfigMap after the Secret, so the ConfigMap values win. Once things run, you can trim the
Secret down to real secrets (`DATABASE_URL`, `GOOGLE_CLIENT_*`, `COOKIE_SECRET`, …) or move to chart-
managed secrets by removing `existingSecret` and filling `api.secret`.

Helm 4 note: Helm 4 applies server-side by default and merges into the live object, so adopted
Deployments would keep stale fields from the old manifests (init containers, volumes, command).
Adopt with Helm 3, or `--server-side=false`, or first `kubectl replace` the Deployments with the
rendered templates (`helm template … -s templates/api/deployment.yaml`). Services and Ingresses
adopt cleanly either way (`--force-conflicts` on Helm 4).

In-cluster runner: namespace `jetkvm` has ServiceAccount/Role/RoleBinding `helm-runner` (full
rights on core, apps and networking.k8s.io in that namespace only). A throwaway `alpine:3.20` pod
with `apk add git helm kubectl` and that service account can run every command above without a
workstation.

Rollback: `helm rollback jetkvm 0` restores the pre-Helm manifests only if Helm recorded them, which
it does not for adopted resources. Keep `kubectl -n jetkvm get deploy,sts,svc,ing -o yaml` from
before the upgrade.

## Upgrading later

- API: change `CLOUD_API_REF` in `build/cloud-api/Dockerfile`. After merge, CI builds and tests the
  image and `deploy/images.yaml` picks up the new tag and digest. Migrations run automatically.
- UI: change `KVM_REF` in `build/cloud-ui/Dockerfile` to the firmware release line you flash to
  devices. The `tag` values in `values-vvlasy.yaml` are overridden by `deploy/images.yaml`.
- `CLOUD_ENABLE_VERSIONED_UI` (0.5.9+) lets one cloud UI serve several device versions from a CDN;
  it is off in this build, so keep UI and firmware on the same release line.

## Values

See `charts/jetkvm-cloud/values.yaml`; every key is commented. The main switches:

| Key | Purpose |
|---|---|
| `api.config.*` | non-secret env → ConfigMap |
| `api.secret.*` / `api.existingSecret` | secret env → chart Secret, or a Secret you manage |
| `api.migrations.enabled` | `prisma migrate deploy` init container |
| `ui.cloudApiUrl` | API URL for the browser; defaults to `api.config.API_HOSTNAME` |
| `ui.nginxConfig` | override the nginx server block |
| `postgres.enabled` | in-chart PostgreSQL; off = bring your own `DATABASE_URL` |
| `*.name` | fixed resource names (used for adoption) |
