;; Restaurant Reservation Marketplace - Reservation Manager Contract
;; Manages restaurant bookings, waitlist optimization, table availability, and seating coordination

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-already-exists (err u103))
(define-constant err-invalid-input (err u104))
(define-constant err-insufficient-funds (err u105))
(define-constant err-invalid-status (err u106))
(define-constant err-no-availability (err u107))
(define-constant err-past-timestamp (err u108))
(define-constant err-double-booking (err u109))
(define-constant err-cancellation-deadline (err u110))

;; Reservation status codes
(define-constant status-pending u1)
(define-constant status-confirmed u2)
(define-constant status-seated u3)
(define-constant status-completed u4)
(define-constant status-cancelled u5)
(define-constant status-no-show u6)

;; Waitlist status codes
(define-constant waitlist-active u1)
(define-constant waitlist-seated u2)
(define-constant waitlist-cancelled u3)

;; Platform settings
(define-constant min-deposit-amount u50000) ;; 0.05 STX in microSTX
(define-constant platform-fee-percentage u5) ;; 5% platform fee
(define-constant cancellation-hours-threshold u24) ;; 24 hours before reservation

;; Data Variables
(define-data-var next-restaurant-id uint u1)
(define-data-var next-reservation-id uint u1)
(define-data-var next-waitlist-id uint u1)
(define-data-var next-table-id uint u1)
(define-data-var total-platform-fees uint u0)

;; Data Maps

;; Restaurant registry
(define-map restaurants
  uint
  {
    owner: principal,
    name: (string-ascii 100),
    total-capacity: uint,
    available-capacity: uint,
    deposit-amount: uint,
    active: bool,
    total-reservations: uint,
    total-revenue: uint
  }
)

;; Reservation records
(define-map reservations
  uint
  {
    restaurant-id: uint,
    guest: principal,
    party-size: uint,
    reservation-time: uint,
    deposit-paid: uint,
    status: uint,
    created-at: uint,
    confirmed-at: (optional uint),
    table-id: (optional uint)
  }
)

;; Waitlist entries
(define-map waitlist
  uint
  {
    restaurant-id: uint,
    guest: principal,
    party-size: uint,
    joined-at: uint,
    status: uint,
    priority-score: uint
  }
)

;; Table management
(define-map tables
  uint
  {
    restaurant-id: uint,
    capacity: uint,
    is-occupied: bool,
    current-reservation-id: (optional uint),
    occupied-since: (optional uint)
  }
)

;; Restaurant operating hours (restaurant-id -> day-of-week -> {open, close})
(define-map operating-hours
  { restaurant-id: uint, day: uint }
  { open-hour: uint, close-hour: uint, is-open: bool }
)

;; Guest reservation history
(define-map guest-reservations
  { guest: principal, index: uint }
  uint
)

(define-map guest-reservation-count
  principal
  uint
)

;; Restaurant availability by time slot
(define-map time-slot-availability
  { restaurant-id: uint, time-slot: uint }
  { available-tables: uint, total-bookings: uint }
)

;; Public Functions

;; Register a new restaurant
(define-public (register-restaurant (name (string-ascii 100)) (capacity uint) (deposit-amount uint))
  (let
    (
      (restaurant-id (var-get next-restaurant-id))
    )
    (asserts! (>= deposit-amount min-deposit-amount) err-invalid-input)
    (asserts! (> capacity u0) err-invalid-input)
    
    (map-set restaurants restaurant-id
      {
        owner: tx-sender,
        name: name,
        total-capacity: capacity,
        available-capacity: capacity,
        deposit-amount: deposit-amount,
        active: true,
        total-reservations: u0,
        total-revenue: u0
      }
    )
    
    (var-set next-restaurant-id (+ restaurant-id u1))
    (ok restaurant-id)
  )
)

;; Create a new table for a restaurant
(define-public (create-table (restaurant-id uint) (capacity uint))
  (let
    (
      (restaurant (unwrap! (map-get? restaurants restaurant-id) err-not-found))
      (table-id (var-get next-table-id))
    )
    (asserts! (is-eq (get owner restaurant) tx-sender) err-unauthorized)
    (asserts! (> capacity u0) err-invalid-input)
    
    (map-set tables table-id
      {
        restaurant-id: restaurant-id,
        capacity: capacity,
        is-occupied: false,
        current-reservation-id: none,
        occupied-since: none
      }
    )
    
    (var-set next-table-id (+ table-id u1))
    (ok table-id)
  )
)

