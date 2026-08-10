# Adapting the identity contract

`internal/models/identity.go` is the one file in the scaffold that is **guaranteed wrong** for any
given project. The header names, role values, and authorization rules come from whatever gateway sits
in front of the service — there is no portable default.

This document covers what generalizes, what does not, and worked adaptations.

## What generalizes

Only the mechanism:

```
gateway sets headers
  -> AuthMiddleware (Fiber) parses them ONCE into ctx["UserAction"]
     -> handlers read via models.GetUserActionContext(ctx)
        -> services stamp created_by / updated_by
```

Handlers must never re-parse headers. There is exactly one parse point, and it is the middleware.

## What does not generalize

| Concern | Why it is project-specific |
|---|---|
| Header names | `X-User-Id` vs `user-id` vs `Authorization` — set by the gateway |
| Extra claims | ECP codes, tenant ids, group ids, duties, scopes |
| Role values | `admin` / `customer` / `bolon_customer` / numeric levels |
| `IsAdmin()` | Some projects invert it: everyone is admin unless a specific customer role |
| Caller classes | Some gateways send different header sets per caller class |

## The default, and why it is deliberately unsafe

```go
func (u *UserAction) IsAdmin() bool {
	return u != nil && u.Role != ""
}
```

Any caller with any non-empty role is an admin. This exists so the scaffold builds and its smoke
tests pass without a gateway. **Replace it before exposing a privileged endpoint.** If you are unsure
what the rule should be, fail closed:

```go
func (u *UserAction) IsAdmin() bool {
	return u != nil && u.Role == UserRoleAdmin
}
```

## The audit coupling

`MongoBaseModel` stores `*UserAction` verbatim:

```go
CreatedBy *UserAction `json:"created_by" bson:"created_by"`
UpdatedBy *UserAction `json:"updated_by" bson:"updated_by"`
DeletedBy *UserAction `json:"deleted_by,omitempty" bson:"deleted_by,omitempty"`
```

Consequences to accept before adding a field:

- Every field lands on **every document** the service writes, forever.
- Changing the struct does **not** migrate existing documents. Old documents keep the old shape;
  reads decode into the new struct, and removed fields are silently dropped while added fields decode
  as zero values.
- Never put tokens, secrets, or PII you would not want in every collection.

If the identity is large but the audit trail only needs a stamp, decouple them — store a narrow
`{id, name, role}` in `MongoBaseModel` and map from `UserAction` at the service layer. That diverges
from the reference architecture, so do it consistently or not at all.

## Adaptation 1: extra headers

Gateway also sends a tenant and a partner code:

```go
type UserAction struct {
	ID       bson.ObjectID `json:"id" bson:"id" header:"X-User-Id"`
	Name     string        `json:"name" bson:"name" header:"X-Name"`
	Role     UserRole      `json:"role" bson:"role" header:"X-Role"`
	TenantID string        `json:"tenant_id" bson:"tenant_id" header:"X-Tenant-Id"`
	ECPCode  string        `json:"ecp_code,omitempty" bson:"ecp_code,omitempty" header:"X-Ecp-Code"`
}
```

Fiber's `c.Bind().Header()` maps by the `header` tag, so no parsing code changes.

## Adaptation 2: real role enum

```go
type UserRole string

const (
	UserRoleAdmin    UserRole = "admin"
	UserRoleStaff    UserRole = "staff"
	UserRoleCustomer UserRole = "customer"
)

func (u *UserAction) IsAdmin() bool {
	return u != nil && (u.Role == UserRoleAdmin || u.Role == UserRoleStaff)
}

func (u *UserAction) IsCustomer() bool {
	return u != nil && u.Role == UserRoleCustomer
}
```

Note the inverted variant some gateways need — every caller is internal **except** one customer role:

```go
func (u *UserAction) IsAdmin() bool {
	return u != nil && u.Role != UserRoleCustomer
}
```

