;; water-management
;; Tracks water usage per household, enforces quotas, calculates billing, and manages conservation incentives

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-registered (err u102))
(define-constant err-invalid-amount (err u103))
(define-constant err-not-authorized (err u104))
(define-constant err-quota-exceeded (err u105))
(define-constant err-invalid-quota (err u106))
(define-constant err-meter-not-authorized (err u107))
(define-constant err-billing-period-active (err u108))

;; Account status constants
(define-constant status-active u1)
(define-constant status-restricted u2)
(define-constant status-suspended u3)

;; Pricing tier constants (multipliers in basis points, 100 = 1x)
(define-constant tier-1-rate u100)   ;; 0-80%: 1.0x rate
(define-constant tier-2-rate u100)   ;; 80-100%: 1.0x rate
(define-constant tier-3-rate u150)   ;; 100-120%: 1.5x rate
(define-constant tier-4-rate u200)   ;; 120%+: 2.0x rate

;; Data Variables
(define-data-var base-rate-per-liter uint u10)
(define-data-var conservation-reward-rate uint u5)
(define-data-var billing-period-blocks uint u4320) ;; ~30 days
(define-data-var total-households uint u0)
(define-data-var total-water-saved uint u0)

;; Data Maps
(define-map households
    principal
    {
        meter-id: (string-ascii 50),
        monthly-quota: uint,
        current-usage: uint,
        previous-period-usage: uint,
        total-lifetime-usage: uint,
        status: uint,
        registered-at: uint,
        last-billing-period: uint,
        conservation-tokens: uint
    }
)

(define-map usage-records
    {household: principal, period: uint}
    {
        usage: uint,
        quota: uint,
        billing-amount: uint,
        rewards-earned: uint,
        recorded-at: uint
    }
)

(define-map authorized-meters
    principal
    {
        meter-operator: (string-ascii 50),
        active: bool,
        total-updates: uint
    }
)

(define-map billing-periods
    uint
    {
        start-block: uint,
        end-block: uint,
        total-usage: uint,
        total-households-billed: uint
    }
)

;; Private Functions

(define-private (calculate-tier-rate (usage uint) (quota uint))
    (let
        (
            (usage-percentage (if (> quota u0) (/ (* usage u100) quota) u0))
        )
        (if (<= usage-percentage u80)
            tier-1-rate
            (if (<= usage-percentage u100)
                tier-2-rate
                (if (<= usage-percentage u120)
                    tier-3-rate
                    tier-4-rate
                )
            )
        )
    )
)

(define-private (calculate-billing (usage uint) (quota uint))
    (let
        (
            (tier-multiplier (calculate-tier-rate usage quota))
            (base-cost (* usage (var-get base-rate-per-liter)))
        )
        (/ (* base-cost tier-multiplier) u100)
    )
)

(define-private (calculate-conservation-reward (usage uint) (quota uint))
    (if (< usage (/ (* quota u80) u100))
        (let
            (
                (water-saved (- (/ (* quota u80) u100) usage))
            )
            (* water-saved (var-get conservation-reward-rate))
        )
        u0
    )
)

;; Public Functions

;; Register household with water quota
(define-public (register-household (meter-id (string-ascii 50)) (monthly-quota uint))
    (begin
        (asserts! (is-none (map-get? households tx-sender)) err-already-registered)
        (asserts! (> monthly-quota u0) err-invalid-quota)
        
        (map-set households tx-sender {
            meter-id: meter-id,
            monthly-quota: monthly-quota,
            current-usage: u0,
            previous-period-usage: u0,
            total-lifetime-usage: u0,
            status: status-active,
            registered-at: block-height,
            last-billing-period: u0,
            conservation-tokens: u0
        })
        
        (var-set total-households (+ (var-get total-households) u1))
        (ok true)
    )
)

;; Authorize smart meter to report usage
(define-public (authorize-meter (meter principal) (operator-name (string-ascii 50)))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (ok (map-set authorized-meters meter {
            meter-operator: operator-name,
            active: true,
            total-updates: u0
        }))
    )
)

