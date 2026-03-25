;; =============================================================================
;; DeltaNeutral - Automated Delta-Hedging Service on Stacks (Clarity)
;; Maintains market-neutral positions by rebalancing long/short exposures
;; =============================================================================

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER          (err u100))
(define-constant ERR-NOT-AUTHORIZED     (err u101))
(define-constant ERR-POSITION-EXISTS    (err u102))
(define-constant ERR-NO-POSITION        (err u103))
(define-constant ERR-INSUFFICIENT-FUNDS (err u104))
(define-constant ERR-HEDGE-NOT-NEEDED   (err u105))
(define-constant ERR-PAUSED             (err u106))
(define-constant ERR-INVALID-PARAM      (err u107))

;; Basis-point precision: 10_000 bp = 100 %
(define-constant BP-DENOM u10000)

;; Default rebalance threshold: 5 % drift (500 bp)
(define-constant DEFAULT-THRESHOLD u500)

;; ---------------------------------------------------------------------------
;; Data vars
;; ---------------------------------------------------------------------------

(define-data-var protocol-paused   bool  false)
(define-data-var total-collateral  uint  u0)
(define-data-var hedge-threshold   uint  DEFAULT-THRESHOLD)
(define-data-var total-positions   uint  u0)
(define-data-var keeper            principal CONTRACT-OWNER)

;; ---------------------------------------------------------------------------
;; Position map
;; key   : position owner (principal)
;; value : position record
;; ---------------------------------------------------------------------------

(define-map positions
  principal
  {
    collateral   : uint,   ;; deposited STX (micro-STX)
    long-size    : uint,   ;; notional long exposure  (micro-STX)
    short-size   : uint,   ;; notional short exposure (micro-STX)
    last-price   : uint,   ;; oracle price at last rebalance (8-dec fixed)
    entry-block  : uint,   ;; block height at open
    is-active    : bool
  }
)

;; Rebalance history for audit / analytics
(define-map rebalance-log
  { owner: principal, idx: uint }
  {
    block-height : uint,
    old-long     : uint,
    old-short    : uint,
    new-long     : uint,
    new-short    : uint,
    price        : uint
  }
)

(define-map rebalance-count principal uint)

;; ---------------------------------------------------------------------------
;; Read-only helpers
;; ---------------------------------------------------------------------------

(define-read-only (get-position (owner principal))
  (map-get? positions owner)
)

(define-read-only (get-protocol-paused)
  (var-get protocol-paused)
)

(define-read-only (get-total-collateral)
  (var-get total-collateral)
)

(define-read-only (get-hedge-threshold)
  (var-get hedge-threshold)
)

(define-read-only (get-keeper)
  (var-get keeper)
)

;; Compute net delta: positive = net long, returned as signed via two uints
;; Returns { direction: "long"/"short"/"neutral", delta-bp: uint }
(define-read-only (compute-delta (owner principal))
  (match (map-get? positions owner)
    pos
      (let
        (
          (l (get long-size  pos))
          (s (get short-size pos))
          (c (get collateral pos))
        )
        (if (is-eq c u0)
          { direction: "neutral", delta-bp: u0 }
          (if (> l s)
            { direction: "long",
              delta-bp: (/ (* (- l s) BP-DENOM) c) }
            (if (> s l)
              { direction: "short",
                delta-bp: (/ (* (- s l) BP-DENOM) c) }
              { direction: "neutral", delta-bp: u0 }
            )
          )
        )
      )
    { direction: "none", delta-bp: u0 }
  )
)

;; Check whether a rebalance is required given current drift
(define-read-only (needs-rebalance (owner principal))
  (let
    (
      (d    (compute-delta owner))
      (thr  (var-get hedge-threshold))
    )
    (> (get delta-bp d) thr)
  )
)

;; ---------------------------------------------------------------------------
;; Internal helpers
;; ---------------------------------------------------------------------------

(define-private (only-owner)
  (if (is-eq tx-sender CONTRACT-OWNER) (ok true) ERR-NOT-OWNER)
)

(define-private (only-keeper)
  (if (or (is-eq tx-sender CONTRACT-OWNER)
          (is-eq tx-sender (var-get keeper)))
    (ok true)
    ERR-NOT-AUTHORIZED
  )
)

(define-private (not-paused)
  (if (var-get protocol-paused) ERR-PAUSED (ok true))
)

;; ---------------------------------------------------------------------------
;; Admin functions
;; ---------------------------------------------------------------------------

(define-public (set-paused (paused bool))
  (begin
    (try! (only-owner))
    (var-set protocol-paused paused)
    (ok paused)
  )
)

(define-public (set-keeper (new-keeper principal))
  (begin
    (try! (only-owner))
    (var-set keeper new-keeper)
    (ok new-keeper)
  )
)

(define-public (set-hedge-threshold (bp uint))
  (begin
    (try! (only-owner))
    (asserts! (and (>= bp u50) (<= bp u2000)) ERR-INVALID-PARAM)
    (var-set hedge-threshold bp)
    (ok bp)
  )
)

;; ---------------------------------------------------------------------------
;; Core: open position
;; ---------------------------------------------------------------------------

