/* global process, console */
// Rehearsal step R8b -- does the Auth ADMIN update MERGE app_metadata, or REPLACE it?
//
// ⚠️ NEVER EXECUTED. Prepared for the scratch rehearsal; it runs only after the rehearsal is approved, and only against the
//    SCRATCH project (see scratch-guard.mjs -- it refuses live and SSN before any network call).
//
// WHY THIS MATTERS. The forced-password-change flag is auth.users.raw_app_meta_data.must_change_password. set-user-password and
// onboard-organization set it with
//         auth.admin.updateUserById(id, { password, app_metadata: { must_change_password: true } })
// and change-own-password clears it with { password, app_metadata: { must_change_password: false } }. That is only safe if the
// admin update MERGES the object into what is there. If it REPLACES, every such call would silently wipe the provider keys
// (`provider`, `providers`) and anything else stored in app_metadata. This script proves which one it is, using the exact
// payloads the functions send, on a throwaway user.
//
// STEP 6 (added with migration 270000) proves the OTHER assumption: provision-employee no longer updates anything after creating the
// account -- it sends the password, must_change_password and a NESTED provenance stamp in ONE createUser call. Step 6 uses a second
// throwaway user (so checks 2-5 stay meaningful) and proves that call is accepted, the stamp is stored intact next to the provider
// keys, the user can sign in at once with that password, and a user cannot forge or overwrite the stamp from user_metadata.
//
//   REHEARSAL_APPROVED=yes-scratch-only REHEARSAL_SCRATCH_REF=<ref> \
//   SUPABASE_URL=https://<ref>.supabase.co SUPABASE_SERVICE_ROLE_KEY=<scratch service key> \
//   SUPABASE_ANON_KEY=<scratch anon key> node supabase/rehearsal/verify_app_metadata_merge.mjs
//
// Exit 0 = every check passed. Exit 1 = a check failed (READ THE VERDICT). Exit 2 = refused by the guard.
import { createClient } from '@supabase/supabase-js'
import { randomBytes } from 'node:crypto'
import { assertScratchTarget } from './scratch-guard.mjs'

let target
try {
  target = assertScratchTarget(process.env)
} catch (e) {
  console.error(e.message)
  process.exit(2)
}

