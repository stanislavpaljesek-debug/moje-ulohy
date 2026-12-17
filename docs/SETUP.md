# Založenie prostredia MOJE ÚLOHY (etapa 1)

Tieto kroky robí vlastník účtov (stano). Heslá ani kľúče sa nikdy neposielajú do chatu.

## 1. Supabase – dva projekty

1. Prihlásiť sa na https://supabase.com/dashboard a založiť organizáciu (napr. „MOJE ÚLOHY“).
2. Prepnúť organizáciu na plán **Pro** (Free sa po 7 dňoch nečinnosti pozastaví a nemá denné zálohy).
3. Založiť projekt **moje-ulohy-dev**, región **Central EU (Frankfurt)**. Silné heslo databázy uložiť do správcu hesiel.
4. Rovnako založiť **moje-ulohy-prod** (do produkcie sa nasadzuje až po otestovaní v dev).
5. V oboch projektoch: Authentication → nastavenia prihlásenia → vypnúť registráciu nových používateľov.
   Potom Authentication → Users → Add user → váš e-mail a heslo (jediný používateľ).

## 2. Ako sa nasadí databáza a funkcie

Sieť tohto cloudového prostredia predvolene nepovoľuje servery Supabase. Sú dve možnosti:

- **A (odporúčané):** v nastaveniach projektu Claude (Project settings → Cloud environment → ozubené koliesko)
  povoliť domény `api.supabase.com` a `*.supabase.co` a pridať premenné prostredia
  `SUPABASE_ACCESS_TOKEN` (Account → Access Tokens v Supabase) a `SUPABASE_DB_PASSWORD_DEV`.
  Potom nasadenie do **dev** urobím ja príkazmi `supabase link`, `supabase db push`, `supabase functions deploy`.
- **B:** nasadenie spustíte na svojom počítači (Windows) podľa príkazov nižšie, prípadne s mojou pomocou cez vzdialené ovládanie.

```
npx supabase login
npx supabase link --project-ref <ref-dev>
npx supabase db push
npx supabase functions deploy health
npx supabase functions deploy outbox-worker
npx supabase secrets set INTERNAL_CRON_SECRET=<náhodný reťazec>
```

Plánovač (`supabase/deploy/cron.sql`) sa zapne až v etape 3, keď bude spracovateľ kalendára hotový.

## 3. Záloha

`scripts/backup.sh` vytvorí úplnú zálohu (`pg_dump`) a CSV export úloh, zákaziek, dodávateľov a histórie.
Pred každou migráciou v **prod** sa spustí záloha a overí sa jej čitateľnosť.
