-- Adds an 'info' level to validation results (fix 3 of the 26 November 2026 accuracy work).
--
-- Info notes are gentle hints shown to the customer on the order summary, such as "first time you order this
-- product" or "this address differs from your last 3 orders". They do NOT change validation_outcome and do not
-- count as flagged: the outcome is still fail if any fail, else warn if any warn, else pass.
--
-- Placed before 'pass' so that "order by severity desc" lists fail, warn, pass, then info.
-- Kept in its own migration because a new enum value cannot be used in the transaction that adds it.
alter type severity add value if not exists 'info' before 'pass';
