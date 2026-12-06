-- ============================================================
-- Q2: REPEAT PURCHASE VS FIRST-ORDER EXPERIENCE (Olist: orders, customers, reviews)
-- Question: do customers whose first order arrived late (after the estimated
-- delivery date), or who left a low review, come back less often?
-- STATUS: done. Late vs on time, review groups, a time check and a fixed
-- follow-up window (126 days main, 29 days sensitivity).
--
-- GRAIN: first_orders has one row per customer (93,350), describing that customer's
-- first delivered order. A person is identified by customer_unique_id, because
-- customer_id is created fresh for every order.
--
-- FIRST ORDER: a customer's first delivered order that has a delivery date. The filter
-- sits in the first CTE, before the window functions, so ranking and LEAD only see
-- delivered orders. Customers whose orders were all canceled or still in progress are
-- out: a "late first order" needs a delivery. Ranking is by purchase time, then
-- approval time, then order_id as a last tie-break so the result is the same on every run.
--
-- CAME BACK (next_ord): LEAD finds a later delivered order for the same customer.
-- 2,801 of the 93,350 customers came back (3.0%), matching the warm-up.
--
-- LATE (late_flag): delivered after the estimated date, compared on the date part.
-- Estimated dates are at midnight, so comparing full timestamps counts same-day
-- deliveries as late: 7,603 first orders are late by timestamp but 6,354 by date.
-- The date version is used (same-day delivery counts as on time).
--
-- REVIEWS: some orders have several reviews, so the latest one (by answer time) is kept
-- per order, because Q2 asks how the experience was left (Q1 used the first review,
-- since it measured how fast the response came). First orders with no review (616,
-- 0.66%) stay in the late comparison and are left out of the review comparison.
-- Review groups: 1-2 stars low, 3 neutral, 4-5 high; 1-3 as low is the sensitivity
-- version. First-order scores: 1 star 9,082; 2: 2,832; 3: 7,666; 4: 18,360; 5: 54,794.
--
-- FIXED WINDOW (time control): the data ends soon after the last first orders, so
-- recent customers had less time to come back. returned = next delivered order within
-- N days of the first, counted only for first orders placed at least N days before
-- the latest delivered purchase (29 Aug 2018). N comes from the days between first
-- and next order for the 2,801 returners: median 29, 75th percentile 126, 90th 246.
-- 126 keeps three-quarters of returners and the Feb-Mar 2018 late spike (246 would
-- drop first orders after about Dec 2017). Change N in one place: max_cutoff.
--
-- FINDINGS
-- All customers: on time 86,996, 3.04% came back; late 6,354, 2.50% (159 returners).
-- About 0.5 points, 18% fewer, roughly 2.6 standard errors.
-- 126-day window: on time 62,495, 2.66% returned; late 5,219, 2.22% (about 116).
-- 0.44 points, 16% fewer, roughly 1.9 standard errors: borderline.
-- 29-day window: on time 81,070, 1.58%; late 5,961, 1.48%. 0.10 points, about 6%
-- fewer, roughly 0.6 standard errors: could be chance.
-- Review groups: low 11,914 customers, 2.83%; neutral 7,666, 2.92%; high 73,154, 3.03%
-- (1-3 as low: 2.87% vs 3.03%). About 1.2 standard errors: could be chance.
-- Reading: late first deliveries go with slightly fewer returns in every version, but
-- the gap is under half a point and only borderline once follow-up time is fixed, so
-- late delivery is at most a weak factor. The review score shows almost no link.
-- A link, not a cause.
--
-- CAVEATS
-- Late share by first-order month is about 3-4% most months but high from Nov 2017 to
-- Mar 2018 (up to 19.1% in Mar 2018), so late customers mostly had more follow-up time,
-- not less. Other possible reasons for fewer returns: how long delivery took against
-- how long it needed to, and product quality or damage (only visible through the review).
-- HOW TO RUN: run the CREATE VIEW statement first (it saves first_orders in the
-- database), then run any query below it on its own (Cmd+Enter on the query in DBeaver).
-- To change the window, edit n_days in max_cutoff and rerun the CREATE VIEW.
-- ============================================================
CREATE OR REPLACE VIEW first_orders AS
WITH cus_ord AS (
-- cus_ord: delivered orders with a delivery date, joined to customers to get
-- customer_unique_id. Filtered here, before the window functions.
	SELECT * FROM orders
		LEFT JOIN customers
		ON orders.customer_id = customers.customer_id
		WHERE order_status = 'delivered' AND order_delivered_customer_date IS NOT NULL
),
ranked AS(
-- ranked: one row per delivered order, numbered per customer in purchase order
-- (order_num), with a flag for whether a later order exists (next_ord) and the
-- purchase time of that next order (next_purchase).
	SELECT
		customer_unique_id,
		order_id,
		order_purchase_timestamp,
		order_approved_at,
		order_delivered_customer_date,
		order_estimated_delivery_date,
-- order_num = 1 is the customer's first order. Ties on purchase time are broken
-- by approval time, then order_id.
		ROW_NUMBER() OVER(
		PARTITION BY customer_unique_id
		ORDER BY order_purchase_timestamp ASC,order_approved_at ASC,order_id ASC) AS order_num,
-- next_ord = 1 when LEAD finds a later order for the same customer (came back).
-- Same PARTITION BY and ORDER BY as order_num, so the columns agree.
		CASE WHEN
			LEAD(customer_unique_id) OVER(
			PARTITION BY customer_unique_id
			ORDER BY order_purchase_timestamp ASC,order_approved_at ASC,order_id ASC) IS NOT NULL
		THEN 1 ELSE 0
		END AS next_ord,
		LEAD(order_purchase_timestamp) OVER(
			PARTITION BY customer_unique_id
			ORDER BY order_purchase_timestamp ASC,order_approved_at ASC,order_id ASC)
		AS next_purchase
	FROM cus_ord
),
-- latest_review: orders can have several reviews; rn = 1 is the latest by answer time
-- (DESC on both columns, review_id as tie-break).
latest_review AS(
	SELECT
		order_id,
		review_score,
		ROW_NUMBER() OVER(
			PARTITION BY order_id
			ORDER BY review_answer_timestamp DESC,review_id DESC
		) AS rn
	FROM reviews
),
-- max_cutoff: one row. n_days is the follow-up window (126 main, 29 sensitivity);
-- cutoff = latest delivered purchase (29 Aug 2018) minus n_days (126 -> 25 Apr 2018).
max_cutoff AS (
	SELECT
		n_days,
		(SELECT MAX(order_purchase_timestamp) FROM ranked) - n_days * INTERVAL '1 day' AS cutoff
	FROM (SELECT 126 AS n_days) AS params
),
first_order_rows AS(
-- first_order_rows: one row per customer, describing their first delivered order, with its
-- latest review score and group, a late flag, the came-back flag (next_ord), days to
-- the next order and the fixed-window flag (returned).
	SELECT customer_unique_id,
		ranked.order_id,
		review_score,
-- Main version: 1-2 low, 3 neutral, 4-5 high. Sensitivity (1-3 low): swap the first
-- line for the commented one and comment out the neutral line.
		CASE
			WHEN review_score IN (1,2) THEN 'low'
--			WHEN review_score IN (1,2,3) THEN 'low'
			WHEN review_score = 3 THEN 'neutral'
			WHEN review_score IN (4,5) THEN 'high'
			ELSE 'no review'
		END AS review_bucket,
-- late_flag1 (for comparison only): full timestamp comparison, 7,603 late. Same-day
-- delivery counts as late because estimated dates are at midnight.
		CASE WHEN order_delivered_customer_date > order_estimated_delivery_date
			THEN 1
			ELSE 0
		END AS late_flag1,
-- late_flag: date-part comparison, 6,354 late. Same-day delivery counts as on time.
		CASE WHEN CAST(order_delivered_customer_date AS DATE) > CAST(order_estimated_delivery_date AS DATE)
			THEN 1
			ELSE 0
		END AS late_flag,
		order_purchase_timestamp,
		order_approved_at,
		order_delivered_customer_date,
		order_estimated_delivery_date,
		next_purchase,
		next_ord,
-- days_to_nxt_ord: days from first to next order; NULL for customers who never came back.
		EXTRACT(EPOCH FROM (next_purchase - order_purchase_timestamp)) / 86400.0 AS days_to_nxt_ord,
-- returned = 1 if the next order came within n_days; NULL (no next order) gives 0.
-- Only meaningful for first orders inside the window, so filter on in_window.
		CASE
			WHEN EXTRACT(EPOCH FROM (next_purchase - order_purchase_timestamp)) / 86400.0
				<= (SELECT n_days FROM max_cutoff) THEN 1
			ELSE 0
		END AS returned,
-- in_window = 1 when the first order is old enough for a full n_days of follow-up.
		CASE
			WHEN order_purchase_timestamp < (SELECT cutoff FROM max_cutoff) THEN 1
			ELSE 0
		END AS in_window
-- LEFT JOIN so first orders with no review stay in (616). rn = 1 is filtered inside
-- the subquery, before the join, so unmatched orders are not dropped.
	FROM ranked
	LEFT JOIN (
		SELECT *
		FROM latest_review
		WHERE rn = 1
	) AS lr
	ON ranked.order_id = lr.order_id
-- one row per customer: their first order only
	WHERE order_num = 1
)
SELECT * FROM first_order_rows;

