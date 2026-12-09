# Contributing to Parqo

Thanks for helping make parking in Delhi less painful. This guide covers how to
set up the project, what a good change looks like, and how to get it merged.

By taking part you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md).

## Ways to contribute

- **Fix wrong data.** A spot in the wrong place, an outdated tariff, a closed
  lot? Use the *Data correction* issue template. Link an official rate card or
  describe what you saw on site.
- **Report a bug** with the *Bug report* template.
- **Suggest a feature** with the *Feature request* template. For anything big,
  open an issue first so we can agree on the approach before you build it.
- **Send a pull request** for any of the above.

Found a security problem? Do not open a public issue. Follow
[SECURITY.md](SECURITY.md).

## Development setup

You need Node.js 22 or newer and npm.

```bash
git clone https://github.com/singhkrish2006/parqo.git
cd parqo
npm install
npm run dev
```

The app runs without any configuration. Add a Supabase project and the other
variables from [`.env.local.example`](.env.local.example) only if you are
working on shared reports, suggestions or the database.

## Before you open a pull request

Run the same checks CI runs. All four must pass:

```bash
npm run lint
npm run typecheck
npm test
npm run build
```

Also:

- **Add or update tests** for behaviour you change. Pure logic lives in
  `src/lib` and is tested in `tests/`.
- **Keep changes focused.** One concern per pull request is easier to review
  and easier to revert.
- **Changed `src/data/spots.ts`?** Run `npm run schema:gen` and commit the
  regenerated `supabase/schema.sql`.
- **Changed the database?** Keep `supabase/schema.sql` idempotent so it stays
  safe to re-run, and describe the migration in your pull request.
- **Changed anything users see?** Add a line under *Unreleased* in
  [CHANGELOG.md](CHANGELOG.md).

## Code style

- TypeScript with `strict` on; avoid `any`.
- Match the surrounding code. [`.editorconfig`](.editorconfig) sets
  indentation and line endings, ESLint enforces the rest.
- Prefer small, well-named functions and hooks over comments. Comment the
  *why* when something is surprising.
- Keep UI accessible: labelled controls, keyboard operation, visible focus,
  and respect for `prefers-reduced-motion`.
- No emojis in the UI or the code.

## Commit messages and pull requests

- Write commit messages in the imperative mood: "Add route filter", not
  "Added route filter".
- Explain *why* in the body when it is not obvious.
- Fill in the pull request template: what changed, why, and how you tested it.
  Screenshots help for UI changes.
- A maintainer will review. CI must be green before merging.

## Data guidelines

Parqo's value is trust, so data changes are held to a higher bar:

- Do not mark a spot **verified** unless you have confirmed its location and
  tariff from an official source or in person.
- Cite the source for tariff changes (rate card link, notice, photo).
- Availability status comes from driver reports, not from edits to the
  catalogue.

## Licence

By contributing you agree that your contributions are licensed under the
[MIT License](LICENSE).
