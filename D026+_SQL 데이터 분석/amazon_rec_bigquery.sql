-- =====================================================================
-- Amazon 판매 데이터 추천 시스템 — BigQuery 버전
-- 원본 테이블: `modulabs-di2.amazon_rec.amazon` (모든 열 STRING으로 적재)
--
-- 사용법
--   - 블록(-- [M1], -- [R1] ...) 단위로 드래그해서 선택한 뒤 [실행]한다.
--     (선택 영역만 실행됨. 전체 실행 시 마지막 결과만 보이므로 블록별 실행 권장)
--   - 📸 표시가 있는 블록의 결과 화면을 캡처한다.
--   - 마트(M1~M3)를 먼저 한 번 실행해야 R1~B1이 동작한다.
--
-- DuckDB 노트북과 다른 점
--   - MEDIAN 대신 PERCENTILE_CONT(x, 0.5) OVER () 사용 (정확한 중앙값)
--   - COUNT(*) FILTER (WHERE ...) 대신 COUNTIF(...)
--   - BigQuery는 오름차순 정렬 시 NULL이 맨 앞 → NULLS LAST를 명시해 DuckDB와 결과를 맞춤
--   - QUALIFY는 WHERE / GROUP BY / HAVING과 함께 써야 하므로 WHERE TRUE를 붙임
--   - 결과 열 이름은 영문으로 작성
-- =====================================================================


-- =====================================================================
-- 데이터 마트
-- =====================================================================

-- [M1] 상품 마트: 숫자 변환 + 카테고리 분할 + 중복 제거 (상품 1개 = 1행)
CREATE OR REPLACE TABLE `modulabs-di2.amazon_rec.products` AS
SELECT
  product_id, product_name, category,
  SPLIT(category, '|')[SAFE_OFFSET(0)]                                AS cat_main,
  ARRAY_REVERSE(SPLIT(category, '|'))[SAFE_OFFSET(0)]                 AS cat_leaf,
  SAFE_CAST(REGEXP_REPLACE(discounted_price, r'[₹,]', '') AS FLOAT64) AS price,
  SAFE_CAST(REGEXP_REPLACE(actual_price,     r'[₹,]', '') AS FLOAT64) AS list_price,
  SAFE_CAST(REPLACE(discount_percentage, '%', '') AS FLOAT64)         AS discount_pct,
  SAFE_CAST(rating AS FLOAT64)                                        AS rating,
  SAFE_CAST(REPLACE(rating_count, ',', '') AS INT64)                  AS rating_count,
  user_id, review_content
FROM `modulabs-di2.amazon_rec.amazon` AS a
WHERE TRUE
QUALIFY ROW_NUMBER() OVER (
  PARTITION BY a.product_id
  -- a.를 붙여 원본(STRING) 열을 지정. 안 붙이면 위에서 INT64로 바꾼 별칭 rating_count로 해석돼 에러 발생
  ORDER BY SAFE_CAST(REPLACE(a.rating_count, ',', '') AS INT64) DESC NULLS LAST
) = 1;

-- [M1-확인] 📸 기대값: 1,351행
SELECT product_id, cat_main, cat_leaf, price, list_price, discount_pct, rating, rating_count
FROM `modulabs-di2.amazon_rec.products`
LIMIT 5;


-- [M2] 상품×리뷰어 마트: user_id를 펼쳐서 1행 = (상품, 사용자)
CREATE OR REPLACE TABLE `modulabs-di2.amazon_rec.product_users` AS
SELECT DISTINCT p.product_id, TRIM(uid) AS user_id
FROM `modulabs-di2.amazon_rec.products` p,
     UNNEST(SPLIT(p.user_id, ',')) AS uid;

-- [M2-확인] 📸 기대값: 10,597쌍 / 9,046명
SELECT COUNT(*) AS n_pairs, COUNT(DISTINCT user_id) AS n_users
FROM `modulabs-di2.amazon_rec.product_users`;


