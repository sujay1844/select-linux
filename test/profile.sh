#!/bin/bash
# Save what training found, for the next build to ship.
cd "$(dirname "$0")/.." && ./pg.sh psql -qAt -F $'\t' -c "SELECT h.key, h.hits, COALESCE(t.weight, 0)::int8, t.key IS NOT NULL FROM linux.heat h LEFT JOIN linux.trace t USING (key) WHERE t.key IS NOT NULL OR h.hits >= 20 ORDER BY 1" > src/profile.tsv; wc -l src/profile.tsv