These two rules differ sharply for an empty role. Pick explicitly; do not inherit the default by accident.

## Adaptation 3: two header sets

A common gateway pattern: customer-facing calls carry `X-*` headers, internal admin calls carry
lowercase unprefixed ones. Bind the primary, fall back when its key field is empty:

```go
// adminAction mirrors the admin header contract. Distinct from the customer
// headers — do not unify them, the gateway sends one set or the other.
type adminAction struct {
	ID     bson.ObjectID `header:"user-id"`
	Name   string        `header:"user-name"`
	Role   string        `header:"role"`
	Duties string        `header:"X-Duties"`
}

func GetUserAction(c fiber.Ctx) *UserAction {
	userAction := new(UserAction)
	if err := c.Bind().Header(userAction); err != nil {
		return nil
	}
	if userAction.ID == bson.NilObjectID {
		return GetAdminAction(c)
	}
	return userAction
}

func GetAdminAction(c fiber.Ctx) *UserAction {
	action := new(adminAction)
	if err := c.Bind().Header(action); err != nil {
		return nil
	}
	return &UserAction{
		ID:     action.ID,
		Name:   action.Name,
		Role:   UserRole(action.Role),
		Duties: strings.Split(action.Duties, ","),
	}
}
```

The fallback keys on the primary's **identifying** field being zero, not on the struct being empty —
a partially-populated customer header set must not silently fall through to admin.

## Adaptation 4: duty / scope authorization

When roles are too coarse:

```go
type UserAction struct {
	ID     bson.ObjectID `json:"id" bson:"id" header:"X-User-Id"`
	Name   string        `json:"name" bson:"name" header:"X-Name"`
	Role   UserRole      `json:"role" bson:"role" header:"X-Role"`
	Duties []string      `json:"duties" bson:"duties"`
}

func (u *UserAction) HasDuty(duty string) bool {
	if u == nil {
		return false
	}
	for _, d := range u.Duties {
		if d == duty {
			return true
		}
	}
	return false
}
```

Enforce in the service layer, where the business rule lives:

```go
func (s *ProductService) Delete(ctx context.Context, req *models.ProductDeleteRequest) error {
	if !req.User.HasDuty("product:delete") {
		return huma.Error403Forbidden("missing product:delete duty")
	}
	return s.repo.Product.Delete(ctx, req)
}
```

## Nil identity

`GetUserActionContext` returns nil when the middleware did not run or no headers were sent. The
helpers are nil-safe (`u != nil && ...`), but code that dereferences must check:

```go
user := models.GetUserActionContext(ctx)
if user == nil {
	return nil, huma.Error401Unauthorized("missing identity")
}
```

This matters most in tests: `humatest` bypasses Fiber, so `AuthMiddleware` never runs and the harness
must inject the identity itself.

## Testing with an adapted identity

The generated harness builds a `UserAction` — update it whenever you change the struct, or the
package stops compiling:

```go
user := &models.UserAction{
	ID:       bson.NewObjectID(),
	Name:     "Smoke Tester",
	Role:     models.UserRoleAdmin,
	TenantID: "tenant-1",
}
api.UseMiddleware(func(ctx huma.Context, next func(huma.Context)) {
	next(huma.WithValue(ctx, "UserAction", user))
})
```

Add a second harness constructor for a non-admin caller when testing authorization, rather than
mutating the shared one mid-test.

## Checklist

- [ ] Every header the gateway sends has a matching `header:"..."` field
- [ ] Unused scaffold fields deleted
- [ ] `UserRole` constants defined for real role values
- [ ] `IsAdmin()` replaced with the real rule (fail closed if uncertain)
- [ ] Dual header sets handled in `GetUserAction`, if applicable
- [ ] Nothing secret added to the struct (it is persisted on every document)
- [ ] Test harness identity updated to match
- [ ] `go build ./... && go vet ./... && go test ./...` clean
