CREATE DATABASE IF NOT EXISTS saas_churn;
USE saas_churn;

CREATE TABLE users (
  user_id INT PRIMARY KEY,
  company_name VARCHAR(150), email VARCHAR(150), country CHAR(2),
  signup_date DATE, payment_gateway VARCHAR(20), card_type VARCHAR(20),
  card_expiry_date DATE
);
CREATE TABLE subscriptions (
  subscription_id INT PRIMARY KEY, user_id INT NOT NULL,
  plan_name VARCHAR(20), billing_interval ENUM('monthly','annual'),
  amount DECIMAL(10,2), start_date DATE, end_date DATE NULL,
  status ENUM('active','voluntary_cancelled','involuntary_churned'),
  FOREIGN KEY (user_id) REFERENCES users(user_id)
);
CREATE TABLE invoices (
  invoice_id INT PRIMARY KEY, subscription_id INT NOT NULL, user_id INT NOT NULL,
  invoice_date DATE, due_date DATE, amount DECIMAL(10,2),
  status ENUM('paid','retried','failed'), paid_at DATETIME NULL, total_attempts TINYINT,
  FOREIGN KEY (subscription_id) REFERENCES subscriptions(subscription_id),
  INDEX idx_inv_date (invoice_date), INDEX idx_inv_status (status)
);
CREATE TABLE payment_attempts (
  attempt_id INT PRIMARY KEY, invoice_id INT NOT NULL, attempt_number TINYINT,
  attempt_timestamp DATETIME, attempt_status ENUM('success','failed'),
  error_code VARCHAR(30) NULL, gateway VARCHAR(20), retry_count TINYINT,
  FOREIGN KEY (invoice_id) REFERENCES invoices(invoice_id),
  INDEX idx_pa_inv_att (invoice_id, attempt_number)
);
SET GLOBAL local_infile = 1;
SHOW GLOBAL VARIABLES LIKE 'local_infile';

SELECT 'users' AS tbl, COUNT(*) AS n FROM users
UNION ALL SELECT 'subscriptions', COUNT(*) FROM subscriptions
UNION ALL SELECT 'invoices', COUNT(*) FROM invoices
UNION ALL SELECT 'payment_attempts', COUNT(*) FROM payment_attempts;

