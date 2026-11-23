# Manual browser validation — scratch project only

**NOT YET RUN.** Nothing in this file has been observed in a browser. The unit tests cover behaviour with mocks and jsdom; **none of them
renders real CSS, a real Supabase session or a real redirect.** This checklist is what closes that gap. It is run **only** against the
scratch project (Rehearsal step R9b), after R1–R8b pass, with the frontend pointed at the scratch project.

**Setup.** A local build (`npm run dev`) with `.env` set to the scratch project's URL and **anon** key — *never* the live project's. Check the
browser's address bar and the network tab: every request must go to `<scratch-ref>.supabase.co`. Use a fresh browser profile (or a private
window) for each "fresh sign-in" item so no earlier session or `localStorage` leaks in. Record a screenshot or a note against every row in
the **Evidence** column; a row without evidence is not passed.

Result column: `PASS` / `FAIL` / `N/A (why)`. A FAIL is a finding — fix the code or the doc, then re-run the whole section from a clean session.

Prerequisites (seeded during R9): a platform administrator; **Organization A** with WFO provisioned and **no work locations**; **Organization B**
with WFO provisioned and **one active and one inactive work location** (created through MFIN master data, since Workforce cannot create them);
an HR user in **both** A and B; an employee in each with and without a login; one user with a **temporary password**.

---

## 1. Dark mode (and light mode, which must be unchanged)

Do each in **light**, then **dark**, then reload in dark (the choice must persist — `localStorage` key `druthion-theme`).

| # | Check | Expected | Result | Evidence |
|---|---|---|---|---|
| 1.1 | Footer of the WFO sidebar has a **Dark mode / Light mode** button; the user menu has the same item | Both flip the theme, and the label always names the *other* mode | | |
| 1.2 | Flip theme in **WFO**, then open **Administration** and **MFIN** from the launcher | Same theme in all three products — one switch, no product keeps its own | | |
| 1.3 | Dark: Employees list, table rows, row hover, header band, search box, status filter, pager | Readable; no light-grey islands; no white text on white; borders visible but not harsh | | |
| 1.4 | Dark: **New Employee** flow — every step (Identity, Employment, Login, Access, Review) | Inputs, selects, date field, the login toggle, the password fields + show/hide icons + requirement checklist are all themed; focus ring visible | | |
| 1.5 | Dark: **Manage Employee** form, status pills (Active / Linked / No login), alerts (error and success) | Contrast is sufficient; the "(met)" checklist text is legible | | |
| 1.6 | Dark: empty state, loading state, error state (stop the network briefly), the "page unavailable" panel | Legible and themed | | |
| 1.7 | Dark: primary buttons (`Create Employee`, `Save Changes`, `New Employee`) | WFO **blue**, not Administration's teal, in both themes; white label readable | | |
| 1.8 | Dark: **Change your password** screen, and the organization wizard (Steps 1–3) | Themed | | |
| 1.9 | **Light mode regression:** Employees list, create, edit, My Profile | Pixel-for-pixel what it was before this work (compare with a screenshot from the live app) | | |
| 1.10 | Narrow the window to phone width (≤ 620 px), both themes | Bottom nav appears; no horizontal page scroll; the table scrolls inside its own wrapper | | |
| 1.11 | The organization theme (if the scratch org has one): switch org, dark | WFO picks up that organization's dark palette, because it inherits Administration's tokens | | |

## 2. Forced password change

Use a **fresh browser profile** for every sign-in below.