const admin = createClient(target.url, process.env.SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false, autoRefreshToken: false } })
const anonKey = process.env.SUPABASE_ANON_KEY
const results = []
const check = (name, ok, detail = '') => { results.push({ name, ok: Boolean(ok), detail }); console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}${detail ? `  -- ${detail}` : ''}`) }
const info = (msg) => console.log(`INFO  ${msg}`)
const read = async (id) => (await admin.auth.admin.getUserById(id)).data.user

const email = `rehearsal-merge-${Date.now()}@rehearsal.invalid`
const password1 = `Rehearse-${randomBytes(6).toString('hex')}-1`
const password2 = `Rehearse-${randomBytes(6).toString('hex')}-2`
let id = null

try {
  // 1. A user that already carries provider keys, an unrelated app_metadata key, and user_metadata.
  const created = await admin.auth.admin.createUser({
    email, password: password1, email_confirm: true,
    app_metadata: { rehearsal_marker: 'keep-me' }, user_metadata: { display: 'Original' },
  })
  if (created.error || !created.data.user) throw new Error(`could not create the throwaway user: ${created.error?.message}`)
  id = created.data.user.id
  const before = await read(id)
  const hadProvider = before.app_metadata?.provider !== undefined
  const hadProviders = Array.isArray(before.app_metadata?.providers)
  info(`before: app_metadata = ${JSON.stringify(before.app_metadata)}`)
  check('1  the throwaway user starts with its unrelated marker', before.app_metadata?.rehearsal_marker === 'keep-me')
  check('1b it starts with the provider keys the Auth server adds (provider, providers)', hadProvider && hadProviders, `provider=${before.app_metadata?.provider}, providers=${JSON.stringify(before.app_metadata?.providers)}`)

  // 2. EXACTLY what set-user-password / onboard-organization / provision-employee send.
  const set = await admin.auth.admin.updateUserById(id, { password: password2, app_metadata: { must_change_password: true } })
  check('2  the admin update succeeds', !set.error, set.error?.message)
  const afterSet = await read(id)
  info(`after set: app_metadata = ${JSON.stringify(afterSet.app_metadata)}`)
  check('2a the flag is now true', afterSet.app_metadata?.must_change_password === true)
  check('2b MERGE: the unrelated marker survived', afterSet.app_metadata?.rehearsal_marker === 'keep-me', `marker=${afterSet.app_metadata?.rehearsal_marker}`)
  check('2c MERGE: provider survived', !hadProvider || afterSet.app_metadata?.provider === before.app_metadata.provider, `provider=${afterSet.app_metadata?.provider}`)
  check('2d MERGE: providers survived', !hadProviders || JSON.stringify(afterSet.app_metadata?.providers) === JSON.stringify(before.app_metadata.providers), `providers=${JSON.stringify(afterSet.app_metadata?.providers)}`)
  check('2e user_metadata was not touched', afterSet.user_metadata?.display === 'Original', JSON.stringify(afterSet.user_metadata))

  // 3. The client-side view: does the SIGN-IN response carry the flag where the route guard reads it?
  if (anonKey) {
    const user = createClient(target.url, anonKey, { auth: { persistSession: false, autoRefreshToken: false } })
    const signedIn = await user.auth.signInWithPassword({ email, password: password2 })
    check('3  the user can sign in with the password that was set', !signedIn.error, signedIn.error?.message)
    check('3a signInWithPassword returns user.app_metadata.must_change_password === true (what AuthContext reads)', signedIn.data?.user?.app_metadata?.must_change_password === true, JSON.stringify(signedIn.data?.user?.app_metadata))

    // 4. A user cannot clear it themselves: user_metadata is theirs, app_metadata is not.
    const attempt = await user.auth.updateUser({ data: { must_change_password: false } })
    check('4  the user CAN edit their own user_metadata (so it must never be trusted)', !attempt.error && attempt.data.user?.user_metadata?.must_change_password === false)
    const afterAttempt = await read(id)
    check('4a ...and that did NOT clear the flag: app_metadata is still true', afterAttempt.app_metadata?.must_change_password === true, JSON.stringify(afterAttempt.app_metadata))
    await user.auth.signOut()
  } else {
    info('SUPABASE_ANON_KEY not set: checks 3 and 4 (the client view, and "a user cannot clear it") were SKIPPED -- run them before approving.')
  }

  // 4. EXACTLY what change-own-password sends.
  const clear = await admin.auth.admin.updateUserById(id, { password: randomBytes(9).toString('hex') + 'aA1', app_metadata: { must_change_password: false } })
  check('5  the clearing update succeeds', !clear.error, clear.error?.message)
  const afterClear = await read(id)
  info(`after clear: app_metadata = ${JSON.stringify(afterClear.app_metadata)}`)
  check('5a the flag reads false', afterClear.app_metadata?.must_change_password === false)
  check('5b MERGE: the marker still survives', afterClear.app_metadata?.rehearsal_marker === 'keep-me')
  check('5c MERGE: provider/providers still survive', (!hadProvider || afterClear.app_metadata?.provider === before.app_metadata.provider) && (!hadProviders || Array.isArray(afterClear.app_metadata?.providers)))
} catch (e) {
  check('script ran to completion', false, e.message)
} finally {
  if (id) {
    const del = await admin.auth.admin.deleteUser(id)   // only the throwaway user THIS run created
    console.log(del.error ? `WARN  could not delete the throwaway user ${id}: ${del.error.message} -- delete it by hand` : `INFO  throwaway user ${id} deleted`)
  }
}

// 6. THE ATOMIC MINT provision-employee performs (270000): ONE createUser call with the password, must_change_password and a nested provenance stamp.
let id2 = null
try {
  const stamp = { purpose: 'employee-login', caller: '00000000-0000-4000-8000-000000000001', request_id: `rehearsal-${Date.now()}`, created_at: new Date().toISOString() }
  const password3 = `Rehearse-${randomBytes(6).toString('hex')}-3`
  const email2 = `rehearsal-mint-${Date.now()}@rehearsal.invalid`
  const minted = await admin.auth.admin.createUser({ email: email2, password: password3, email_confirm: true, app_metadata: { must_change_password: true, provisioning: stamp } })
  check('6  ONE createUser call accepts the password, must_change_password and a nested provisioning stamp', !minted.error && minted.data?.user, minted.error?.message)
  if (minted.data?.user) {
    id2 = minted.data.user.id
    const u = await read(id2)
    info(`after mint: app_metadata = ${JSON.stringify(u.app_metadata)}; created_at = ${u.created_at} (local clock ${new Date().toISOString()})`)
    check('6a the flag is true from the moment the account exists', u.app_metadata?.must_change_password === true)
    check('6b the nested stamp is stored intact (purpose, caller, request_id, created_at)', JSON.stringify(u.app_metadata?.provisioning) === JSON.stringify(stamp), JSON.stringify(u.app_metadata?.provisioning))
    check('6c the provider keys the Auth server adds are still there next to it', u.app_metadata?.provider !== undefined && Array.isArray(u.app_metadata?.providers))
    if (anonKey) {
      const user = createClient(target.url, anonKey, { auth: { persistSession: false, autoRefreshToken: false } })
      const signedIn = await user.auth.signInWithPassword({ email: email2, password: password3 })
      check('6d the user can sign in IMMEDIATELY with the password set at creation', !signedIn.error, signedIn.error?.message)
      check('6e ...and the sign-in response carries must_change_password === true (the route guard sees it at once)', signedIn.data?.user?.app_metadata?.must_change_password === true)
      await user.auth.updateUser({ data: { provisioning: { caller: 'forged', request_id: 'forged', purpose: 'employee-login' } } })
      const afterForge = await read(id2)
      check('6f a user editing their own user_metadata cannot forge or change the stamp (the database reads app_metadata only)', JSON.stringify(afterForge.app_metadata?.provisioning) === JSON.stringify(stamp), JSON.stringify(afterForge.app_metadata?.provisioning))
      await user.auth.signOut()
    } else {
      info('SUPABASE_ANON_KEY not set: checks 6d-6f were SKIPPED -- run them before approving.')
    }
  }
} catch (e) {
  check('step 6 ran to completion', false, e.message)
} finally {
  if (id2) {
    const del = await admin.auth.admin.deleteUser(id2)   // only the second throwaway user THIS run created
    console.log(del.error ? `WARN  could not delete the throwaway user ${id2}: ${del.error.message} -- delete it by hand` : `INFO  throwaway user ${id2} deleted`)
  }
}

const failed = results.filter((r) => !r.ok)
console.log(`\n${results.length - failed.length}/${results.length} checks passed`)
if (failed.some((r) => /MERGE/.test(r.name))) {
  console.log('\nVERDICT: the Auth admin update does NOT merge app_metadata. STOP. Do not deploy the setters as they are.')
  console.log('FIX: in set-user-password, onboard-organization and change-own-password, read the current object first')
  console.log('     (admin.auth.admin.getUserById(id).data.user.app_metadata) and send { ...current, must_change_password: <value> }. Re-run this script.')
}
process.exit(failed.length ? 1 : 0)
