"""
The Druthion One backend, laid out as in the "DruthionOne Backend Structure" design.

  main.py   the app factory: routers, middleware, error handlers, app.state wiring
  core/     settings and the plumbing every route shares: dependencies, errors, the upstream forwarder
  api/      thin HTTP controllers: routes/ (AI and the documented platform API), schemas/, middleware.py
  ai/       everything the model touches: agents, tools, prompts, security, observability, ...
  models/   the LLM factory
"""
