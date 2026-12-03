// Functional: the library shelf and the reader against the lab's own API.
//
// Nothing here is seeded: the spec uploads its pictures, publishes the statuses that
// carry them, creates both libraries through `POST /api/v1/libraries`, and appends the
// statuses as items. What it then reads is the same book a reader would open — the
// contract in nodus-backend/docs/19-library.md §7, numbered there and named here:
//
//   3  a spread is two pages within one status (1 alone, 2 a spread, 3 a spread plus a
//      single), and never crosses a status boundary
//   4  right to left: page 0 on the right, page 1 on the left
//   8  the strip concatenates with zero gap in one scroll container
//   12 the saved page is restored, and the cover is skipped when it is not the answer
//   15 a status with no attachments is a text page, not a hole
//   16 a deleted status is a visible placeholder that keeps its position
//
// The fixture is one book of five chapters carrying 1, 2, 3, 0 and (deleted) 1 pages,
// plus a strip over the same three picture posts.

import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

import { expect, test } from '@playwright/test';

import { ACCOUNTS, BASE_URL } from '../fixtures.mjs';
import { authHeaders } from '../helpers/api.mjs';
import { navigate } from '../helpers/navigation.mjs';
import { signIn } from '../helpers/session.mjs';

const FIXTURE = fileURLToPath(new URL('../fixtures/status-image.png', import.meta.url));

/// A multipart upload whose bytes are unique per call.
///
/// The drive is content-addressed: an upload whose bytes the account already holds is
/// answered with the row it stored before, and that row belongs to the status that
/// published it. A nonce past the end of the PNG keeps every page a separate attachment;
/// decoders stop at IEND, so the picture itself is unchanged.
let uploaded = 0;
async function upload(request, session, description) {
  uploaded += 1;
  const response = await request.post(`${BASE_URL}/api/v1/media`, {
    headers: authHeaders(session),
    multipart: {
      file: {
        name: `page-${uploaded}.png`,
        mimeType: 'image/png',
        buffer: Buffer.concat([readFileSync(FIXTURE), Buffer.from(`\npage-${uploaded}`)]),
      },
      description,
    },
  });
  if (!response.ok()) {
    throw new Error(`POST /api/v1/media failed with HTTP ${response.status()}`);
  }
  return (await response.json()).id;
}

/// A status carrying `count` pictures, `undefined` description meaning none.
async function publish(request, session, text, descriptions) {
  const mediaIds = [];
  for (const description of descriptions) {
    mediaIds.push(await upload(request, session, description ?? ''));
  }
  const response = await request.post(`${BASE_URL}/api/v1/statuses`, {
    headers: authHeaders(session),
    data: { status: text, media_ids: mediaIds },
  });
  if (!response.ok()) {
    throw new Error(`POST /api/v1/statuses failed with HTTP ${response.status()}`);
  }
  return response.json();
}

/// A library created through the owner route, as the shelf will list it.
async function createLibrary(request, session, { slug, name, format }) {
  const response = await request.post(`${BASE_URL}/api/v1/libraries`, {
    headers: authHeaders(session),
    data: { slug, name, summary: `${name} fixture`, format, visibility: 'private' },
  });
  if (!response.ok()) {
    throw new Error(`POST /api/v1/libraries failed with HTTP ${response.status()}`);
  }
  return response.json();
}

/// Appends statuses to a library in one call; order is position order.
async function append(request, session, id, statusIds) {
  const response = await request.post(`${BASE_URL}/api/v1/libraries/${id}/items`, {
    headers: authHeaders(session),
    data: { status_ids: statusIds },
  });
  if (!response.ok()) {
    throw new Error(`POST /api/v1/libraries/${id}/items failed with HTTP ${response.status()}`);
  }
  return response.json();
}