-- [M3] 점수 마트: 베이지안 평점 + 카테고리 내 가격·평점 백분위
CREATE OR REPLACE TABLE `modulabs-di2.amazon_rec.product_scores` AS
WITH s AS (
  SELECT AVG(rating)                       OVER () AS C,   -- 전체 평균 평점
         PERCENTILE_CONT(rating_count, 0.5) OVER () AS m   -- 평점 수 중앙값
  FROM `modulabs-di2.amazon_rec.products`
  LIMIT 1
)
SELECT
  p.product_id, p.cat_main, p.cat_leaf, p.price, p.rating, p.rating_count, p.discount_pct,
  ROUND(p.rating_count / (p.rating_count + s.m) * p.rating
      + s.m / (p.rating_count + s.m) * s.C, 4)                                AS bayes_score,
  PERCENT_RANK() OVER (PARTITION BY p.cat_leaf ORDER BY p.price  NULLS LAST) AS price_pct_in_cat,
  PERCENT_RANK() OVER (PARTITION BY p.cat_leaf ORDER BY p.rating NULLS LAST) AS rating_pct_in_cat,
  COUNT(*)       OVER (PARTITION BY p.cat_leaf)                              AS cat_size
FROM `modulabs-di2.amazon_rec.products` p
CROSS JOIN s;

-- [M3-확인] 📸 기대값: 1위 InstantWaterHeaters (평점 4.8, 53,803건, 4.7427)
SELECT *
FROM `modulabs-di2.amazon_rec.product_scores`
ORDER BY bayes_score DESC NULLS LAST
LIMIT 5;


-- =====================================================================
-- 추천 시스템 1 — 믿고 사는 카테고리 베스트 (전환율)
-- =====================================================================

-- [R1] 📸 카테고리별 베스트 Top 3 (예시 카테고리 4개)
WITH uniq AS (
  -- 같은 시리즈(리뷰어 목록이 같은 옵션 상품)는 최저가 1개만 남김
  SELECT s.*, p.product_name
  FROM `modulabs-di2.amazon_rec.product_scores` s
  JOIN `modulabs-di2.amazon_rec.products` p USING (product_id)
  WHERE s.bayes_score IS NOT NULL
    AND s.cat_size >= 5
  QUALIFY ROW_NUMBER() OVER (PARTITION BY p.user_id ORDER BY s.price) = 1
), ranked AS (
  SELECT cat_main, cat_leaf, product_name, price, rating, rating_count, bayes_score,
         ROW_NUMBER() OVER (PARTITION BY cat_leaf ORDER BY bayes_score DESC) AS rank_in_cat
  FROM uniq
)
SELECT cat_leaf, rank_in_cat, LEFT(product_name, 50) AS product_name,
       price, rating, rating_count, bayes_score
FROM ranked
WHERE rank_in_cat <= 3
  AND cat_leaf IN ('USBCables', 'In-Ear', 'SmartTelevisions', 'MixerGrinders')
ORDER BY cat_leaf, rank_in_cat;

-- [R1-검증] 📸 평점 순 Top 20 vs 베이지안 순 Top 20
--   기대값: 평점 순 (4.72 / 5,935 / 5), 베이지안 순 (4.55 / 33,305 / 7,779)
WITH r AS (
  SELECT rating, rating_count,
         ROW_NUMBER() OVER (ORDER BY rating DESC, rating_count DESC) AS rating_rank,
         ROW_NUMBER() OVER (ORDER BY bayes_score DESC NULLS LAST)    AS bayes_rank
  FROM `modulabs-di2.amazon_rec.product_scores`
), top_rating AS (
  SELECT *, PERCENTILE_CONT(rating_count, 0.5) OVER () AS med FROM r WHERE rating_rank <= 20
), top_bayes AS (
  SELECT *, PERCENTILE_CONT(rating_count, 0.5) OVER () AS med FROM r WHERE bayes_rank <= 20
)
SELECT 'by rating (평점 순)' AS basis, ROUND(AVG(rating), 2) AS avg_rating,
       ANY_VALUE(med) AS median_rating_count, MIN(rating_count) AS min_rating_count
FROM top_rating
UNION ALL
SELECT 'by bayes (베이지안 순)', ROUND(AVG(rating), 2), ANY_VALUE(med), MIN(rating_count)
FROM top_bayes;


