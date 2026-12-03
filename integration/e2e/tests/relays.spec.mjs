// Functional: the relays screen against the live instance, the relay write path
// driven with an administration-scoped token, and the two reasons the same door
// refuses an ordinary session.
//
// The screen case is the one no other spec covers: it signs in the way an
// operator does, walks the Administration door and the Relays section link with
// the app's own links, and submits an inbox the instance refuses. Nothing is
// subscribed — the instance rejects the URL before it writes a row — and the
// sentence under test is the one the instance answered with, compared to the
// text the screen painted.
//
// The console asks for a second token before it shows any administration panel:
// the ordinary session cannot read `/api/v1/admin/*`. `grantAdmin` walks that
// consent screen, so the case below holds the same grant an operator holds.
//
// `Authenticated::allows` is hierarchical only within a scope family, so a
// `read write follow` token — the one every other spec signs in with — can
// neither read nor write `/api/v1/admin/relays`. This spec signs in again with
// the grant the console requests for administration (`read write follow
// admin:read admin:write`) and exercises POST and DELETE, which no other spec
// has done against a shipped backend.
//
// What this does NOT prove: that a relay accepts the subscription, or that any
// federation happens. The lab has no relay listening at the test inbox, so the
// backend queues a Follow activity and the row stays `pending`; delivery is a
// queue this spec cannot read. The assertions below are about the API's
// bookkeeping, not about another instance.
//
// The lab must be left exactly as it was found, so any relay at the test inbox
// is removed before the flow and the one this spec creates is removed after it
// — including when an assertion fails halfway. The seeded lab subscribes no
// relay, so a clean run starts and ends at zero.

import { expect, test } from '@playwright/test';

import { ACCOUNTS } from '../fixtures.mjs';
import { authHeaders } from '../helpers/api.mjs';
import { API_BASE, signIn, signInWithAdminScopes } from '../helpers/session.mjs';
import { grantAdmin } from '../helpers/staff.mjs';

const RELAYS = `${API_BASE}/api/v1/admin/relays`;
const INBOX = 'https://relay.example/actor';

// The console's administration token, kept per instance and account in
// `localStorage` under `nodus-admin/2` as `<host>\t<account>\t<token>`
// (web/crates/web-client/src/state/bridge/admin_token.rs). Read the way
// `readSession` reads the session: it is asserted here, not imported.
async function grantToken(page) {
  const raw = await page.evaluate(() =>
    window.localStorage.getItem('nodus-admin/2'),
  );
  const token = (raw ?? '')
    .split('\n')
    .map((line) => line.split('\t'))
    .find((fields) => fields.length === 3)?.[2];
  expect(token, 'the browser holds the administration grant').toBeTruthy();
  return token;
}

async function listRelays(request, session) {
  const response = await request.get(RELAYS, { headers: authHeaders(session) });
  expect(response.status(), 'GET /api/v1/admin/relays answers 200').toBe(200);
  const relays = await response.json();
  expect(Array.isArray(relays), 'the relay list is an array').toBe(true);
  return relays;
}

async function unsubscribe(request, session, id, allowed) {
  const response = await request.delete(`${RELAYS}/${id}`, {
    headers: authHeaders(session),
  });
  expect(
    allowed,
    `DELETE /api/v1/admin/relays/${id} answers ${allowed.join(' or ')}`,
  ).toContain(response.status());
  return response;
}

// The administration door and its grouped sidebar are drawn in the desktop
// rail; narrow shells put the area behind no door at all, so the screen case
// runs where the path it walks exists.
function desktopOnly(testInfo) {
  test.skip(
    testInfo.project.name !== 'desktop',
    'the administration door and its grouped sidebar are pinned in the desktop rail',
  );
}