// §7.16 wants "this page was deleted" on a post its author removed. It failed while the
// API answered `reason: "restricted"` for both cases (deletion is a flag on a row that
// still exists, so the item kept its `status_id` and took the wrong branch);
// nodus-backend#62 separated the two reasons, and the sentence is now the one this test
// asks for. A plain assertion from here on: a regression must read red again.
test('a deleted post reads as deleted, not as restricted', async ({ page }) => {
  const session = await signIn(page, ACCOUNTS.ada);
  const request = page.request;
  const suffix = Date.now().toString(36);
  let library = null;
  let status = null;

  try {
    status = await publish(request, session, `libraries tombstone ${suffix}`, ['Gone']);
    library = await createLibrary(request, session, {
      slug: `tombstone-${suffix}`,
      name: `Tombstone ${suffix}`,
      format: 'pages-rtl',
    });
    await append(request, session, library.id, [status.id]);
    await request.delete(`${BASE_URL}/api/v1/statuses/${status.id}`, {
      headers: authHeaders(session),
    });

    await navigate(page, '/libraries');
    await page.getByRole('button', { name: new RegExp(`Tombstone ${suffix}`) }).click();
    await page.getByRole('button', { name: 'Open' }).click();

    await expect(page.locator('[data-page="1"]')).toBeVisible();
    await expect(page.getByText('this page was deleted.')).toBeVisible();
    await expect(page.getByText('this page is not available to you.')).toHaveCount(0);
  } finally {
    if (library) {
      await request.delete(`${BASE_URL}/api/v1/libraries/${library.id}`, {
        headers: authHeaders(session),
      });
    }
    if (status) {
      await request.delete(`${BASE_URL}/api/v1/statuses/${status.id}`, {
        headers: authHeaders(session),
      });
    }
  }
});

