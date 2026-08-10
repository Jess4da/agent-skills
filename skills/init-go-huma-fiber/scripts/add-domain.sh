#!/usr/bin/env bash
# Scaffold one CRUD domain (model + repository + service + handler) into a
# project created by init-project.sh.
#
# Usage: add-domain.sh <target-dir> <module-name> <Domain>
#   Domain must be PascalCase singular, e.g. Product
#
# This writes four files. It deliberately does NOT edit the aggregator structs
# or the router — patching Go source with sed breaks on formatting drift. The
# required edits are printed at the end.
set -euo pipefail

TARGET="${1:?usage: add-domain.sh <target-dir> <module-name> <Domain>}"
MODULE="${2:?module name required}"
DOMAIN="${3:?domain name required (PascalCase singular, e.g. Product)}"

# Derive naming variants. LOWER is the receiver/var name, PLURAL the collection
# and route segment.
LOWER="$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]')"
case "$LOWER" in
  *s|*x|*z|*ch|*sh) PLURAL="${LOWER}es" ;;
  *y)               PLURAL="${LOWER%y}ies" ;;
  *)                PLURAL="${LOWER}s" ;;
esac

cd "$TARGET"

for f in "internal/models/$LOWER.go" "internal/repositories/$LOWER.go" \
         "internal/services/$LOWER.go" "internal/apis/handlers/$LOWER.go"; do
  if [ -e "$f" ]; then
    echo "error: $f already exists; refusing to overwrite" >&2
    exit 1
  fi
done

# ---------------------------------------------------------------- model
cat > "internal/models/$LOWER.go" <<EOF
package models

import (
	"time"

	"go.mongodb.org/mongo-driver/v2/bson"
)

