# Architecture reference

Layer-by-layer breakdown of the scaffold, with the reasoning behind the choices that look unusual.

## Request lifecycle

```
HTTP request
  -> Fiber router
     -> recover middleware          panics become 500s instead of killing the process
     -> logger middleware           ECS-format access log
     -> AuthMiddleware              parses identity headers into ctx["UserAction"]
  -> humafiber adapter              Fiber <-> Huma bridge
     -> Huma operation              binds + validates the request struct from tags
        -> handler                  reads identity from ctx, delegates
           -> service               business logic, cross-domain resolution
              -> repository         Mongo access, raises 404s
                 -> MongoDB
```

Huma owns binding, validation, OpenAPI generation, and error-to-status mapping. Fiber owns the
network layer and anything that must run before Huma sees the request.

## Why the aggregator injection

The obvious design injects one dependency per layer:

```go
type ProductService struct { repo repositories.ProductRepository }  // NOT what this does
```

The scaffold injects the whole aggregator instead:

```go
type ProductService struct { repo *repositories.Repositories }
```

Reason: services routinely need sibling domains. A product create validates and snapshots its brand,
category, and material. With single-dependency injection, every new relation changes a constructor
signature and every call site. With the aggregator, `s.repo.Brand.GetByID(ctx, id)` just works.

The cost is honest: the dependency graph is coarse, and a service *can* reach anything. That is
accepted deliberately. Do not "fix" it — mixed styles are worse than either style alone.

The same reasoning applies one layer up: handlers hold `*services.Services`.

## Constructor visibility

Per-domain constructors are unexported:

```go
func newProductRepository(col *mongo.Collection) ProductRepository  // lowercase
func New(db *mongo.Database) *Repositories                          // only this is exported
```

This makes the aggregator the single construction path. You cannot accidentally build a half-wired
service from another package.

## Interfaces live with their implementation

`ProductRepository` is declared in `internal/repositories/product.go`, next to `productRepository`.
Mockery generates from `internal/repositories` only, so repositories are mockable and services and
handlers are not. Tests exercise the real service and handler code against mocked data access —
which is the useful boundary.

## Huma specifics that bite

### The Body wrapper

```go
type ProductResponse struct {
    Body *Product      // required — Huma serializes the Body field, not the struct
}
```

Omit `Body` and the endpoint returns an empty response with a 200. No error, no warning. This is the
single most common mistake with Huma.

### Status codes from the return type

```go
func (h *Handler) Update(...) (*struct{}, error)   // -> 204 No Content
func (h *Handler) GetByID(...) (*Response, error)  // -> 200 with JSON body
```

Tests must accept `200` or `204` for update/delete endpoints.

### Errors carry status

```go
return nil, huma.Error404NotFound("product not found", err)
```

Raised in the **repository**, propagated untouched through service and handler. Huma maps the type to
the HTTP status. Do not translate errors at each layer.

### Binding is by tag

```go
type ProductGetRequest struct {
    ID bson.ObjectID `path:"id"`
}
type ProductListRequest struct {
    Name string `query:"name"`
    PaginationRequest                    // embedded: page, page_size, sort
}
type ProductCreateRequest struct {
    Body struct {                        // nested Body = JSON request body
        Name string `json:"name"`
    }
}
```

## Identity flow

> The identity **struct** is project-specific and lives in `internal/models/identity.go` — the
> scaffold's version is a placeholder. See `identity.md`. What follows is the mechanism, which is
> the part that generalizes.

`AuthMiddleware` is a **Fiber** middleware, so it runs before Huma:

```go
ctx := context.WithValue(c.Context(), "UserAction", models.GetUserAction(c))
c.SetContext(ctx)
```

Handlers read it with `models.GetUserActionContext(ctx)` — never re-parse headers downstream.

Consequence for tests: `humatest` bypasses Fiber entirely, so `AuthMiddleware` never runs. The
harness re-injects the identity through a Huma middleware:

```go
api.UseMiddleware(func(ctx huma.Context, next func(huma.Context)) {
    next(huma.WithValue(ctx, "UserAction", user))
})
```