test('both formats read a library the API created, with no seeded row', async ({ page }) => {
  const session = await signIn(page, ACCOUNTS.ada);
  const request = page.request;
  const suffix = Date.now().toString(36);
  const statuses = [];
  const libraries = [];
  let doomed;

  try {
    // Five chapters: one picture, two, three, a text page, and a picture whose status is
    // deleted after it is shelved, which is what makes a tombstone.
    const single = await publish(request, session, `libraries one ${suffix}`, ['A green door']);
    const pair = await publish(request, session, `libraries two ${suffix}`, ['A blue boat', null]);
    const triple = await publish(request, session, `libraries three ${suffix}`, ['P1', 'P2', 'P3']);
    const text = await publish(request, session, `libraries text ${suffix}`, []);
    doomed = await publish(request, session, `libraries gone ${suffix}`, ['Doomed']);
    statuses.push(single.id, pair.id, triple.id, text.id, doomed.id);

    const book = await createLibrary(request, session, {
      slug: `spreads-${suffix}`,
      name: `Spreads ${suffix}`,
      format: 'pages-rtl',
    });
    libraries.push(book.id);
    await append(request, session, book.id, [single.id, pair.id, triple.id, text.id, doomed.id]);
    // The status leaves the library as a gap, not as a shorter book.
    await request.delete(`${BASE_URL}/api/v1/statuses/${doomed.id}`, {
      headers: authHeaders(session),
    });

    const strip = await createLibrary(request, session, {
      slug: `strip-${suffix}`,
      name: `Strip ${suffix}`,
      format: 'strip',
    });
    libraries.push(strip.id);
    await append(request, session, strip.id, [single.id, pair.id, triple.id]);

    // The shelf is a read of the same route: the card is the library the API made.
    await navigate(page, '/libraries');
    await expect(page.getByRole('heading', { name: 'Libraries' })).toBeVisible();
    await page.getByRole('button', { name: new RegExp(`Spreads ${suffix}`) }).click();

    // 1: the cover stands alone and carries no page number.
    await expect(page.getByRole('button', { name: 'Open' })).toBeVisible();
    await expect(page.locator('[data-page]')).toHaveCount(0);
    await page.getByRole('button', { name: 'Open' }).click();

    // 3+4: one picture is a single page, alone in the right-hand cell of a
    // right-bound book. Measure against the spread, not the viewport: below
    // `xl` the app's scrollbar narrows the content box, so half the viewport
    // is not the spread's midpoint.
    const spread = await page.locator('[data-spread]').boundingBox();
    expect(spread, 'the spread is painted').not.toBeNull();
    const first = await page.locator('[data-page="1"]').boundingBox();
    expect(first, 'the first picture is page 1').not.toBeNull();
    expect(first.x, 'a lone page sits in the right-hand cell').toBeGreaterThanOrEqual(
      spread.x + spread.width / 2,
    );

    // Two pictures are one spread: page 2 on the right, page 3 on the left.
    await page.keyboard.press('ArrowLeft');
    const right = await page.locator('[data-page="2"]').boundingBox();
    const left = await page.locator('[data-page="3"]').boundingBox();
    expect(right).not.toBeNull();
    expect(left).not.toBeNull();
    expect(right.x, 'page 0 of a spread is the right-hand page').toBeGreaterThan(left.x);
    // 14: an empty description is announced by its page, and the author is told.
    await expect(page.getByRole('img', { name: /page 3, no description/ })).toBeVisible();
    await expect(page.getByText('No alt text')).toBeVisible();

    // Three pictures are a spread and then a single page — never paired with the next
    // status's first picture.
    await page.keyboard.press('ArrowLeft');
    await expect(page.locator('[data-page="4"]')).toBeVisible();
    await expect(page.locator('[data-page="5"]')).toBeVisible();
    await page.keyboard.press('ArrowLeft');
    await expect(page.locator('[data-page="6"]')).toBeVisible();
    await expect(page.locator('[data-page="7"]')).toHaveCount(0);

    // 15: no attachments is a text page, drawn rather than skipped.
    await page.keyboard.press('ArrowLeft');
    await expect(page.getByText(`libraries text ${suffix}`)).toBeVisible();
    await expect(page.locator('[data-page="7"] img')).toHaveCount(0);

    // 16: the deleted status keeps its page and places a placeholder there, so the
    // reader is never handed a book that silently skips. Which sentence the placeholder
    // carries is the second test's business, because the API gets that reason wrong today
    // (nodus-backend issue #62).
    await page.keyboard.press('ArrowLeft');
    await expect(page.locator('[data-page="8"]')).toBeVisible();
    await expect(page.getByText('page 8')).toBeVisible();

    // 12: the spread just read is saved, and reopening the book restores it rather than
    // the cover. A full document reload drops the stored session (integration/README.md),
    // so the proof is a client-side leave and return, which re-reads progress through the
    // same path a reload would.
    await page.keyboard.press('Home');
    await page.keyboard.press('ArrowLeft');
    await page.keyboard.press('ArrowLeft');
    await expect(page.locator('[data-page="2"]')).toBeVisible();
    await expect
      .poll(async () => {
        const response = await request.get(`${BASE_URL}/api/v1/libraries/${book.id}/progress`, {
          headers: authHeaders(session),
        });
        // `GET …/progress` answers the record itself, not a `{"progress": …}`
        // envelope (web c92d6a0 has the reader take the same bare shape). `status_id`
        // is the status the position is keyed by, which is what the book restores.
        return (await response.json()).status_id ?? null;
      })
      .toBe(pair.id);

    await navigate(page, '/libraries');
    await page.getByRole('button', { name: new RegExp(`Spreads ${suffix}`) }).click();
    await expect(page.locator('[data-page="2"]')).toBeVisible();
    await expect(page.getByRole('button', { name: 'Open' })).toHaveCount(0);

    // 8: the strip flattens the same posts into one run with no gap, in one scroller.
    await navigate(page, '/libraries');
    await page.getByRole('button', { name: new RegExp(`Strip ${suffix}`) }).click();
    const sections = page.locator('[data-status]');
    await expect(sections).toHaveCount(3);
    await expect(sections.nth(0).locator('img')).toHaveCount(1);
    await expect(sections.nth(1).locator('img')).toHaveCount(2);
    const upper = await sections.nth(0).boundingBox();
    const lower = await sections.nth(1).boundingBox();
    expect(upper).not.toBeNull();
    expect(lower).not.toBeNull();
    expect(Math.round(lower.y - (upper.y + upper.height)), 'zero vertical gap').toBe(0);
    await expect(page.locator('.overflow-y-auto')).toHaveCount(1);
  } finally {
    // Libraries first: deleting a library drops its items, so the statuses below are
    // then unreferenced and deletable.
    for (const id of libraries) {
      await request.delete(`${BASE_URL}/api/v1/libraries/${id}`, { headers: authHeaders(session) });
    }
    for (const id of statuses) {
      await request.delete(`${BASE_URL}/api/v1/statuses/${id}`, { headers: authHeaders(session) });
    }
  }
});
