/* global process, URL */
// Hard guard every script in this directory calls before opening a connection.
// Never connect to production or any remote database from these scripts — see
// supabase/local-rls-concurrency-tests/README.md.

const PRODUCTION_PROJECT_REF = 'ftvphmlllttgtpmmgzvp'; // docs/wfo-specs/WFO-RULES.md

const ALLOWED_HOSTS = new Set(['localhost', '127.0.0.1']);

/**
 * Throws unless `config.host` is exactly localhost/127.0.0.1 (not merely a name that
 * resolves there) and `config.database` does not look like the production database.
 * Call this with the exact config you are about to pass to `new pg.Client(...)`,
 * before constructing the client — never after.
 */
export function assertLocalOnly(config) {
  let host = String(config.host ?? '').trim();
  let database = String(config.database ?? '').trim();
  const connectionString = String(config.connectionString ?? '');

  if (connectionString) {
    try {
      const parsed = new URL(connectionString);
      host = host || parsed.hostname;
      database = database || parsed.pathname.replace(/^\//, '');
    } catch {
      throw new Error(`local-db-guard: could not parse connectionString as a URL: ${connectionString}`);
    }
  }

  if (!ALLOWED_HOSTS.has(host)) {
    throw new Error(
      `local-db-guard: refusing to connect — host "${host}" is not localhost or 127.0.0.1. ` +
      'These scripts must never run against a remote database, including production.'
    );
  }

  const haystack = `${database} ${connectionString}`.toLowerCase();
  if (haystack.includes(PRODUCTION_PROJECT_REF.toLowerCase())) {
    throw new Error(
      `local-db-guard: refusing to connect — the connection names the production project ref (${PRODUCTION_PROJECT_REF}). ` +
      'Even on localhost (e.g. an SSH tunnel to production), these scripts must never target it.'
    );
  }

  return true;
}

/** Reads PG* env vars (or DATABASE_URL) the way `pg` itself would, for scripts to pass to assertLocalOnly/pg.Client. */
export function readLocalConnectionConfig() {
  if (process.env.DATABASE_URL) {
    return { connectionString: process.env.DATABASE_URL };
  }
  return {
    host: process.env.PGHOST || '127.0.0.1',
    port: Number(process.env.PGPORT || 54322),
    database: process.env.PGDATABASE || 'postgres',
    user: process.env.PGUSER || 'postgres',
    password: process.env.PGPASSWORD || 'postgres',
  };
}
