# Adding a domain

A domain is four files plus four edits. `scripts/add-domain.sh` writes the files; the edits are
manual because patching Go source with `sed` breaks on any formatting drift.

Worked example: adding `Product` to module `be-payment-service`.

```bash
scripts/add-domain.sh ./be-payment-service be-payment-service Product
```

## The four generated files

| File | Contains |
|---|---|
| `internal/models/product.go` | `Product` struct + request/response types |
| `internal/repositories/product.go` | `ProductRepository` interface + Mongo impl + indexes |
| `internal/services/product.go` | `ProductService` business logic |
| `internal/apis/handlers/product.go` | `ProductHandler` thin Huma handlers |

## The four manual edits

### 1. `internal/repositories/repositories.go`

```go
type Repositories struct {
	Product ProductRepository
}

func New(db *mongo.Database) *Repositories {
	return &Repositories{
		Product: newProductRepository(db.Collection("products")),
	}
}
```

### 2. `internal/services/services.go`

```go
type Services struct {
	Product *ProductService
}

func New(repo *repositories.Repositories) *Services {
	return &Services{
		Product: newProductService(repo),
	}
}
```

### 3. `internal/apis/handlers/handlers.go`

```go
type Handlers struct {
	Healthz *HealthzHandler
	Product *ProductHandler
}

func New(service *services.Services) *Handlers {
	return &Handlers{
		Healthz: newHealthzHandler(),
		Product: newProductHandler(service),
	}
}
```

### 4. `internal/apis/router.go`

Inside the `admin` group:

```go
product := huma.NewGroup(admin, "/products")
product.UseModifier(middlewares.TagModifier("Product"))
{
	huma.Post(product, "", h.Product.Create)
	huma.Get(product, "", h.Product.List)
	huma.Get(product, "/{id}", h.Product.GetByID)
	huma.Patch(product, "/{id}", h.Product.Update)
	huma.Delete(product, "/{id}", h.Product.Delete)
}
```

Then regenerate mocks and verify:

```bash
mockery && go build ./... && go vet ./... && go test ./...
```

## Adding a public endpoint

Public endpoints return a trimmed projection, not the full model. Add to the model:

```go
type PublicProductListRequest struct {
	Name string `query:"name"`
	PaginationRequest
}

type PublicProductListResponse struct {
	Body struct {
		Data []*IDNamePair `json:"data"`
		PaginationResponse
	}
}
```

Repository — project at the database level so the hidden fields are never read:

```go
func (r *productRepository) PublicGetList(ctx context.Context, req *models.PublicProductListRequest) ([]*models.IDNamePair, int64, error) {
	filter := bson.M{"deleted_at": nil}
	if req.Name != "" {
		filter["name"] = bson.Regex{Pattern: regexp.QuoteMeta(req.Name), Options: "i"}
	}

	var results []*models.IDNamePair
	count, err := r.col.CountDocuments(ctx, filter)
	if err != nil {
		return nil, 0, err
	}
	if count == 0 {
		return results, 0, nil
	}

	findOpts := req.ToOptions().SetProjection(bson.M{"_id": 1, "name": 1})
	cur, err := r.col.Find(ctx, filter, findOpts)
	if err != nil {
		return nil, 0, err
	}
	if err := cur.All(ctx, &results); err != nil {
		return nil, 0, err
	}
	return results, count, nil
}
```

Register under the `public` group in the router — outside `private`, so `AuthModifier` does not apply.

## Adding a cross-domain relation

To give `Product` a `Brand`:

**Model** — store a snapshot, take an ID on input:

```go
type Product struct {
	MongoBaseModel `bson:",inline"`
	Name           string     `json:"name"`
	Brand          IDNamePair `json:"brand" bson:"brand"`
}

type ProductCreateRequest struct {
	Body struct {
		Name    string        `json:"name"`
		BrandID bson.ObjectID `json:"brand_id"`
	}
}
```

**Service** — resolve the ID and embed the snapshot. This is what the aggregator injection is for:

```go
func (s *ProductService) Create(ctx context.Context, req *models.ProductCreateRequest, createdBy *models.UserAction) (*models.Product, error) {
	brand, err := s.repo.Brand.GetByID(ctx, req.Body.BrandID)   // sibling repo
	if err != nil {
		return nil, err                                          // 404 propagates as-is
	}

	product := &models.Product{
		Name:           req.Body.Name,
		Brand:          models.IDNamePair{ID: brand.ID, Name: brand.Name},
		MongoBaseModel: models.MongoBaseModel{CreatedBy: createdBy, UpdatedBy: createdBy},
	}
	if err := s.repo.Product.Create(ctx, product); err != nil {
		return nil, err
	}
	return product, nil
}
```

**Filtering** by the relation uses the sub-document path:

```go
filter["brand._id"] = brandID   // not "brand_id"
```

**Update** — pointer ID with `bson:"-"`, resolved pair with `bson:"brand,omitempty"`, so the raw ID
never reaches Mongo:

```go
type ProductUpdate struct {
	BrandID *bson.ObjectID `json:"brand_id,omitempty" bson:"-"`
	Brand   *IDNamePair    `json:"-"                  bson:"brand,omitempty"`
	Name    *string        `json:"name,omitempty"     bson:"name,omitempty"`
}
```

Remember: snapshots do not resync. Renaming a brand leaves existing products with the old name.

## Writing tests for a domain

`testHarness` wires mocks through the real service and handler chain, so a test must mock **every**
repository call the service makes — including sibling domains it resolves.

```go
func TestProduct_Create(t *testing.T) {
	h := newTestHarness(t)

	brandID := bson.NewObjectID()
	h.brandRepo.EXPECT().
		GetByID(mock.Anything, brandID).
		Return(&models.Brand{MongoBaseModel: models.MongoBaseModel{ID: brandID}, Name: "Acme"}, nil)

	h.productRepo.EXPECT().
		Create(mock.Anything, mock.MatchedBy(func(p *models.Product) bool {
			return p.Name == "Widget" && p.Brand.Name == "Acme" && p.CreatedBy != nil
		})).
		Run(func(_ context.Context, p *models.Product) { p.ID = bson.NewObjectID() }).
		Return(nil)

	resp := h.api.Post("/api/v1/private/admin/products", map[string]any{
		"name":     "Widget",
		"brand_id": brandID.Hex(),
	})
	assert.Equal(t, 200, resp.Code)
}
```

Points worth noting:

- `.Run(...)` simulates the repo assigning `_id`, because the handler reads the populated struct back
  into the response.
- `mock.MatchedBy` asserts fields the service or handler populated (`CreatedBy`, embedded snapshots).
- Update and delete handlers return `(*struct{}, nil)`, so assert `resp.Code` is `200` **or** `204`.

## Checklist

- [ ] Four files generated
- [ ] Three aggregators updated
- [ ] Routes registered under the right group (public vs admin)
- [ ] Indexes declared in the repo constructor, versions start at 1
- [ ] Every read filters `"deleted_at": nil`
- [ ] `mockery` re-run
- [ ] `go build ./... && go vet ./... && go test ./...` clean
