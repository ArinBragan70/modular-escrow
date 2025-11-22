;; title: escrow-verifier
;; version: 1.0.0
;; summary: Verifies claims and signatures related to escrow transactions
;; description: This contract provides verification mechanisms for escrow operations,
;;              including signature verification, claim validation, and authorization checks.

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-unauthorized (err u103))
(define-constant err-invalid-signature (err u104))
(define-constant err-expired (err u105))
(define-constant err-insufficient-amount (err u106))
(define-constant err-invalid-status (err u107))
(define-constant err-not-arbiter (err u108))
(define-constant err-not-participant (err u109))
(define-constant err-already-released (err u110))
(define-constant err-already-refunded (err u111))

;; Escrow status constants
(define-constant status-pending u1)
(define-constant status-active u2)
(define-constant status-completed u3)
(define-constant status-refunded u4)
(define-constant status-disputed u5)

;; Data Variables
(define-data-var escrow-nonce uint u0)
(define-data-var platform-fee-percentage uint u100) ;; 1% = 100 basis points
(define-data-var minimum-escrow-amount uint u1000000) ;; 1 STX minimum

;; Data Maps
(define-map escrows
  uint
  {
    creator: principal,
    beneficiary: principal,
    arbiter: (optional principal),
    amount: uint,
    status: uint,
    created-at: uint,
    expires-at: uint,
    description: (string-ascii 256),
    released: bool,
    refunded: bool
  }
)

(define-map authorized-verifiers principal bool)

(define-map escrow-signatures
  { escrow-id: uint, signer: principal }
  { signature-hash: (buff 32), signed-at: uint }
)

(define-map claim-verifications
  uint
  {
    verified-by: principal,
    verified-at: uint,
    claim-hash: (buff 32),
    is-valid: bool
  }
)

(define-map participant-approvals
  { escrow-id: uint, participant: principal }
  { approved: bool, approved-at: uint }
)

;; Authorization Functions
(define-public (add-verifier (verifier principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set authorized-verifiers verifier true))
  )
)

(define-public (remove-verifier (verifier principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-delete authorized-verifiers verifier))
  )
)

(define-read-only (is-authorized-verifier (verifier principal))
  (default-to false (map-get? authorized-verifiers verifier))
)

;; Escrow Creation
(define-public (create-escrow
  (beneficiary principal)
  (arbiter (optional principal))
  (amount uint)
  (duration uint)
  (description (string-ascii 256))
)
  (let
    (
      (escrow-id (var-get escrow-nonce))
      (expires-at (+ stacks-block-height duration))
    )
    (asserts! (>= amount (var-get minimum-escrow-amount)) err-insufficient-amount)
    (asserts! (not (is-eq tx-sender beneficiary)) err-unauthorized)
    
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    (map-set escrows escrow-id
      {
        creator: tx-sender,
        beneficiary: beneficiary,
        arbiter: arbiter,
        amount: amount,
        status: status-active,
        created-at: stacks-block-height,
        expires-at: expires-at,
        description: description,
        released: false,
        refunded: false
      }
    )
    
    (var-set escrow-nonce (+ escrow-id u1))
    (ok escrow-id)
  )
)