-- =====================================================================
-- 추천 시스템 2 — 조금만 더 쓰면 업그레이드 (객단가)
-- =====================================================================

-- [R2] 📸 상품별 업그레이드 추천 (평점 수가 많은 = 많이 조회되는 상품 순)
WITH base AS (
  SELECT s.*, p.product_name, p.user_id AS reviewers
  FROM `modulabs-di2.amazon_rec.product_scores` s
  JOIN `modulabs-di2.amazon_rec.products` p USING (product_id)
  WHERE s.bayes_score IS NOT NULL
), pairs AS (
  SELECT a.product_id AS base_id, a.cat_leaf,
         a.product_name AS base_name, a.price AS base_price, a.rating AS base_rating, a.rating_count AS base_cnt,
         b.product_name AS up_name,   b.price AS up_price,   b.rating AS up_rating,   b.rating_count AS up_cnt,
         b.price - a.price                        AS extra_price,
         ROUND((b.price / a.price - 1) * 100)     AS extra_pct,
         ROUND(b.bayes_score - a.bayes_score, 3)  AS score_gain
  FROM base a
  JOIN base b
    ON  a.cat_leaf   = b.cat_leaf
    AND a.reviewers <> b.reviewers                -- 같은 시리즈 제외
    AND b.price      > a.price
    AND b.price     <= a.price * 1.5              -- 최대 1.5배
    AND b.bayes_score >= a.bayes_score + 0.1      -- 의미 있는 품질 차이
    AND b.rating_count >= 1000                    -- 검증된 상품만
), best AS (
  SELECT *
  FROM pairs
  WHERE TRUE
  QUALIFY ROW_NUMBER() OVER (PARTITION BY base_id ORDER BY score_gain DESC, up_price) = 1
)
SELECT cat_leaf,
       LEFT(base_name, 35) AS base_product, base_price, base_rating,
       LEFT(up_name, 35)   AS upgrade_product, up_price, up_rating,
       extra_price, extra_pct, score_gain
FROM best
ORDER BY base_cnt DESC
LIMIT 15;

-- [R2-검증] 📸 커버리지와 추가 금액 규모
--   기대값: 451 / 1,348 / 23 / 150 / 0.18
WITH base AS (
  SELECT s.*, p.user_id AS reviewers
  FROM `modulabs-di2.amazon_rec.product_scores` s
  JOIN `modulabs-di2.amazon_rec.products` p USING (product_id)
  WHERE s.bayes_score IS NOT NULL
), pairs AS (
  SELECT a.product_id AS base_id, b.price AS up_price,
         b.price - a.price                        AS extra_price,
         ROUND((b.price / a.price - 1) * 100)     AS extra_pct,
         ROUND(b.bayes_score - a.bayes_score, 3)  AS score_gain
  FROM base a
  JOIN base b
    ON  a.cat_leaf   = b.cat_leaf
    AND a.reviewers <> b.reviewers
    AND b.price      > a.price
    AND b.price     <= a.price * 1.5
    AND b.bayes_score >= a.bayes_score + 0.1
    AND b.rating_count >= 1000
), best AS (
  SELECT *
  FROM pairs
  WHERE TRUE
  QUALIFY ROW_NUMBER() OVER (PARTITION BY base_id ORDER BY score_gain DESC, up_price) = 1
), med AS (
  SELECT *,
         PERCENTILE_CONT(extra_pct,   0.5) OVER () AS med_extra_pct,
         PERCENTILE_CONT(extra_price, 0.5) OVER () AS med_extra_price,
         PERCENTILE_CONT(score_gain,  0.5) OVER () AS med_score_gain
  FROM best
)
SELECT COUNT(*) AS n_recommendable,
       (SELECT COUNT(*) FROM `modulabs-di2.amazon_rec.product_scores` WHERE bayes_score IS NOT NULL) AS n_products,
       ANY_VALUE(med_extra_pct)   AS median_extra_pct,
       ANY_VALUE(med_extra_price) AS median_extra_price,
       ANY_VALUE(med_score_gain)  AS median_score_gain
FROM med;