;; Make a reservation
(define-public (make-reservation (restaurant-id uint) (party-size uint) (reservation-time uint))
  (let
    (
      (restaurant (unwrap! (map-get? restaurants restaurant-id) err-not-found))
      (reservation-id (var-get next-reservation-id))
      (deposit (get deposit-amount restaurant))
      (current-time block-height)
      (guest-count (default-to u0 (map-get? guest-reservation-count tx-sender)))
    )
    (asserts! (get active restaurant) err-invalid-input)
    (asserts! (> party-size u0) err-invalid-input)
    (asserts! (>= (get available-capacity restaurant) party-size) err-no-availability)
    (asserts! (> reservation-time current-time) err-past-timestamp)
    
    ;; Transfer deposit
    (try! (stx-transfer? deposit tx-sender (as-contract tx-sender)))
    
    ;; Create reservation
    (map-set reservations reservation-id
      {
        restaurant-id: restaurant-id,
        guest: tx-sender,
        party-size: party-size,
        reservation-time: reservation-time,
        deposit-paid: deposit,
        status: status-pending,
        created-at: current-time,
        confirmed-at: none,
        table-id: none
      }
    )
    
    ;; Update restaurant capacity
    (map-set restaurants restaurant-id
      (merge restaurant { 
        available-capacity: (- (get available-capacity restaurant) party-size),
        total-reservations: (+ (get total-reservations restaurant) u1)
      })
    )
    
    ;; Track guest reservations
    (map-set guest-reservations { guest: tx-sender, index: guest-count } reservation-id)
    (map-set guest-reservation-count tx-sender (+ guest-count u1))
    
    (var-set next-reservation-id (+ reservation-id u1))
    (ok reservation-id)
  )
)

;; Confirm a reservation (restaurant owner only)
(define-public (confirm-reservation (reservation-id uint) (table-id uint))
  (let
    (
      (reservation (unwrap! (map-get? reservations reservation-id) err-not-found))
      (restaurant (unwrap! (map-get? restaurants (get restaurant-id reservation)) err-not-found))
      (table (unwrap! (map-get? tables table-id) err-not-found))
    )
    (asserts! (is-eq (get owner restaurant) tx-sender) err-unauthorized)
    (asserts! (is-eq (get status reservation) status-pending) err-invalid-status)
    (asserts! (is-eq (get restaurant-id table) (get restaurant-id reservation)) err-invalid-input)
    (asserts! (not (get is-occupied table)) err-invalid-status)
    (asserts! (>= (get capacity table) (get party-size reservation)) err-invalid-input)
    
    (map-set reservations reservation-id
      (merge reservation { 
        status: status-confirmed,
        confirmed-at: (some block-height),
        table-id: (some table-id)
      })
    )
    
    (ok true)
  )
)

;; Seat a guest (mark table as occupied)
(define-public (seat-guest (reservation-id uint))
  (let
    (
      (reservation (unwrap! (map-get? reservations reservation-id) err-not-found))
      (restaurant (unwrap! (map-get? restaurants (get restaurant-id reservation)) err-not-found))
      (table-id (unwrap! (get table-id reservation) err-not-found))
      (table (unwrap! (map-get? tables table-id) err-not-found))
    )
    (asserts! (is-eq (get owner restaurant) tx-sender) err-unauthorized)
    (asserts! (is-eq (get status reservation) status-confirmed) err-invalid-status)
    
    (map-set reservations reservation-id
      (merge reservation { status: status-seated })
    )
    
    (map-set tables table-id
      (merge table {
        is-occupied: true,
        current-reservation-id: (some reservation-id),
        occupied-since: (some block-height)
      })
    )
    
    (ok true)
  )
)

