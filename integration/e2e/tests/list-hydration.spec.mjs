// Functional: the five read-only list screens arrive as adopted shells. Each
// route serves the markers, the shell seed and the screen's own content in the
// first document response, and the client adopts that paint without a panic or
// an error on the console.
//
// The wiring under test: web 3add2bc renders `/saved/bookmarks`,
// `/saved/favourites`, `/messages`, `/scheduled` and `/directory` through the
// shell (`web/crates/web-server/src/pages.rs`, `render_shell_pages_with_style`)
// and `document.rs` marks `#app` with `data-hydrate data-shell` and ships the
// seed in `#nodus-shell`; with NODUS_TRY_HYDRATE=1 the client adopts that root
// (`web/crates/web-client/src/boot.rs`, `mount_app`) instead of mounting blind.
// The markers promise the client's node sequence is the one the server painted,
// so the assertions below read the served bytes, not only the live DOM: a
// document that arrives without them can still pass a "the page works" check
// while the client has thrown the server's paint away.
//
// The saved shelves are the two routes whose content is not in the seed, so
// each saved test bookmarks (or favourites) Grace's first post through the REST
// surface for the length of the test and removes the mark again afterwards.
// The same post is the fixture both shelves read; a missing card fails the test
// rather than skipping it.
//
// The console assertion is narrow on purpose. web c7fbe1c made the first
// `POST /api/session/style` wait for the session announcement; before that fix
// the post landed without the cookie and the server answered 401, a failure
// that looked cosmetic for days. The per-route tests watch the first document
// load and require every style post to be answered 200; the last test restores
// a stored session in a context with no cookie, which is the arrangement where
// that race can actually happen.
//
// These are the specs that do navigate with `page.goto` after the helper signs
// in. The sign-in helper lands on `/home` by client-side navigation because a
// full reload re-reads the stored host (integration/README.md, limitations),
// but the served bytes only exist on a document load. The helper's session is
// kept by re-announcing it to `/api/session` at the canonical origin first: the
// client's own announcement is fire-and-forget, so without that handoff the
// document request can overtake the cookie and be painted signed-out.

import { expect, test } from '@playwright/test';

import {
  ACCOUNTS,
  BROWSER_ORIGIN,
  INSTANCE_HOST,
  POSTS,
} from '../fixtures.mjs';
import {
  accountStatuses,
  bookmarkStatus,
  favouriteStatus,
  lookupAccount,
  unbookmarkStatus,
  unfavouriteStatus,
} from '../helpers/api.mjs';
import { signIn } from '../helpers/session.mjs';

const ROUTES = [
  {
    path: '/saved/bookmarks',
    label: 'Bookmarks',
    heading: 'Saved',
    description: 'Your favourites and bookmarks, newest first.',
    shelf: 'bookmark',
  },
  {
    path: '/saved/favourites',
    label: 'Favourites',
    heading: 'Saved',
    description: 'Your favourites and bookmarks, newest first.',
    shelf: 'favourite',
  },
  {
    path: '/messages',
    label: 'Messages',
    heading: 'Messages',
    description: 'Direct conversations with other accounts. Opening one marks it read.',
  },
  {
    path: '/scheduled',
    label: 'Scheduled',
    heading: 'Scheduled',
    description: 'Posts waiting to be published. Write one from the box above the home timeline.',
  },
  {
    path: '/directory',
    label: 'People',
    heading: 'People',
    description: 'Accounts this instance suggests, most active first.',
  },
];

/// The count of status cards in a served document. The markup is the client's
/// (`web/crates/ui/src/components/status/card/mod.rs`) and the server paints the
/// same card through `status_card_view` (`web/crates/web-server/src/rows.rs`).
function servedCards(html) {
  return (html.match(/<li class="card /g) ?? []).length;
}

/// The session the client stores is a `#app` promise too: with the cookie
/// missing the server paints the signed-out door and no markers at all, which
/// is a different document from the adopted one this spec is about. Announcing
/// the token here installs the cookie before the document request, so the
/// response under test is the signed-in paint deterministically instead of a
/// race against the client's own fire-and-forget announcement.
async function announceSession(page, session) {
  const status = await page.evaluate(
    async ({ host, token }) => {
      const response = await fetch('/api/session', {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ host, token }),
      });
      return response.status;
    },
    { host: INSTANCE_HOST, token: session.token },
  );
  expect(status, 'the session is announced at the canonical origin').toBe(200);
}