-- Main result: late vs on time with the fixed window (rerun the view with n_days = 126 and 29).
-- 126: on time 62,495, 2.66%; late 5,219, 2.22%. 29: on time 81,070, 1.58%; late 5,961, 1.48%.
SELECT
	late_flag,
	COUNT(DISTINCT customer_unique_id) AS customers,
	AVG(returned) AS returned_rate
FROM first_orders
WHERE in_window = 1
GROUP BY late_flag
ORDER BY late_flag;

-- Check: customers with a delivered first order: 93,350 (warm-up 93,358 minus 8
-- delivered orders without a delivery date).
SELECT COUNT(DISTINCT customer_unique_id) AS customers FROM first_orders;

-- Check: late by timestamp vs by date: 7,603 vs 6,354.
SELECT SUM(late_flag1) AS late_by_timestamp, SUM(late_flag) AS late_by_date FROM first_orders;

-- Review scores of first orders: 1: 9,082; 2: 2,832; 3: 7,666; 4: 18,360; 5: 54,794;
-- no review (NULL): 616.
SELECT review_score, COUNT(*) AS customers FROM first_orders GROUP BY review_score ORDER BY review_score;

-- Late vs on time, all customers (no window): on time 86,996, 3.04%; late 6,354, 2.50%.
SELECT
	late_flag,
	COUNT(DISTINCT customer_unique_id) AS customers,
	AVG(next_ord) AS came_back_rate