-- =====================================================================
-- 추천 시스템 3 — 같은 시리즈, 더 합리적인 옵션 (신뢰 → 재방문)
-- =====================================================================

-- [R3] 📸 더 저렴한 같은 시리즈 옵션 추천 (많이 조회되는 상품 순)
WITH grp AS (
  SELECT product_id, product_name, cat_leaf, price, rating, rating_count,
         DENSE_RANK() OVER (ORDER BY user_id)     AS group_id,   -- 리뷰어 목록이 같으면 같은 시리즈
         COUNT(*)     OVER (PARTITION BY user_id) AS n_options
  FROM `modulabs-di2.amazon_rec.products`
), cheapest AS (
  SELECT group_id, product_name AS cheap_name, price AS cheap_price
  FROM grp
  WHERE n_options > 1
  QUALIFY ROW_NUMBER() OVER (PARTITION BY group_id ORDER BY price, product_id) = 1
), rec AS (
  SELECT g.group_id, g.cat_leaf, g.product_name, g.price, g.rating, g.rating_count, g.n_options,
         c.cheap_name, c.cheap_price,
         g.price - c.cheap_price                       AS saving,
         ROUND((1 - c.cheap_price / g.price) * 100, 1) AS saving_pct
  FROM grp g
  JOIN cheapest c USING (group_id)
  WHERE g.price > c.cheap_price
)
SELECT cat_leaf,
       LEFT(product_name, 45) AS viewing_option, price,
       LEFT(cheap_name, 45)   AS cheaper_option, cheap_price,
       saving, saving_pct, rating
FROM rec
ORDER BY rating_count DESC, saving DESC
LIMIT 15;

-- [R3-검증] 📸 추천 대상 규모와 절약 금액
--   기대값: 116 / 71 / 18.1 / 260 / 81.4
WITH grp AS (
  SELECT product_id, price,
         DENSE_RANK() OVER (ORDER BY user_id)     AS group_id,
         COUNT(*)     OVER (PARTITION BY user_id) AS n_options
  FROM `modulabs-di2.amazon_rec.products`
), cheapest AS (
  SELECT group_id, price AS cheap_price
  FROM grp
  WHERE n_options > 1
  QUALIFY ROW_NUMBER() OVER (PARTITION BY group_id ORDER BY price, product_id) = 1
), rec AS (
  SELECT g.group_id,
         g.price - c.cheap_price                       AS saving,
         ROUND((1 - c.cheap_price / g.price) * 100, 1) AS saving_pct
  FROM grp g
  JOIN cheapest c USING (group_id)
  WHERE g.price > c.cheap_price
), med AS (
  SELECT *,
         PERCENTILE_CONT(saving_pct, 0.5) OVER () AS med_saving_pct,
         PERCENTILE_CONT(saving,     0.5) OVER () AS med_saving
  FROM rec
)
SELECT COUNT(*)                 AS n_products,
       COUNT(DISTINCT group_id) AS n_series,
       ANY_VALUE(med_saving_pct) AS median_saving_pct,
       ANY_VALUE(med_saving)     AS median_saving,
       MAX(saving_pct)           AS max_saving_pct
FROM med;


-- =====================================================================
-- 추천 시스템 4 — 할인율보다 만족도, 진짜 득템 할인 (프로모션 효율)
-- =====================================================================

-- [R4-근거] 📸 할인율 구간별 평점
--   기대값: 0~19% 4.16 → 80% 이상 4.02
SELECT CASE WHEN discount_pct < 20 THEN '1) 0-19%'
            WHEN discount_pct < 40 THEN '2) 20-39%'
            WHEN discount_pct < 60 THEN '3) 40-59%'
            WHEN discount_pct < 80 THEN '4) 60-79%'
            ELSE                        '5) 80%+' END AS discount_band,
       COUNT(*)                   AS n_products,
       ROUND(AVG(rating), 2)      AS avg_rating,
       ROUND(AVG(bayes_score), 3) AS avg_score
FROM `modulabs-di2.amazon_rec.product_scores`
GROUP BY discount_band
ORDER BY discount_band;

