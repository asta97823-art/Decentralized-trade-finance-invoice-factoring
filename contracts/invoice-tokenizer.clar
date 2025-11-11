;; title: invoice-tokenizer
;; version: 1.0.0
;; summary: Tokenizes verified invoices for fractional factoring by investors
;; description: Manages invoice tokenization, fractional ownership, payment tracking, and automated distribution of proceeds to token holders

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-unauthorized (err u103))
(define-constant err-insufficient-balance (err u104))
(define-constant err-invoice-not-active (err u105))
(define-constant err-invoice-already-paid (err u106))
(define-constant err-invalid-amount (err u107))
(define-constant err-invalid-percentage (err u108))
(define-constant err-no-tokens (err u109))
(define-constant err-already-distributed (err u110))

;; Status constants
(define-constant status-active u1)
(define-constant status-funded u2)
(define-constant status-paid u3)
(define-constant status-distributed u4)

;; data vars
(define-data-var invoice-nonce uint u0)
(define-data-var total-invoices-value uint u0)
(define-data-var platform-fee-percentage uint u250) ;; 2.5% (basis points)

;; data maps
(define-map invoices
  { invoice-id: uint }
  {
    issuer: principal,
    debtor: principal,
    amount: uint,
    due-date: uint,
    status: uint,
    total-tokens: uint,
    tokens-sold: uint,
    token-price: uint,
    payment-received: uint,
    created-at: uint
  }
)

(define-map invoice-tokens
  { invoice-id: uint, investor: principal }
  { balance: uint }
)

(define-map investor-portfolios
  { investor: principal }
  { total-invested: uint, total-invoices: uint, total-returns: uint }
)

(define-map payment-distributions
  { invoice-id: uint }
  { distributed: bool, distribution-date: uint }
)

;; public functions

;; Create a new tokenized invoice
(define-public (create-invoice (debtor principal) (amount uint) (due-date uint) (total-tokens uint) (token-price uint))
  (let
    (
      (invoice-id (+ (var-get invoice-nonce) u1))
      (issuer tx-sender)
    )
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (> total-tokens u0) err-invalid-amount)
    (asserts! (> token-price u0) err-invalid-amount)
    (asserts! (> due-date burn-block-height) err-invalid-amount)
    
    (map-set invoices
      { invoice-id: invoice-id }
      {
        issuer: issuer,
        debtor: debtor,
        amount: amount,
        due-date: due-date,
        status: status-active,
        total-tokens: total-tokens,
        tokens-sold: u0,
        token-price: token-price,
        payment-received: u0,
        created-at: burn-block-height
      }
    )
    
    (var-set invoice-nonce invoice-id)
    (var-set total-invoices-value (+ (var-get total-invoices-value) amount))
    (ok invoice-id)
  )
)

;; Investor purchases invoice tokens
(define-public (purchase-tokens (invoice-id uint) (token-amount uint))
  (let
    (
      (invoice (unwrap! (map-get? invoices { invoice-id: invoice-id }) err-not-found))
      (investor tx-sender)
      (total-cost (* token-amount (get token-price invoice)))
      (current-balance (default-to u0 (get balance (map-get? invoice-tokens { invoice-id: invoice-id, investor: investor }))))
      (investor-portfolio (default-to { total-invested: u0, total-invoices: u0, total-returns: u0 } 
                           (map-get? investor-portfolios { investor: investor })))
    )
    (asserts! (is-eq (get status invoice) status-active) err-invoice-not-active)
    (asserts! (> token-amount u0) err-invalid-amount)
    (asserts! (<= (+ (get tokens-sold invoice) token-amount) (get total-tokens invoice)) err-insufficient-balance)
    
    ;; Transfer payment from investor
    (try! (stx-transfer? total-cost investor (get issuer invoice)))
    
    ;; Update token balance
    (map-set invoice-tokens
      { invoice-id: invoice-id, investor: investor }
      { balance: (+ current-balance token-amount) }
    )
    
    ;; Update invoice
    (map-set invoices
      { invoice-id: invoice-id }
      (merge invoice { 
        tokens-sold: (+ (get tokens-sold invoice) token-amount),
        status: (if (is-eq (+ (get tokens-sold invoice) token-amount) (get total-tokens invoice)) 
                    status-funded 
                    (get status invoice))
      })
    )
    
    ;; Update investor portfolio
    (map-set investor-portfolios
      { investor: investor }
      {
        total-invested: (+ (get total-invested investor-portfolio) total-cost),
        total-invoices: (if (is-eq current-balance u0) 
                            (+ (get total-invoices investor-portfolio) u1)
                            (get total-invoices investor-portfolio)),
        total-returns: (get total-returns investor-portfolio)
      }
    )
    
    (ok true)
  )
)