test('the relays screen paints the instance sentence when it refuses an inbox', async ({
  page,
  request,
}, testInfo) => {
  desktopOnly(testInfo);
  const session = await signIn(page, ACCOUNTS.admin);
  expect(session.acct, 'the administrator is signed in').toBe('admin');
  // The panels behind the area need the wider grant; obtaining it against the
  // live answer first keeps the refusal the only variable.
  await grantAdmin(page);
  const granted = { token: await grantToken(page) };

  // Nothing in this case may leave a subscription behind, so the list is read
  // before and after through the API rather than inferred from the screen.
  expect(
    await listRelays(request, granted),
    'the seeded lab subscribes no relay',
  ).toHaveLength(0);

  // The postal path, not a URL: page.goto() after sign-in would drop the
  // session, so the door and the section link are the app's own anchors.
  await page.getByRole('link', { name: 'Administration', exact: true }).click();
  const relaysLink = page
    .locator('nav[aria-label="Administration"]')
    .getByRole('link', { name: 'Relays', exact: true });
  await expect(relaysLink, 'the area offers the Relays section').toBeVisible();
  await relaysLink.click();
  await page.waitForURL(/\/admin\/relays$/, { timeout: 30_000 });

  await expect(
    page.getByRole('heading', { name: 'Relays', exact: true }),
    'the section draws its panel',
  ).toBeVisible();
  await expect(
    page.getByText('This instance relays to no servers', { exact: true }),
    'an instance with no subscription says so before anything is typed',
  ).toBeVisible();

  await page.locator('#relay-inbox').fill('not a url');
  // The instance's own answer, taken off the wire: the sentence the screen must
  // paint is the one the backend wrote, not one this spec assumes.
  const [answer] = await Promise.all([
    page.waitForResponse(
      (response) =>
        response.request().method() === 'POST' &&
        new URL(response.url()).pathname === '/api/v1/admin/relays',
      { timeout: 30_000 },
    ),
    page.getByRole('button', { name: 'Add relay' }).click(),
  ]);
  expect(answer.status(), 'the instance refuses the inbox').toBe(422);
  const sentence = (await answer.json()).error;
  expect(sentence, 'the refusal names what an inbox has to be').toMatch(
    /https URL/,
  );

  // One alert, not a toast beside it: the refusal is the panel's own sentence.
  await expect(page.locator('[role="alert"]'), 'one refusal is painted').toHaveCount(1);
  const refusal = page.locator('[role="alert"]');
  await expect(
    refusal,
    "the screen paints the instance's sentence, not the transport's status",
  ).toHaveText(sentence);
  await expect(refusal).not.toContainText('422');

  await expect(
    page.getByText('This instance relays to no servers', { exact: true }),
    'a refused inbox is not drawn as a row',
  ).toBeVisible();
  expect(
    await listRelays(request, granted),
    'the refused attempt left nothing subscribed',
  ).toHaveLength(0);
});

test('an admin-scoped token subscribes and unsubscribes a relay', async ({
  page,
  request,
}) => {
  const session = await signInWithAdminScopes(page, ACCOUNTS.admin);

  // Converge on a clean slate: a previous interrupted run may have left the
  // test inbox subscribed, and POST would then answer 422 instead of 200.
  const before = await listRelays(request, session);
  for (const relay of before.filter((relay) => relay.inbox_url === INBOX)) {
    await unsubscribe(request, session, relay.id, [200, 204]);
  }
  const baseline = (await listRelays(request, session)).length;

  let created = null;
  try {
    // The form shape the console sends; the handler accepts form or JSON.
    const added = await request.post(RELAYS, {
      headers: authHeaders(session),
      form: { inbox_url: INBOX },
    });
    expect(added.status(), 'POST /api/v1/admin/relays answers 200').toBe(200);
    const relay = await added.json();
    expect(relay.inbox_url).toBe(INBOX);
    expect(relay.id, 'the new subscription carries an id').toBeTruthy();
    expect(relay.state, 'a queued subscription starts pending').toBe('pending');
    created = relay.id;

    const duplicate = await request.post(RELAYS, {
      headers: authHeaders(session),
      form: { inbox_url: INBOX },
    });
    expect(duplicate.status(), 'subscribing twice answers 422').toBe(422);
    expect((await duplicate.json()).error).toMatch(/already subscribed/);

    const malformed = await request.post(RELAYS, {
      headers: authHeaders(session),
      form: { inbox_url: 'not a url' },
    });
    expect(malformed.status(), 'a malformed inbox answers 422').toBe(422);
    expect((await malformed.json()).error).toMatch(/https URL/);

    await unsubscribe(request, session, created, [200, 204]);
    created = null;

    const after = await listRelays(request, session);
    expect(after, 'the list is back to its previous length').toHaveLength(baseline);
    expect(
      after.filter((relay) => relay.inbox_url === INBOX),
      'the test inbox is no longer subscribed',
    ).toHaveLength(0);
  } finally {
    if (created) {
      // Cleanup after a failed assertion must not become a second failure of
      // its own, so a 404 (already gone) is tolerated here only.
      await request.delete(`${RELAYS}/${created}`, { headers: authHeaders(session) });
    }
  }
});

test('a staff token without the admin family is refused the scope it lacks', async ({
  page,
  request,
}) => {
  const session = await signIn(page, ACCOUNTS.admin);

  const response = await request.get(RELAYS, { headers: authHeaders(session) });
  expect(response.status()).toBe(403);
  expect(
    (await response.json()).error,
    'the refusal names the scope the token lacks',
  ).toBe('This action requires the admin:read scope');
});

test('a token from a non-staff account is refused for the missing role', async ({
  page,
  request,
}) => {
  const session = await signIn(page, ACCOUNTS.ada);

  const response = await request.get(RELAYS, { headers: authHeaders(session) });
  expect(response.status()).toBe(403);
  expect(
    (await response.json()).error,
    'the role is checked before the scope, so this door names the role',
  ).toBe('Administrator access is required');
});