-- [R4-분면] 📸 4분면별 규모와 특성
--   기대값: ① 293 / ② 382 / ③ 385 / ④ 288
WITH th AS (
  SELECT PERCENTILE_CONT(discount_pct, 0.5) OVER () AS disc_cut,
         PERCENTILE_CONT(bayes_score,  0.5) OVER () AS score_cut
  FROM `modulabs-di2.amazon_rec.product_scores`
  LIMIT 1
), quad AS (
  SELECT s.*,
         CASE WHEN s.discount_pct >= th.disc_cut AND s.bayes_score >= th.score_cut THEN '1) real deal (진짜 득템)'
              WHEN s.discount_pct >= th.disc_cut                                  THEN '2) discount illusion (할인 착시)'
              WHEN s.bayes_score  >= th.score_cut                                 THEN '3) worth full price (제값 하는 상품)'
              ELSE                                                                     '4) wait (관망)'
         END AS segment
  FROM `modulabs-di2.amazon_rec.product_scores` s
  CROSS JOIN th
  WHERE s.bayes_score IS NOT NULL
), med AS (
  SELECT *, PERCENTILE_CONT(rating_count, 0.5) OVER (PARTITION BY segment) AS med_cnt
  FROM quad
)
SELECT segment,
       COUNT(*)                    AS n_products,
       ROUND(AVG(discount_pct), 1) AS avg_discount,
       ROUND(AVG(rating), 2)       AS avg_rating,
       ANY_VALUE(med_cnt)          AS median_rating_count
FROM med
GROUP BY segment
ORDER BY segment;

-- [R4] 📸 진짜 득템 할인 추천 (카테고리별 1개)
WITH th AS (
  SELECT PERCENTILE_CONT(discount_pct, 0.5) OVER () AS disc_cut,
         PERCENTILE_CONT(bayes_score,  0.5) OVER () AS score_cut
  FROM `modulabs-di2.amazon_rec.product_scores`
  LIMIT 1
)
SELECT s.cat_leaf, LEFT(p.product_name, 45) AS product_name,
       s.price, s.discount_pct, s.rating, s.rating_count, s.bayes_score
FROM `modulabs-di2.amazon_rec.product_scores` s
JOIN `modulabs-di2.amazon_rec.products` p USING (product_id)
CROSS JOIN th
WHERE s.discount_pct >= th.disc_cut
  AND s.bayes_score  >= th.score_cut
  AND s.rating_count >= 1000
QUALIFY ROW_NUMBER() OVER (PARTITION BY s.cat_leaf ORDER BY s.bayes_score DESC) = 1
ORDER BY s.discount_pct * s.bayes_score DESC
LIMIT 15;


-- =====================================================================
-- 추천 시스템 5 — ○○님이 관심 가질 상품 (재구매)
-- =====================================================================

-- [R5] 📸 사용자 맞춤 추천 (예시 사용자: 5개 카테고리 상품을 리뷰한 사용자)
WITH target AS (
  SELECT 'AF7IXQKBUL6NEIQG4R53LMJJUGXQ' AS user_id
), seen AS (
  SELECT pu.product_id, p.cat_leaf, p.user_id AS reviewers
  FROM `modulabs-di2.amazon_rec.product_users` pu
  JOIN target t ON pu.user_id = t.user_id
  JOIN `modulabs-di2.amazon_rec.products` p ON pu.product_id = p.product_id
), pref AS (
  SELECT cat_leaf, COUNT(DISTINCT reviewers) AS pref_cnt   -- 같은 시리즈는 1번만 셈
  FROM seen
  GROUP BY cat_leaf
), uniq AS (
  SELECT s.product_id, s.cat_leaf, p.product_name, s.price, s.rating, s.rating_count, s.bayes_score
  FROM `modulabs-di2.amazon_rec.product_scores` s
  JOIN `modulabs-di2.amazon_rec.products` p USING (product_id)
  WHERE s.bayes_score IS NOT NULL
  QUALIFY ROW_NUMBER() OVER (PARTITION BY p.user_id ORDER BY s.bayes_score DESC, s.price) = 1
), cand AS (
  SELECT u.*, pr.pref_cnt
  FROM uniq u
  JOIN pref pr USING (cat_leaf)
  WHERE NOT EXISTS (SELECT 1 FROM seen WHERE seen.product_id = u.product_id)
)
SELECT cat_leaf, pref_cnt, LEFT(product_name, 50) AS product_name,
       price, rating, rating_count, bayes_score
