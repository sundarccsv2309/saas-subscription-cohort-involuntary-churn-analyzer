# SaaS Subscription Cohort & Involuntary Churn Analyzer

End-to-end analysis of revenue lost to failed payments in a B2B subscription SaaS business, built on synthetic data. Stack: Python (Faker, Pandas, lifelines), MySQL 8 (CTEs, window functions), Power BI.

![Overview](Overview.png)

## Business problem
Involuntary churn (expired cards, declines, gateway timeouts) silently loses revenue that customers never meant to cancel. This project measures how much, where it leaks, and how well the dunning retry schedule recovers it.

## Data
Synthetic relational data generated in Python, seeded for reproducibility: 5,000 users, 5,000 subscriptions, 62,373 invoices and 72,238 payment attempts across four gateways (Stripe, Razorpay, PayPal, Adyen), monthly and annual plans, 2023 to 2026. Dunning schedule: first attempt plus four retries over seven days.
All findings describe the simulated data and reflect the assumptions built into the generator. They are not real-company results.

## Method
1. **Generate** four related tables (users, subscriptions, invoices, payment_attempts) with failed and recovered edge cases.
2. **SQL (MySQL 8):** billing funnel with LAG and running SUM() OVER, per-invoice retry lifecycle, recovery by gateway and error code, monthly leakage on a recursive-CTE month spine, signup-month cohort retention.
3. **Survival analysis:** Kaplan-Meier curves and log-rank tests (lifelines). Involuntary churn is the event. Voluntary cancels and active customers are censored.
4. **Power BI:** four-page dashboard (Overview, Dunning Funnel, Gateways, Customers).

## Key findings
- **6.68%** of invoices (4,168 of 62,373) fail on the first attempt. Dunning recovers **76.32%** of them (3,181), and **987** invoices are lost.
- **$201.5K** of revenue leaked, against $624.3K recovered by retries. Retries rescued 75.6% of the revenue at risk.
- Each retry recovers less than the one before: **37.4% → 31.0% → 28.7% → 23.2%** of the invoices still failing.
- **Monthly plans lose 24.75%** of subscriptions to payment failure against **4.26% for annual** (5.8x). Log-rank test: chi-square 286.29, p < 0.001.
- First-attempt failure rates differ by gateway (chi-square 102.31, p < 0.001): Adyen 8.62%, Razorpay 7.48%, PayPal 6.72%, Stripe 5.67%.
- **Adyen fails most but recovers best** (81.54%), because 44% of its failures are gateway timeouts and processing errors that retries fix. **Stripe leaks the most money** ($78.8K, 434 lost invoices), because its failures are mostly insufficient-funds and do-not-honor declines that rarely recover.
- Involuntary churn is **42.9%** of all subscription churn (987 of 2,303 cancellations).

## Recommendations
1. **Retry timing:** later retries succeed less, so test retry times for soft declines (insufficient funds, do not honor) instead of a fixed day 1, 3, 5, 7 schedule.
2. **Card-expiry prevention:** prompt customers to update expiring cards before the billing date, since expired cards almost never recover on retry.
3. **Push monthly customers toward annual billing:** annual plans face one payment event a year, which is where the 5.8x gap comes from.
4. **Handle gateways by failure type:** keep aggressive retries on timeout-heavy gateways, and use customer outreach for decline-heavy ones.

## Limitations
- Data is synthetic. Failure and recovery rates are model assumptions, so absolute levels are illustrative.
- The survival curves treat voluntary cancellation as censoring, so they describe the payment-failure risk only.
- The cohort heatmap counts voluntary and involuntary exits together, so it falls faster than the survival curves.

## Repo guide
`python/` data generation and analysis, `sql/` schema and queries, `powerbi/` dashboard and PDF, `images/` screenshots.