type $DOMAIN struct {
	MongoBaseModel \`bson:",inline"\`
	Name           string \`json:"name" example:"Example"\`
}

// Response payloads must be wrapped in a Body field or Huma will not serialize them.
type ${DOMAIN}Response struct {
	Body *$DOMAIN
}

type ${DOMAIN}CreateRequest struct {
	Body struct {
		Name string \`json:"name" example:"Example"\`
	}
}

type ${DOMAIN}GetRequest struct {
	ID bson.ObjectID \`path:"id" example:"5f3f1b9b1f1b4b0001f4b1b4"\`
}

// Pointer fields make partial updates expressible: nil means "not supplied",
// and omitempty keeps unset fields out of the \$set document.
type ${DOMAIN}Update struct {
	Name      *string     \`json:"name,omitempty" bson:"name,omitempty"\`
	UpdatedAt *time.Time  \`json:"-" bson:"updated_at,omitempty"\`
	UpdatedBy *UserAction \`json:"-" bson:"updated_by,omitempty"\`
}

type ${DOMAIN}UpdateRequest struct {
	ID   bson.ObjectID \`path:"id" example:"5f3f1b9b1f1b4b0001f4b1b4"\`
	Body ${DOMAIN}Update
}

type ${DOMAIN}DeleteRequest struct {
	ID   bson.ObjectID \`path:"id" example:"5f3f1b9b1f1b4b0001f4b1b4"\`
	Body struct {
		Reason *string \`json:"reason" example:"No longer needed"\`
	}
	User *UserAction \`json:"-"\`
}

type ${DOMAIN}ListRequest struct {
	Name string \`query:"name" example:"Example"\`
	PaginationRequest
}

type ${DOMAIN}ListResponse struct {
	Body struct {
		Data []*$DOMAIN \`json:"data"\`
		PaginationResponse
	}
}
EOF

# ---------------------------------------------------------------- repository
cat > "internal/repositories/$LOWER.go" <<EOF
package repositories

import (
	"context"
	"errors"
	"regexp"
	"time"

	"$MODULE/internal/models"

	"github.com/danielgtaylor/huma/v2"
	"go.mongodb.org/mongo-driver/v2/bson"
	"go.mongodb.org/mongo-driver/v2/mongo"
)

// The interface lives with its implementation so mockery can generate from this
// package alone.
type ${DOMAIN}Repository interface {
	Create(ctx context.Context, ${LOWER} *models.$DOMAIN) error
	GetByID(ctx context.Context, id bson.ObjectID) (*models.$DOMAIN, error)
	GetList(ctx context.Context, req *models.${DOMAIN}ListRequest) ([]*models.$DOMAIN, int64, error)
	Update(ctx context.Context, req *models.${DOMAIN}UpdateRequest) error
	Delete(ctx context.Context, req *models.${DOMAIN}DeleteRequest) error
}

type ${LOWER}Repository struct {
	col *mongo.Collection
}

// Indexes are declared here and reconciled by syncIndexes. Bump an index's
// version when its keys change so the stale index is dropped on next startup.
func new${DOMAIN}Repository(col *mongo.Collection) ${DOMAIN}Repository {
	syncIndexes(context.Background(), col, []mongo.IndexModel{
		activeIndex("name", 1, bson.D{{Key: "name", Value: 1}}),
		activeIndex("created_at", 1, bson.D{{Key: "created_at", Value: -1}}),
	})
	return &${LOWER}Repository{col: col}
}

func (r *${LOWER}Repository) Create(ctx context.Context, ${LOWER} *models.$DOMAIN) error {
	now := time.Now()
	${LOWER}.CreatedAt = &now
	${LOWER}.UpdatedAt = &now
	result, err := r.col.InsertOne(ctx, ${LOWER})
	if err != nil {
		return err
	}
	${LOWER}.ID = result.InsertedID.(bson.ObjectID)
	return nil
}

func (r *${LOWER}Repository) GetByID(ctx context.Context, id bson.ObjectID) (*models.$DOMAIN, error) {
	${LOWER} := new(models.$DOMAIN)
	err := r.col.FindOne(ctx, bson.M{"_id": id, "deleted_at": nil}).Decode(${LOWER})
	if err != nil {
		if errors.Is(err, mongo.ErrNoDocuments) {
			// The repo layer is where 404s are raised; Huma maps them to status codes.
			return nil, huma.Error404NotFound("$LOWER not found", err)
		}
		return nil, err
	}
	return ${LOWER}, nil
}

func (r *${LOWER}Repository) GetList(ctx context.Context, req *models.${DOMAIN}ListRequest) ([]*models.$DOMAIN, int64, error) {
	filter := bson.M{"deleted_at": nil}
	if req.Name != "" {
		filter["name"] = bson.Regex{Pattern: regexp.QuoteMeta(req.Name), Options: "i"}
	}

	var results []*models.$DOMAIN
	count, err := r.col.CountDocuments(ctx, filter)
	if err != nil {
		return nil, 0, err
	}
	if count == 0 {
		return results, 0, nil
	}

	cur, err := r.col.Find(ctx, filter, req.ToOptions())
	if err != nil {
		return nil, 0, err
	}
	if err := cur.All(ctx, &results); err != nil {
		return nil, 0, err
	}
	return results, count, nil
}

func (r *${LOWER}Repository) Update(ctx context.Context, req *models.${DOMAIN}UpdateRequest) error {
	now := time.Now()
	req.Body.UpdatedAt = &now

	result, err := r.col.UpdateOne(ctx, bson.M{"_id": req.ID, "deleted_at": nil}, bson.M{"\$set": req.Body})
	if err != nil {
		return err
	}
	if result.MatchedCount == 0 {
		return huma.Error404NotFound("$LOWER not found")
	}
	return nil
}

// Delete is a soft delete: the document is retained and stamped, never removed.
func (r *${LOWER}Repository) Delete(ctx context.Context, req *models.${DOMAIN}DeleteRequest) error {
	result, err := r.col.UpdateOne(ctx, bson.M{"_id": req.ID, "deleted_at": nil}, bson.M{
		"\$set": bson.M{"deleted_at": time.Now(), "deleted_by": req.User, "delete_reason": req.Body.Reason},
	})
	if err != nil {
		return err
	}
	if result.MatchedCount == 0 {
		return huma.Error404NotFound("$LOWER not found")
	}
	return nil
}
EOF

# ---------------------------------------------------------------- service
cat > "internal/services/$LOWER.go" <<EOF
package services

import (
	"context"

	"$MODULE/internal/models"
	"$MODULE/internal/repositories"

	"go.mongodb.org/mongo-driver/v2/bson"
)

// The service holds the whole Repositories aggregator, not a single repo, so it
// can resolve cross-domain relations (s.repo.Other.GetByID(...)).
type ${DOMAIN}Service struct {
	repo *repositories.Repositories
}

func new${DOMAIN}Service(repo *repositories.Repositories) *${DOMAIN}Service {
	return &${DOMAIN}Service{repo: repo}
}

func (s *${DOMAIN}Service) Create(ctx context.Context, req *models.${DOMAIN}CreateRequest, createdBy *models.UserAction) (*models.$DOMAIN, error) {
	${LOWER} := &models.$DOMAIN{
		Name: req.Body.Name,
		MongoBaseModel: models.MongoBaseModel{
			CreatedBy: createdBy,
			UpdatedBy: createdBy,
		},
	}
	if err := s.repo.$DOMAIN.Create(ctx, ${LOWER}); err != nil {
		return nil, err
	}
	return ${LOWER}, nil
}

func (s *${DOMAIN}Service) GetByID(ctx context.Context, id bson.ObjectID) (*models.$DOMAIN, error) {
	return s.repo.$DOMAIN.GetByID(ctx, id)
}

func (s *${DOMAIN}Service) GetList(ctx context.Context, req *models.${DOMAIN}ListRequest) (*models.${DOMAIN}ListResponse, error) {
	data, count, err := s.repo.$DOMAIN.GetList(ctx, req)
	if err != nil {
		return nil, err
	}
	resp := new(models.${DOMAIN}ListResponse)
	resp.Body.Data = data
	resp.Body.TotalRecords = count
	resp.Body.TotalPages = req.GetTotalPages(count)
	return resp, nil
}

func (s *${DOMAIN}Service) Update(ctx context.Context, req *models.${DOMAIN}UpdateRequest) error {
	return s.repo.$DOMAIN.Update(ctx, req)
}

func (s *${DOMAIN}Service) Delete(ctx context.Context, req *models.${DOMAIN}DeleteRequest) error {
	return s.repo.$DOMAIN.Delete(ctx, req)
}
EOF

# ---------------------------------------------------------------- handler
cat > "internal/apis/handlers/$LOWER.go" <<EOF
package handlers

import (
	"context"

	"$MODULE/internal/models"
	"$MODULE/internal/services"
)

// The handler holds the whole Services aggregator, mirroring the service layer.
type ${DOMAIN}Handler struct {
	service *services.Services
}

func new${DOMAIN}Handler(service *services.Services) *${DOMAIN}Handler {
	return &${DOMAIN}Handler{service: service}
}

func (h *${DOMAIN}Handler) Create(ctx context.Context, req *models.${DOMAIN}CreateRequest) (*models.${DOMAIN}Response, error) {
	${LOWER}, err := h.service.$DOMAIN.Create(ctx, req, models.GetUserActionContext(ctx))
	if err != nil {
		return nil, err
	}
	return &models.${DOMAIN}Response{Body: ${LOWER}}, nil
}

func (h *${DOMAIN}Handler) GetByID(ctx context.Context, req *models.${DOMAIN}GetRequest) (*models.${DOMAIN}Response, error) {
	${LOWER}, err := h.service.$DOMAIN.GetByID(ctx, req.ID)
	if err != nil {
		return nil, err
	}
	return &models.${DOMAIN}Response{Body: ${LOWER}}, nil
}

func (h *${DOMAIN}Handler) List(ctx context.Context, req *models.${DOMAIN}ListRequest) (*models.${DOMAIN}ListResponse, error) {
	return h.service.$DOMAIN.GetList(ctx, req)
}

// Returning (*struct{}, nil) makes Huma respond 204 No Content.
func (h *${DOMAIN}Handler) Update(ctx context.Context, req *models.${DOMAIN}UpdateRequest) (*struct{}, error) {
	req.Body.UpdatedBy = models.GetUserActionContext(ctx)
	if err := h.service.$DOMAIN.Update(ctx, req); err != nil {
		return nil, err
	}
	return nil, nil
}

func (h *${DOMAIN}Handler) Delete(ctx context.Context, req *models.${DOMAIN}DeleteRequest) (*struct{}, error) {
	req.User = models.GetUserActionContext(ctx)
	if err := h.service.$DOMAIN.Delete(ctx, req); err != nil {
		return nil, err
	}
	return nil, nil
}
EOF

cat <<EOF

Generated 4 files for domain "$DOMAIN":
  internal/models/$LOWER.go
  internal/repositories/$LOWER.go
  internal/services/$LOWER.go
  internal/apis/handlers/$LOWER.go

Now make these 4 edits by hand (scripts must not patch Go source):

1. internal/repositories/repositories.go
     struct: $DOMAIN ${DOMAIN}Repository
     New():  $DOMAIN: new${DOMAIN}Repository(db.Collection("$PLURAL")),

2. internal/services/services.go
     struct: $DOMAIN *${DOMAIN}Service
     New():  $DOMAIN: new${DOMAIN}Service(repo),

3. internal/apis/handlers/handlers.go
     struct: $DOMAIN *${DOMAIN}Handler
     New():  $DOMAIN: new${DOMAIN}Handler(service),

4. internal/apis/router.go — inside the admin group:

	${LOWER} := huma.NewGroup(admin, "/$PLURAL")
	${LOWER}.UseModifier(middlewares.TagModifier("$DOMAIN"))
	{
		huma.Post(${LOWER}, "", h.$DOMAIN.Create)
		huma.Get(${LOWER}, "", h.$DOMAIN.List)
		huma.Get(${LOWER}, "/{id}", h.$DOMAIN.GetByID)
		huma.Patch(${LOWER}, "/{id}", h.$DOMAIN.Update)
		huma.Delete(${LOWER}, "/{id}", h.$DOMAIN.Delete)
	}

Then: mockery && go build ./... && go vet ./... && go test ./...
EOF
