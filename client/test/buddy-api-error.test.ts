import assert from 'node:assert/strict';
import test from 'node:test';
import { POST_BODY_MAX_CHARS, PostBodySchema, PostEditSchema } from '@unleashd/shared';
import { errorText } from '../src/components/buddies/api';

// Fix-guard: owner hit the old 32,000-character limit and saw a raw Zod JSON dump (post_01a2bd81).
test('post schemas accept large bodies up to POST_BODY_MAX_CHARS and reject larger ones cleanly', () => {
  const large = 'x'.repeat(40_000);
  assert.equal(PostBodySchema.safeParse({ body: large, key: 'k1' }).success, true);
  assert.equal(PostEditSchema.safeParse({ body: large, baseRevision: 1, key: 'k2' }).success, true);

  const atCap = 'y'.repeat(POST_BODY_MAX_CHARS);
  assert.equal(PostBodySchema.safeParse({ body: atCap, key: 'k3' }).success, true);
  assert.equal(PostEditSchema.safeParse({ body: atCap, baseRevision: 1, key: 'k4' }).success, true);

  const tooBig = PostBodySchema.safeParse({ body: 'z'.repeat(POST_BODY_MAX_CHARS + 1), key: 'k5' });
  assert.equal(tooBig.success, false);
  const formatted = errorText(tooBig.error);
  assert.equal(formatted.startsWith('body: '), true);
  assert.equal(formatted.includes(`${POST_BODY_MAX_CHARS}`), true);
  assert.equal(formatted.trim().startsWith('['), false);
});
