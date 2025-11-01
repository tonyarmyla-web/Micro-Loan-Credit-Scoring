;; Credit Oracle Integration Contract
;; Integrates off-chain alternative data via oracle for on-chain credit scoring

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-invalid-oracle (err u101))
(define-constant err-invalid-score (err u102))
(define-constant err-user-not-found (err u103))
(define-constant err-data-too-old (err u104))
(define-constant err-oracle-exists (err u105))
(define-constant err-insufficient-data (err u106))

;; Credit score tiers
(define-constant tier-bronze u1)
(define-constant tier-silver u2)
(define-constant tier-gold u3)
(define-constant tier-platinum u4)

;; Score thresholds
(define-constant bronze-threshold u300)
(define-constant silver-threshold u550)
(define-constant gold-threshold u700)
(define-constant platinum-threshold u850)

;; Maximum data age (blocks)
(define-constant max-data-age u1440) ;; ~10 days

;; Data maps
(define-map credit-scores
  principal
  {
    score: uint,
    tier: uint,
    last-updated: uint,
    mobile-usage-score: uint,
    payment-history-score: uint,
    transaction-score: uint,
    data-points-count: uint
  }
)

(define-map trusted-oracles principal bool)

(define-map oracle-submissions
  { oracle: principal, user: principal }
  {
    mobile-data: uint,
    payment-data: uint,
    transaction-data: uint,
    timestamp: uint,
    verified: bool
  }
)

(define-map user-data-sources
  principal
  {
    mobile-connected: bool,
    payment-connected: bool,
    transaction-connected: bool,
    consent-given: bool
  }
)

;; Data variables
(define-data-var total-users uint u0)
(define-data-var total-oracles uint u0)

;; Private functions

(define-private (calculate-tier (score uint))
  (if (>= score platinum-threshold)
    tier-platinum
    (if (>= score gold-threshold)
      tier-gold
      (if (>= score silver-threshold)
        tier-silver
        tier-bronze
      )
    )
  )
)

(define-private (calculate-composite-score (mobile uint) (payment uint) (transaction uint))
  (let
    (
      (weighted-mobile (/ (* mobile u30) u100))
      (weighted-payment (/ (* payment u50) u100))
      (weighted-transaction (/ (* transaction u20) u100))
    )
    (+ weighted-mobile (+ weighted-payment weighted-transaction))
  )
)

(define-private (is-data-fresh (last-update uint))
  (< (- stacks-block-height last-update) max-data-age)
)

;; Public functions - Oracle management

(define-public (add-trusted-oracle (oracle principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (is-none (map-get? trusted-oracles oracle)) err-oracle-exists)
    (map-set trusted-oracles oracle true)
    (var-set total-oracles (+ (var-get total-oracles) u1))
    (ok true)
  )
)

(define-public (remove-trusted-oracle (oracle principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (is-some (map-get? trusted-oracles oracle)) err-invalid-oracle)
    (map-delete trusted-oracles oracle)
    (var-set total-oracles (- (var-get total-oracles) u1))
    (ok true)
  )
)

;; Public functions - Data submission

(define-public (submit-user-data
  (user principal)
  (mobile-data uint)
  (payment-data uint)
  (transaction-data uint)
  )
  (let
    (
      (oracle tx-sender)
      (is-trusted (default-to false (map-get? trusted-oracles oracle)))
    )
    (asserts! is-trusted err-invalid-oracle)
    (asserts! (<= mobile-data u1000) err-invalid-score)
    (asserts! (<= payment-data u1000) err-invalid-score)
    (asserts! (<= transaction-data u1000) err-invalid-score)
    
    (map-set oracle-submissions
      { oracle: oracle, user: user }
      {
        mobile-data: mobile-data,
        payment-data: payment-data,
        transaction-data: transaction-data,
        timestamp: stacks-block-height,
        verified: true
      }
    )
    (ok true)
  )
)

(define-public (update-credit-score (user principal))
  (let
    (
      (submission (map-get? oracle-submissions { oracle: tx-sender, user: user }))
    )
    (match submission
      data
      (let
        (
          (mobile (get mobile-data data))
          (payment (get payment-data data))
          (transaction (get transaction-data data))
          (composite-score (calculate-composite-score mobile payment transaction))
          (calculated-tier (calculate-tier composite-score))
          (data-count (+ (if (> mobile u0) u1 u0) (+ (if (> payment u0) u1 u0) (if (> transaction u0) u1 u0))))
        )
        (asserts! (>= data-count u2) err-insufficient-data)
        (map-set credit-scores
          user
          {
            score: composite-score,
            tier: calculated-tier,
            last-updated: stacks-block-height,
            mobile-usage-score: mobile,
            payment-history-score: payment,
            transaction-score: transaction,
            data-points-count: data-count
          }
        )
        (if (is-none (map-get? credit-scores user))
          (var-set total-users (+ (var-get total-users) u1))
          true
        )
        (ok composite-score)
      )
      err-user-not-found
    )
  )
)

;; Public functions - User consent

(define-public (grant-data-consent)
  (begin
    (map-set user-data-sources
      tx-sender
      {
        mobile-connected: false,
        payment-connected: false,
        transaction-connected: false,
        consent-given: true
      }
    )
    (ok true)
  )
)

(define-public (connect-data-source (source-type (string-ascii 20)))
  (let
    (
      (current-sources (default-to
        { mobile-connected: false, payment-connected: false, transaction-connected: false, consent-given: false }
        (map-get? user-data-sources tx-sender)
      ))
    )
    (asserts! (get consent-given current-sources) err-user-not-found)
    (if (is-eq source-type "mobile")
      (map-set user-data-sources tx-sender (merge current-sources { mobile-connected: true }))
      (if (is-eq source-type "payment")
        (map-set user-data-sources tx-sender (merge current-sources { payment-connected: true }))
        (if (is-eq source-type "transaction")
          (map-set user-data-sources tx-sender (merge current-sources { transaction-connected: true }))
          false
        )
      )
    )
    (ok true)
  )
)

;; Read-only functions

(define-read-only (get-credit-score (user principal))
  (ok (map-get? credit-scores user))
)

(define-read-only (get-credit-tier (user principal))
  (match (map-get? credit-scores user)
    score-data (ok (get tier score-data))
    err-user-not-found
  )
)

(define-read-only (is-score-fresh (user principal))
  (match (map-get? credit-scores user)
    score-data (ok (is-data-fresh (get last-updated score-data)))
    err-user-not-found
  )
)

(define-read-only (is-oracle-trusted (oracle principal))
  (ok (default-to false (map-get? trusted-oracles oracle)))
)

(define-read-only (get-user-data-sources (user principal))
  (ok (map-get? user-data-sources user))
)

(define-read-only (get-total-users)
  (ok (var-get total-users))
)

(define-read-only (get-total-oracles)
  (ok (var-get total-oracles))
)

(define-read-only (get-score-breakdown (user principal))
  (match (map-get? credit-scores user)
    score-data
    (ok {
      mobile: (get mobile-usage-score score-data),
      payment: (get payment-history-score score-data),
      transaction: (get transaction-score score-data),
      total: (get score score-data)
    })
    err-user-not-found
  )
)

;; title: credit-oracle-integration
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

