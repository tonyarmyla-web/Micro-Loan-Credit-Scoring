;; Repayment and Slashing Contract
;; Handles repayments, late fees, and collateral slashing rules

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u300))
(define-constant err-loan-not-found (err u301))
(define-constant err-unauthorized (err u302))
(define-constant err-invalid-amount (err u303))
(define-constant err-loan-not-active (err u304))
(define-constant err-overpayment (err u305))
(define-constant err-already-defaulted (err u306))
(define-constant err-grace-period-active (err u307))

;; Payment constants
(define-constant grace-period-blocks u144) ;; ~1 day
(define-constant late-fee-rate u500)        ;; 5% late fee
(define-constant default-threshold u3)      ;; 3 missed payments = default

;; Loan status
(define-constant status-active u1)
(define-constant status-completed u2)
(define-constant status-defaulted u3)
(define-constant status-liquidated u4)

;; Data maps
(define-map loan-repayments
  uint
  {
    borrower: principal,
    total-paid: uint,
    remaining-balance: uint,
    payments-made: uint,
    payments-missed: uint,
    last-payment-block: uint,
    next-due-block: uint,
    late-fees-accrued: uint,
    status: uint,
    collateral-held: uint
  }
)

(define-map payment-history
  { loan-id: uint, payment-number: uint }
  {
    amount: uint,
    timestamp: uint,
    late-fee: uint,
    was-late: bool
  }
)

(define-map liquidation-records
  uint
  {
    loan-id: uint,
    borrower: principal,
    collateral-slashed: uint,
    remaining-debt: uint,
    liquidation-block: uint
  }
)

;; Data variables
(define-data-var total-repayments uint u0)
(define-data-var total-defaults uint u0)
(define-data-var total-late-fees-collected uint u0)
(define-data-var liquidation-nonce uint u0)

;; Private functions

(define-private (calculate-late-fee (payment-amount uint))
  (/ (* payment-amount late-fee-rate) u10000)
)

(define-private (is-payment-late (due-block uint))
  (> stacks-block-height (+ due-block grace-period-blocks))
)

(define-private (calculate-blocks-per-payment)
  u4320  ;; ~30 days in blocks (assuming 10 min blocks)
)

;; Public functions - Loan initialization

(define-public (initialize-repayment-schedule
  (loan-id uint)
  (borrower principal)
  (total-amount uint)
  (collateral uint)
  )
  (begin
    (asserts! (is-none (map-get? loan-repayments loan-id)) err-loan-not-found)
    (map-set loan-repayments
      loan-id
      {
        borrower: borrower,
        total-paid: u0,
        remaining-balance: total-amount,
        payments-made: u0,
        payments-missed: u0,
        last-payment-block: stacks-block-height,
        next-due-block: (+ stacks-block-height (calculate-blocks-per-payment)),
        late-fees-accrued: u0,
        status: status-active,
        collateral-held: collateral
      }
    )
    (ok true)
  )
)

;; Public functions - Repayment

(define-public (make-repayment (loan-id uint) (amount uint))
  (let
    (
      (repayment-data (unwrap! (map-get? loan-repayments loan-id) err-loan-not-found))
      (borrower (get borrower repayment-data))
      (remaining (get remaining-balance repayment-data))
      (due-block (get next-due-block repayment-data))
      (is-late (is-payment-late due-block))
      (late-fee (if is-late (calculate-late-fee amount) u0))
      (total-payment (+ amount late-fee))
      (payment-num (+ (get payments-made repayment-data) u1))
    )
    ;; Validations
    (asserts! (is-eq tx-sender borrower) err-unauthorized)
    (asserts! (is-eq (get status repayment-data) status-active) err-loan-not-active)
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (<= amount remaining) err-overpayment)
    
    ;; Process payment
    (try! (stx-transfer? total-payment tx-sender (as-contract tx-sender)))
    
    ;; Record payment history
    (map-set payment-history
      { loan-id: loan-id, payment-number: payment-num }
      {
        amount: amount,
        timestamp: stacks-block-height,
        late-fee: late-fee,
        was-late: is-late
      }
    )
    
    ;; Update repayment data
    (let
      (
        (new-remaining (- remaining amount))
        (new-status (if (is-eq new-remaining u0) status-completed status-active))
      )
      (map-set loan-repayments
        loan-id
        (merge repayment-data {
          total-paid: (+ (get total-paid repayment-data) amount),
          remaining-balance: new-remaining,
          payments-made: payment-num,
          last-payment-block: stacks-block-height,
          next-due-block: (+ stacks-block-height (calculate-blocks-per-payment)),
          late-fees-accrued: (+ (get late-fees-accrued repayment-data) late-fee),
          status: new-status
        })
      )
      
      ;; Update statistics
      (var-set total-repayments (+ (var-get total-repayments) u1))
      (if (> late-fee u0)
        (var-set total-late-fees-collected (+ (var-get total-late-fees-collected) late-fee))
        true
      )
      
      ;; Return collateral if loan completed
      (if (is-eq new-status status-completed)
        (try! (as-contract (stx-transfer? (get collateral-held repayment-data) tx-sender borrower)))
        true
      )
      
      (ok new-remaining)
    )
  )
)