;; Record invoice payment from debtor
(define-public (record-payment (invoice-id uint) (amount uint))
  (let
    (
      (invoice (unwrap! (map-get? invoices { invoice-id: invoice-id }) err-not-found))
    )
    (asserts! (is-eq tx-sender (get debtor invoice)) err-unauthorized)
    (asserts! (or (is-eq (get status invoice) status-active) 
                  (is-eq (get status invoice) status-funded)) err-invoice-already-paid)
    (asserts! (> amount u0) err-invalid-amount)
    
    ;; Update invoice with payment
    (map-set invoices
      { invoice-id: invoice-id }
      (merge invoice { 
        payment-received: (+ (get payment-received invoice) amount),
        status: (if (>= (+ (get payment-received invoice) amount) (get amount invoice))
                    status-paid
                    (get status invoice))
      })
    )
    
    (ok true)
  )
)

;; Distribute proceeds to token holders
(define-public (distribute-proceeds (invoice-id uint) (investor principal))
  (let
    (
      (invoice (unwrap! (map-get? invoices { invoice-id: invoice-id }) err-not-found))
      (token-balance (get balance (unwrap! (map-get? invoice-tokens { invoice-id: invoice-id, investor: investor }) err-no-tokens)))
      (investor-portfolio (unwrap! (map-get? investor-portfolios { investor: investor }) err-not-found))
      (distribution (default-to { distributed: false, distribution-date: u0 } 
                     (map-get? payment-distributions { invoice-id: invoice-id })))
      (ownership-percentage (/ (* token-balance u10000) (get total-tokens invoice)))
      (gross-distribution (/ (* (get payment-received invoice) ownership-percentage) u10000))
      (platform-fee (/ (* gross-distribution (var-get platform-fee-percentage)) u10000))
      (net-distribution (- gross-distribution platform-fee))
    )
    (asserts! (is-eq (get status invoice) status-paid) err-invoice-not-active)
    (asserts! (> token-balance u0) err-no-tokens)
    (asserts! (> (get payment-received invoice) u0) err-invalid-amount)
    
    ;; Transfer proceeds to investor
    (try! (as-contract (stx-transfer? net-distribution tx-sender investor)))
    
    ;; Update distribution record
    (map-set payment-distributions
      { invoice-id: invoice-id }
      { distributed: true, distribution-date: burn-block-height }
    )
    
    ;; Update investor portfolio
    (map-set investor-portfolios
      { investor: investor }
      (merge investor-portfolio {
        total-returns: (+ (get total-returns investor-portfolio) net-distribution)
      })
    )
    
    ;; Clear investor tokens
    (map-delete invoice-tokens { invoice-id: invoice-id, investor: investor })
    
    (ok net-distribution)
  )
)

;; Update platform fee (owner only)
(define-public (update-platform-fee (new-fee uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-fee u1000) err-invalid-percentage) ;; Max 10%
    (var-set platform-fee-percentage new-fee)
    (ok true)
  )
)

;; read only functions

;; Get invoice details
(define-read-only (get-invoice (invoice-id uint))
  (map-get? invoices { invoice-id: invoice-id })
)

;; Get investor token balance for an invoice
(define-read-only (get-token-balance (invoice-id uint) (investor principal))
  (default-to u0 (get balance (map-get? invoice-tokens { invoice-id: invoice-id, investor: investor })))
)

;; Get investor portfolio
(define-read-only (get-investor-portfolio (investor principal))
  (map-get? investor-portfolios { investor: investor })
)

;; Get distribution status
(define-read-only (get-distribution-status (invoice-id uint))
  (map-get? payment-distributions { invoice-id: invoice-id })
)

;; Calculate investor's share of proceeds
(define-read-only (calculate-proceeds (invoice-id uint) (investor principal))
  (let
    (
      (invoice (unwrap! (map-get? invoices { invoice-id: invoice-id }) err-not-found))
      (token-balance (get balance (unwrap! (map-get? invoice-tokens { invoice-id: invoice-id, investor: investor }) err-no-tokens)))
      (ownership-percentage (/ (* token-balance u10000) (get total-tokens invoice)))
      (gross-distribution (/ (* (get payment-received invoice) ownership-percentage) u10000))
      (platform-fee (/ (* gross-distribution (var-get platform-fee-percentage)) u10000))
      (net-distribution (- gross-distribution platform-fee))
    )
    (ok { gross: gross-distribution, fee: platform-fee, net: net-distribution })
  )
)

;; Get platform statistics
(define-read-only (get-platform-stats)
  {
    total-invoices: (var-get invoice-nonce),
    total-value: (var-get total-invoices-value),
    platform-fee: (var-get platform-fee-percentage)
  }
)

;; Get current invoice nonce
(define-read-only (get-invoice-nonce)
  (var-get invoice-nonce)
)

