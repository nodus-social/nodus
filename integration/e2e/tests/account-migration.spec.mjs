// Functional: the account migration card a signed-in person reaches from
// Settings → Account.
//
// What this drives end to end: the alias list is read from the instance, an
// alias is added through the card, painted as a row, removed, and the empty
// state returns. The move form is filled with a target that has not listed the
// mover in `also_known_as`, so the instance refuses with its own sentence and
// the card prints it. The refusal is the only move outcome exercised here: a
// successful move is irreversible (there is no un-move endpoint, and seed.sh
// does not reset moves), so a spec that performed one would poison every later
// run of the lab. The success path is pinned by `MovedTarget` and profile
// notices in `web/crates/pages/src/pages/settings/migration.rs` and
// `web/crates/pages/src/pages/accounts/[id]/mod.rs`, and the reader-side moved
// banner is not driven in the lab for the same reason.
//
// The aliases touched here belong to Ada alone. `clearAliases` runs before and
// after the test through the REST surface so a half-finished run does not turn
// the next one into a duplicate-alias refusal.

import { expect, test } from '@playwright/test';

import { ACCOUNTS } from '../fixtures.mjs';
import { authHeaders } from '../helpers/api.mjs';
import { navigate } from '../helpers/navigation.mjs';
import { API_BASE, signIn } from '../helpers/session.mjs';

const ALIAS_TARGET = `${ACCOUNTS.grace.username}@nodus.test`;
// The instance answers a local account with the bare `acct`, so the row is
// `@grace`, not the full handle that was typed into the form.
const ALIAS_LABEL = `@${ACCOUNTS.grace.username}`;

async function aliases(page, session) {
  const response = await page.request.get(`${API_BASE}/api/v1/accounts/aliases`, {
    headers: authHeaders(session),
  });
  expect(response.status(), 'GET /api/v1/accounts/aliases answers').toBe(200);
  return response.json();
}

async function clearAliases(page, session) {
  for (const alias of await aliases(page, session)) {
    const response = await page.request.delete(
      `${API_BASE}/api/v1/accounts/aliases/${encodeURIComponent(alias.id)}`,
      { headers: authHeaders(session) },
    );
    expect(
      [200, 204, 404],
      `deleting alias ${alias.id} is accepted`,
    ).toContain(response.status());
  }
}

async function openAccountSettings(page) {
  await navigate(page, '/settings/account');
  await expect(
    page.getByRole('heading', { name: 'Account migration', exact: true }),
    'the migration card is on the Account settings section',
  ).toBeVisible();
}

test('an alias is added, painted as a row, and removed again', async ({ page }) => {
  const session = await signIn(page, ACCOUNTS.ada);
  await clearAliases(page, session);

  try {
    await openAccountSettings(page);
    await expect(
      page.getByText('No aliases yet', { exact: false }),
      'the empty list is explained, not left blank',
    ).toBeVisible();

    await page.getByPlaceholder('heir@example.social').fill(ALIAS_TARGET);
    await page.getByRole('button', { name: 'Add alias', exact: true }).click();

    // The row is read back from the instance's answer, so the painted handle is
    // the one the server stored rather than the text that was typed.
    await expect(
      page.getByText(ALIAS_LABEL, { exact: true }),
      'the new alias is painted with its handle',
    ).toBeVisible();
    await expect(
      page.getByText('No aliases yet', { exact: false }),
      'the empty state gives way to the row',
    ).toHaveCount(0);

    await page.getByRole('button', { name: 'Remove', exact: true }).click();
    await expect(
      page.getByText('No aliases yet', { exact: false }),
      'removing the last alias returns the explained empty state',
    ).toBeVisible();

    expect(
      await aliases(page, session),
      'the instance agrees the alias list is empty',
    ).toEqual([]);
  } finally {
    await clearAliases(page, session);
  }
});

test('a move without the target consent prints the instance refusal', async ({ page }) => {
  const session = await signIn(page, ACCOUNTS.ada);
  await openAccountSettings(page);

  try {
    await page.getByPlaceholder('new@example.social').fill(ALIAS_TARGET);
    await page.getByRole('button', { name: 'Move account', exact: true }).click();

    // Grace has not listed Ada in also_known_as, which is the consent the move
    // requires. The sentence is the backend's, printed unchanged by the card.
    await expect(
      page.getByRole('alert'),
      'the refusal is painted where the form is',
    ).toHaveText(
      'The target account has not listed you in also_known_as, so it has not agreed to this move',
    );

    // The refused move must not have redirected anything.
    await expect(
      page.getByText('This account has moved to', { exact: false }),
      'a refused move leaves the profile where it was',
    ).toHaveCount(0);
    await expect(
      page.getByRole('button', { name: 'Move account', exact: true }),
      'the form stays available after a refusal',
    ).toBeVisible();
  } finally {
    await clearAliases(page, session);
  }
});

test('a signed-out visit is sent to sign in rather than shown migration controls', async ({
  page,
}) => {
  await page.goto('/settings/account');

  await expect(
    page.getByRole('heading', { name: 'Sign in', exact: true }),
    'the settings route asks for a session',
  ).toBeVisible();
  await expect(
    page.getByRole('heading', { name: 'Account migration', exact: true }),
    'no signed-out reader is offered the card',
  ).toHaveCount(0);
});
