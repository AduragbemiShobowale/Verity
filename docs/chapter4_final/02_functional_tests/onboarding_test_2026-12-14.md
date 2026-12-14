# "Try first, check later" onboarding, 14 December 2026

Change requested after the client's product review: let customers use Verity before asking for company details.
Every new business is still checked by an administrator before its first order is processed.

Built: migrations `0017_customer_status_exploring.sql`, `0018_try_first_onboarding.sql`,
`0019_validate_unapproved_account_note.sql`; `src/App.jsx`, `src/pages/auth/Onboarding.jsx` (StartExploring,
CompanyDetails), `src/components/Layout.jsx` (account banner), `src/pages/customer/NewOrder.jsx` (review modal).

## Database journey (rolled back)
A brand-new verified customer, new.buyer@trialco.example:
1. Signed in and verified, no customer record yet.
2. `start_exploring()` created a customer with status `exploring`; calling it again returned the same record. It does
   not appear in the administrator's registration queue.
3. Saved a delivery address, built a draft and checked it.
4. `submit_order` refused: "Add your company details before submitting your first order. Your draft is saved." The
   order stayed a draft.
5. `submit_registration` turned the same customer into `awaiting_review` (outcome manual_review, registration number
   saved).
6. The draft could still be edited; `submit_order` refused: "We are still checking your company details..."
7. After the administrator accepted the registration, the order was submitted: status pending_approval.
8. An e-mail on a blocked domain could not start exploring.
Nothing was left behind.

## Browser test (built app, mocked data)
- New customer: start_exploring is called, the app opens with the "You are exploring Verity" banner, and no
  registration form blocks the way.
- Exploring, review modal: no Submit button and no tick box; "Add company details to submit" opens /company-details,
  which shows the registration form without the banner.
- Awaiting review: banner shown, "Waiting for account approval" button disabled.
- On hold: still kept out of the app on the full-screen status page.
No page errors.

## Functional tests
`_test_extended` cases 15a to 15d re-run: 15a (awaiting review saves an order) now saves a draft instead of being
blocked, which is the intended change; submitting is refused (journey step 6). 15b, 15c and 15d (on hold, blocked,
on hold at submit) are unchanged.

## Simulation
Not affected. Run 40 (seed 0.42, factor 4, made after migrations 0014 to 0019) has the same inputs and the same
outcomes for all 500 orders as runs 20, 32, 36 and 39.
