# Supabase

## Files

- `migrations/`: database schema, applied in filename order. Run each file once in the Supabase SQL Editor, or apply them with `supabase db push`.
- `tests/rls_tests.sql`: 42 Row Level Security checks, run against a local PostgreSQL.
- `tests/supabase_stub.sql`: a minimal stand-in for Supabase's `auth` schema and roles, for local testing only. Never run it on the real project.

## Testing locally

```bash
# Start a throwaway PostgreSQL 16, then:
PGHOST=/srv/pgt PGPORT=5499 PGUSER=postgres supabase/tests/run.sh
```

The output should end with `ALL RLS TESTS PASSED`.

## Access model

| Who | Can |
|---|---|
| Anyone | Submit enquiries; read published courses, preview lessons and the resource list |
| Member | Read and write their own profile (name and consent only), businesses, goals, tasks, reviews, progress, bookmarks, favourites and AI conversations; use the community |
| Paid member | Lessons up to their tier (active or trialing memberships only) |
| Client | Their own projects, deliverables, meetings and messages; approve or request changes |
| Admin | Everything except members' private AI conversations |
| Server (secret key) | Memberships, subscriptions, payments, certificates, notifications and AI messages |
