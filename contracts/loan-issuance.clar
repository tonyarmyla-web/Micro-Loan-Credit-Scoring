;; Loan Issuance Contract
;; Underwrites and issues loans based on credit score tiers

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u200))
(define-constant err-invalid-tier (err u201))
(define-constant err-insufficient-score (err u202))
(define-constant err-loan-not-found (err u203))
(define-constant err-already-has-loan (err u204))
(define-constant err-invalid-amount (err u205))
(define-constant err-invalid-term (err u206))
(define-constant err-insufficient-funds (err u207))
(define-constant err-loan-already-disbursed (err u208))

;; Credit tiers
(define-constant tier-bronze u1)
(define-constant tier-silver u2)
(define-constant tier-gold u3)
(define-constant tier-platinum u4)

;; Loan limits per tier (in microSTX)
(define-constant bronze-max-loan u500000000)    ;; 500 STX
(define-constant silver-max-loan u1500000000)   ;; 1,500 STX
(define-constant gold-max-loan u3000000000)     ;; 3,000 STX
(define-constant platinum-max-loan u5000000000) ;; 5,000 STX

;; Interest rates per tier (basis points: 1000 = 10%)
(define-constant bronze-rate u1500)    ;; 15%
(define-constant silver-rate u1200)    ;; 12%
(define-constant gold-rate u900)       ;; 9%
(define-constant platinum-rate u600)   ;; 6%

;; Term limits
(define-constant min-term u3)   ;; 3 months
(define-constant max-term u24)  ;; 24 months

;; Loan status
(define-constant status-pending u0)
(define-constant status-approved u1)
(define-constant status-disbursed u2)
(define-constant status-rejected u3)

;; Data maps
(define-map loans
  uint
  {
    borrower: principal,
    amount: uint,
    interest-rate: uint,
    term-months: uint,
    monthly-payment: uint,
    total-repayment: uint,
    status: uint,
    credit-tier: uint,
    application-block: uint,
    disbursement-block: (optional uint),
    collateral-amount: uint
  }
)

(define-map active-loans principal uint)
(define-map user-loan-history principal (list 50 uint))

;; Data variables
(define-data-var loan-nonce uint u0)
(define-data-var total-loans-issued uint u0)
(define-data-var total-volume uint u0)
(define-data-var liquidity-pool uint u0)

;; Private functions

(define-private (get-max-loan-amount (tier uint))
  (if (is-eq tier tier-platinum)
    platinum-max-loan
    (if (is-eq tier tier-gold)
      gold-max-loan
      (if (is-eq tier tier-silver)
        silver-max-loan
        bronze-max-loan
      )
    )
  )
)

(define-private (get-interest-rate (tier uint))
  (if (is-eq tier tier-platinum)
    platinum-rate
    (if (is-eq tier tier-gold)
      gold-rate
      (if (is-eq tier tier-silver)
        silver-rate
        bronze-rate
      )
    )
  )
)

(define-private (calculate-monthly-payment (principal-amount uint) (rate uint) (term uint))
  (let
    (
      (total-interest (/ (* principal-amount rate) u10000))
      (total-amount (+ principal-amount total-interest))
    )
    (/ total-amount term)
  )
)

(define-private (calculate-total-repayment (principal-amount uint) (rate uint))
  (+ principal-amount (/ (* principal-amount rate) u10000))
)

(define-private (calculate-collateral (amount uint) (tier uint))
  (if (is-eq tier tier-platinum)
    (/ (* amount u10) u100)  ;; 10% for platinum
    (if (is-eq tier tier-gold)
      (/ (* amount u15) u100)  ;; 15% for gold
      (if (is-eq tier tier-silver)
        (/ (* amount u25) u100)  ;; 25% for silver
        (/ (* amount u40) u100)  ;; 40% for bronze
      )
    )
  )
)

;; Public functions - Loan application