;; Signature Verification
(define-public (submit-signature
  (escrow-id uint)
  (signature-hash (buff 32))
)
  (let
    (
      (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
    )
    (asserts! (or
      (is-eq tx-sender (get creator escrow))
      (is-eq tx-sender (get beneficiary escrow))
      (is-some (get arbiter escrow))
    ) err-not-participant)
    
    (ok (map-set escrow-signatures
      { escrow-id: escrow-id, signer: tx-sender }
      { signature-hash: signature-hash, signed-at: stacks-block-height }
    ))
  )
)

(define-read-only (verify-signature
  (escrow-id uint)
  (signer principal)
  (signature-hash (buff 32))
)
  (match (map-get? escrow-signatures { escrow-id: escrow-id, signer: signer })
    signature-data (is-eq (get signature-hash signature-data) signature-hash)
    false
  )
)

;; Claim Verification
(define-public (verify-claim
  (escrow-id uint)
  (claim-hash (buff 32))
)
  (let
    (
      (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
    )
    (asserts! (is-authorized-verifier tx-sender) err-unauthorized)
    (asserts! (is-eq (get status escrow) status-active) err-invalid-status)
    
    (ok (map-set claim-verifications escrow-id
      {
        verified-by: tx-sender,
        verified-at: stacks-block-height,
        claim-hash: claim-hash,
        is-valid: true
      }
    ))
  )
)

(define-read-only (get-claim-verification (escrow-id uint))
  (map-get? claim-verifications escrow-id)
)

;; Approval System
(define-public (approve-release (escrow-id uint))
  (let
    (
      (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
    )
    (asserts! (or
      (is-eq tx-sender (get creator escrow))
      (is-eq tx-sender (get beneficiary escrow))
      (match (get arbiter escrow) arbiter-principal (is-eq tx-sender arbiter-principal) false)
    ) err-not-participant)
    
    (ok (map-set participant-approvals
      { escrow-id: escrow-id, participant: tx-sender }
      { approved: true, approved-at: stacks-block-height }
    ))
  )
)

(define-read-only (has-approved (escrow-id uint) (participant principal))
  (match (map-get? participant-approvals { escrow-id: escrow-id, participant: participant })
    approval-data (get approved approval-data)
    false
  )
)

;; Release Escrow
(define-public (release-escrow (escrow-id uint))
  (let
    (
      (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
      (amount (get amount escrow))
      (beneficiary (get beneficiary escrow))
    )
    (asserts! (is-eq (get status escrow) status-active) err-invalid-status)
    (asserts! (not (get released escrow)) err-already-released)
    (asserts! (has-approved escrow-id (get creator escrow)) err-unauthorized)
    
    (try! (as-contract (stx-transfer? amount tx-sender beneficiary)))
    
    (ok (map-set escrows escrow-id
      (merge escrow { status: status-completed, released: true })
    ))
  )
)

;; Refund Escrow
(define-public (refund-escrow (escrow-id uint))
  (let
    (
      (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
      (amount (get amount escrow))
      (creator (get creator escrow))
    )
    (asserts! (is-eq (get status escrow) status-active) err-invalid-status)
    (asserts! (not (get refunded escrow)) err-already-refunded)
    (asserts! (or
      (> stacks-block-height (get expires-at escrow))
      (has-approved escrow-id (get beneficiary escrow))
    ) err-unauthorized)
    
    (try! (as-contract (stx-transfer? amount tx-sender creator)))
    
    (ok (map-set escrows escrow-id
      (merge escrow { status: status-refunded, refunded: true })
    ))
  )
)

;; Dispute Resolution
(define-public (raise-dispute (escrow-id uint))
  (let
    (
      (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
    )
    (asserts! (is-eq (get status escrow) status-active) err-invalid-status)
    (asserts! (or
      (is-eq tx-sender (get creator escrow))
      (is-eq tx-sender (get beneficiary escrow))
    ) err-not-participant)
    (asserts! (is-some (get arbiter escrow)) err-not-arbiter)
    
    (ok (map-set escrows escrow-id
      (merge escrow { status: status-disputed })
    ))
  )
)

(define-public (resolve-dispute (escrow-id uint) (release-to-beneficiary bool))
  (let
    (
      (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
      (arbiter (unwrap! (get arbiter escrow) err-not-arbiter))
      (amount (get amount escrow))
    )
    (asserts! (is-eq tx-sender arbiter) err-not-arbiter)
    (asserts! (is-eq (get status escrow) status-disputed) err-invalid-status)
    
    (if release-to-beneficiary
      (begin
        (try! (as-contract (stx-transfer? amount tx-sender (get beneficiary escrow))))
        (ok (map-set escrows escrow-id
          (merge escrow { status: status-completed, released: true })
        ))
      )
      (begin
        (try! (as-contract (stx-transfer? amount tx-sender (get creator escrow))))
        (ok (map-set escrows escrow-id
          (merge escrow { status: status-refunded, refunded: true })
        ))
      )
    )
  )
)

;; Read-Only Functions
(define-read-only (get-escrow (escrow-id uint))
  (map-get? escrows escrow-id)
)

(define-read-only (get-escrow-status (escrow-id uint))
  (match (map-get? escrows escrow-id)
    escrow (ok (get status escrow))
    err-not-found
  )
)

(define-read-only (is-escrow-expired (escrow-id uint))
  (match (map-get? escrows escrow-id)
    escrow (ok (> stacks-block-height (get expires-at escrow)))
    err-not-found
  )
)

(define-read-only (get-current-nonce)
  (ok (var-get escrow-nonce))
)

(define-read-only (get-platform-fee-percentage)
  (ok (var-get platform-fee-percentage))
)

(define-read-only (get-minimum-escrow-amount)
  (ok (var-get minimum-escrow-amount))
)

;; Administrative Functions
(define-public (set-platform-fee (new-fee uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-fee u1000) err-unauthorized) ;; Max 10%
    (ok (var-set platform-fee-percentage new-fee))
  )
)

(define-public (set-minimum-amount (new-minimum uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (var-set minimum-escrow-amount new-minimum))
  )
)