| # | Check | Expected | Result | Evidence |
|---|---|---|---|---|
| 2.1 | Give a user a temporary password via **each** setter: org wizard (Step 2), **New Employee** (login on), **Add Login** on an existing employee, **Manage Employee → Set New Password** | Each reports the password as set | | |
| 2.2 | Sign in as that user | **Change your password** and *nothing else*: no sidebar, no launcher, no header. Only two fields, the checklist, **Change Password**, **Sign out** | | |
| 2.3 | Type `/admin/organizations`, `/mfin/money-in/invoice`, `/wfo/people/employees`, `/` into the address bar (press Enter each) | The same Change-password screen every time. Nothing else flashes first | | |
| 2.4 | Browser **Back / Forward** and a hard reload | Still only the Change-password screen | | |
| 2.5 | Submit empty, then a short password, then a mismatch | Each refused **in the browser**; the network tab shows **no** `change-own-password` request | | |
| 2.6 | Submit a valid pair | One request to `change-own-password` → 200; the app opens (launcher or the deep link typed in 2.3); **no** second password prompt | | |
| 2.7 | Sign out, sign in with the **new** password | Straight through — no prompt | | |
| 2.8 | Sign out, sign in with the **old temporary** password | Refused: invalid credentials | | |
| 2.9 | On the Change-password screen, click **Sign out** | Back to Sign in; signing in again shows the Change-password screen again | | |
| 2.10 | Long-lived session: sign in as a normal user and stay signed in; from another browser, set a temporary password for that user; wait for the next token refresh (or force one: DevTools → Application → delete the access token / wait ≤ 1 h) | Within a token refresh the first browser switches to the Change-password screen | | |
| 2.11 | A **recovery link** for a still-flagged user | Recovery flow works; afterwards the user is asked once more at next sign-in (known, documented) | | |
| 2.12 | A flagged user who has **no `admin.app_user` row** (create one in the scratch DB by hand) | Still stopped at Change-password; not bounced with "not linked to a profile" | | |
| 2.13 | An administrator sets a **permanent** password (`Force password change` off) for a flagged user | The flag is cleared; next sign-in goes straight through | | |
| 2.14 | The **metadata check**: `select raw_app_meta_data from auth.users where id = '<uuid>'` before/after 2.1 and 2.6 | `must_change_password` true → false; **`provider` and `providers` still present** (also proven by `verify_app_metadata_merge.mjs`) | | |
| 2.15 | A user signs in, opens DevTools and runs `supabase.auth.updateUser({ data: { must_change_password: false } })` | The screen does **not** change; `raw_app_meta_data.must_change_password` is still true (user_metadata is theirs, app_metadata is not) | | |

## 3. Employee create and edit

| # | Check | Expected | Result | Evidence |
|---|---|---|---|---|
| 3.1 | **New Employee**, switch *Create application login* **off** (it is on by default) | Created; `Application Login` = *No login*; no membership or role | | |
| 3.2 | **New Employee** (login on by default), username + password + confirm + a role | Created in ONE step: the account carries the typed password from the moment it exists; result screen says the password is active and shows **no** "NOT applied" or email wording; the employee is in the list immediately; the new user is forced to change the password (2.2). In `auth.users`: `must_change_password: true` and a `provisioning` stamp | | |
| 3.3 | Same, as an HR user who does **not** dominate the new user (a role equal to or above their own) | **Refused** on the Review step with "You cannot create this login: its access would equal or exceed your own…"; the form stays open; **nothing was created** — no employee in the list, and `select count(*) from auth.users where email = '<that email>'` = 0 | | |
| 3.4 | Password fields: show/hide on **each** independently; weak / missing / mismatch each refused before Next | As described; the checklist ticks live | | |
| 3.5 | **Department / Job / Manager** dropdowns | Only the **active organization's** active records; the employee is never offered as their own manager (edit) | | |
| 3.6 | Organization with **no** departments or jobs | The form says where they are created and leaves the field blank — it invents none | | |
| 3.7 | The very first employee of a new org: **Manager** | Blank, with the "normal for a new organization's first administrator" note; creation succeeds | | |
| 3.8 | **Access** step: applications and roles | Only applications provisioned to the org; only that application's roles; the effective-interface preview appears before confirmation; the confirmation is required | | |
| 3.9 | **Conversion is gone** | The Employees page has **no** *Available Users to Convert* section and no Convert button; the empty state says *Use New Employee to create the first one*; the network tab shows no call to `fn_eligible_logins_for_employee` / `fn_eligible_app_users_for_employee` / `fn_link_employee_login` | | |
| 3.10 | **Manage Employee**: change name, department, job, manager, type, hire date, location; Save | Saved; the list shows it; **Employment Status and Employee Number are read-only** | | |
| 3.11 | Manage Employee → **Set New Password**: weak, mismatch, valid; then as HR who does **not** dominate the target | Weak/mismatch refused in the browser; valid succeeds and the fields clear; a non-dominating HR gets the server's refusal | | |
| 3.12 | The current password is **never** visible anywhere | Confirmed | | |
| 3.13 | **Manage Application Access** | Opens the Administration App Users screen for that person | | |
| 3.14 | A user with **READ but not UPDATE** on WFO_HR_EMPLOYEE opens Manage Employee | Read-only: fields disabled, no Save, no password section | | |
| 3.15 | The list: columns exactly Employee Number, Name, Department, Job, Manager, Work Location, Employment Type, Employment Status, Application Login (+ actions); sort each sortable column; search; status filter | As described; **no** email/phone/bench/fake-account/import | | |
| 3.16 | **Add Login**: an employee created without a login → the key icon in the list, then *Add Login* (also: *Manage Employee → Add Application Login*) | Three steps (Application Login, Access and Roles, Review and Add Login); the login email is **pre-filled** from the work email and editable; password + confirm required; on completion *the same employee* (same number, still ONE row in the list) shows *Linked*; the new user is forced to change the password (2.2) | | |
| 3.17 | Add Login for an employee that **already has a login**, or as an HR user who does **not** dominate the new login | The first is not offered (*Login linked*); the second is refused with the reason, and nothing is created (no `auth.users` row for that email) | | |
| 3.18 | **Request Login** on an employee without a login | Still raises a request (User Creation Requests); creates no login here. There is **no** *Link Existing Login* button | | |
| 3.19 | Before the upgrade is applied (only if you also test that state): **New Employee** and **Add Login** | New Employee is **visible and enabled** and shows the *Upgrade pending* panel; Add Login shows the same; neither creates anything and neither shows an error | | |