;; Complete dining and release table
(define-public (complete-reservation (reservation-id uint))
  (let
    (
      (reservation (unwrap! (map-get? reservations reservation-id) err-not-found))
      (restaurant (unwrap! (map-get? restaurants (get restaurant-id reservation)) err-not-found))
      (table-id (unwrap! (get table-id reservation) err-not-found))
      (table (unwrap! (map-get? tables table-id) err-not-found))
      (deposit (get deposit-paid reservation))
      (platform-fee (/ (* deposit platform-fee-percentage) u100))
      (refund-amount (- deposit platform-fee))
    )
    (asserts! (is-eq (get owner restaurant) tx-sender) err-unauthorized)
    (asserts! (is-eq (get status reservation) status-seated) err-invalid-status)
    
    ;; Update reservation status
    (map-set reservations reservation-id
      (merge reservation { status: status-completed })
    )
    
    ;; Release table
    (map-set tables table-id
      (merge table {
        is-occupied: false,
        current-reservation-id: none,
        occupied-since: none
      })
    )
    
    ;; Restore restaurant capacity
    (map-set restaurants (get restaurant-id reservation)
      (merge restaurant {
        available-capacity: (+ (get available-capacity restaurant) (get party-size reservation)),
        total-revenue: (+ (get total-revenue restaurant) deposit)
      })
    )
    
    ;; Return deposit to guest minus platform fee
    (try! (as-contract (stx-transfer? refund-amount tx-sender (get guest reservation))))
    
    ;; Track platform fees
    (var-set total-platform-fees (+ (var-get total-platform-fees) platform-fee))
    
    (ok true)
  )
)

;; Cancel a reservation
(define-public (cancel-reservation (reservation-id uint))
  (let
    (
      (reservation (unwrap! (map-get? reservations reservation-id) err-not-found))
      (restaurant (unwrap! (map-get? restaurants (get restaurant-id reservation)) err-not-found))
      (deposit (get deposit-paid reservation))
      (time-until-reservation (- (get reservation-time reservation) block-height))
      (refund-percentage (if (>= time-until-reservation cancellation-hours-threshold) u100 u50))
      (refund-amount (/ (* deposit refund-percentage) u100))
      (penalty (- deposit refund-amount))
    )
    (asserts! (is-eq (get guest reservation) tx-sender) err-unauthorized)
    (asserts! (or 
      (is-eq (get status reservation) status-pending)
      (is-eq (get status reservation) status-confirmed)
    ) err-invalid-status)
    
    ;; Update reservation status
    (map-set reservations reservation-id
      (merge reservation { status: status-cancelled })
    )
    
    ;; Restore restaurant capacity
    (map-set restaurants (get restaurant-id reservation)
      (merge restaurant {
        available-capacity: (+ (get available-capacity restaurant) (get party-size reservation)),
        total-revenue: (+ (get total-revenue restaurant) penalty)
      })
    )
    
    ;; Refund deposit (if applicable)
    (if (> refund-amount u0)
      (try! (as-contract (stx-transfer? refund-amount tx-sender (get guest reservation))))
      true
    )
    
    ;; Track platform fee from penalty
    (let ((platform-fee (/ (* penalty platform-fee-percentage) u100)))
      (var-set total-platform-fees (+ (var-get total-platform-fees) platform-fee))
    )
    
    (ok refund-amount)
  )
)

;; Join waitlist
(define-public (join-waitlist (restaurant-id uint) (party-size uint))
  (let
    (
      (restaurant (unwrap! (map-get? restaurants restaurant-id) err-not-found))
      (waitlist-id (var-get next-waitlist-id))
      (guest-count (default-to u0 (map-get? guest-reservation-count tx-sender)))
      (priority-score (+ block-height guest-count)) ;; Simple priority: earlier + loyalty
    )
    (asserts! (get active restaurant) err-invalid-input)
    (asserts! (> party-size u0) err-invalid-input)
    
    (map-set waitlist waitlist-id
      {
        restaurant-id: restaurant-id,
        guest: tx-sender,
        party-size: party-size,
        joined-at: block-height,
        status: waitlist-active,
        priority-score: priority-score
      }
    )
    
    (var-set next-waitlist-id (+ waitlist-id u1))
    (ok waitlist-id)
  )
)

;; Remove from waitlist
(define-public (leave-waitlist (waitlist-id uint))
  (let
    (
      (entry (unwrap! (map-get? waitlist waitlist-id) err-not-found))
    )
    (asserts! (is-eq (get guest entry) tx-sender) err-unauthorized)
    (asserts! (is-eq (get status entry) waitlist-active) err-invalid-status)
    
    (map-set waitlist waitlist-id
      (merge entry { status: waitlist-cancelled })
    )
    
    (ok true)
  )
)

