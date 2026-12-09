## What and why

<!-- What does this change, and why is it needed? Link the issue: Closes #123 -->

## How it was tested

<!-- Commands you ran, pages you clicked through, devices or browsers you used. Add screenshots for UI changes. -->

## Checklist

- [ ] `npm run lint`, `npm run typecheck`, `npm test` and `npm run build` pass
- [ ] Tests added or updated for changed behaviour
- [ ] `npm run schema:gen` run and `supabase/schema.sql` committed (if `src/data/spots.ts` changed)
- [ ] `supabase/schema.sql` stays idempotent (if the database changed)
- [ ] `CHANGELOG.md` updated under *Unreleased* (if users will notice)
- [ ] Data changes cite a source, and nothing is marked verified without being checked