-- Query 1 : Dunning funnel with stage drop-off (window functions) 
WITH stage AS (
  SELECT pa.attempt_number,
         COUNT(*)                               AS attempts_made,
         SUM(pa.attempt_status = 'success')     AS recovered,
         SUM(pa.attempt_status = 'failed')      AS still_failing,
         SUM(CASE WHEN pa.attempt_status = 'success' THEN i.amount ELSE 0 END) AS revenue_collected
  FROM payment_attempts pa
  JOIN invoices i ON i.invoice_id = pa.invoice_id
  GROUP BY pa.attempt_number
)
SELECT attempt_number,
       attempts_made,
       recovered,
       still_failing,
       ROUND(100 * recovered / attempts_made, 2)                         AS stage_success_pct,
       LAG(still_failing) OVER (ORDER BY attempt_number)                 AS entered_from_prev_stage,
       ROUND(100 * still_failing /
             NULLIF(LAG(still_failing) OVER (ORDER BY attempt_number), 0), 2) AS stage_dropoff_pct,
       SUM(recovered) OVER (ORDER BY attempt_number
                            ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS cumulative_recovered,
       ROUND(100 * SUM(CASE WHEN attempt_number > 1 THEN recovered END)
                   OVER (ORDER BY attempt_number)
             / FIRST_VALUE(still_failing) OVER (ORDER BY attempt_number), 2) AS cumulative_recovery_pct,
       revenue_collected
FROM stage
ORDER BY attempt_number;
-- Query 2: Revenue-leakage funnel (one row)
WITH inv AS (
  SELECT invoice_id, amount, status
  FROM invoices
)
SELECT COUNT(*)                                         AS invoices_issued,
       SUM(status = 'paid')                             AS paid_first_attempt,
       SUM(status IN ('retried','failed'))              AS first_attempt_failed,
       SUM(status = 'retried')                          AS recovered_by_dunning,
       SUM(status = 'failed')                           AS lost_invoices,
       ROUND(100 * SUM(status IN ('retried','failed')) / COUNT(*), 2)            AS first_fail_rate_pct,
       ROUND(100 * SUM(status = 'retried') /
             NULLIF(SUM(status IN ('retried','failed')), 0), 2)                  AS dunning_recovery_pct,
       SUM(CASE WHEN status = 'retried' THEN amount END)                         AS revenue_recovered,
       SUM(CASE WHEN status = 'failed'  THEN amount END)                         AS revenue_leaked
FROM inv;
-- Query 3: Retry lifecycle per invoice (LAG/LEAD with a named window)
SELECT pa.invoice_id,
       pa.attempt_number,
       pa.attempt_timestamp,
       pa.attempt_status,
       pa.error_code,
       LAG(pa.error_code)   OVER w AS prev_error_code,
       LEAD(pa.attempt_status) OVER w AS next_attempt_status,
       TIMESTAMPDIFF(HOUR, LAG(pa.attempt_timestamp) OVER w, pa.attempt_timestamp) AS hrs_since_prev_attempt,
       CASE WHEN pa.error_code IS NOT NULL
             AND LAG(pa.error_code) OVER w IS NOT NULL
             AND NOT (pa.error_code <=> LAG(pa.error_code) OVER w)
            THEN 1 ELSE 0 END                                   AS error_code_changed,
       SUM(pa.attempt_status = 'failed') OVER (w ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS failures_so_far
FROM payment_attempts pa
WINDOW w AS (PARTITION BY pa.invoice_id ORDER BY pa.attempt_number)
ORDER BY pa.invoice_id, pa.attempt_number;
-- Query 4: Recovery rate and time-to-recover by gateway and initial error
SELECT pa.gateway,
       pa.error_code                                              AS initial_error,
       COUNT(*)                                                   AS failed_invoices,
       SUM(i.status = 'retried')                                  AS recovered,
       ROUND(100 * SUM(i.status = 'retried') / COUNT(*), 1)       AS recovery_pct,
       ROUND(AVG(CASE WHEN i.status = 'retried'
                      THEN TIMESTAMPDIFF(HOUR, pa.attempt_timestamp, i.paid_at) / 24 END), 2) AS avg_days_to_recover,
       SUM(CASE WHEN i.status = 'failed' THEN i.amount ELSE 0 END) AS revenue_lost
FROM payment_attempts pa
JOIN invoices i ON i.invoice_id = pa.invoice_id
WHERE pa.attempt_number = 1
  AND pa.attempt_status = 'failed'
GROUP BY pa.gateway, pa.error_code
ORDER BY revenue_lost DESC;

-- Query 5: Monthly leakage trend (recursive CTE month spine, running totals, MoM change)
WITH RECURSIVE month_spine AS (
  SELECT DATE('2023-01-01') AS month_start
  UNION ALL
  SELECT DATE_ADD(month_start, INTERVAL 1 MONTH)
  FROM month_spine
  WHERE month_start < '2026-09-01'
),
monthly AS (
  SELECT DATE_SUB(invoice_date, INTERVAL DAYOFMONTH(invoice_date) - 1 DAY) AS month_start,
         SUM(amount)                                          AS billed,
         SUM(CASE WHEN status = 'retried' THEN amount END)    AS recovered,
         SUM(CASE WHEN status = 'failed'  THEN amount END)    AS leaked
  FROM invoices
  GROUP BY month_start
)
SELECT s.month_start,
       COALESCE(m.billed, 0)    AS billed,
       COALESCE(m.recovered, 0) AS recovered,
       COALESCE(m.leaked, 0)    AS leaked,
       ROUND(100 * COALESCE(m.leaked, 0) / NULLIF(m.billed, 0), 2)       AS leakage_pct,
       SUM(COALESCE(m.leaked, 0)) OVER (ORDER BY s.month_start)           AS cumulative_leaked,
       COALESCE(m.leaked, 0) - LAG(COALESCE(m.leaked, 0)) OVER (ORDER BY s.month_start) AS leaked_mom_change
FROM month_spine s
LEFT JOIN monthly m ON m.month_start = s.month_start
ORDER BY s.month_start;

-- Part 1: Cohort retention in MySQL (Workbench)
-- Query 6: Signup-month retention grid (recursive CTE, window functions)
USE saas_churn;

WITH RECURSIVE offsets AS (
  SELECT 0 AS m
  UNION ALL
  SELECT m + 1 FROM offsets WHERE m < 36
),
subs AS (
  SELECT subscription_id, status, start_date, end_date,
         DATE_SUB(start_date, INTERVAL DAYOFMONTH(start_date) - 1 DAY) AS cohort_month
  FROM subscriptions
),
grid AS (
  SELECT s.cohort_month,
         o.m AS month_offset,
         COUNT(*) AS observable_subs,
         SUM(s.end_date IS NULL OR s.end_date > DATE_ADD(s.start_date, INTERVAL o.m MONTH)) AS still_active,
         SUM(s.status = 'involuntary_churned'
             AND s.end_date <= DATE_ADD(s.start_date, INTERVAL o.m MONTH)) AS cum_involuntary_churned
  FROM subs s
  JOIN offsets o
    ON DATE_ADD(s.start_date, INTERVAL o.m MONTH) <= '2026-09-30'
  GROUP BY s.cohort_month, o.m
)
SELECT cohort_month,
       month_offset,
       observable_subs,
       still_active,
       ROUND(100 * still_active / observable_subs, 2)            AS retention_pct,
       cum_involuntary_churned,
       ROUND(100 * cum_involuntary_churned / observable_subs, 2) AS cum_involuntary_pct,
       still_active - LAG(still_active) OVER (PARTITION BY cohort_month ORDER BY month_offset) AS net_change_vs_prev_month
FROM grid
ORDER BY cohort_month, month_offset;

-- Query 7: Involuntary churn by billing interval and gateway
SELECT s.billing_interval,
       u.payment_gateway,
       COUNT(*)                                             AS subscriptions,
       SUM(s.status = 'involuntary_churned')                AS involuntary_churned,
       SUM(s.status = 'voluntary_cancelled')                AS voluntary_cancelled,
       ROUND(100 * SUM(s.status = 'involuntary_churned') / COUNT(*), 2) AS involuntary_churn_pct
FROM subscriptions s
JOIN users u ON u.user_id = s.user_id
GROUP BY s.billing_interval, u.payment_gateway
ORDER BY s.billing_interval, involuntary_churn_pct DESC;

-- 
