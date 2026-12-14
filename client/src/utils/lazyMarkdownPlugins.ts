import { useEffect, useState } from 'react';
import type { PluggableList } from 'unified';
import { type MarkdownFlavor, type MarkdownPipeline, markdownPipeline } from './markdown-pipeline';

/**
 * ONE loading path for rehype-katex/highlight so Rollup splits them from the entry chunk. Never add
 * a static import of rehype-katex, katex CSS or highlight.js styles anywhere in client/src. See
 * docs/client-rationale.md#lazy-markdown-plugins.
 */

/** Stable module constant — an unloaded render must not churn react-markdown. */
const NO_PLUGINS: PluggableList = [];

// Fix-guard (perf audit 2026-12-14): the first markdown render loaded KaTeX (79 KB gz) and
// highlight.js (53 KB gz) together, even for plain text. Each loads only when the text needs it.
// Guard: client/test/lazy-markdown-needs.test.ts.
export interface MarkdownNeeds {
  readonly math: boolean;
  readonly code: boolean;
}

const MATH = /\$|\\\(|\\\[/;
const FENCE = /^ {0,3}(```|~~~)/m;

/** What `text` needs beyond plain markdown. Conservative: a stray `$` loads KaTeX. */
export function markdownNeeds(text: string): MarkdownNeeds {
  return { math: MATH.test(text), code: FENCE.test(text) };
}

type Plugin = PluggableList[number];
const modules: { code?: Plugin; math?: Plugin } = {};
const inFlight: { code?: Promise<void>; math?: Promise<void> } = {};
/** One stable list per need combination: an unloaded or settled render must not churn react-markdown. */
const lists = new Map<string, PluggableList>();

/**
 * The CSS is imported with its plugin (not from a component) so Vite emits it as an
 * async style chunk instead of inlining it into the entry stylesheet.
 */
function loadModule(kind: 'code' | 'math'): Promise<void> {
  inFlight[kind] ??= (
    kind === 'code'
      ? Promise.all([
          import('rehype-highlight'),
          import('highlight.js/styles/base16/solarized-dark.css'),
        ]).then(([mod]) => {
          modules.code = mod.default as Plugin;
        })
      : Promise.all([import('rehype-katex'), import('katex/dist/katex.min.css')]).then(([mod]) => {
          modules.math = mod.default as Plugin;
        })
  ).catch(() => {
    // Plugins are optional — markdown still renders without them.
    inFlight[kind] = undefined;
  });
  return inFlight[kind] as Promise<void>;
}

/** The plugin list when everything `need` asks for has loaded, else null. */
function settled(need: MarkdownNeeds): PluggableList | null {
  if ((need.code && !modules.code) || (need.math && !modules.math)) return null;
  const key = `${need.code ? 'c' : ''}${need.math ? 'm' : ''}`;
  let list = lists.get(key);
  if (!list) {
    list = [need.code ? modules.code : null, need.math ? modules.math : null].filter(
      (p): p is Plugin => p != null
    );
    lists.set(key, list);
  }
  return list;
}

/**
 * Returns `[]` until what `text` needs has loaded, then the stable plugin list.
 * Plain text never loads either chunk.
 */
export function useLazyMarkdownPlugins(text: string): PluggableList {
  const { math, code } = markdownNeeds(text);
  const [, setLoaded] = useState(0);
  const ready = settled({ math, code });

  useEffect(() => {
    if (ready) return;
    let cancelled = false;
    void Promise.all([code ? loadModule('code') : null, math ? loadModule('math') : null]).then(
      () => {
        if (!cancelled) setLoaded((n) => n + 1);
      }
    );
    return () => {
      cancelled = true;
    };
  }, [ready, math, code]);

  return ready ?? NO_PLUGINS;
}

/**
 * The frozen processor for `flavor` plus whatever rehype plugins have loaded.
 * Hand it to `renderMarkdownCached` / `renderMarkdownLive`
 * (utils/markdown-pipeline) — never render chat or channel text through
 * react-markdown's `<Markdown>`, which rebuilds and re-freezes the whole
 * processor on every render.
 */
export function useMarkdownPipeline(flavor: MarkdownFlavor, text: string): MarkdownPipeline {
  return markdownPipeline(flavor, useLazyMarkdownPlugins(text));
}
