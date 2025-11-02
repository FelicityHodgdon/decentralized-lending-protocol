;; Lending Pool Contract
;; Manages liquidity pools for lending and borrowing with automated interest rates

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-insufficient-balance (err u103))
(define-constant err-insufficient-collateral (err u104))
(define-constant err-invalid-amount (err u105))
(define-constant err-liquidation-not-allowed (err u106))
(define-constant err-loan-not-active (err u107))
(define-constant err-transfer-failed (err u108))
(define-constant err-already-exists (err u109))

;; Collateralization ratios (in basis points, 10000 = 100%)
(define-constant min-collateral-ratio u15000) ;; 150%
(define-constant liquidation-threshold u12500) ;; 125%
(define-constant liquidation-bonus u10500) ;; 105% (5% bonus for liquidators)

;; Interest rate parameters (annual rates in basis points)
(define-constant base-rate u200) ;; 2%
(define-constant optimal-utilization u8000) ;; 80%
(define-constant slope-1 u400) ;; 4% below optimal
(define-constant slope-2 u6000) ;; 60% above optimal

;; Data Variables
(define-data-var total-deposits uint u0)
(define-data-var total-borrows uint u0)
(define-data-var loan-nonce uint u0)

;; Data Maps

;; Lender deposits
(define-map deposits
  principal
  {
    amount: uint,
    shares: uint,
    last-interaction: uint
  }
)

;; Borrower loans
(define-map loans
  uint
  {
    borrower: principal,
    collateral-amount: uint,
    borrowed-amount: uint,
    interest-rate: uint,
    start-block: uint,
    last-update: uint,
    is-active: bool
  }
)

;; User loan IDs
(define-map user-loans
  { user: principal, index: uint }
  { loan-id: uint }
)

;; User loan counts
(define-map user-loan-count
  principal
  { count: uint }
)

;; Pool state
(define-map pool-state
  { pool-id: uint }
  {
    total-liquidity: uint,
    total-borrowed: uint,
    utilization-rate: uint,
    current-interest-rate: uint,
    last-update: uint
  }
)

;; Interest accrued
(define-map accrued-interest
  uint
  { amount: uint }
)

;; Read-only functions

;; Get deposit information
(define-read-only (get-deposit (user principal))
  (ok (map-get? deposits user))
)

;; Get loan information
(define-read-only (get-loan (loan-id uint))
  (ok (map-get? loans loan-id))
)

;; Get pool state
(define-read-only (get-pool-state)
  (ok (map-get? pool-state { pool-id: u0 }))
)

;; Calculate current utilization rate
(define-read-only (get-utilization-rate)
  (let
    (
      (total-deposit-amount (var-get total-deposits))
      (total-borrow-amount (var-get total-borrows))
    )
    (if (is-eq total-deposit-amount u0)
      (ok u0)
      (ok (/ (* total-borrow-amount u10000) total-deposit-amount))
    )
  )
)

;; Calculate current interest rate based on utilization
(define-read-only (calculate-interest-rate (utilization uint))
  (if (<= utilization optimal-utilization)
    ;; Below optimal: base + (utilization * slope1 / optimal)
    (ok (+ base-rate (/ (* utilization slope-1) optimal-utilization)))
    ;; Above optimal: base + slope1 + ((utilization - optimal) * slope2 / (10000 - optimal))
    (ok (+ (+ base-rate slope-1)
           (/ (* (- utilization optimal-utilization) slope-2)
              (- u10000 optimal-utilization))))
  )
)

;; Calculate collateral ratio
(define-read-only (get-collateral-ratio (loan-id uint))
  (match (map-get? loans loan-id)
    loan
      (if (is-eq (get borrowed-amount loan) u0)
        (ok u0)
        (ok (/ (* (get collateral-amount loan) u10000) (get borrowed-amount loan))))
    (err err-not-found)
  )
)

;; Check if loan can be liquidated
(define-read-only (can-liquidate (loan-id uint))
  (let
    (
      (ratio (unwrap! (get-collateral-ratio loan-id) (err err-not-found)))
    )
    (ok (< ratio liquidation-threshold))
  )
)

;; Get user loan count
(define-read-only (get-user-loan-count (user principal))
  (match (map-get? user-loan-count user)
    record (ok (get count record))
    (ok u0)
  )
)

