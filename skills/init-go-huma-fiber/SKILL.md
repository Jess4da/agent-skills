---
name: init-go-huma-fiber
description: Use when the user wants to scaffold, bootstrap, or initialize a new Go REST API service using Huma v2 + GoFiber v3 + MongoDB — triggers on "new Go service", "init Go project", "scaffold huma fiber", "create a Go API skeleton", "start a new backend service like be-bolon-order-service". Also use when adding a new CRUD domain (model/repository/service/handler + routes) to an existing project already built on this stack.
---

# Go + Huma v2 + GoFiber v3 Service Scaffold

Bootstraps a layered Go REST service: `handlers -> services -> repositories -> MongoDB`, wired
through Huma v2 (OpenAPI + validation) on a GoFiber v3 router, configured via `humacli`.

Two entry points:

- **New project** — run `scripts/init-project.sh`, then verify.
- **New domain in an existing project** — run `scripts/add-domain.sh`, then wire the two aggregators + routes.

## Prerequisites

Check before scaffolding:

1. `go version` — the templates target **Go 1.24+**. Report the version to the user if older.
2. Target directory is empty or does not exist. Never scaffold over existing files without asking.
3. If the user needs private modules (e.g. an internal GitLab library), collect the module host up
   front — it changes `go env` setup and the Dockerfile.

## Required user inputs

Ask for these BEFORE generating anything, unless the user already specified them:

1. **Module name** — the Go module path and binary name (e.g. `be-payment-service`). Used verbatim
   as the import prefix, so it must be a valid module path.
2. **Base path** — the API prefix the service is served under (e.g. `/payment`). Defaults to `/` + module name minus any `be-`/`-service` affixes.
3. **Database name** — MongoDB database. Defaults to the module name.
4. **Port** — defaults to `8080`.
5. **First domain** (optional) — one resource to scaffold as a worked example (e.g. `Product`).
   Skipping this yields a service with only `/healthz`.
6. **Identity contract** — which headers the upstream gateway sends (e.g. `X-User-Id`, `X-Name`,
   `X-Role`) and which roles exist. If the user does not know yet, scaffold the minimal default and
   flag `internal/models/identity.go` as needing adaptation before any privileged endpoint ships.

## Architecture contract

Everything generated obeys these rules. Preserve them when extending.

### Layering

```
app/main.go            humacli entrypoint: config -> fiber -> huma -> mongo -> DI chain
pkg/                   app-wide infra (config, mongo client). NOT a public library package.
internal/models/       domain structs + Huma request/response types
internal/repositories/ Mongo access; interfaces live with their implementation
internal/services/     business logic
internal/apis/handlers/ thin Huma handlers
internal/apis/router.go route registration
internal/middlewares/  Fiber middleware + Huma operation modifiers
tests/                 humatest smoke tests against mocked repositories
mocks/repositories/    mockery-generated
```

### Aggregator injection (non-obvious, load-bearing)

Services and handlers receive the **whole aggregator struct**, not their own slice:

```go
type ProductService struct { repo *repositories.Repositories }  // not ProductRepository
type ProductHandler struct { service *services.Services }       // not *ProductService
```

This is deliberate — it lets a service resolve cross-domain relations
(`s.repo.Brand.GetByID(...)`) without constructor churn. Do NOT "clean this up" to a single
dependency; every new domain mirrors the pattern.

### Constructor visibility

Per-domain constructors are **unexported** (`newProductRepository`, `newProductService`,
`newProductHandler`). Only the aggregator `New` in each package is exported.

### Huma conventions

- Handler signature is `func(ctx context.Context, req *XRequest) (*XResponse, error)`.
- Responses **must** wrap the payload in a `Body` field, or Huma will not serialize it.
- Binding is by struct tag: `path:"id"`, `query:"name"`, `header:"X-User-Id"`, nested `Body struct{}`.
- Return `huma.Error404NotFound(...)` etc. from the repo/service layer — Huma maps them to status
  codes. The repository is where 404s are raised.
- A handler returning `(*struct{}, nil)` produces `204 No Content`. Tests must accept `200` or `204`.

### Mongo conventions

- Every domain model embeds `models.MongoBaseModel` with `bson:",inline"` — `_id`, audit fields, soft delete.
- Soft delete is the norm: **every read filters `"deleted_at": nil`**; delete is an `$set`, never a real delete.
- Repos own `created_at`/`updated_at`. Services set `created_by`/`updated_by` from `UserAction`.
- Registry is `mgocompat.Registry` for `mgo`-style tag compatibility — keep `bson:"...,omitempty"` style.
- Indexes are declared in the repo constructor and reconciled by `syncIndexes`, never `CreateMany` directly.

### Index versioning (the migration signal)

Indexes are named `<base>_v<version>`. `syncIndexes` drops any live index whose name is not in the
desired set, then creates the desired set. **The version integer IS the migration mechanism**: change
an index's keys, bump its version, and the old `<base>_vN` is dropped automatically on next startup.

Keep `base` stable and field-descriptive. Never reuse a version number for different keys.

### Identity is project-specific

`internal/models/identity.go` is **a template, not a contract**. The scaffold ships the minimum that
audit fields require (`ID`, `Name`, `Role`); the real header set, role values, and authorization rule
differ per gateway and must be adapted per project.

What generalizes is only the mechanism: a Fiber middleware parses headers once into the request
context, and handlers read it via `GetUserActionContext`. Never re-parse headers downstream.

Note the coupling this creates: `UserAction` is stored verbatim in `created_by`/`updated_by`/
`deleted_by`. Every field added to it is persisted on every document from then on, and existing
documents keep the old shape — there is no migration. Keep the struct small; never put tokens or
secrets in it.

