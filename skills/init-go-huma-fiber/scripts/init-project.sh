#!/usr/bin/env bash
# Scaffold a Go REST service: Huma v2 + GoFiber v3 + MongoDB.
#
# Usage: init-project.sh <target-dir> <module-name> [base-path] [db-name] [port]
#   target-dir   where to create the project (must be empty or absent)
#   module-name  Go module path / binary name, e.g. be-payment-service
#   base-path    API prefix, default: /<module-name minus be- and -service>
#   db-name      Mongo database, default: <module-name>
#   port         listen port, default: 8080
set -euo pipefail

TARGET="${1:?usage: init-project.sh <target-dir> <module-name> [base-path] [db-name] [port]}"
MODULE="${2:?module name required}"
SHORT="$(printf '%s' "$MODULE" | sed -e 's/^be-//' -e 's/-service$//')"
BASE_PATH="${3:-/$SHORT}"
DB_NAME="${4:-$MODULE}"
PORT="${5:-8080}"

# Refuse to scaffold over an existing project.
if [ -d "$TARGET" ] && [ -n "$(ls -A "$TARGET" 2>/dev/null)" ]; then
  echo "error: $TARGET exists and is not empty; refusing to overwrite" >&2
  exit 1
fi

mkdir -p "$TARGET"/{app,pkg,tests}
mkdir -p "$TARGET"/internal/{models,repositories,services,middlewares}
mkdir -p "$TARGET"/internal/apis/handlers
cd "$TARGET"

# ---------------------------------------------------------------- go.mod
cat > go.mod <<EOF
module $MODULE

go 1.24
EOF

# ---------------------------------------------------------------- pkg/config.go
cat > pkg/config.go <<EOF
package pkg

