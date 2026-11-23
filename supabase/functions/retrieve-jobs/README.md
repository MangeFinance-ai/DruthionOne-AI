# retrieve-jobs — "Retrieve jobs" for Druthion ATS

Fetches the organization's **job sources** (career pages or RSS / Atom feeds) and puts what they say in a **temporary queue**
(`ats.retrieved_job`), with the vendor name, phone and email the posting itself contains. Shown on the **Retrieved** tab of the
Openings screen. Nothing here creates an opening, touches a rate, or submits anything.

## Status (2026-11-17): built and tested, NOT applied, NOT deployed

| Piece | File | State |
|---|---|---|
| Tables + two commands | `supabase/ats-adoption/100_ats_retrieved_jobs_PROPOSED.sql` (+ `_VERIFY`, rollback in `supabase/rollbacks/`) | Written, scratch-tested (`run_all.sh` gate `g6` / `g6ro`). **Not applied to any project.** |
| This function | `supabase/functions/retrieve-jobs/` | Written, unit-tested. **Not deployed.** |
| Screen | `src/features/ats/components/RetrievedQueue.tsx`, `pages/AtsOpeningsPage.tsx` | Built. Until 100 and the function exist, the Retrieved tab shows a retryable error and Retrieve jobs shows "not available"; Openings is unaffected. |

Deploy order (each step needs the owner's approval; never `supabase db push`): apply 100 → check the `ats` schema is exposed to
PostgREST → deploy `retrieve-jobs`. Rollback: `supabase/rollbacks/100_ats_retrieved_jobs_PROPOSED_rollback.sql` (drops the sources and any queued
jobs; a NOTICE gives the counts).

## What a run does

1. The browser calls the function with an **empty body**. The body is ignored on purpose: the server decides the user, the organization and the sources.
2. `ats.fn_retrieval_plan()` (on the caller's own session; needs `ATS_OPENING` CREATE) purges expired queue rows, then **claims** up to 10 active
   sources not run in the last 60 s. The claim is the rate limit.
3. For each source: SSRF-guarded fetch → parse → `ats.fn_stage_retrieved_jobs(source, jobs, error)`. A failing source is recorded on the source
   (`last_status = ERROR` and a fixed sentence) and the run goes on.
4. The response carries counts and fixed sentences only: never page text, never a vendor's phone or email.

## What it can read

* **RSS / Atom**: each item (title, link, guid, date, location, company / author, description).
* **Any other page**: its **schema.org `JobPosting` JSON-LD** (the standard career pages publish for Google for Jobs). No generic HTML scraping.
* Vendor details come only from the posting: `hiringOrganization` (name, telephone, email) or `contactPoint`, a company / author tag, then a
  `mailto:` / `tel:` link or a plain email / US-style phone in the description. **Absent stays absent** ("Not in the posting"); nothing is guessed.
* Sites that forbid automated reading (robots rules, terms, 403/429) are not worked around: the source shows the refusal. Use feeds the site offers.

## Limits

Per source: 10 s, 1.5 MB, 3 redirects, 100 jobs. Per call: 10 sources, 45 s total. Per organization: 1000 queued jobs. A job stays 14 days (or until dismissed);
a dismissed job is not brought back while it is in the feed. Descriptions are cut at 4000 characters.

## Security notes

* **No service-role key.** Every write is a security-definer command that rechecks the session, the active organization and the privilege.
* **SSRF guard** (`fetch-guard.ts`, `safe-fetch.ts`): https and port 443 only; no credentials in the URL; no IP literals or internal-looking names;
  every resolved A/AAAA address must be public; redirects are re-checked; responses must be XML / HTML.
* **Known ceiling** (marked `ponytail:` in `fetch-guard.ts`): the host is resolved, then `fetch()` resolves it again, so a DNS server that answers
  differently the second time (rebinding) could get past the check. Closing it needs egress through a proxy that blocks private ranges.
* The queue holds business contact details of vendors, copied from public postings. It expires on its own. No audit rows are written for queue rows (they are temporary).

## Not verified yet (needs a deployed function and a real source)

1. `Deno.resolveDns` must be available in the Supabase Edge runtime. If it is not, every source fails closed with "The host name could not be looked up."
2. No real career page or feed has been fetched: the parser is tested on constructed samples only. Try one real feed and one real career page after deploy.
3. The organization-deletion cascade does not know **any** `ats` table (existing gap for 73-99; 100 adds two more).

## Tests

`npx vitest run supabase/functions/retrieve-jobs` (78 tests: guard, fetch, parser, handler ordering) and `supabase/tests/run_all.sh` (gate `g6`).
