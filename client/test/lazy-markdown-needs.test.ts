import assert from 'node:assert/strict';
import test from 'node:test';
import { markdownNeeds } from '../src/utils/lazyMarkdownPlugins';

/** Fix-guard (perf audit 2026-12-14): plain text must not pull KaTeX or highlight.js. */
test('plain text needs no plugin chunk', () => {
  assert.deepEqual(markdownNeeds('hello **world**, `x` and a list\n- a'), {
    math: false,
    code: false,
  });
});

test('math and fences each ask only for their own chunk', () => {
  assert.deepEqual(markdownNeeds('cost is $5'), { math: true, code: false });
  assert.deepEqual(markdownNeeds('see \\(x\\) and \\[y\\]').math, true);
  assert.deepEqual(markdownNeeds('text\n```ts\nlet a\n```'), { math: false, code: true });
  assert.deepEqual(markdownNeeds('~~~\ncode\n~~~').code, true);
});
