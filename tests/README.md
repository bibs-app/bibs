# Tests

Run against a local Postgres 16 with the Supabase `auth` schema stubbed (see the top of `dbtest.py` for what it expects), with `setup.sql` loaded.

- `dbtest.py`: 59 database checks (permissions, undo window, mates, blocking, charging, last-place race).
- `fakesupa.py`: a tiny stand-in for Supabase's REST and auth endpoints, serving the app on localhost:8765.
- `e2e.py`: 21 browser checks through the real app against `fakesupa.py`.