(define-public (make-partial-payment (loan-id uint) (amount uint))
  (let
    (
      (repayment-data (unwrap! (map-get? loan-repayments loan-id) err-loan-not-found))
      (borrower (get borrower repayment-data))
      (remaining (get remaining-balance repayment-data))
    )
    (asserts! (is-eq tx-sender borrower) err-unauthorized)
    (asserts! (is-eq (get status repayment-data) status-active) err-loan-not-active)
    (asserts! (and (> amount u0) (< amount remaining)) err-invalid-amount)
    
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    (map-set loan-repayments
      loan-id
      (merge repayment-data {
        total-paid: (+ (get total-paid repayment-data) amount),
        remaining-balance: (- remaining amount),
        last-payment-block: stacks-block-height
      })
    )
    
    (ok (- remaining amount))
  )
)

;; Public functions - Default and slashing

(define-public (mark-as-defaulted (loan-id uint))
  (let
    (
      (repayment-data (unwrap! (map-get? loan-repayments loan-id) err-loan-not-found))
      (due-block (get next-due-block repayment-data))
      (missed-payments (get payments-missed repayment-data))
    )
    (asserts! (is-eq (get status repayment-data) status-active) err-already-defaulted)
    (asserts! (>= missed-payments default-threshold) err-grace-period-active)
    (asserts! (> stacks-block-height (+ due-block grace-period-blocks)) err-grace-period-active)
    
    (map-set loan-repayments
      loan-id
      (merge repayment-data { status: status-defaulted })
    )
    
    (var-set total-defaults (+ (var-get total-defaults) u1))
    (ok true)
  )
)

(define-public (liquidate-collateral (loan-id uint))
  (let
    (
      (repayment-data (unwrap! (map-get? loan-repayments loan-id) err-loan-not-found))
      (collateral (get collateral-held repayment-data))
      (remaining-debt (get remaining-balance repayment-data))
      (liquidation-id (+ (var-get liquidation-nonce) u1))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (is-eq (get status repayment-data) status-defaulted) err-loan-not-active)
    
    ;; Slash collateral
    (try! (as-contract (stx-transfer? collateral tx-sender contract-owner)))
    
    ;; Record liquidation
    (map-set liquidation-records
      liquidation-id
      {
        loan-id: loan-id,
        borrower: (get borrower repayment-data),
        collateral-slashed: collateral,
        remaining-debt: remaining-debt,
        liquidation-block: stacks-block-height
      }
    )
    
    ;; Update loan status
    (map-set loan-repayments
      loan-id
      (merge repayment-data {
        status: status-liquidated,
        collateral-held: u0
      })
    )
    
    (var-set liquidation-nonce liquidation-id)
    (ok liquidation-id)
  )
)

;; Read-only functions

(define-read-only (get-repayment-status (loan-id uint))
  (ok (map-get? loan-repayments loan-id))
)

(define-read-only (get-payment-history (loan-id uint) (payment-num uint))
  (ok (map-get? payment-history { loan-id: loan-id, payment-number: payment-num }))
)

(define-read-only (is-loan-current (loan-id uint))
  (match (map-get? loan-repayments loan-id)
    repayment-data
    (ok (not (is-payment-late (get next-due-block repayment-data))))
    err-loan-not-found
  )
)

(define-read-only (get-next-payment-due (loan-id uint))
  (match (map-get? loan-repayments loan-id)
    repayment-data (ok (get next-due-block repayment-data))
    err-loan-not-found
  )
)

(define-read-only (get-total-late-fees (loan-id uint))
  (match (map-get? loan-repayments loan-id)
    repayment-data (ok (get late-fees-accrued repayment-data))
    err-loan-not-found
  )
)

(define-read-only (get-liquidation-record (liquidation-id uint))
  (ok (map-get? liquidation-records liquidation-id))
)

(define-read-only (get-total-repayments)
  (ok (var-get total-repayments))
)

(define-read-only (get-total-defaults)
  (ok (var-get total-defaults))
)

(define-read-only (get-total-late-fees-collected)
  (ok (var-get total-late-fees-collected))
)

;; title: repayment-and-slashing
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

