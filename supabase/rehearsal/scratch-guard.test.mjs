// @vitest-environment node
/* global Buffer */
import { describe, expect, it } from 'vitest'
import { assertScratchTarget, NEVER_TOUCH } from './scratch-guard.mjs'

/**
 * The guard is what stops a rehearsal script (service-role key!) from ever running against live or SSN. These tests are the
 * proof it refuses -- each one is a way the wrong project could be reached by accident.
 */
const LIVE = 'ftvphmlllttgtpmmgzvp'
const SSN = 'jyfzglsougbnqvpansps'
const SCRATCH = 'abcdefghijklmnopqrst'

const jwt = (claims) => `h.${Buffer.from(JSON.stringify(claims)).toString('base64url')}.s`
const good = () => ({
  REHEARSAL_APPROVED: 'yes-scratch-only', REHEARSAL_SCRATCH_REF: SCRATCH,
  SUPABASE_URL: `https://${SCRATCH}.supabase.co`, SUPABASE_SERVICE_ROLE_KEY: jwt({ ref: SCRATCH, role: 'service_role' }),
})
const refuse = (env, re) => expect(() => assertScratchTarget(env)).toThrow(re)

describe('scratch guard', () => {
  it('accepts a correctly configured scratch project', () => {
    expect(assertScratchTarget(good())).toEqual({ ref: SCRATCH, url: `https://${SCRATCH}.supabase.co` })
  })

  it('knows live and SSN by name, not from the environment', () => {
    expect(NEVER_TOUCH[LIVE]).toMatch(/live/)
    expect(NEVER_TOUCH[SSN]).toBe('SSN')
    expect(Object.isFrozen(NEVER_TOUCH)).toBe(true)
  })

  it('refuses without the per-run approval, whatever else is set', () => {
    refuse({ ...good(), REHEARSAL_APPROVED: undefined }, /REHEARSAL_APPROVED/)
    refuse({ ...good(), REHEARSAL_APPROVED: 'yes' }, /REHEARSAL_APPROVED/)
    refuse({ ...good(), REHEARSAL_APPROVED: 'true' }, /REHEARSAL_APPROVED/)
  })

  it('refuses live and SSN as the scratch ref -- even with a URL and key that match each other', () => {
    for (const ref of [LIVE, SSN]) {
      refuse({ ...good(), REHEARSAL_SCRATCH_REF: ref, SUPABASE_URL: `https://${ref}.supabase.co`, SUPABASE_SERVICE_ROLE_KEY: jwt({ ref, role: 'service_role' }) }, /must never run against it/)
    }
  })

  it('refuses a live or SSN URL hiding behind a scratch ref', () => {
    refuse({ ...good(), SUPABASE_URL: `https://${LIVE}.supabase.co` }, /DruthionOne/)
    refuse({ ...good(), SUPABASE_URL: `https://${SSN}.supabase.co` }, /SSN/)
    refuse({ ...good(), SUPABASE_URL: `https://${SCRATCH}.supabase.co/?x=${LIVE}` }, /DruthionOne/)
  })

  it('refuses a URL that is not exactly the scratch project', () => {
    refuse({ ...good(), SUPABASE_URL: `https://${SCRATCH}.supabase.co/` }, /must be exactly/)
    refuse({ ...good(), SUPABASE_URL: `http://${SCRATCH}.supabase.co` }, /must be exactly/)
    refuse({ ...good(), SUPABASE_URL: 'https://zzzzzzzzzzzzzzzzzzzz.supabase.co' }, /must be exactly/)
    refuse({ ...good(), SUPABASE_URL: undefined }, /must be exactly/)
  })

  it('refuses a malformed or missing scratch ref', () => {
    for (const ref of [undefined, '', 'short', 'ABCDEFGHIJKLMNOPQRST', `${SCRATCH}x`]) refuse({ ...good(), REHEARSAL_SCRATCH_REF: ref }, /20-letter/)
  })

  it('refuses a service-role key that belongs to a DIFFERENT project (a live key with a scratch URL)', () => {
    refuse({ ...good(), SUPABASE_SERVICE_ROLE_KEY: jwt({ ref: LIVE, role: 'service_role' }) }, /belongs to project/)
    refuse({ ...good(), SUPABASE_SERVICE_ROLE_KEY: jwt({ role: 'service_role' }) }, /belongs to project/)
  })

  it('refuses a key that is not a service-role key', () => {
    refuse({ ...good(), SUPABASE_SERVICE_ROLE_KEY: jwt({ ref: SCRATCH, role: 'anon' }) }, /expected service_role/)
  })

  it('refuses a missing key; a non-JWT key only with the explicit unverified override', () => {
    refuse({ ...good(), SUPABASE_SERVICE_ROLE_KEY: undefined }, /not set/)
    refuse({ ...good(), SUPABASE_SERVICE_ROLE_KEY: 'sb_secret_abc' }, /cannot be verified/)
    expect(assertScratchTarget({ ...good(), SUPABASE_SERVICE_ROLE_KEY: 'sb_secret_abc', REHEARSAL_KEY_UNVERIFIED: 'yes' }).ref).toBe(SCRATCH)
    refuse({ ...good(), SUPABASE_SERVICE_ROLE_KEY: 'sb_secret_abc', REHEARSAL_KEY_UNVERIFIED: 'true' }, /cannot be verified/)
  })
})
