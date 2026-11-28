BEGIN;

-- Align the original database names with the current JPA entity mappings.
-- Each rename is guarded so this migration is safe on fresh and existing local databases.

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'users' AND column_name = 'email_encrypted')
       AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'users' AND column_name = 'email_ciphertext') THEN
        ALTER TABLE users RENAME COLUMN email_encrypted TO email_ciphertext;
    END IF;
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'users' AND column_name = 'is_active')
       AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'users' AND column_name = 'active') THEN
        ALTER TABLE users RENAME COLUMN is_active TO active;
    END IF;

    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'patients' AND column_name = 'nic_encrypted')
       AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'patients' AND column_name = 'nic_ciphertext') THEN
        ALTER TABLE patients RENAME COLUMN nic_encrypted TO nic_ciphertext;
    END IF;
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'patients' AND column_name = 'phone_encrypted')
       AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'patients' AND column_name = 'phone_ciphertext') THEN
        ALTER TABLE patients RENAME COLUMN phone_encrypted TO phone_ciphertext;
    END IF;
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'patients' AND column_name = 'address_encrypted')
       AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'patients' AND column_name = 'address_ciphertext') THEN
        ALTER TABLE patients RENAME COLUMN address_encrypted TO address_ciphertext;
    END IF;

    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'doctors' AND column_name = 'qualification')
       AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'doctors' AND column_name = 'qualifications') THEN
        ALTER TABLE doctors RENAME COLUMN qualification TO qualifications;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'doctors' AND column_name = 'slmc_number') THEN
        ALTER TABLE doctors ADD COLUMN slmc_number VARCHAR(30);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'doctors' AND column_name = 'bio') THEN
        ALTER TABLE doctors ADD COLUMN bio TEXT;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'doctors' AND column_name = 'created_at') THEN
        ALTER TABLE doctors ADD COLUMN created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP;
    END IF;

    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'audit_logs' AND column_name = 'entity_type')
       AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'audit_logs' AND column_name = 'target_type') THEN
        ALTER TABLE audit_logs RENAME COLUMN entity_type TO target_type;
    END IF;
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'audit_logs' AND column_name = 'entity_id')
       AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'audit_logs' AND column_name = 'target_id') THEN
        ALTER TABLE audit_logs RENAME COLUMN entity_id TO target_id;
    END IF;
END $$;

ALTER TABLE users ALTER COLUMN full_name TYPE TEXT;
ALTER TABLE users
    ALTER COLUMN email_lookup_hash TYPE VARCHAR(64)
    USING BTRIM(email_lookup_hash);
ALTER TABLE patients
    ALTER COLUMN nic_lookup_hash TYPE VARCHAR(64)
    USING BTRIM(nic_lookup_hash);
ALTER TABLE audit_logs ALTER COLUMN target_id TYPE VARCHAR(255) USING target_id::TEXT;

-- If this repository's interim encrypted-DOB schema was already created,
-- preserve that column as legacy data and add the correct DATE column.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'patients' AND column_name = 'date_of_birth_ciphertext')
       AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'patients' AND column_name = 'date_of_birth') THEN
        ALTER TABLE patients ADD COLUMN date_of_birth DATE;
        UPDATE patients
        SET date_of_birth = date_of_birth_ciphertext::DATE
        WHERE date_of_birth_ciphertext ~ '^\\d{4}-\\d{2}-\\d{2}$';
        ALTER TABLE patients RENAME COLUMN date_of_birth_ciphertext TO date_of_birth_ciphertext_legacy;
    END IF;
END $$;

ALTER TABLE users ADD COLUMN IF NOT EXISTS failed_login_attempts INTEGER NOT NULL DEFAULT 0;
ALTER TABLE users ADD COLUMN IF NOT EXISTS locked_until TIMESTAMPTZ;
ALTER TABLE users ADD COLUMN IF NOT EXISTS password_change_required BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE audit_logs ADD COLUMN IF NOT EXISTS ip_address VARCHAR(64);

COMMIT;
