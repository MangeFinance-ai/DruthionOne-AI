"""
The documented API: the 62 endpoints of the API reference
(https://druthion-one-docs.netlify.app/apis/overview), one folder per group of the reference.

  authentication/                Authentication (5)
  session/                       Session and context (3)
  organizations/                 Organizations (13)
  organization_applications/     Organization applications (2)
  employees/                     Employees (8)
  roles/                         Roles and access (5)
  workforce/                     Workforce Operations (11)
  mfin_customers_vendors/        MFIN customers and vendors (6)
  mfin_billing/                  MFIN invoices and settlements (6)
  mfin_accounting/               MFIN accounting and reports (3)

  documented_endpoints.json      the reference as data: one entry per endpoint (core/documented.py reads it)

Paths, methods, headers and parameter names are the reference's own, so the published
Postman collection works against this service by changing `baseUrl`.

Every route validates its request, then calls the database function, table, Edge Function
or Supabase Auth endpoint it documents, with the caller's own token. See core/upstream.py.
"""

from .authentication import router as authentication_router
from .session import router as session_router
from .organizations import router as organizations_router
from .organization_applications import router as organization_applications_router
from .employees import router as employees_router
from .roles import router as roles_router
from .workforce import router as workforce_router
from .mfin_customers_vendors import router as mfin_customers_vendors_router
from .mfin_billing import router as mfin_billing_router
from .mfin_accounting import router as mfin_accounting_router

# In the reference's order. app/main.py includes each one.
DOCUMENTED_ROUTERS = (
    authentication_router,
    session_router,
    organizations_router,
    organization_applications_router,
    employees_router,
    roles_router,
    workforce_router,
    mfin_customers_vendors_router,
    mfin_billing_router,
    mfin_accounting_router,
)

__all__ = ["DOCUMENTED_ROUTERS"]