;; Report water usage (called by authorized meter)
(define-public (report-usage (household principal) (liters uint))
    (let
        (
            (meter (unwrap! (map-get? authorized-meters tx-sender) err-meter-not-authorized))
            (household-data (unwrap! (map-get? households household) err-not-found))
        )
        (asserts! (get active meter) err-not-authorized)
        (asserts! (is-eq (get status household-data) status-active) err-not-authorized)
        
        (let
            (
                (new-usage (+ (get current-usage household-data) liters))
                (new-status (if (> new-usage (get monthly-quota household-data))
                    status-restricted
                    status-active
                ))
            )
            (map-set households household (merge household-data {
                current-usage: new-usage,
                total-lifetime-usage: (+ (get total-lifetime-usage household-data) liters),
                status: new-status
            }))
            
            (map-set authorized-meters tx-sender (merge meter {
                total-updates: (+ (get total-updates meter) u1)
            }))
            
            (ok true)
        )
    )
)

;; Process billing for household
(define-public (process-billing (household principal))
    (let
        (
            (household-data (unwrap! (map-get? households household) err-not-found))
            (usage (get current-usage household-data))
            (quota (get monthly-quota household-data))
            (billing-amount (calculate-billing usage quota))
            (rewards (calculate-conservation-reward usage quota))
        )
        (try! (stx-transfer? billing-amount household (as-contract tx-sender)))
        
        (map-set usage-records 
            {household: household, period: (get last-billing-period household-data)}
            {
                usage: usage,
                quota: quota,
                billing-amount: billing-amount,
                rewards-earned: rewards,
                recorded-at: block-height
            }
        )
        
        (map-set households household (merge household-data {
            previous-period-usage: usage,
            current-usage: u0,
            last-billing-period: (+ (get last-billing-period household-data) u1),
            conservation-tokens: (+ (get conservation-tokens household-data) rewards)
        }))
        
        (if (< usage (/ (* quota u80) u100))
            (var-set total-water-saved (+ (var-get total-water-saved) (- (/ (* quota u80) u100) usage)))
            true
        )
        
        (ok billing-amount)
    )
)

;; Update household quota
(define-public (update-quota (household principal) (new-quota uint))
    (let
        (
            (household-data (unwrap! (map-get? households household) err-not-found))
        )
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (> new-quota u0) err-invalid-quota)
        
        (ok (map-set households household (merge household-data {
            monthly-quota: new-quota
        })))
    )
)

;; Update household status
(define-public (update-household-status (household principal) (new-status uint))
    (let
        (
            (household-data (unwrap! (map-get? households household) err-not-found))
        )
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (or (is-eq new-status status-active)
                     (or (is-eq new-status status-restricted)
                         (is-eq new-status status-suspended))) err-invalid-amount)
        
        (ok (map-set households household (merge household-data {
            status: new-status
        })))
    )
)

;; Redeem conservation tokens for STX
(define-public (redeem-conservation-tokens (amount uint))
    (let
        (
            (household-data (unwrap! (map-get? households tx-sender) err-not-found))
        )
        (asserts! (>= (get conservation-tokens household-data) amount) err-invalid-amount)
        
        (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
        
        (ok (map-set households tx-sender (merge household-data {
            conservation-tokens: (- (get conservation-tokens household-data) amount)
        })))
    )
)

;; Update base rate (admin only)
(define-public (update-base-rate (new-rate uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (> new-rate u0) err-invalid-amount)
        (ok (var-set base-rate-per-liter new-rate))
    )
)

;; Update meter status
(define-public (update-meter-status (meter principal) (active bool))
    (let
        (
            (meter-data (unwrap! (map-get? authorized-meters meter) err-not-found))
        )
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (ok (map-set authorized-meters meter (merge meter-data {active: active})))
    )
)

;; Read-only Functions

(define-read-only (get-household (household principal))
    (ok (map-get? households household))
)

(define-read-only (get-usage-record (household principal) (period uint))
    (ok (map-get? usage-records {household: household, period: period}))
)

(define-read-only (get-meter (meter principal))
    (ok (map-get? authorized-meters meter))
)

(define-read-only (get-current-usage-percentage (household principal))
    (let
        (
            (household-data (unwrap! (map-get? households household) err-not-found))
        )
        (ok (if (> (get monthly-quota household-data) u0)
            (/ (* (get current-usage household-data) u100) (get monthly-quota household-data))
            u0
        ))
    )
)

(define-read-only (get-total-households)
    (ok (var-get total-households))
)

(define-read-only (get-total-water-saved)
    (ok (var-get total-water-saved))
)

(define-read-only (get-base-rate)
    (ok (var-get base-rate-per-liter))
)

(define-read-only (estimate-billing (usage uint) (quota uint))
    (ok (calculate-billing usage quota))
)

(define-read-only (estimate-rewards (usage uint) (quota uint))
    (ok (calculate-conservation-reward usage quota))
)
