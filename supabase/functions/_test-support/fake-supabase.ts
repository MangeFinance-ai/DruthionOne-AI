// Test support for the Edge Function authorization tests -- NOT a Supabase function (no index.ts; the
// leading underscore keeps it out of `supabase functions deploy`).
//
// WHAT IT PROVES. The Edge Functions' security property is an ORDERING property: the caller is
// authenticated and authorized on THEIR OWN client before the service-role client is used for anything
// (a createUser, a password update, an email lookup). A test double that records every call, tagged with
// which client made it, lets a test assert exactly that -- e.g. "an unauthorized request produced zero
// `admin:` calls" -- which no response-body assertion can show.
//
// Clients are told apart by the key createClient() is given: the service key => `admin`; the anon key
// with an Authorization header => `caller`; the anon key alone => `anon`.
import { vi } from 'vitest'

export const ENV: Record<string, string> = {
  SUPABASE_URL: 'https://project.supabase.test',
  SUPABASE_ANON_KEY: 'anon-key',
  SUPABASE_SERVICE_ROLE_KEY: 'service-key',
  SITE_URL: 'https://app.example.test',
  RESEND_API_KEY: 're_test',
  INVITATION_FROM_EMAIL: 'no-reply@example.test',
  SUPPORT_EMAIL: 'support@example.test',
}

type Result = { data?: unknown; error?: { message: string } | null }
export type Script = Record<string, Result | ((payload: unknown) => Result)>
type Handler = (req: Request) => Promise<Response>

export interface Fake {
  /** every call, in order, as `client:operation` */
  calls: string[]
  /** payload of the most recent call to an operation key (`client:operation`) */
  payloads: Record<string, unknown>
  /** the schema each RPC was called through, by function name (e.g. `fn_provision_employee` -> `wfo`) */
  schemas: Record<string, string>
  createClient: (url: string, key: string, options?: { global?: { headers?: Record<string, string> } }) => unknown
  clientCalls: (client: 'admin' | 'caller' | 'anon') => string[]
}

/**
 * `script` maps an operation to its result. Operation names:
 *   auth.getUser | auth.admin.createUser | auth.admin.deleteUser | auth.admin.updateUserById |
 *   auth.admin.getUserById | auth.resetPasswordForEmail | rpc:<fn> | from:<table>.<select|update|insert>
 * Anything unscripted resolves to `{ data: null, error: null }`.
 */
export function fake(script: Script): Fake {
  const calls: string[] = []
  const payloads: Record<string, unknown> = {}
  const schemas: Record<string, string> = {}

  const make = (client: 'admin' | 'caller' | 'anon') => {
    const run = (op: string, payload?: unknown): Promise<Result> => {
      calls.push(`${client}:${op}`)
      payloads[`${client}:${op}`] = payload
      const scripted = script[op]
      const result = typeof scripted === 'function' ? scripted(payload) : scripted
      return Promise.resolve(result ?? { data: null, error: null })
    }
    const from = (table: string) => {
      let op = 'select'
      let payload: unknown
      const q = {
        select: () => q,
        update: (v: unknown) => { op = 'update'; payload = v; return q },
        insert: (v: unknown) => { op = 'insert'; payload = v; return q },
        eq: () => q,
        is: () => q,
        order: () => q,
        limit: () => q,
        maybeSingle: () => run(`from:${table}.${op}`, payload),
        then: (onF: (r: Result) => unknown, onR?: (e: unknown) => unknown) => run(`from:${table}.${op}`, payload).then(onF, onR),
      }
      return q
    }
    return {
      auth: {
        getUser: () => run('auth.getUser'),
        resetPasswordForEmail: (email: string, options?: unknown) => run('auth.resetPasswordForEmail', { email, options }),
        admin: {
          createUser: (attrs: unknown) => run('auth.admin.createUser', attrs),
          deleteUser: (id: string) => run('auth.admin.deleteUser', id),
          getUserById: (id: string) => run('auth.admin.getUserById', id),
          updateUserById: (id: string, attrs: unknown) => run('auth.admin.updateUserById', { id, attrs }),
        },
      },
      schema: (name: string) => ({
        rpc: (fn: string, args?: unknown) => { schemas[fn] = name; return run(`rpc:${fn}`, args) },
        from,
      }),
    }
  }

  return {
    calls,
    payloads,
    schemas,
    createClient: (_url, key, options) => {
      if (key === ENV.SUPABASE_SERVICE_ROLE_KEY) return make('admin')
      return make(options?.global?.headers?.Authorization ? 'caller' : 'anon')
    },
    clientCalls: (client) => calls.filter((c) => c.startsWith(`${client}:`)),
  }
}

/** Import a function module with a stubbed Deno global and return the handler it registered. */
export async function loadHandler(load: () => Promise<unknown>): Promise<Handler> {
  let handler: Handler | undefined
  vi.stubGlobal('Deno', {
    serve: (h: Handler) => { handler = h },
    env: { get: (k: string) => ENV[k] },
  })
  vi.resetModules()
  await load()
  if (!handler) throw new Error('module did not call Deno.serve')
  return handler
}

export const authorization = (mustChangePassword = false) => {
  const payload = btoa(JSON.stringify({ app_metadata: { must_change_password: mustChangePassword } }))
    .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
  return `Bearer eyJhbGciOiJub25lIn0.${payload}.test-signature`
}

export const post = (body: unknown, headers: Record<string, string> = { Authorization: authorization() }) =>
  new Request('https://functions.test/fn', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...headers },
    body: JSON.stringify(body),
  })

export const CALLER = { data: { user: { id: '11111111-1111-1111-1111-111111111111' } } }