## 4. Organization switching

| # | Check | Expected | Result | Evidence |
|---|---|---|---|---|
| 4.1 | As the HR user of A and B, open Employees in **A**, then switch to **B** from the user menu | A's rows disappear **immediately** (not after B loads); B's appear; the header names B | | |
| 4.2 | Open **New Employee** in A, then switch to B mid-form | The form closes; nothing typed in A can be submitted into B | | |
| 4.2b | Open **Add Login** for an employee in A, then switch to B mid-flow | The flow closes; nothing typed in A (login email, password) can be submitted into B | | |
| 4.3 | In B, open the New Employee flow | Departments, jobs, managers, locations, applications and roles are **B's only** | | |
| 4.4 | Copy an employee URL/id from A, switch to B, try to open it (Manage) | "Not found in the current organization" — never A's record | | |
| 4.5 | Switch A → B → A quickly several times | No stale rows, no error flashes, no cross-org names in any dropdown | | |
| 4.6 | In DevTools call the API for A's employees while B is active (`wfo_employee?organization_id=eq.A`) | Refused or empty by RLS — not merely hidden by the UI | | |
| 4.7 | Switch organization while on **Change-password** (not possible) / after it | N/A on that screen; after the change the launcher shows the right organization | | |

## 5. Empty-location behaviour

| # | Check | Expected | Result | Evidence |
|---|---|---|---|---|
| 5.1 | **Org wizard, Step 2** | **No Work Location input.** The text explains a location is assigned later in Workforce from an organization-owned record and that none is invented | | |
| 5.2 | Complete the wizard; open the new administrator's employee | Work location empty; `work_location_id` **and** `work_location` NULL in the database | | |
| 5.3 | In **Organization A (no locations)**: New Employee → Employment | Work Location select has only "No work location"; the note says locations are created under **MFIN → Locations** and need a legal entity; creating the employee works | | |
| 5.4 | Same org: Manage Employee | The same empty-state note; no error | | |
| 5.5 | Same org: Employees list | Work Location column shows a dash | | |
| 5.6 | In **B**: the select lists only the **active** location; the inactive one is not offered | Confirmed | | |
| 5.7 | Assign the active location; list and edit show its **name** | Confirmed | | |
| 5.8 | Deactivate that location in MFIN, reload Manage Employee | The assigned (now inactive) location stays visible and selected, labelled *-- inactive*; saving *unchanged* works; choosing it for a *different* employee is not offered | | |
| 5.9 | Hide/deny the read: log in as an HR user whose role lacks `WFO_HR_EMPLOYEE` READ but who somehow reaches the form (or block `fn_work_locations` in DevTools) | "work locations could not be loaded" note; the rest of the form still works; the list shows an alert but still renders employees | | |
| 5.10 | An employee whose **legacy text** is set and who has no location record (seed one by hand with the trigger disabled) | List shows the recorded text; Manage shows "Recorded before locations were structured…"; choosing a location replaces it in the UI; the text cannot be re-typed anywhere | | |
| 5.11 | Try to write the legacy text through the API (`PATCH wfo_employee` with `work_location`) | Refused (23514) | | |

