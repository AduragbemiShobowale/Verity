-- Adds the customer status 'exploring' (14 December 2026), for the "try first, check later" onboarding in 0018.
-- An exploring customer has verified their e-mail but not yet given company details. Kept in its own migration
-- because a new enum value cannot be used in the transaction that adds it.
alter type customer_status add value if not exists 'exploring' before 'awaiting_review';