;; Mark no-show
(define-public (mark-no-show (reservation-id uint))
  (let
    (
      (reservation (unwrap! (map-get? reservations reservation-id) err-not-found))
      (restaurant (unwrap! (map-get? restaurants (get restaurant-id reservation)) err-not-found))
      (deposit (get deposit-paid reservation))
    )
    (asserts! (is-eq (get owner restaurant) tx-sender) err-unauthorized)
    (asserts! (is-eq (get status reservation) status-confirmed) err-invalid-status)
    (asserts! (>= block-height (get reservation-time reservation)) err-invalid-input)
    
    ;; Update reservation
    (map-set reservations reservation-id
      (merge reservation { status: status-no-show })
    )
    
    ;; Restore capacity
    (map-set restaurants (get restaurant-id reservation)
      (merge restaurant {
        available-capacity: (+ (get available-capacity restaurant) (get party-size reservation)),
        total-revenue: (+ (get total-revenue restaurant) deposit)
      })
    )
    
    ;; Full deposit goes to restaurant (no refund)
    (let ((platform-fee (/ (* deposit platform-fee-percentage) u100)))
      (var-set total-platform-fees (+ (var-get total-platform-fees) platform-fee))
    )
    
    (ok true)
  )
)

;; Update restaurant status
(define-public (toggle-restaurant-status (restaurant-id uint))
  (let
    (
      (restaurant (unwrap! (map-get? restaurants restaurant-id) err-not-found))
    )
    (asserts! (is-eq (get owner restaurant) tx-sender) err-unauthorized)
    
    (map-set restaurants restaurant-id
      (merge restaurant { active: (not (get active restaurant)) })
    )
    
    (ok true)
  )
)

;; Withdraw platform fees (contract owner only)
(define-public (withdraw-platform-fees (amount uint))
  (let
    (
      (available-fees (var-get total-platform-fees))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= amount available-fees) err-insufficient-funds)
    
    (try! (as-contract (stx-transfer? amount tx-sender contract-owner)))
    (var-set total-platform-fees (- available-fees amount))
    
    (ok amount)
  )
)

;; Read-Only Functions

;; Get restaurant details
(define-read-only (get-restaurant (restaurant-id uint))
  (ok (unwrap! (map-get? restaurants restaurant-id) err-not-found))
)

;; Get reservation details
(define-read-only (get-reservation (reservation-id uint))
  (ok (unwrap! (map-get? reservations reservation-id) err-not-found))
)

;; Get waitlist entry
(define-read-only (get-waitlist-entry (waitlist-id uint))
  (ok (unwrap! (map-get? waitlist waitlist-id) err-not-found))
)

;; Get table details
(define-read-only (get-table (table-id uint))
  (ok (unwrap! (map-get? tables table-id) err-not-found))
)

;; Get guest reservation count
(define-read-only (get-guest-reservation-count (guest principal))
  (ok (default-to u0 (map-get? guest-reservation-count guest)))
)

;; Get guest specific reservation
(define-read-only (get-guest-reservation (guest principal) (index uint))
  (ok (map-get? guest-reservations { guest: guest, index: index }))
)

;; Check restaurant availability
(define-read-only (check-availability (restaurant-id uint))
  (let
    (
      (restaurant (unwrap! (map-get? restaurants restaurant-id) err-not-found))
    )
    (ok {
      available: (get available-capacity restaurant),
      total: (get total-capacity restaurant),
      is-active: (get active restaurant)
    })
  )
)

;; Get total platform fees collected
(define-read-only (get-platform-fees)
  (ok (var-get total-platform-fees))
)

;; Get contract statistics
(define-read-only (get-contract-stats)
  (ok {
    total-restaurants: (- (var-get next-restaurant-id) u1),
    total-reservations: (- (var-get next-reservation-id) u1),
    total-waitlist-entries: (- (var-get next-waitlist-id) u1),
    total-tables: (- (var-get next-table-id) u1),
    platform-fees: (var-get total-platform-fees)
  })
)

