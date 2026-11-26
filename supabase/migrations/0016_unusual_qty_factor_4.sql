-- Sets the live unusual-quantity factor to 4 (26 November 2026).
--
-- Migration 0012 switched rule 9 from the mean to the median but left the live factor at 3. In the tuning runs that
-- combination gave the most false alarms of any tested (33-41 per 500-order run, runs 17-19), more than the old mean
-- rule at 3 (16-28, runs 14-16). Factor 4 was chosen before the confirmation runs, as the lowest factor that still
-- flagged every quantity typo on the tuning seeds (runs 20-22: 17-24 false alarms, 0 typos missed); see
-- docs/simulation_report_2026-11-26.md. This changes only the setting. A genuine order of 10 times a customer's usual
-- quantity is still flagged at 4.
update settings set value = '4'::jsonb where key = 'unusual_qty_factor';