// Config is wired through humacli: every field is settable by flag (--port 9090)
// or env var. Env vars are prefixed SERVICE_ and camelCase field names split on
// case boundaries (MongoDB -> MONGO_DB), e.g. SERVICE_MONGO_DB_URI.
//
// When you add, rename, or remove a field here, update .env.example and the
// README table in the same change.
type Config struct {
	BasePath string \`help:"Base path for the API" default:"$BASE_PATH"\`
	Port     int    \`help:"Port to listen on" default:"$PORT"\`
	MongoDB  MongoDB
}

type MongoDB struct {
	URI      string \`help:"MongoDB connection URI" default:"mongodb://root:rootpassword@localhost:27017/?directConnection=true"\`
	Database string \`help:"MongoDB database name" default:"$DB_NAME"\`
}
EOF

# ---------------------------------------------------------------- pkg/mongodb.go
cat > pkg/mongodb.go <<'EOF'
package pkg

import (
	"context"
	"errors"
	"time"

	"go.mongodb.org/mongo-driver/v2/bson/mgocompat"
	"go.mongodb.org/mongo-driver/v2/mongo"
	"go.mongodb.org/mongo-driver/v2/mongo/options"
)

// MongoConnect dials Mongo and verifies the connection with a ping.
// mgocompat.Registry keeps mgo-style bson tag semantics (omitempty on zero
// values) — keep using `bson:"field,omitempty"` style tags throughout.
func MongoConnect(URI string, Database string) (*mongo.Database, error) {
	client, err := mongo.Connect(options.Client().ApplyURI(URI).SetRegistry(mgocompat.Registry))
	if err != nil {
		return nil, err
	}

	timeoutCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	if err := client.Ping(timeoutCtx, nil); err != nil {
		return nil, err
	}

	db := client.Database(Database)
	if db == nil {
		return nil, errors.New("failed to connect to the database: " + Database)
	}
	return db, nil
}
EOF

# ---------------------------------------------------------------- models/common.go
cat > internal/models/common.go <<'EOF'
package models

import (
	"strconv"
	"strings"
	"time"

	"go.mongodb.org/mongo-driver/v2/bson"
	"go.mongodb.org/mongo-driver/v2/mongo/options"
)

type CommonResponse struct {
	Body struct {
		Message string `json:"message"`
	}
}

// MongoBaseModel is embedded (bson:",inline") by every domain model: it supplies
// the id, audit fields, and soft-delete columns.
type MongoBaseModel struct {
	ID           bson.ObjectID `json:"id" bson:"_id,omitempty"`
	CreatedAt    *time.Time    `json:"created_at" bson:"created_at"`
	CreatedBy    *UserAction   `json:"created_by" bson:"created_by"`
	UpdatedAt    *time.Time    `json:"updated_at" bson:"updated_at"`
	UpdatedBy    *UserAction   `json:"updated_by" bson:"updated_by"`
	DeletedAt    *time.Time    `json:"deleted_at,omitempty" bson:"deleted_at"`
	DeletedBy    *UserAction   `json:"deleted_by,omitempty" bson:"deleted_by,omitempty"`
	DeleteReason *string       `json:"delete_reason,omitempty" bson:"delete_reason,omitempty"`
}

// IDNamePair is the embedded snapshot used for cross-domain relations. Related
// entities are stored by value, not by reference — see references/architecture.md.
type IDNamePair struct {
	ID   bson.ObjectID `json:"id" bson:"_id" example:"5f3f1b9b1f1b4b0001f4b1b4"`
	Name string        `json:"name" bson:"name" example:"Example Name"`
}

// PaginationRequest is embedded in list request structs. Sort syntax is
// ?sort=name|1,created_at|-1
type PaginationRequest struct {
	Page     int64    `query:"page" json:"page" default:"1" bson:"-" example:"1"`
	PageSize int64    `query:"page_size" json:"page_size" default:"10" bson:"-" example:"10"`
	Sort     []string `query:"sort" json:"sort" bson:"-" example:"name|1,created_at|-1"`
}

func (p *PaginationRequest) GetOffset() int64 {
	return p.PageSize * (p.Page - 1)
}

func (p *PaginationRequest) GetTotalPages(totalRecords int64) int64 {
	if totalRecords == 0 {
		return 0
	}
	if p.PageSize == 0 {
		return 1
	}
	totalPages := totalRecords / p.PageSize
	if totalRecords%p.PageSize != 0 {
		totalPages++
	}
	return totalPages
}

func (p *PaginationRequest) GetSort() bson.D {
	sort := bson.D{}
	for _, s := range p.Sort {
		parts := strings.Split(s, "|")
		if len(parts) != 2 {
			continue
		}
		direction, err := strconv.Atoi(parts[1])
		if err != nil || (direction != 1 && direction != -1) {
			continue
		}
		sort = append(sort, bson.E{Key: parts[0], Value: direction})
	}
	if len(sort) == 0 {
		sort = bson.D{{Key: "created_at", Value: -1}}
	}
	return sort
}

func (p *PaginationRequest) ToOptions() *options.FindOptionsBuilder {
	opts := options.Find()
	opts.SetSort(p.GetSort())
	opts.SetLimit(p.PageSize)
	opts.SetSkip(p.GetOffset())
	return opts
}

type PaginationResponse struct {
	TotalRecords int64 `json:"total_records"`
	TotalPages   int64 `json:"total_pages"`
}
EOF

# ---------------------------------------------------------------- models/identity.go
cat > internal/models/identity.go <<'EOF'
package models

import (
	"context"

	"github.com/gofiber/fiber/v3"
	"go.mongodb.org/mongo-driver/v2/bson"
)

// ============================================================================
// ADAPT THIS FILE TO YOUR GATEWAY.
//
// The identity contract is project-specific: which headers the gateway sends,
// which roles exist, and whether there is more than one caller class. Only the
// *mechanism* below is general — headers are parsed once by AuthMiddleware and
// read from the request context by handlers.
//
// The struct below is the minimum that MongoBaseModel's audit fields need. Add
// the fields your gateway actually sends; delete what it does not.
//
// Note the coupling: UserAction is stored verbatim in created_by / updated_by /
// deleted_by. Every field you add here is persisted on every document, and
// changing the shape changes what new documents store (existing ones keep the
// old shape — there is no migration). Keep it small, and do not put secrets or
// tokens in it.
// ============================================================================

type UserRole string

// Define the roles your gateway issues, e.g.:
//
//	const (
//		UserRoleAdmin    UserRole = "admin"
//		UserRoleCustomer UserRole = "customer"
//	)

// UserAction is the acting identity, populated upstream by the gateway and
// injected into the request context by AuthMiddleware.
type UserAction struct {
	ID   bson.ObjectID `json:"id" bson:"id" header:"X-User-Id"`
	Name string        `json:"name" bson:"name" header:"X-Name"`
	Role UserRole      `json:"role" bson:"role" header:"X-Role"`
}

// IsAdmin encodes the project's authorization rule. The default treats every
// non-empty role as admin, which is deliberately permissive — replace it with
// your real rule before exposing privileged endpoints.
func (u *UserAction) IsAdmin() bool {
	return u != nil && u.Role != ""
}

// GetUserAction binds the identity headers off a Fiber request. Extend this if
// your gateway uses more than one header set (e.g. a separate admin contract):
// bind the primary struct, and when its key field is empty, fall back to the
// secondary one and map it onto UserAction.
func GetUserAction(c fiber.Ctx) *UserAction {
	userAction := new(UserAction)
	if err := c.Bind().Header(userAction); err != nil {
		return nil
	}
	return userAction
}

// GetUserActionContext retrieves the identity injected by AuthMiddleware.
// Handlers must use this rather than re-parsing headers. Returns nil when the
// middleware did not run (e.g. humatest, which bypasses Fiber) or no identity
// headers were sent — callers that require an identity must nil-check.
func GetUserActionContext(ctx context.Context) *UserAction {
	if v, ok := ctx.Value("UserAction").(*UserAction); ok {
		return v
	}
	return nil
}
EOF

# ---------------------------------------------------------------- repositories/common.go
cat > internal/repositories/common.go <<'EOF'
package repositories

import (
	"context"
	"fmt"

	"github.com/gofiber/fiber/v3/log"
	"go.mongodb.org/mongo-driver/v2/bson"
	"go.mongodb.org/mongo-driver/v2/mongo"
	"go.mongodb.org/mongo-driver/v2/mongo/options"
)

func notDeletedPartialFilter() bson.M {
	return bson.M{"deleted_at": bson.M{"$eq": nil}}
}

// activeIndex builds a partial (not-deleted) index named "<base>_v<version>".
// Bump `version` whenever `keys` change so syncIndexes drops the old "<base>_vN"
// and creates the new one on startup. Names key on base+version, not on the
// keys, so the version integer is the migration signal — keep base stable.
func activeIndex(base string, version int, keys bson.D) mongo.IndexModel {
	return mongo.IndexModel{
		Keys: keys,
		Options: options.Index().
			SetName(fmt.Sprintf("%s_v%d", base, version)).
			SetPartialFilterExpression(notDeletedPartialFilter()),
	}
}

// activeUniqueIndex is activeIndex with SetUnique(true).
func activeUniqueIndex(base string, version int, keys bson.D) mongo.IndexModel {
	m := activeIndex(base, version, keys)
	m.Options.SetUnique(true)
	return m
}

// syncIndexes reconciles a collection's indexes to exactly `desired`: it drops
// any existing index whose name is not in `desired` (except the implicit
// `_id_`), then creates the desired set. Because reconciliation keys on index
// names, bumping an index's version is enough to retire the old one. Failures
// are logged, not fatal — a bad index must not stop the service booting.
func syncIndexes(ctx context.Context, col *mongo.Collection, desired []mongo.IndexModel) {
	want := make(map[string]struct{}, len(desired))
	for _, m := range desired {
		if name := indexName(m.Options); name != "" {
			want[name] = struct{}{}
		}
	}

	cur, err := col.Indexes().List(ctx)
	if err != nil {
		log.Warnf("%s: failed to list indexes: %v", col.Name(), err)
	} else {
		var existing []struct {
			Name string `bson:"name"`
		}
		if err := cur.All(ctx, &existing); err != nil {
			log.Warnf("%s: failed to decode indexes: %v", col.Name(), err)
		} else {
			for _, idx := range existing {
				if idx.Name == "_id_" {
					continue
				}
				if _, ok := want[idx.Name]; ok {
					continue
				}
				if err := col.Indexes().DropOne(ctx, idx.Name); err != nil {
					log.Warnf("%s: failed to drop stale index %q: %v", col.Name(), idx.Name, err)
				} else {
					log.Infof("%s: dropped stale index %q", col.Name(), idx.Name)
				}
			}
		}
	}

	if len(desired) == 0 {
		return
	}
	if _, err := col.Indexes().CreateMany(ctx, desired); err != nil {
		log.Warnf("%s: failed to create indexes: %v", col.Name(), err)
	}
}

// indexName resolves the Name set on an index options builder by applying its
// deferred setters and reading the result.
func indexName(b *options.IndexOptionsBuilder) string {
	if b == nil {
		return ""
	}
	opts := &options.IndexOptions{}
	for _, set := range b.List() {
		if set == nil {
			continue
		}
		if err := set(opts); err != nil {
			return ""
		}
	}
	if opts.Name == nil {
		return ""
	}
	return *opts.Name
}

// parseQueryBool exists because optional boolean list filters arrive as strings
// via query params; binding a *bool directly cannot distinguish unset from false.
func parseQueryBool(s string) *bool {
	switch s {
	case "true":
		v := true
		return &v
	case "false":
		v := false
		return &v
	default:
		return nil
	}
}
EOF

# ---------------------------------------------------------------- repositories aggregator
cat > internal/repositories/repositories.go <<'EOF'
package repositories

import "go.mongodb.org/mongo-driver/v2/mongo"

// Repositories is the aggregator injected wholesale into every service, so a
// service can reach across domains without constructor churn.
type Repositories struct {
	// Add one field per domain, e.g.:
	// Product ProductRepository
}

func New(db *mongo.Database) *Repositories {
	return &Repositories{
		// Product: newProductRepository(db.Collection("products")),
	}
}
EOF

# ---------------------------------------------------------------- services aggregator
cat > internal/services/services.go <<EOF
package services

import "$MODULE/internal/repositories"

// Services is the aggregator injected wholesale into every handler.
type Services struct {
	// Add one field per domain, e.g.:
	// Product *ProductService
}

func New(repo *repositories.Repositories) *Services {
	return &Services{
		// Product: newProductService(repo),
	}
}
EOF

# ---------------------------------------------------------------- handlers aggregator
cat > internal/apis/handlers/handlers.go <<EOF
package handlers

import "$MODULE/internal/services"

type Handlers struct {
	Healthz *HealthzHandler
	// Add one field per domain, e.g.:
	// Product *ProductHandler
}

func New(service *services.Services) *Handlers {
	return &Handlers{
		Healthz: newHealthzHandler(),
		// Product: newProductHandler(service),
	}
}
EOF

# ---------------------------------------------------------------- healthz handler
cat > internal/apis/handlers/healthz.go <<'EOF'
package handlers

import "context"

type HealthzHandler struct{}

func newHealthzHandler() *HealthzHandler { return &HealthzHandler{} }

type HealthzResponse struct {
	Body struct {
		Status string `json:"status" example:"ok"`
	}
}

func (h *HealthzHandler) Healthz(_ context.Context, _ *struct{}) (*HealthzResponse, error) {
	resp := new(HealthzResponse)
	resp.Body.Status = "ok"
	return resp, nil
}
EOF

# ---------------------------------------------------------------- middlewares
cat > internal/middlewares/middlewares.go <<EOF
package middlewares

import (
	"context"

	"$MODULE/internal/models"

	"github.com/gofiber/fiber/v3"
)

// AuthMiddleware runs before Huma, parses the identity headers, and stuffs
// *models.UserAction into the request context under the key "UserAction".
// Handlers retrieve it with models.GetUserActionContext — never re-parse.
func AuthMiddleware() fiber.Handler {
	return func(c fiber.Ctx) error {
		ctx := context.WithValue(c.Context(), "UserAction", models.GetUserAction(c))
		c.SetContext(ctx)
		return c.Next()
	}
}
EOF

cat > internal/middlewares/modifier.go <<'EOF'
package middlewares

import "github.com/danielgtaylor/huma/v2"

// AuthModifier tags every operation in a group as requiring bearer auth in the
// generated OpenAPI document. The key must match the security scheme registered
// in app/main.go.
func AuthModifier() func(o *huma.Operation, next func(*huma.Operation)) {
	return func(o *huma.Operation, next func(*huma.Operation)) {
		o.Security = append(o.Security, map[string][]string{"BearerAuth": {}})
		next(o)
	}
}

// TagModifier groups operations under a tag in the OpenAPI document.
func TagModifier(tag string) func(o *huma.Operation, next func(*huma.Operation)) {
	return func(o *huma.Operation, next func(*huma.Operation)) {
		o.Tags = append(o.Tags, tag)
		next(o)
	}
}
EOF

# ---------------------------------------------------------------- router
cat > internal/apis/router.go <<EOF
package apis

import (
	"$MODULE/internal/apis/handlers"
	"$MODULE/internal/middlewares"

	"github.com/danielgtaylor/huma/v2"
)

func NewRouter(api huma.API, h *handlers.Handlers) {
	v1 := huma.NewGroup(api, "/api/v1")

	public := huma.NewGroup(v1, "/public")
	{
		healthz := huma.NewGroup(public, "/healthz")
		healthz.UseModifier(middlewares.TagModifier("Healthz"))
		{
			huma.Get(healthz, "", h.Healthz.Healthz)
		}
	}

	private := huma.NewGroup(v1, "/private")
	private.UseModifier(middlewares.AuthModifier())
	{
		admin := huma.NewGroup(private, "/admin")
		_ = admin // register admin route groups here
	}
}
EOF

# ---------------------------------------------------------------- main
cat > app/main.go <<EOF
package main

import (
	"errors"
	"fmt"

	"$MODULE/internal/apis"
	"$MODULE/internal/apis/handlers"
	"$MODULE/internal/middlewares"
	"$MODULE/internal/repositories"
	"$MODULE/internal/services"
	"$MODULE/pkg"

	"github.com/danielgtaylor/huma/v2"
	"github.com/danielgtaylor/huma/v2/adapters/humafiber"
	"github.com/danielgtaylor/huma/v2/humacli"
	"github.com/gofiber/fiber/v3"
	"github.com/gofiber/fiber/v3/log"
	"github.com/gofiber/fiber/v3/middleware/logger"
	recovermw "github.com/gofiber/fiber/v3/middleware/recover"
)

func main() {
	cli := humacli.New(func(hooks humacli.Hooks, cfg *pkg.Config) {
		router := fiber.New()
		router.Use(recovermw.New())
		router.Use(logger.New(logger.Config{Format: logger.ECSFormat}))
		router.Use(middlewares.AuthMiddleware())

		config := huma.DefaultConfig("$MODULE API", "1.0.0")
		config.Servers = []*huma.Server{{URL: cfg.BasePath}}
		config.Components.SecuritySchemes = map[string]*huma.SecurityScheme{
			"BearerAuth": {Type: "http", Scheme: "bearer", BearerFormat: "JWT"},
		}
		config.OpenAPIPath = "/docs/openapi"
		config.SchemasPath = "/docs/schemas"
		api := humafiber.New(router, config)

		db, err := pkg.MongoConnect(cfg.MongoDB.URI, cfg.MongoDB.Database)
		if err != nil {
			log.Fatalf("Failed to connect to MongoDB: %v", err)
		}
		if db == nil {
			log.Fatal(errors.New("database connection is nil"))
		}

		// Constructor chain: repositories -> services -> handlers -> router.
		r := repositories.New(db)
		s := services.New(r)
		h := handlers.New(s)
		apis.NewRouter(api, h)

		hooks.OnStart(func() {
			log.Fatal(router.Listen(fmt.Sprintf(":%d", cfg.Port)))
		})
	})

	cli.Run()
}
EOF

# ---------------------------------------------------------------- test harness
cat > tests/helpers_test.go <<EOF
package tests

import (
	"testing"

	"$MODULE/internal/apis"
	"$MODULE/internal/apis/handlers"
	"$MODULE/internal/models"
	"$MODULE/internal/repositories"
	"$MODULE/internal/services"

	"github.com/danielgtaylor/huma/v2"
	"github.com/danielgtaylor/huma/v2/humatest"
	"go.mongodb.org/mongo-driver/v2/bson"
)

// testHarness wires mocked repositories through the real service and handler
// chain, then exposes a humatest API. Note this bypasses Fiber entirely, so
// AuthMiddleware never runs — the identity is re-injected via huma middleware.
type testHarness struct {
	api        humatest.TestAPI
	userAction *models.UserAction
}

func newTestHarness(t *testing.T) *testHarness {
	t.Helper()

	// Add mock repositories here as domains are created:
	//   productRepo := mockrepos.NewMockProductRepository(t)
	repos := &repositories.Repositories{}

	svc := services.New(repos)
	h := handlers.New(svc)

	_, api := humatest.New(t, huma.DefaultConfig("$MODULE API", "1.0.0-test"))

	// Keep this in sync with models.UserAction — changing the identity struct
	// breaks this harness at compile time, which is the intended signal.
	user := &models.UserAction{
		ID:   bson.NewObjectID(),
		Name: "Smoke Tester",
		Role: "admin",
	}
	api.UseMiddleware(func(ctx huma.Context, next func(huma.Context)) {
		next(huma.WithValue(ctx, "UserAction", user))
	})

	apis.NewRouter(api, h)

	return &testHarness{api: api, userAction: user}
}
EOF

cat > tests/healthz_test.go <<'EOF'
package tests

import (
	"testing"

	"github.com/stretchr/testify/assert"
)

func TestHealthz(t *testing.T) {
	h := newTestHarness(t)
	resp := h.api.Get("/api/v1/public/healthz")
	assert.Equal(t, 200, resp.Code)
	assert.Contains(t, resp.Body.String(), "ok")
}
EOF

# ---------------------------------------------------------------- mockery
cat > .mockery.yaml <<EOF
template: testify
template-data:
  unroll-variadic: true
packages:
  $MODULE/internal/repositories:
    config:
      all: true
      dir: mocks/repositories
      recursive: true
      filename: "mock_{{.InterfaceName}}.go"
EOF

# ---------------------------------------------------------------- env + docker
cat > .env.example <<EOF
# $MODULE config (humacli-backed).
# All env vars are prefixed SERVICE_; camelCase field names split on case
# boundaries (e.g. MongoDB -> MONGO_DB). Keep in sync with pkg/config.go.
# Values below are the built-in defaults.

SERVICE_BASE_PATH=$BASE_PATH
SERVICE_PORT=$PORT

SERVICE_MONGO_DB_URI=mongodb://root:rootpassword@localhost:27017/?directConnection=true
SERVICE_MONGO_DB_DATABASE=$DB_NAME
EOF

cat > Dockerfile <<'DOCKEREOF'
FROM golang:latest AS builder

WORKDIR /app

COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -o main app/main.go

FROM alpine:3.20

# tzdata is required for the TZ setting below to resolve.
RUN apk add --no-cache tzdata
ENV TZ=Asia/Bangkok

WORKDIR /app
COPY --from=builder /app/main .

EXPOSE PORT_PLACEHOLDER
CMD ["./main"]
DOCKEREOF
sed -i.bak "s/PORT_PLACEHOLDER/$PORT/" Dockerfile && rm -f Dockerfile.bak

cat > .gitignore <<'EOF'
main
bin/
*.exe
.env
.idea/
.vscode/
EOF

# ---------------------------------------------------------------- README
cat > README.md <<EOF
# $MODULE

Go REST service: Huma v2 (OpenAPI) on GoFiber v3, MongoDB, configured via humacli.

## Architecture

Layered \`handlers -> services -> repositories -> MongoDB\`. Each layer is aggregated into a
top-level struct (\`handlers.Handlers\`, \`services.Services\`, \`repositories.Repositories\`) and
composed in \`app/main.go\`.

Services and handlers receive the **whole aggregator**, not a single dependency — this lets a
service resolve cross-domain relations without constructor churn. Mirror this when adding domains.

## Configuration

Config is wired through humacli, so every field in \`pkg/config.go\` is settable by flag
(\`--port 9090\`) or env var. Env vars are prefixed \`SERVICE_\`; camelCase field names split on
case boundaries (\`MongoDB\` -> \`MONGO_DB\`).

| Var | Default | Description |
|---|---|---|
| \`SERVICE_BASE_PATH\` | \`$BASE_PATH\` | Base path for the API |
| \`SERVICE_PORT\` | \`$PORT\` | Port to listen on |
| \`SERVICE_MONGO_DB_URI\` | \`mongodb://root:rootpassword@localhost:27017/?directConnection=true\` | MongoDB connection URI |
| \`SERVICE_MONGO_DB_DATABASE\` | \`$DB_NAME\` | MongoDB database name |

> **Keep this in sync.** Env config is defined in \`pkg/config.go\`. Whenever you add, remove, or
> rename a field there, update \`.env.example\` and the table above in the same change.

## Commands

\`\`\`bash
go mod tidy
go run app/main.go                                   # start
go build ./... && go vet ./... && go test ./...      # verify
CGO_ENABLED=0 GOOS=linux go build -o main app/main.go # release build (matches Dockerfile)
mockery                                              # regenerate repository mocks
\`\`\`

Docs UI: <http://localhost:$PORT$BASE_PATH/docs>
Health:  <http://localhost:$PORT$BASE_PATH/api/v1/public/healthz>

## Identity

\`internal/models/identity.go\` is scaffolded with a **placeholder** contract: \`X-User-Id\`,
\`X-Name\`, \`X-Role\`, and an \`IsAdmin()\` that treats any non-empty role as admin.

Adapt it to this project's gateway before exposing a privileged endpoint: add the headers actually
sent, define the real \`UserRole\` constants, and replace \`IsAdmin()\`.

\`UserAction\` is stored verbatim in \`created_by\`/\`updated_by\`/\`deleted_by\`, so every field
added to it is persisted on every document. Keep it small; never put tokens or secrets in it.

## Conventions

- Every domain model embeds \`models.MongoBaseModel\` with \`bson:",inline"\`.
- Soft delete is the norm: every read filters \`"deleted_at": nil\`.
- Indexes are declared in each repo constructor and reconciled by \`syncIndexes\`. Index names are
  \`<base>_v<version>\` — bump the version when keys change and the stale index is dropped on boot.
- Repos own \`created_at\`/\`updated_at\`; services set \`created_by\`/\`updated_by\`.
- Response structs must wrap their payload in a \`Body\` field or Huma will not serialize it.
EOF

# ---------------------------------------------------------------- deps
echo "==> resolving dependencies"
go get github.com/danielgtaylor/huma/v2@latest
go get github.com/danielgtaylor/huma/v2/adapters/humafiber@latest
go get github.com/gofiber/fiber/v3@latest
go get go.mongodb.org/mongo-driver/v2@latest
go get github.com/stretchr/testify@latest
go mod tidy

echo "==> verifying"
go build ./...
go vet ./...
go test ./...

cat <<EOF

Scaffold complete: $TARGET

  module     $MODULE
  base path  $BASE_PATH
  database   $DB_NAME
  port       $PORT

Next:
  cd $TARGET && go run app/main.go
  add-domain.sh $TARGET $MODULE <Domain>    # scaffold a CRUD domain
EOF
