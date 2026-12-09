# Security policy

## Supported versions

Parqo is under active development. Security fixes are applied to the latest
commit on `main`.

| Version | Supported |
| --- | --- |
| `main` | Yes |
| Older commits | No |

## Reporting a vulnerability

**Please do not open a public issue for security problems.**

Report it privately using GitHub's
[private vulnerability reporting](https://github.com/singhkrish2006/parqo/security/advisories/new).
Include:

- what the problem is and where (file, endpoint, table or page),
- steps to reproduce it, or a proof of concept,
- the impact you think it has.

You can expect an acknowledgement within a few days. We will keep you updated
while we investigate, aim to ship a fix promptly, and credit you in the release
notes if you would like.

## Scope

In scope:

- The web app and its `/api` routes.
- The database rules in [`supabase/schema.sql`](supabase/schema.sql): row-level
  security, the report and suggestion triggers, and the moderation function.
- Ways to bypass the report limits (proximity, cooldown, hourly cap) or the
  suggestion queue.
- Leaks of data that is meant to stay private, such as unreviewed suggestions.

Out of scope:

- Denial-of-service through sheer traffic volume.
- Findings that need a rooted or already-compromised device.
- Missing best-practice headers with no demonstrated impact.
- Vulnerabilities in third-party services (Supabase, map and routing
  providers); report those to the provider.

## Notes for self-hosters

- The Supabase **anon key** is public by design. Your security comes from the
  row-level-security policies, so do not weaken them.
- Never expose the Supabase **service role** key to the browser or commit it.
- Do not commit `.env.local`. Only `.env.local.example` belongs in the repo.
