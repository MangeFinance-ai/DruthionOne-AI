import { describe, expect, it } from 'vitest'
import { assertLocalOnly } from './local-db-guard.mjs'

describe('assertLocalOnly', () => {
  it('allows 127.0.0.1 with a non-production database name', () => {
    expect(() => assertLocalOnly({ host: '127.0.0.1', database: 'postgres' })).not.toThrow()
  })

  it('allows localhost with a non-production database name', () => {
    expect(() => assertLocalOnly({ host: 'localhost', database: 'postgres' })).not.toThrow()
  })

  it('refuses a remote host', () => {
    expect(() => assertLocalOnly({ host: 'db.supabase.co', database: 'postgres' })).toThrow(/localhost or 127\.0\.0\.1/)
  })

  it('refuses a host that merely resembles localhost (not an exact match)', () => {
    expect(() => assertLocalOnly({ host: 'localhost.evil.example', database: 'postgres' })).toThrow(/localhost or 127\.0\.0\.1/)
  })

  it('refuses a connection string naming the production project ref, even with host=localhost (an SSH tunnel)', () => {
    expect(() => assertLocalOnly({
      connectionString: 'postgres://postgres:pw@localhost:5432/ftvphmlllttgtpmmgzvp',
    })).toThrow(/production project ref/)
  })

  it('refuses when the database name itself is the production project ref', () => {
    expect(() => assertLocalOnly({ host: '127.0.0.1', database: 'ftvphmlllttgtpmmgzvp' })).toThrow(/production project ref/)
  })

  it('allows a localhost connection string for an ordinary local database', () => {
    expect(() => assertLocalOnly({ connectionString: 'postgres://postgres:postgres@127.0.0.1:54322/postgres' })).not.toThrow()
  })

  it('refuses a remote connection string even though it is well-formed', () => {
    expect(() => assertLocalOnly({ connectionString: 'postgres://postgres:pw@db.project.supabase.co:5432/postgres' })).toThrow(/localhost or 127\.0\.0\.1/)
  })
})
