# ADR-001: Preventing double bookings

Status: Accepted

## Context
- One doctor must never have two bookings at once.
- Patient messages start a booking.
- The receptionist confirms or cancels each booking.

## Options
1. Check for overlaps in the app before inserting. Simple, but two requests can pass the check at the same moment and both insert.
2. Unique index on Booking (DoctorId, Starts_at). The database enforces it, but it only blocks identical start times, so overlapping ranges still get in.
3. Exclusion constraint on DoctorId and tstzrange(Starts_at, Ends_at, '[)'), where BookingStatus <> 'Cancelled'. The database rejects any overlap, even when two inserts run at the same time. Needs the btree_gist extension.

## Decision
- Use option 3. The '[)' bounds let back-to-back bookings (5:00 to 5:45, then 5:45 to 6:30) both exist.
- The app still checks first so it can offer other times, and catches error 23P01 to tell the patient the time was just taken.
- Booking statuses: PendingConfirmation, Confirmed, Cancelled. Only the receptionist changes them.
- A new booking starts as PendingConfirmation and blocks its time range until it's cancelled.
- Unique index on Patients (ClinicId, PhoneNumber).
- Unique index on DoctorServices (DoctorId, ServiceId), with Booking (DoctorId, ServiceId) as a foreign key to it.

## Consequences
- Overlaps are impossible at the database level, whichever code path inserts.
- The schema depends on Postgres (exclusion constraints and btree_gist).
- A pending booking the receptionist forgets keeps blocking its time, so their list shows pending bookings oldest first.
- No cancellation reason is stored yet: a receptionist rejection and a patient cancellation both read as Cancelled.
- There's no patient confirmation step. Adding one later means adding a second pending status.