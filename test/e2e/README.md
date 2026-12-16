# ZAQ E2E (Playwright)

This suite covers synthetic-user journeys for UI regression protection. The journeys are
ExUnit tests on playwright_ex in `test/e2e_pw/`; this directory keeps the JS parts (the
Storybook project, the `support/*.cjs` runners and `support/bo.js` used by the `:real_browser`
tests, and the `node --test` units in `support/*.test.cjs`). See `docs/e2e-testing.md`.

## Scope

- Persona: `Knowledge Ops Lead`
- Test: `test/e2e_pw/knowledge_ops_lead_test.exs`
- Environment: `MIX_ENV=test` with `E2E=1` (uses isolated DB `zaq_test_e2e`)

## Shared BO Helper

Use `Zaq.E2EPw.BO` (`test/support/e2e_pw/bo.ex`) in BO journeys to keep setup consistent
across modules. With `Zaq.E2EPw.Case`, which logs each test's own admin in:

- `test/test_helper.exs` checks the required frontend assets are built
- `goto_back_office_live` waits for LiveView to be connected before interacting with the UI

This prevents false failures where selectors never appear because LiveView JS was not connected.

## Local Run

```bash
mix playwright.install chromium
mix e2e
```

`npm --prefix test/e2e install` is only needed for the JS parts above.

## Test Data

`mix e2e` migrates the isolated E2E test database (`zaq_test_e2e`). When the suite starts,
`Zaq.E2EPw.Baseline` resets `tmp/e2e_documents`, pre-indexes its source files through the
E2E fake document processor and seeds the prompt templates and embedding configuration. Each
test runs in its own SQL sandbox and creates its data in `setup` (`Zaq.E2EPw.Fixtures`), such
as its admin user.

## CI

The workflow `.github/workflows/e2e.yml` runs this suite on non-release branches (it skips `main`, `release`, and `release/**`).
