# MOJE ÚLOHY

Centrálny systém pracovných úloh, zákaziek a termínov: Supabase (PostgreSQL) ako jediný zdroj pravdy,
Windows 11 PWA, Android aplikácia s widgetom, Google Kalendár a spracovanie e-mailov.

Realizačný plán: https://claude.ai/artifact/WhqAki5ao8g3Z8xK9DKzGi

## Štruktúra

| Priečinok | Obsah |
|---|---|
| `supabase/migrations/` | schéma databázy (tabuľky, história, outbox, RLS, rozpoznanie čísiel 26VOXXXX) |
| `supabase/tests/` | testy DB; `run_local_tests.sh` ich spustí na lokálnom PostgreSQL |
| `supabase/functions/` | Edge Functions (Deno/TypeScript): `health`, `outbox-worker` |
| `supabase/deploy/` | SQL, ktoré sa spúšťa ručne po nasadení (pg_cron) |
| `scripts/backup.sh` | záloha a CSV export |
| `docs/SETUP.md` | založenie účtov a nasadenie |
| `web/`, `android/`, `local-service/` | pribudnú v etapách 2, 4, 5 |

## Testy

```
PGHOST=localhost PGUSER=postgres bash supabase/tests/run_local_tests.sh
cd supabase/functions && deno test _shared/
```

## Pravidlá

- Žiadny kód nesmie mazať, presúvať ani odosielať e-maily.
- Úlohy, zákazky a e-maily sa nemažú fyzicky (`deleted_at`); každá zmena úlohy sa zapisuje do `task_history`.
- Zmeny schémy iba cez migrácie; najprv `dev`, potom `prod` po zálohe.