FROM cand
WHERE TRUE
QUALIFY ROW_NUMBER() OVER (PARTITION BY cat_leaf ORDER BY bayes_score DESC) <= 2
ORDER BY pref_cnt DESC, bayes_score DESC
LIMIT 10;

-- [R5-참고] 📸 예시 사용자가 리뷰한 상품
SELECT p.cat_leaf, LEFT(p.product_name, 60) AS product_name, p.price, p.rating
FROM `modulabs-di2.amazon_rec.product_users` pu
JOIN `modulabs-di2.amazon_rec.products` p ON pu.product_id = p.product_id
WHERE pu.user_id = 'AF7IXQKBUL6NEIQG4R53LMJJUGXQ'
ORDER BY p.cat_leaf;

-- [R5-검증] 📸 추천 후보를 5개 이상 받을 수 있는 사용자 비율
--   기대값: 9,046 / 6,680 / 73.8
WITH uniq AS (
  SELECT s.product_id, s.cat_leaf
  FROM `modulabs-di2.amazon_rec.product_scores` s
  JOIN `modulabs-di2.amazon_rec.products` p USING (product_id)
  WHERE s.bayes_score IS NOT NULL
  QUALIFY ROW_NUMBER() OVER (PARTITION BY p.user_id ORDER BY s.bayes_score DESC, s.price) = 1
), user_leaf AS (
  SELECT DISTINCT pu.user_id, p.cat_leaf
  FROM `modulabs-di2.amazon_rec.product_users` pu
  JOIN `modulabs-di2.amazon_rec.products` p ON pu.product_id = p.product_id
), cand AS (
  SELECT ul.user_id, COUNT(*) AS n_cand
  FROM user_leaf ul
  JOIN uniq u ON u.cat_leaf = ul.cat_leaf
  WHERE NOT EXISTS (SELECT 1 FROM `modulabs-di2.amazon_rec.product_users` x
                    WHERE x.user_id = ul.user_id AND x.product_id = u.product_id)
  GROUP BY ul.user_id
)
SELECT (SELECT COUNT(DISTINCT user_id) FROM `modulabs-di2.amazon_rec.product_users`) AS n_users,
       COUNTIF(n_cand >= 5) AS n_users_5plus,
       ROUND(100 * COUNTIF(n_cand >= 5)
             / (SELECT COUNT(DISTINCT user_id) FROM `modulabs-di2.amazon_rec.product_users`), 1) AS pct
FROM cand;


-- =====================================================================
-- 보너스 — 광고 효과가 큰 숨은 보석 (판매자용, 광고 수익)
-- =====================================================================

-- [B1] 📸 판매자에게 광고를 제안할 숨은 보석
WITH pct AS (
  SELECT s.*, p.product_name,
         PERCENT_RANK()  OVER (PARTITION BY s.cat_leaf ORDER BY s.rating_count) AS cnt_pct_in_cat,
         PERCENTILE_CONT(s.rating_count, 0.5) OVER (PARTITION BY s.cat_leaf)    AS cat_median_cnt,
         AVG(s.rating)   OVER (PARTITION BY s.cat_leaf)                         AS cat_avg_rating
  FROM `modulabs-di2.amazon_rec.product_scores` s
  JOIN `modulabs-di2.amazon_rec.products` p USING (product_id)
  WHERE s.rating_count IS NOT NULL
)
SELECT cat_leaf, LEFT(product_name, 45) AS product_name, price,
       rating, ROUND(cat_avg_rating, 2) AS cat_avg_rating,
       rating_count, cat_median_cnt AS cat_median_rating_count
FROM pct
WHERE cat_size >= 5
  AND rating_pct_in_cat >= 0.75
  AND cnt_pct_in_cat    <  0.5
  AND rating_count      >= 50
ORDER BY rating - cat_avg_rating DESC
LIMIT 15;
