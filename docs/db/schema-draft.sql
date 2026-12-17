CREATE EXTENSION IF NOT EXISTS btree_gist;

CREATE TYPE booking_status    AS ENUM ('PendingConfirmation', 'Confirmed', 'Cancelled');
CREATE TYPE job_kind          AS ENUM ('ExtractBooking');
CREATE TYPE job_status        AS ENUM ('Queued', 'Running', 'Succeeded', 'Failed');
CREATE TYPE extraction_status AS ENUM ('Succeeded', 'Failed');
CREATE TYPE outbox_kind       AS ENUM ('BookingReceived', 'BookingConfirmed', 'BookingCancelled', 'TimeTaken', 'Reply');
CREATE TYPE outbox_status     AS ENUM ('Pending', 'Sent', 'Failed');

-- Part 1 and the booking core
CREATE TABLE clinics (
  id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name text NOT NULL
);

CREATE TABLE patients (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  clinic_id    bigint NOT NULL REFERENCES clinics (id),
  name         text,                 -- null until the AI or the receptionist fills it
  phone_number text NOT NULL,
  UNIQUE (clinic_id, phone_number)
);

CREATE TABLE doctors (
  id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  clinic_id bigint NOT NULL REFERENCES clinics (id),
  name      text NOT NULL
);

CREATE TABLE services (
  id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  name     text NOT NULL,
  price    numeric(10, 2) NOT NULL CHECK (price >= 0),
  duration interval NOT NULL CHECK (duration > interval '0')
);

CREATE TABLE slots (
  id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  doctor_id bigint NOT NULL REFERENCES doctors (id),
  starts_at timestamptz NOT NULL,
  ends_at   timestamptz NOT NULL,
  CHECK (ends_at > starts_at)
);

CREATE TABLE doctor_services (
  id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  doctor_id  bigint NOT NULL REFERENCES doctors (id),
  service_id bigint NOT NULL REFERENCES services (id),
  UNIQUE (doctor_id, service_id)
);

-- Schema part 2: the pipeline
CREATE TABLE messages (
  id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  patient_id          bigint NOT NULL REFERENCES patients (id),
  provider            text NOT NULL,        -- e.g. 'whatsapp'
  provider_message_id text NOT NULL,
  body                text NOT NULL,
  received_at         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (provider, provider_message_id)    -- a resent webhook can't make a second row
);

CREATE TABLE jobs (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  kind         job_kind NOT NULL DEFAULT 'ExtractBooking',
  message_id   bigint NOT NULL REFERENCES messages (id),
  status       job_status NOT NULL DEFAULT 'Queued',
  attempts     int NOT NULL DEFAULT 0,
  max_attempts int NOT NULL DEFAULT 5,
  run_after    timestamptz NOT NULL DEFAULT now(),  -- pushed later on each retry
  locked_at    timestamptz,                         -- set when claimed; old = worker died
  last_error   text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  UNIQUE (message_id, kind)
);
CREATE INDEX jobs_ready ON jobs (run_after) WHERE status = 'Queued';

CREATE TABLE extraction_runs (
  id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  message_id     bigint NOT NULL REFERENCES messages (id),
  job_id         bigint NOT NULL REFERENCES jobs (id),
  model          text NOT NULL,
  prompt_version text NOT NULL,
  status         extraction_status NOT NULL,
  output         jsonb,                    -- intent, patient name, service, doctor, time window
  error          text,
  input_tokens   int,
  output_tokens  int,
  latency_ms     int,
  created_at     timestamptz NOT NULL DEFAULT now(),
  CHECK (status = 'Failed' OR output IS NOT NULL)
);

CREATE TABLE bookings (
  id                bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  patient_id        bigint NOT NULL REFERENCES patients (id),
  doctor_id         bigint NOT NULL REFERENCES doctors (id),
  service_id        bigint NOT NULL REFERENCES services (id),
  message_id        bigint REFERENCES messages (id),         -- null when the receptionist enters it
  extraction_run_id bigint REFERENCES extraction_runs (id),  -- the AI answer that proposed it
  starts_at         timestamptz NOT NULL,
  ends_at           timestamptz NOT NULL,
  status            booking_status NOT NULL DEFAULT 'PendingConfirmation',
  created_at        timestamptz NOT NULL DEFAULT now(),
  CHECK (ends_at > starts_at),
  FOREIGN KEY (doctor_id, service_id) REFERENCES doctor_services (doctor_id, service_id),
  EXCLUDE USING gist (
    doctor_id WITH =,
    tstzrange(starts_at, ends_at, '[)') WITH &&
  ) WHERE (status <> 'Cancelled')
);
CREATE INDEX bookings_pending ON bookings (created_at) WHERE status = 'PendingConfirmation';

CREATE TABLE outbox (
  id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  patient_id          bigint NOT NULL REFERENCES patients (id),
  booking_id          bigint REFERENCES bookings (id),
  kind                outbox_kind NOT NULL,
  body                text NOT NULL,
  status              outbox_status NOT NULL DEFAULT 'Pending',
  attempts            int NOT NULL DEFAULT 0,
  run_after           timestamptz NOT NULL DEFAULT now(),
  last_error          text,
  provider_message_id text,                -- set once sent
  created_at          timestamptz NOT NULL DEFAULT now(),
  sent_at             timestamptz,
  UNIQUE (booking_id, kind)                -- a booking is confirmed to the patient once
);
CREATE INDEX outbox_ready ON outbox (run_after) WHERE status = 'Pending';