/// Grace's first seeded post, marked on `shelf` for the test's length. The
/// fixture is created through the API, not read from the database, and the
/// caller removes the mark in a `finally`.
async function saveSeededPost(page, session, shelf) {
  const grace = await lookupAccount(page.request, session, ACCOUNTS.grace.username);
  const statuses = await accountStatuses(page.request, session, grace.id);
  const status = statuses.find((entry) => entry.content.includes(POSTS.graceFirst));
  expect(status, 'the seed left Grace her first post').toBeTruthy();
  if (shelf === 'bookmark') {
    await bookmarkStatus(page.request, session, status.id);
  } else {
    await favouriteStatus(page.request, session, status.id);
  }
  return status;
}

async function unsaveSeededPost(page, session, shelf, status) {
  if (shelf === 'bookmark') {
    await unbookmarkStatus(page.request, session, status.id);
  } else {
    await unfavouriteStatus(page.request, session, status.id);
  }
}

/// Everything the console, the page's requests and the client's session calls
/// say during one document load. The listeners are attached before the
/// navigation, so the first paint is what they describe.
function watchFirstLoad(page) {
  const consoleErrors = [];
  const pageErrors = [];
  const foreignRequests = [];
  const sessionResponses = [];
  const browserOrigin = new URL(BROWSER_ORIGIN).origin;

  const onConsole = (message) => {
    if (message.type() === 'error') consoleErrors.push(message.text());
  };
  const onPageError = (error) => pageErrors.push(error.message);
  const onRequest = (request) => {
    const url = new URL(request.url());
    if (url.origin !== browserOrigin) foreignRequests.push(request.url());
  };
  const onResponse = (response) => {
    const path = new URL(response.url()).pathname;
    if (path.startsWith('/api/session')) {
      sessionResponses.push({
        method: response.request().method(),
        path,
        status: response.status(),
      });
    }
  };

  page.on('console', onConsole);
  page.on('pageerror', onPageError);
  page.on('request', onRequest);
  page.on('response', onResponse);

  return {
    stop() {
      page.off('console', onConsole);
      page.off('pageerror', onPageError);
      page.off('request', onRequest);
      page.off('response', onResponse);
      return { consoleErrors, pageErrors, foreignRequests, sessionResponses };
    },
  };
}

/// The 401 the fix removed. `sessionResponses` is in response order; a style
/// post is only allowed to be answered by the cookie the announcement installs.
function expectStyleSyncWasAuthorized(sessionResponses) {
  const style = sessionResponses.filter((entry) => entry.path === '/api/session/style');
  expect(
    style.filter((entry) => entry.status === 401),
    'the style sync never posts before the session exists',
  ).toEqual([]);
  expect(style.length, 'the client did sync its style on this load').toBeGreaterThan(0);
  expect(
    style.every((entry) => entry.status === 200),
    `every style sync answered 200, got ${JSON.stringify(style)}`,
  ).toBe(true);
}

function expectCleanFirstLoad({ consoleErrors, pageErrors, foreignRequests }) {
  expect(foreignRequests, 'the document reads nothing off this instance').toEqual([]);
  expect(pageErrors, 'the adopted tree never throws').toEqual([]);
  expect(consoleErrors, 'the console is clean on a first document load').toEqual([]);
}

function waitForClient(page) {
  return page.waitForFunction(() => window.__nodus === true, null, { timeout: 30_000 });
}