---

## 6. Foundation flows (migrations 280000 / 290000 / 300000) — run after R5f, in R9c

Prerequisites: as §1–§5, plus **one global role marked assignable** by the platform administrator (`admin.fn_set_role_org_assignable`), a **company role** in B holding the
self-service persona (`WFO_MY_PROFILE` / `MY_PERSONAL` / `MY_CONTACT` read + update, `MY_SKILL` and `MY_CERTIFICATION` create), and an administrator who is a member of **both** A and B.

| # | Step | Expected | Evidence | Result |
|---|---|---|---|---|
| 6.1 | **The hook, from the browser.** Sign in as a user with a temporary password; on the Change-password screen open DevTools → Network and, in the console, run `fetch('<scratch>/rest/v1/rpc/fn_my_profile', …)` with the session's access token (or use the token from `localStorage`) | **403**, code `42501`, hint `must_change_password` — for a table read (`/rest/v1/employee`, `Accept-Profile: wfo`) too. **(This is the only proof the PostgREST hook is active — R5d-http.)** | | |
| 6.2 | Same user: **Sign out**, and let the token refresh | Both work while flagged; nothing else does | | |
| 6.3 | Change the password, then repeat 6.1 **without** refreshing; then after a refresh | Stale token → still 403; refreshed → 200 | | |
| 6.4 | **New Employee, Login = No**, with personal details, a phone and a home address | Created; appears in the Employees list at once; **no** Auth user / membership / role exists for them (SQL: identity counts unchanged) | | |
| 6.5 | **New Employee, Login = Yes** with one **Global** (marked) and one **Company** role | The picker shows exactly two groups per application; the Review step lists the effective access of each; created with the typed temporary password; that user sees only Change-password | | |
| 6.6 | Double-click **Create Employee** / press it again after a network drop | ONE employee; the second answer is the first employee (replay), no second Auth user | | |
| 6.7 | Roles never offered: an **unmarked** global role, another organization's company role, `ADMIN`, an application not provisioned to the organization | Not in the picker (compare with `select * from wfo.fn_assignable_roles()` as that user) | | |
| 6.8 | **Manage Employee → Access and Roles** for an employee with a login: grant a role (preview shown first), then revoke another (needs a second confirmation) | Both persist and are listed by scope; the audit table gets ASSIGN / REMOVE rows naming both Auth UUIDs; **you cannot revoke your own access or that of someone who equals or exceeds you** | | |
| 6.9 | **Add Login** to the no-login employee from 6.4 | Same employee record (no duplicate), linked to the new Auth UUID, roles granted | | |
| 6.10 | **My Profile** as an employee with the self-service persona | Shows employment facts as text; **only** preferred name, work phone, marital status, nationality, personal email, personal phone, phone numbers and home address are editable; no input exists for manager, department, job, hire date, status, salary, date of birth, gender | | |
| 6.11 | Save a change, reload | The saved values are what the database holds; a bad phone number shows the plain sentence, never a constraint name | | |
| 6.12 | A crafted `rpc/fn_update_my_profile` with `{"employee":{"title":"CEO"}}` and `{"personal":{"gender":"x"}}` | 42501 by name; nothing changed | | |
| 6.13 | Two-organization administrator, active in A: open Employees, then in the console request B's employees directly (`/rest/v1/wfo_employee?organization_id=eq.<B>` with `Accept-Profile: wfo`) | **Zero rows** although the person is B's administrator too | | |
| 6.14 | Switch to B in the header while a slow request is in flight (throttle the network) | A's rows are gone at once; B's appear; A's late answer is never drawn | | |
| 6.15 | Type `/wfo/people/employees` as a user with no Workforce grant in the active organization, and after switching to an organization that does not provision Workforce | "Page unavailable" / "No Workforce Ops access"; never the page | | |

---

**Sign-off.** Tester, date, scratch project ref, frontend commit/working-tree state, browser + version: ______________________________