;; Get total value locked (TVL)
(define-read-only (get-tvl)
  (ok (var-get total-deposits))
)

;; Calculate accrued interest for a loan
(define-read-only (calculate-loan-interest (loan-id uint))
  (match (map-get? loans loan-id)
    loan
      (let
        (
          (blocks-elapsed (- stacks-block-height (get last-update loan)))
          (annual-rate (get interest-rate loan))
          ;; Assuming ~52560 blocks per year (10 min blocks)
          (interest (/ (* (* (get borrowed-amount loan) annual-rate) blocks-elapsed) (* u10000 u52560)))
        )
        (ok interest)
      )
    (err err-not-found)
  )
)

;; Public functions

;; Initialize pool
(define-public (initialize-pool)
  (begin
    (asserts! (is-eq tx-sender contract-owner) (err err-owner-only))
    (asserts! (is-none (map-get? pool-state { pool-id: u0 })) (err err-already-exists))
    
    (map-set pool-state { pool-id: u0 } {
      total-liquidity: u0,
      total-borrowed: u0,
      utilization-rate: u0,
      current-interest-rate: base-rate,
      last-update: stacks-block-height
    })
    (ok true)
  )
)

;; Deposit funds to earn interest
(define-public (deposit (amount uint))
  (let
    (
      (depositor tx-sender)
      (current-deposit (default-to { amount: u0, shares: u0, last-interaction: u0 } (map-get? deposits depositor)))
      (new-amount (+ (get amount current-deposit) amount))
    )
    (asserts! (> amount u0) (err err-invalid-amount))
    
    ;; Transfer funds to contract
    (unwrap! (stx-transfer? amount depositor (as-contract tx-sender)) (err err-transfer-failed))
    
    ;; Update deposit
    (map-set deposits depositor {
      amount: new-amount,
      shares: new-amount, ;; Simplified: 1:1 shares for now
      last-interaction: stacks-block-height
    })
    
    ;; Update total deposits
    (var-set total-deposits (+ (var-get total-deposits) amount))
    
    ;; Update pool state
    (try! (update-pool-state))
    
    (ok true)
  )
)

;; Withdraw deposited funds
(define-public (withdraw (amount uint))
  (let
    (
      (depositor tx-sender)
      (deposit-info (unwrap! (map-get? deposits depositor) (err err-not-found)))
      (available (get amount deposit-info))
    )
    (asserts! (> amount u0) (err err-invalid-amount))
    (asserts! (<= amount available) (err err-insufficient-balance))
    (asserts! (<= amount (- (var-get total-deposits) (var-get total-borrows))) (err err-insufficient-balance))
    
    ;; Transfer funds back to depositor
    (unwrap! (as-contract (stx-transfer? amount tx-sender depositor)) (err err-transfer-failed))
    
    ;; Update deposit
    (map-set deposits depositor {
      amount: (- available amount),
      shares: (- (get shares deposit-info) amount),
      last-interaction: stacks-block-height
    })
    
    ;; Update total deposits
    (var-set total-deposits (- (var-get total-deposits) amount))
    
    ;; Update pool state
    (try! (update-pool-state))
    
    (ok true)
  )
)

;; Borrow with collateral
(define-public (borrow (collateral-amount uint) (borrow-amount uint))
  (let
    (
      (borrower tx-sender)
      (loan-id (var-get loan-nonce))
      (utilization (unwrap! (get-utilization-rate) (err err-invalid-amount)))
      (interest-rate (unwrap! (calculate-interest-rate utilization) (err err-invalid-amount)))
      (collateral-ratio (/ (* collateral-amount u10000) borrow-amount))
    )
    (asserts! (> collateral-amount u0) (err err-invalid-amount))
    (asserts! (> borrow-amount u0) (err err-invalid-amount))
    (asserts! (>= collateral-ratio min-collateral-ratio) (err err-insufficient-collateral))
    (asserts! (<= borrow-amount (- (var-get total-deposits) (var-get total-borrows))) (err err-insufficient-balance))
    
    ;; Transfer collateral to contract
    (unwrap! (stx-transfer? collateral-amount borrower (as-contract tx-sender)) (err err-transfer-failed))
    
    ;; Create loan
    (map-set loans loan-id {
      borrower: borrower,
      collateral-amount: collateral-amount,
      borrowed-amount: borrow-amount,
      interest-rate: interest-rate,
      start-block: stacks-block-height,
      last-update: stacks-block-height,
      is-active: true
    })
    
    ;; Track user loans
    (let ((loan-count (default-to { count: u0 } (map-get? user-loan-count borrower))))
      (map-set user-loans { user: borrower, index: (get count loan-count) } { loan-id: loan-id })
      (map-set user-loan-count borrower { count: (+ (get count loan-count) u1) })
    )
    
    ;; Transfer borrowed funds to borrower
    (unwrap! (as-contract (stx-transfer? borrow-amount tx-sender borrower)) (err err-transfer-failed))
    
    ;; Update total borrows
    (var-set total-borrows (+ (var-get total-borrows) borrow-amount))
    (var-set loan-nonce (+ loan-id u1))
    
    ;; Update pool state
    (try! (update-pool-state))
    
    (ok loan-id)
  )
)