for (const route of ROUTES) {
  test(`${route.path} arrives adopted and paints the ${route.heading} screen`, async ({
    page,
  }) => {
    const session = await signIn(page, ACCOUNTS.ada);
    const fixture = route.shelf
      ? await saveSeededPost(page, session, route.shelf)
      : null;

    try {
      await announceSession(page, session);
      const watch = watchFirstLoad(page);
      try {
        const document = await page.goto(route.path);
        expect(document?.status(), `${route.path} is served`).toBe(200);
        const html = await document.text();

        // 1. The adopted document really is adopted: the server painted the
        // shell and promised the client its node sequence.
        expect(
          html,
          'the served document marks #app as an adopted shell',
        ).toContain('id="app" data-hydrate data-shell');
        expect(html, 'the served document carries the shell seed').toContain(
          '<script id="nodus-shell" type="application/json">',
        );
        expect(
          html,
          'the server titled the document for the reader it served',
        ).toContain(`<title>${route.label} · ${session.acct}</title>`);

        // 2. The server painted the screen itself, not a placeholder.
        expect(
          html,
          `the server painted the ${route.heading} description`,
        ).toContain(route.description);
        if (fixture) {
          expect(html, 'the server painted the saved status').toContain(POSTS.graceFirst);
          expect(servedCards(html), 'the served shelf has a status card').toBeGreaterThan(0);
        }

        // 1. The live DOM is that same adopted tree: the markers survive, the
        // client ran, and the heading is the one the server painted.
        await expect(
          page.locator('#app[data-hydrate][data-shell]'),
          'the client adopts the marked root',
        ).toHaveCount(1);
        await waitForClient(page);
        await expect(
          page.getByRole('heading', { level: 1, name: route.heading, exact: true }),
          `the ${route.heading} heading is painted`,
        ).toBeVisible();
        if (fixture) {
          await expect(
            page.locator('li.card').filter({ hasText: POSTS.graceFirst }),
            'the saved status is a live card',
          ).toBeVisible();
        }

        // Give the client's post-mount sync a moment: the style posts are
        // issued from the boot path and a late 401 must still fail here.
        await page.waitForTimeout(1_500);

        const report = watch.stop();
        expectCleanFirstLoad(report);
        expectStyleSyncWasAuthorized(report.sessionResponses);
      } finally {
        watch.stop();
      }
    } finally {
      if (fixture) await unsaveSeededPost(page, session, route.shelf, fixture);
    }
  });
}

test('a restored session syncs style only after its announcement', async ({ browser }) => {
  // Sign in once to obtain the exact record the client stores, then use a new
  // context without cookies: that is a restore, the arrangement where the old
  // code posted the style before the announcement and got a 401.
  const setupContext = await browser.newContext({ baseURL: BROWSER_ORIGIN });
  const setupPage = await setupContext.newPage();
  await signIn(setupPage, ACCOUNTS.ada);
  const record = await setupPage.evaluate(() => window.localStorage.getItem('nodus.session'));
  expect(record, 'the sign-in stored a session record').toBeTruthy();
  await setupContext.close();

  const context = await browser.newContext({ baseURL: BROWSER_ORIGIN });
  expect(
    await context.cookies(BROWSER_ORIGIN),
    'a fresh context starts without the session cookie',
  ).toEqual([]);
  const page = await context.newPage();
  await page.addInitScript((stored) => {
    window.localStorage.setItem('nodus.session', stored);
  }, record);

  try {
    const watch = watchFirstLoad(page);
    try {
      const document = await page.goto('/saved/bookmarks');
      expect(document?.status(), 'the restored document is served').toBe(200);
      await waitForClient(page);
      await page.waitForTimeout(2_000);

      const report = watch.stop();
      expect(
        report.sessionResponses.some(
          (entry) =>
            entry.method === 'POST' &&
            entry.path === '/api/session' &&
            entry.status === 200,
        ),
        'the client announced the stored session',
      ).toBe(true);
      expectCleanFirstLoad(report);
      expectStyleSyncWasAuthorized(report.sessionResponses);
    } finally {
      watch.stop();
    }
  } finally {
    await context.close();
  }
});
