"""
The HTTP layer. Thin controllers: validate the request's shape, check the caller through
core/dependencies.py, hand the work on. No business logic.

  routes/       one module per area: the /ai/ routes, and routes/platform/ for the documented API
  schemas/      request and response models: ai.py, and platform/<group>.py
  middleware.py the body-size limit and the /ai/ validation-error shape

Not built yet: the request-id header and edge-secret check the structure document lists for
middleware.py. CORS is installed in main.py.
"""