;; Repay loan
(define-public (repay-loan (loan-id uint))
  (let
    (
      (loan (unwrap! (map-get? loans loan-id) (err err-not-found)))
      (interest (unwrap! (calculate-loan-interest loan-id) (err err-not-found)))
      (total-repayment (+ (get borrowed-amount loan) interest))
    )
    (asserts! (get is-active loan) (err err-loan-not-active))
    (asserts! (is-eq tx-sender (get borrower loan)) (err err-unauthorized))
    
    ;; Transfer repayment to contract
    (unwrap! (stx-transfer? total-repayment tx-sender (as-contract tx-sender)) (err err-transfer-failed))
    
    ;; Return collateral to borrower
    (unwrap! (as-contract (stx-transfer? (get collateral-amount loan) tx-sender (get borrower loan))) (err err-transfer-failed))
    
    ;; Update loan status
    (map-set loans loan-id (merge loan {
      is-active: false
    }))
    
    ;; Update total borrows
    (var-set total-borrows (- (var-get total-borrows) (get borrowed-amount loan)))
    
    ;; Distribute interest to pool
    (var-set total-deposits (+ (var-get total-deposits) interest))
    
    ;; Update pool state
    (try! (update-pool-state))
    
    (ok true)
  )
)

;; Liquidate undercollateralized loan
(define-public (liquidate-loan (loan-id uint))
  (let
    (
      (loan (unwrap! (map-get? loans loan-id) (err err-not-found)))
      (can-liquidate-result (unwrap! (can-liquidate loan-id) (err err-not-found)))
      (liquidator tx-sender)
      (interest (unwrap! (calculate-loan-interest loan-id) (err err-not-found)))
      (total-debt (+ (get borrowed-amount loan) interest))
      (liquidation-amount (/ (* total-debt liquidation-bonus) u10000))
    )
    (asserts! (get is-active loan) (err err-loan-not-active))
    (asserts! can-liquidate-result (err err-liquidation-not-allowed))
    
    ;; Liquidator pays off debt
    (unwrap! (stx-transfer? total-debt liquidator (as-contract tx-sender)) (err err-transfer-failed))
    
    ;; Liquidator receives collateral with bonus
    (unwrap! (as-contract (stx-transfer? 
      (if (> liquidation-amount (get collateral-amount loan))
        (get collateral-amount loan)
        liquidation-amount)
      tx-sender liquidator)) (err err-transfer-failed))
    
    ;; Update loan status
    (map-set loans loan-id (merge loan {
      is-active: false
    }))
    
    ;; Update total borrows
    (var-set total-borrows (- (var-get total-borrows) (get borrowed-amount loan)))
    
    ;; Update pool state
    (try! (update-pool-state))
    
    (ok true)
  )
)

;; Update pool state (internal function)
(define-private (update-pool-state)
  (let
    (
      (utilization (unwrap! (get-utilization-rate) (err err-invalid-amount)))
      (new-rate (unwrap! (calculate-interest-rate utilization) (err err-invalid-amount)))
    )
    (map-set pool-state { pool-id: u0 } {
      total-liquidity: (var-get total-deposits),
      total-borrowed: (var-get total-borrows),
      utilization-rate: utilization,
      current-interest-rate: new-rate,
      last-update: stacks-block-height
    })
    (ok true)
  )
)

;; title: lending-pool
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