FROM first_orders
GROUP BY late_flag
ORDER BY late_flag;

-- Return rate by review group: low 11,914, 2.83%; neutral 7,666, 2.92%; high 73,154,
-- 3.03%; no review 616, 3.57% (about 22 returners, too small to read).
SELECT
	review_bucket,
	COUNT(*) AS customers,
	AVG(next_ord) AS came_back_rate
FROM first_orders
GROUP BY review_bucket;

-- Time check, late share by first-order month: about 3-4% most months, high Nov 2017 to
-- Mar 2018 (12.5%, 7.5%, 5.8%, 14.2%, 19.1%).
SELECT
	DATE_TRUNC('month', order_purchase_timestamp) AS first_month,
	COUNT(customer_unique_id) AS customers,
	AVG(late_flag) AS late_share
FROM first_orders
GROUP BY DATE_TRUNC('month', order_purchase_timestamp)
ORDER BY DATE_TRUNC('month', order_purchase_timestamp);

-- Days from first to next order (returners only; NULLs are ignored): 29 / 126 / 246.
SELECT
	PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY days_to_nxt_ord) AS tile50,
	PERCENTILE_CONT(0.75) WITHIN GROUP (ORDER BY days_to_nxt_ord) AS tile75,
	PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY days_to_nxt_ord) AS tile90
FROM first_orders;
