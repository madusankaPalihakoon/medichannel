Use versioned SQL migrations for every schema change. Do not rely on Hibernate
`ddl-auto=update` in shared or production environments.

For local Windows development, run `scripts/setup-local-postgres.ps1` from the
repository root. It creates or updates the local PostgreSQL role, database,
schema permissions, and applies the migrations in this directory. Do not run
the migration files manually on a fresh machine. Applied migration versions
are recorded in `public.schema_migrations`, so rerunning the setup is safe and
future `V*.sql` files are picked up automatically.