The default `IsAdmin()` treats any non-empty role as admin. That is deliberately permissive so the
scaffold runs out of the box — replace it before exposing a privileged endpoint.

See `references/identity.md` for worked adaptations: extra headers, real role enums, dual header
sets (customer vs admin), and per-duty authorization.

### Config

All config lives in `pkg/config.go` and is wired via `humacli`, so every field is settable by flag
(`--port 9090`) or env var. Env vars are prefixed `SERVICE_` and camelCase field names split on case
boundaries — so `MongoDB` becomes `MONGO_DB`, giving `SERVICE_MONGO_DB_URI`.

**When you add, rename, or remove a config field, update `.env.example` and the README table in the
same change.** There is no other source of truth for the env surface.

## Workflow: new project

### 1. Collect inputs and confirm

Show the user the resolved module name, base path, database, port, and first domain before writing.

### 2. Run the generator

```bash
scripts/init-project.sh <target-dir> <module-name> <base-path> <db-name> <port>
```

The script is idempotent-hostile by design: it refuses to run if the target directory is non-empty.

### 3. Add the first domain (if requested)

```bash
scripts/add-domain.sh <target-dir> <module-name> <Domain>
```

Pass the domain in PascalCase singular (`Product`, not `products`). The script derives the
lowercase, plural, and collection forms itself.

### 4. Adapt the identity contract

Open `internal/models/identity.go` and reconcile it with the project's gateway:

- Add a `header:"..."` field for each header the gateway actually sends; delete unused ones.
- Define the real `UserRole` constants.
- Replace the placeholder `IsAdmin()` with the project's authorization rule.
- If there are two caller classes with different header sets, extend `GetUserAction` to bind the
  primary struct and fall back to the secondary when the primary's key field is empty.

Skipping this leaves a service where every caller with any role is an admin. Do not skip it for
anything beyond a local spike.

### 5. Wire the domain

`add-domain.sh` generates the four files but does NOT edit the aggregators — that would mean
patching Go source with `sed`, which breaks on any formatting drift. Do these three edits yourself:

1. `internal/repositories/repositories.go` — add the field + `newXRepository(db.Collection("..."))`
2. `internal/services/services.go` — add the field + `newXService(repo)`
3. `internal/apis/handlers/handlers.go` — add the field + `newXHandler(service)`
4. `internal/apis/router.go` — register the route group

### 6. Verify

```bash
cd <target-dir>
go mod tidy
go build ./...
go vet ./...
go test ./...
```

All four must pass before reporting success. If the user has private module dependencies, export
`GOPRIVATE`/`GONOPROXY`/`GONOSUMDB` first or `go mod tidy` will fail against the proxy.

### 7. Report

Tell the user: the run command, the docs URL (`http://localhost:<port><base-path>/docs`), and which
files still need hand-editing — including `internal/models/identity.go` if step 4 was deferred.

## Workflow: add a domain to an existing project

Same as steps 3, 5, and 6 above (identity already exists — do not regenerate it). Before generating, confirm the existing project actually follows this
architecture (check for `internal/repositories/repositories.go` with an aggregator struct). If it
does not, stop — this skill's templates will not fit.

## Verification checklist

A scaffold is only complete when all of these hold:

- [ ] `go build ./...` clean
- [ ] `go vet ./...` clean
- [ ] `go test ./...` passes
- [ ] Service starts and `GET <base-path>/api/v1/public/healthz` returns 200
- [ ] `<base-path>/docs` renders the OpenAPI UI
- [ ] Every config field appears in `pkg/config.go`, `.env.example`, AND the README table
- [ ] `internal/models/identity.go` matches the real gateway contract, and `IsAdmin()` is not the
      permissive placeholder

## Error handling

- **Target dir non-empty** → stop, ask the user whether to pick another path. Never overwrite.
- **`go mod tidy` fails on a private module** → check `GOPRIVATE` and `~/.netrc`. Do not vendor around it.
- **`go build` fails on a Huma version mismatch** → the templates target Huma v2.39+; check the
  `huma.NewGroup` signature, which changed across minor versions.
- **Mongo connection refused at startup** → expected without a running Mongo. Build and test still
  pass; only runtime verification needs the database.

## Anti-patterns

- Do NOT inject a single repository into a service. The aggregator is the contract.
- Do NOT export per-domain constructors.
- Do NOT skip the `Body` wrapper on response structs — the endpoint will silently return an empty body.
- Do NOT hard-delete documents, and do NOT write a read query without `"deleted_at": nil`.
- Do NOT call `col.Indexes().CreateMany` directly; use `syncIndexes` so stale indexes get dropped.
- Do NOT reuse an index version for changed keys — the old index survives and silently diverges.
- Do NOT put shared library code in `pkg/`. It is project-internal infra only.
- Do NOT ship the scaffold's placeholder `IsAdmin()` — it treats any non-empty role as admin.
- Do NOT copy another project's `UserAction` verbatim. Header names and roles are gateway-specific.
- Do NOT add tokens, secrets, or heavy claims to `UserAction`; it is persisted on every document.
- Do NOT re-parse identity headers in a handler or service. Read the context value.
- Do NOT patch the aggregator structs with `sed`/`awk` from a script. Edit them properly.

## References

- `references/architecture.md` — layer-by-layer breakdown with annotated code, the request lifecycle,
  and the cross-domain `IDNamePair` snapshot pattern.
- `references/identity.md` — adapting `UserAction` to a real gateway: extra headers, role enums,
  dual header sets, duty-based authorization, and the audit-field coupling.
- `references/adding-a-domain.md` — the four files plus the exact aggregator and router edits.
- `scripts/init-project.sh` — full project generator.
- `scripts/add-domain.sh` — single-domain CRUD generator.