Without this, every handler calling `GetUserActionContext` gets nil. `GetUserActionContext` returns
nil rather than panicking, so handlers that require an identity must nil-check it.

## Mongo conventions

### Soft delete

Every domain embeds `MongoBaseModel`, which carries `deleted_at`, `deleted_by`, `delete_reason`.

- **Every read filters `"deleted_at": nil`.** Forgetting this leaks deleted rows — a silent bug that
  passes tests written against a clean database.
- Delete is `UpdateOne` with `$set`, never `DeleteOne`.

### Timestamp ownership

- **Repositories** set `created_at` / `updated_at` (they know when the write happens).
- **Services** set `created_by` / `updated_by` from `UserAction` (they know who).
- **Handlers** populate `req.User` / `req.Body.UpdatedBy` from context before calling the service.

### Index versioning

Indexes are named `<base>_v<version>` and reconciled by `syncIndexes` on every startup:

1. List the collection's live indexes.
2. Drop any whose name is not in the desired set (skipping `_id_`).
3. Create the desired set.

So the version integer **is** the migration mechanism:

```go
activeIndex("name", 1, bson.D{{Key: "name", Value: 1}})
// change the keys, bump to 2 -> name_v1 is dropped, name_v2 created on next boot
activeIndex("name", 2, bson.D{{Key: "name", Value: 1}, {Key: "brand", Value: 1}})
```

Rules: keep `base` stable and field-descriptive; never reuse a version for different keys. Reusing a
version means the old index survives with the wrong keys and nothing tells you.

All helpers apply a partial filter on `deleted_at`, so indexes only cover live rows.

Failures are logged, not fatal. A bad index must not stop the service from booting.

### Query helpers

`parseQueryBool` exists because optional boolean filters arrive as strings over query params. Binding
`*bool` directly cannot distinguish "omitted" from "false", which are different filters.

## Cross-domain relations: IDNamePair

Related entities are stored as **embedded snapshots**, not references:

```go
type Product struct {
    MongoBaseModel `bson:",inline"`
    Brand    IDNamePair `json:"brand" bson:"brand"`
    Category IDNamePair `json:"category" bson:"category"`
}
```

The service takes IDs in the request body, fetches each entity, and writes the snapshot.

Query by related ID using the sub-document path — `brand._id`, not `brand_id`:

```go
filter["brand._id"] = brandID
```

**Snapshots are not kept in sync.** Rename a brand and existing products keep the old name. There is
no propagation logic and none is implied. This is a deliberate trade: reads need no joins, at the
cost of historical accuracy. If a domain needs live values, use a real reference and resolve on read
instead — but do not mix both for one relation.

## Public vs admin endpoints

- `/api/v1/private/admin/<resource>` returns the full model.
- `/api/v1/public/<resource>` returns a trimmed projection, built with a Mongo projection map rather
  than by zeroing fields in Go — the sensitive data never leaves the database.

## Config

`humacli` reflects over `pkg/config.go`, so every field is settable by flag or env var with no
parsing code. Env names are `SERVICE_` + the field path, camelCase split on case boundaries:

| Field | Env var |
|---|---|
| `Port` | `SERVICE_PORT` |
| `MongoDB.URI` | `SERVICE_MONGO_DB_URI` |
| `ServiceEndpoints.EssilorAPIURL` | `SERVICE_SERVICE_ENDPOINTS_ESSILOR_APIURL` |

Note `MongoDB` -> `MONGO_DB` (split on the capital D), while an all-caps run like `APIURL` stays
intact.

`--help` lists the **flag** names (`--mongo-db.uri`), not the env names. To derive the env var, take
the flag path, uppercase it, and replace `.` and `-` with `_`, then prefix `SERVICE_`:

```
--mongo-db.uri   ->  SERVICE_MONGO_DB_URI
--base-path      ->  SERVICE_BASE_PATH
--port           ->  SERVICE_PORT
```

Verify a mapping by setting the var and observing the behavior change — a wrong guess is silently
ignored and you get the default, which is the failure mode `.env.example` exists to prevent.

There is no config file. `.env.example` and the README table are documentation only, which is exactly
why they must be updated in the same change as `pkg/config.go` — nothing enforces them.