(define-public (apply-for-loan
  (amount uint)
  (term-months uint)
  (credit-tier uint)
  )
  (let
    (
      (borrower tx-sender)
      (max-amount (get-max-loan-amount credit-tier))
      (interest-rate (get-interest-rate credit-tier))
      (monthly-payment (calculate-monthly-payment amount interest-rate term-months))
      (total-repayment (calculate-total-repayment amount interest-rate))
      (collateral (calculate-collateral amount credit-tier))
      (loan-id (+ (var-get loan-nonce) u1))
    )
    ;; Validations
    (asserts! (is-none (map-get? active-loans borrower)) err-already-has-loan)
    (asserts! (and (>= credit-tier tier-bronze) (<= credit-tier tier-platinum)) err-invalid-tier)
    (asserts! (and (> amount u0) (<= amount max-amount)) err-invalid-amount)
    (asserts! (and (>= term-months min-term) (<= term-months max-term)) err-invalid-term)
    
    ;; Create loan record
    (map-set loans
      loan-id
      {
        borrower: borrower,
        amount: amount,
        interest-rate: interest-rate,
        term-months: term-months,
        monthly-payment: monthly-payment,
        total-repayment: total-repayment,
        status: status-approved,
        credit-tier: credit-tier,
        application-block: stacks-block-height,
        disbursement-block: none,
        collateral-amount: collateral
      }
    )
    
    ;; Update state
    (map-set active-loans borrower loan-id)
    (var-set loan-nonce loan-id)
    
    ;; Update loan history
    (match (map-get? user-loan-history borrower)
      history
      (map-set user-loan-history borrower (unwrap-panic (as-max-len? (append history loan-id) u50)))
      (map-set user-loan-history borrower (list loan-id))
    )
    
    (ok loan-id)
  )
)

(define-public (disburse-loan (loan-id uint))
  (let
    (
      (loan (unwrap! (map-get? loans loan-id) err-loan-not-found))
      (borrower (get borrower loan))
      (amount (get amount loan))
      (collateral (get collateral-amount loan))
      (current-status (get status loan))
    )
    (asserts! (is-eq current-status status-approved) err-loan-already-disbursed)
    (asserts! (>= (var-get liquidity-pool) amount) err-insufficient-funds)
    
    ;; Transfer collateral from borrower
    (try! (stx-transfer? collateral borrower (as-contract tx-sender)))
    
    ;; Transfer loan amount to borrower
    (try! (as-contract (stx-transfer? amount tx-sender borrower)))
    
    ;; Update loan status
    (map-set loans
      loan-id
      (merge loan {
        status: status-disbursed,
        disbursement-block: (some stacks-block-height)
      })
    )
    
    ;; Update statistics
    (var-set liquidity-pool (- (var-get liquidity-pool) amount))
    (var-set total-loans-issued (+ (var-get total-loans-issued) u1))
    (var-set total-volume (+ (var-get total-volume) amount))
    
    (ok true)
  )
)

;; Public functions - Liquidity management

(define-public (add-liquidity (amount uint))
  (begin
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    (var-set liquidity-pool (+ (var-get liquidity-pool) amount))
    (ok true)
  )
)

(define-public (withdraw-liquidity (amount uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (>= (var-get liquidity-pool) amount) err-insufficient-funds)
    (try! (as-contract (stx-transfer? amount tx-sender contract-owner)))
    (var-set liquidity-pool (- (var-get liquidity-pool) amount))
    (ok true)
  )
)

;; Read-only functions

(define-read-only (get-loan-details (loan-id uint))
  (ok (map-get? loans loan-id))
)

(define-read-only (get-active-loan (borrower principal))
  (match (map-get? active-loans borrower)
    loan-id (ok (map-get? loans loan-id))
    (ok none)
  )
)

(define-read-only (get-max-borrowable (tier uint))
  (ok (get-max-loan-amount tier))
)

(define-read-only (get-tier-interest-rate (tier uint))
  (ok (get-interest-rate tier))
)

(define-read-only (calculate-loan-terms
  (amount uint)
  (tier uint)
  (term uint)
  )
  (ok {
    amount: amount,
    interest-rate: (get-interest-rate tier),
    monthly-payment: (calculate-monthly-payment amount (get-interest-rate tier) term),
    total-repayment: (calculate-total-repayment amount (get-interest-rate tier)),
    collateral-required: (calculate-collateral amount tier)
  })
)

(define-read-only (get-loan-history (borrower principal))
  (ok (map-get? user-loan-history borrower))
)

(define-read-only (get-liquidity-pool)
  (ok (var-get liquidity-pool))
)

(define-read-only (get-total-loans-issued)
  (ok (var-get total-loans-issued))
)

(define-read-only (get-total-volume)
  (ok (var-get total-volume))
)

(define-read-only (get-loan-count)
  (ok (var-get loan-nonce))
)

;; title: loan-issuance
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