(define-public (open-position
    (long-size  uint)
    (short-size uint)
    (price      uint))   ;; oracle price passed in by caller / keeper
  (begin
    (try! (not-paused))
    (asserts! (is-none (map-get? positions tx-sender)) ERR-POSITION-EXISTS)
    (asserts! (> price u0) ERR-INVALID-PARAM)

    (let
      (
        (collateral (stx-get-balance tx-sender))
        (required   (+ long-size short-size))
      )
      (asserts! (>= collateral required) ERR-INSUFFICIENT-FUNDS)

      ;; Transfer collateral into the contract
      (try! (stx-transfer? required tx-sender (as-contract tx-sender)))

      (map-set positions tx-sender
        {
          collateral   : required,
          long-size    : long-size,
          short-size   : short-size,
          last-price   : price,
          entry-block  : stacks-block-height,
          is-active    : true
        }
      )

      (var-set total-collateral (+ (var-get total-collateral) required))
      (var-set total-positions  (+ (var-get total-positions)  u1))

      (ok { collateral: required, long-size: long-size, short-size: short-size })
    )
  )
)

;; ---------------------------------------------------------------------------
;; Core: rebalance (delta-hedge)
;;
;; Anyone may call this, but only the keeper / owner may force a rebalance
;; on behalf of a position owner when drift exceeds the threshold.
;;
;; The new sizes are computed to restore a delta-neutral state:
;;   new-long  = collateral / 2
;;   new-short = collateral / 2
;;
;; A real deployment would integrate an on-chain DEX / options protocol here.
;; ---------------------------------------------------------------------------

(define-public (rebalance (owner principal) (current-price uint))
  (begin
    (try! (not-paused))
    (try! (only-keeper))
    (asserts! (> current-price u0) ERR-INVALID-PARAM)

    (match (map-get? positions owner)
      pos
        (begin
          (asserts! (get is-active pos) ERR-NO-POSITION)
          (asserts! (needs-rebalance owner) ERR-HEDGE-NOT-NEEDED)

          (let
            (
              (col       (get collateral pos))
              (old-long  (get long-size  pos))
              (old-short (get short-size pos))
              (new-leg   (/ col u2))
              (idx       (default-to u0 (map-get? rebalance-count owner)))
            )
            ;; Update position to perfectly neutral
            (map-set positions owner
              (merge pos { long-size  : new-leg,
                           short-size : new-leg,
                           last-price : current-price })
            )

            ;; Log rebalance
            (map-set rebalance-log { owner: owner, idx: idx }
              {
                block-height : stacks-block-height,
                old-long     : old-long,
                old-short    : old-short,
                new-long     : new-leg,
                new-short    : new-leg,
                price        : current-price
              }
            )

            (map-set rebalance-count owner (+ idx u1))

            (ok { new-long: new-leg, new-short: new-leg, price: current-price })
          )
        )
      ERR-NO-POSITION
    )
  )
)

;; ---------------------------------------------------------------------------
;; Core: adjust exposure manually (owner only on their own position)
;; ---------------------------------------------------------------------------

(define-public (adjust-position
    (new-long  uint)
    (new-short uint)
    (price     uint))
  (begin
    (try! (not-paused))
    (asserts! (> price u0) ERR-INVALID-PARAM)

    (match (map-get? positions tx-sender)
      pos
        (begin
          (asserts! (get is-active pos) ERR-NO-POSITION)
          (let
            (
              (col      (get collateral pos))
              (required (+ new-long new-short))
            )
            (asserts! (<= required col) ERR-INSUFFICIENT-FUNDS)

            (map-set positions tx-sender
              (merge pos { long-size  : new-long,
                           short-size : new-short,
                           last-price : price })
            )

            (ok { long-size: new-long, short-size: new-short })
          )
        )
      ERR-NO-POSITION
    )
  )
)

;; ---------------------------------------------------------------------------
;; Core: close position & withdraw collateral
;; ---------------------------------------------------------------------------

(define-public (close-position)
  (begin
    (try! (not-paused))

    (match (map-get? positions tx-sender)
      pos
        (begin
          (asserts! (get is-active pos) ERR-NO-POSITION)
          (let
            (
              (col (get collateral pos))
            )
            ;; Mark inactive
            (map-set positions tx-sender
              (merge pos { is-active: false, collateral: u0,
                           long-size: u0, short-size: u0 })
            )

            (var-set total-collateral
              (- (var-get total-collateral) col))
            (var-set total-positions
              (- (var-get total-positions) u1))

            ;; Return collateral to owner
            (try! (as-contract (stx-transfer? col tx-sender tx-sender)))

            (ok col)
          )
        )
      ERR-NO-POSITION
    )
  )
)

;; ---------------------------------------------------------------------------
;; Read-only: fetch rebalance log entry
;; ---------------------------------------------------------------------------

(define-read-only (get-rebalance-log (owner principal) (idx uint))
  (map-get? rebalance-log { owner: owner, idx: idx })
)

(define-read-only (get-rebalance-count (owner principal))
  (default-to u0 (map-get? rebalance-count owner))
)

;; ---------------------------------------------------------------------------
;; Read-only: protocol summary
;; ---------------------------------------------------------------------------

(define-read-only (get-protocol-info)
  {
    owner            : CONTRACT-OWNER,
    keeper           : (var-get keeper),
    paused           : (var-get protocol-paused),
    total-collateral : (var-get total-collateral),
    total-positions  : (var-get total-positions),
    hedge-threshold  : (var-get hedge-threshold)
  }
)