// markdown.ts — marked + highlight.js + DOMPurify pipeline (docs/WEB_DESIGN.md §8).
// The SPA's only dangerous-HTML entry point: marked/hljs output must pass
// DOMPurify's whitelist; the diff's inline syntax highlighting reuses this
// module's sanitizeHtml — no private innerHTML openings. Logic mirrors the legacy static/js/markdown.js one-to-one.

import { marked, Parser, TextRenderer, type Token } from 'marked'
import type { ArtifactRef } from '../protocol/events'
import DOMPurify from 'dompurify'
// hljs registered on demand: only bundle the languages covered by the diff
// highlight whitelist (lib/diff.ts EXT_TO_LANG) — highlight.js/lib/common's
// full ~40 languages are among the shared chunk's largest single items; registering a subset shaves off roughly another quarter of the size.
import hljs from 'highlight.js/lib/core'
import type { LanguageFn } from 'highlight.js'
import bash from 'highlight.js/lib/languages/bash'
import c from 'highlight.js/lib/languages/c'
import cpp from 'highlight.js/lib/languages/cpp'
import csharp from 'highlight.js/lib/languages/csharp'
import css from 'highlight.js/lib/languages/css'
import diff from 'highlight.js/lib/languages/diff'
import go from 'highlight.js/lib/languages/go'
import graphql from 'highlight.js/lib/languages/graphql'
import ini from 'highlight.js/lib/languages/ini'
import java from 'highlight.js/lib/languages/java'
import javascript from 'highlight.js/lib/languages/javascript'
import json from 'highlight.js/lib/languages/json'
import kotlin from 'highlight.js/lib/languages/kotlin'
import less from 'highlight.js/lib/languages/less'
import lua from 'highlight.js/lib/languages/lua'
import makefile from 'highlight.js/lib/languages/makefile'
import markdownLang from 'highlight.js/lib/languages/markdown'
import perl from 'highlight.js/lib/languages/perl'
import php from 'highlight.js/lib/languages/php'
import python from 'highlight.js/lib/languages/python'
import r from 'highlight.js/lib/languages/r'
import ruby from 'highlight.js/lib/languages/ruby'
import rust from 'highlight.js/lib/languages/rust'
import scss from 'highlight.js/lib/languages/scss'
import sql from 'highlight.js/lib/languages/sql'
import swift from 'highlight.js/lib/languages/swift'
import typescript from 'highlight.js/lib/languages/typescript'
import xml from 'highlight.js/lib/languages/xml'
import yaml from 'highlight.js/lib/languages/yaml'

const HLJS_LANGS: [string, LanguageFn][] = [
  ['bash', bash],
  ['c', c],
  ['cpp', cpp],
  ['csharp', csharp],
  ['css', css],
  ['diff', diff],
  ['go', go],
  ['graphql', graphql],
  ['ini', ini],
  ['java', java],
  ['javascript', javascript],
  ['json', json],
  ['kotlin', kotlin],
  ['less', less],
  ['lua', lua],
  ['makefile', makefile],
  ['markdown', markdownLang],
  ['perl', perl],
  ['php', php],
  ['python', python],
  ['r', r],
  ['ruby', ruby],
  ['rust', rust],
  ['scss', scss],
  ['sql', sql],
  ['swift', swift],
  ['typescript', typescript],
  ['xml', xml],
  ['yaml', yaml],
]
for (const [name, fn] of HLJS_LANGS) hljs.registerLanguage(name, fn)

const ANSWER_IMAGE_SCHEME = 'loom-image:'
const ANSWER_IMAGE_ID = /^[a-zA-Z0-9_-]+$/

marked.setOptions({ gfm: true, breaks: false })

function escapeHtml(s: string): string {
  return String(s)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
}

// Code block syntax highlighting: hljs when lang is known (its output escapes
// itself), otherwise plain-escape the raw text. The final HTML still passes DOMPurify — belt and braces.
marked.use({
  tokenizer: {
    // marked v15+'s GFM del rule accepts a single ~ (del:/^(~~?).../), which
    // misreads range notations like "100ms~1s", "31~33°C" as strikethrough.
    // Intercept here: a lone single ~ is always consumed as plain text (returning
    // a token prevents the built-in del from matching again); ~~ goes back to the
    // built-in strikethrough (false = fall back). Same semantics as the TUI's escapeLoneTildes (internal/ui/markdown.go).
    del(src: string) {
      // marked's Del token type declaration requires a tokens field; a runtime
      // text token doesn't need one (same behavior as the legacy version, same workaround as the official issue)
      if (src[0] === '~' && src[1] !== '~')
        return { type: 'text', raw: '~', text: '~' } as unknown as never
      return false
    },
  },
  renderer: {
    image({ href, tokens }) {
      // A Loom reference is never a browser URL. While streaming, or when a
      // final reference cannot be resolved, retain its alt text, not a broken image.
      if (href.startsWith(ANSWER_IMAGE_SCHEME))
        return escapeHtml(this.parser.parseInline(tokens, this.parser.textRenderer))
      return false
    },
    code({ text, lang }: { text: string; lang?: string }) {
      const language = normalizeFenceLanguage(lang)
      if (language && hljs.getLanguage(language)) {
        try {
          const html = hljs.highlight(text, { language, ignoreIllegals: true }).value
          return `<pre><code class="hljs language-${escapeHtml(language)}">${html}</code></pre>`
        } catch {
          // hljs may throw on some incomplete fragments; fall back to plain text
        }
      }
      return `<pre><code>${escapeHtml(text)}</code></pre>`
    },
  },
})

// Open external links in a new window without an opener; DOMPurify doesn't filter target by default.
if (DOMPurify.isSupported) {
  DOMPurify.addHook('afterSanitizeAttributes', (node) => {
    if (node.tagName === 'A') {
      node.setAttribute('target', '_blank')
      node.setAttribute('rel', 'noopener noreferrer')
    }
  })
}

const PURIFY_OPTS = {
  USE_PROFILES: { html: true },
  FORBID_TAGS: ['style', 'form', 'input', 'button', 'select', 'textarea'],
  FORBID_ATTR: ['style', 'srcset'],
}

// sanitizeHtml sanitizes an HTML fragment through the shared whitelist.
// Reused by the diff's hljs inline highlighting (hljs output is only span[class]).
export function sanitizeHtml(html: string): string {
  return DOMPurify.sanitize(html, PURIFY_OPTS)
}

type AnswerFigure = { kind: 'image'; artifact: ArtifactRef; caption: string }
export type AnswerMarkdownPart = { kind: 'markdown'; tokens: Token[] } | AnswerFigure

export interface AnswerMarkdown {
  tokens: Token[]
  references: ReadonlyMap<number, { id: string; caption: string }>
  hasImageReference: boolean
}

export function isAnswerImageID(id: string): boolean {
  return ANSWER_IMAGE_ID.test(id)
}

// Inspect the same lexer output we will render. A reference is only actionable
// as an independent top-level paragraph, never as an example in a code block,
// quoted text, link, or list. Rejected image references still opt out of guessing.
export function analyzeAnswerMarkdown(text: string): AnswerMarkdown {
  const source = text.replace(/\r\n?/g, '\n')
  const tokens = marked.lexer(source)
  const references = new Map<number, { id: string; caption: string }>()
  let hasImageReference = false
  if (!source.includes(ANSWER_IMAGE_SCHEME)) return { tokens, references, hasImageReference }

  marked.walkTokens(tokens, (token) => {
    if (token.type === 'image' && token.href.startsWith(ANSWER_IMAGE_SCHEME))
      hasImageReference = true
  })
  if (!hasImageReference) return { tokens, references, hasImageReference }

  const plainText = new TextRenderer()
  const parser = new Parser()
  let offset = 0
  for (const [index, token] of tokens.entries()) {
    const start = offset
    offset += token.raw.length
    if (token.type !== 'paragraph' || !token.tokens) continue
    const content = token.tokens.filter((item) => item.type !== 'text' || item.raw.trim())
    const image = content[0]
    if (
      content.length !== 1 ||
      image.type !== 'image' ||
      !image.tokens ||
      token.raw.trim() !== image.raw
    )
      continue
    const match = /^!\[.+\]\(loom-image:([a-zA-Z0-9_-]+)\)$/.exec(image.raw)
    if (!match || image.href !== ANSWER_IMAGE_SCHEME + match[1]) continue

    const position = start + token.raw.indexOf(image.raw)
    if (
      !source.startsWith(image.raw, position) ||
      !blankLineBoundaries(source, position, image.raw.length)
    )
      continue
    const caption = parser.parseInline(image.tokens, plainText).trim()
    if (caption) references.set(index, { id: match[1], caption })
  }
  return { tokens, references, hasImageReference }
}

function blankLineBoundaries(source: string, start: number, length: number): boolean {
  const previous = source.lastIndexOf('\n', start - 1)
  const before =
    previous <= 0 ||
    /^[ \t]*$/.test(source.slice(source.lastIndexOf('\n', previous - 1) + 1, previous))
  const next = source.indexOf('\n', start + length)
  const end = next < 0 ? -1 : source.indexOf('\n', next + 1)
  return (
    before && (next < 0 || /^[ \t]*$/.test(source.slice(next + 1, end < 0 ? source.length : end)))
  )
}

export function projectAnswerMarkdown(
  { tokens, references }: AnswerMarkdown,
  resolve: (id: string) => ArtifactRef | undefined,
  legacy?: ArtifactRef,
): AnswerMarkdownPart[] | undefined {
  // Indexes are insertion points before top-level tokens. For a legacy image,
  // insert without replacing a token; a modern figure replaces its paragraph.
  const figures = new Map<number, AnswerFigure>()
  for (const [index, { id, caption }] of references) {
    const artifact = resolve(id)
    if (artifact) figures.set(index, { kind: 'image', artifact, caption })
  }
  if (legacy && !figures.size) {
    const afterIntro = tokens.findIndex((token) => token.type === 'paragraph') + 1
    figures.set(afterIntro, { kind: 'image', artifact: legacy, caption: 'Presented image' })
  }
  if (!figures.size) return undefined

  const parts: AnswerMarkdownPart[] = []
  let start = 0
  const flush = (end: number) => {
    const slice = tokens.slice(start, end)
    if (slice.some((token) => token.type !== 'space' && token.type !== 'def')) {
      parts.push({ kind: 'markdown', tokens: slice })
    }
  }
  for (const [index, figure] of figures) {
    flush(index)
    parts.push(figure)
    start = index + (legacy ? 0 : 1)
  }
  flush(tokens.length)
  return parts
}

export function renderMarkdownTokens(tokens: Token[]): string {
  return sanitizeHtml(marked.parser(tokens))
}

// The lexer keeps entity spellings in alt text. Decode them as text, not markup.
export function decodeCaption(text: string): string {
  return (
    DOMPurify.sanitize(text.replaceAll('<', '&lt;'), {
      RETURN_DOM_FRAGMENT: true,
    }).textContent?.trim() || 'Presented image'
  )
}

// highlightToHtml highlights one text fragment with an explicit language and
// returns sanitized HTML; callers fall back to textContent when it returns "".
export function highlightToHtml(text: string, language: string): string {
  if (!text || !language || !hljs.getLanguage(language)) return ''
  const key = text.length >= HL_CACHE_MIN_LEN ? language + '\n' + text : ''
  if (key) {
    const hit = lruGet(hlCache, key)
    if (hit !== undefined) return hit
  }
  try {
    const out = sanitizeHtml(hljs.highlight(text, { language }).value)
    if (key) lruSet(hlCache, key, out, HL_CACHE_CAP)
    return out
  } catch {
    return ''
  }
}

// Bounded LRU shared by renderMarkdown/highlightToHtml: component-level useMemo
// caches die with their component, so a session switch re-parses every message in
// history (large messages: tens of ms each — a visible hitch on re-entry). Small
// texts are cheap to re-render; only strings at/above the threshold are cached,
// which also keeps streaming tails from constantly flooding the cache.
const MD_CACHE_CAP = 200
const MD_CACHE_MIN_LEN = 4096
const HL_CACHE_CAP = 200
const HL_CACHE_MIN_LEN = 1024

function lruGet<K, V>(cache: Map<K, V>, key: K): V | undefined {
  const v = cache.get(key)
  if (v !== undefined) {
    cache.delete(key)
    cache.set(key, v) // refresh recency
  }
  return v
}
function lruSet<K, V>(cache: Map<K, V>, key: K, value: V, cap: number) {
  if (cache.has(key)) cache.delete(key)
  cache.set(key, value)
  if (cache.size > cap) cache.delete(cache.keys().next().value!)
}

const mdCache = new Map<string, string>()
const hlCache = new Map<string, string>()

// renderMarkdown renders markdown text to sanitized HTML.
// The React side mounts it via dangerouslySetInnerHTML (the app's only entry point, same constraint as the legacy version).
export function renderMarkdown(text: string): string {
  if (text.length >= MD_CACHE_MIN_LEN) {
    const hit = lruGet(mdCache, text)
    if (hit !== undefined) return hit
  }
  const html = marked.parse(text || '', { async: false })
  const out = DOMPurify.sanitize(html, PURIFY_OPTS)
  if (text.length >= MD_CACHE_MIN_LEN) lruSet(mdCache, text, out, MD_CACHE_CAP)
  return out
}

// Extract the hljs language token from a fence info string (e.g. "ts:linenos",
// "swift title=\"Demo.swift\"" → "ts", "swift"). Unknown / plain tags return "".
export function normalizeFenceLanguage(info?: string): string {
  const token = (info || '').trim().split(/[\s:]/)[0].toLowerCase()
  if (!token || token === 'plain' || token === 'text' || token === 'txt' || token === 'plaintext') {
    return ''
  }
  return token
}

export const STREAM_HL_MAX_CHARS = 24_000
export const STREAM_HL_SAME_LINE_MS = 120
export const STREAM_HL_NEWLINE_MS = 50

export interface StreamHighlightCache {
  language: string
  code: string
  html: string
  at: number
}

// highlightStreamCode highlights a growing unclosed code block with trailing
// throttle + prefix reuse:
// - First chunk and chunks after the throttle window (50ms on newline, 120ms
//   mid-line) run hljs immediately.
// - Between highlights, newly streamed characters append as plain escaped text
//   after the already-highlighted balanced HTML prefix, returning pendingMs so
//   the caller can schedule a trailing refresh if the stream pauses mid-line.
// - Very large blocks (>24k chars) degrade to plain escaped text while streaming.
export function highlightStreamCode(
  code: string,
  language: string,
  cache?: StreamHighlightCache,
  now: number = Date.now(),
): { html: string; cache: StreamHighlightCache | undefined; pendingMs: number } {
  if (!language || !hljs.getLanguage(language) || !code || code.length > STREAM_HL_MAX_CHARS) {
    return { html: escapeHtml(code), cache: undefined, pendingMs: 0 }
  }
  if (cache && cache.language === language) {
    if (code === cache.code) {
      return { html: cache.html, cache, pendingMs: 0 }
    }
    if (code.startsWith(cache.code)) {
      const suffix = code.slice(cache.code.length)
      const interval = suffix.includes('\n') ? STREAM_HL_NEWLINE_MS : STREAM_HL_SAME_LINE_MS
      const elapsed = now - cache.at
      if (elapsed >= 0 && elapsed < interval) {
        return {
          html: cache.html + escapeHtml(suffix),
          cache,
          pendingMs: Math.max(1, interval - elapsed),
        }
      }
    }
  }
  try {
    const html = hljs.highlight(code, { language, ignoreIllegals: true }).value
    return { html, cache: { language, code, html, at: now }, pendingMs: 0 }
  } catch {
    return { html: escapeHtml(code), cache: undefined, pendingMs: 0 }
  }
}

// renderStreamTailWithState renders the LIVE, still-growing tail of a streaming
// message (everything after markdownStableBoundary). An unclosed fenced code
// block is highlighted live via highlightStreamCode (throttled + prefix-reused,
// capped at 24k chars) and passed through DOMPurify's single whitelist boundary.
export function renderStreamTailWithState(
  tail: string,
  cache?: StreamHighlightCache,
  now: number = Date.now(),
): { html: string; cache: StreamHighlightCache | undefined; pendingMs: number } {
  // Scan fence lines with the same tolerance as markdownStableBoundary: the first
  // fence line in the tail is an opener; a second one closes it (or a later fence's
  // own opener — either way, nothing unclosed remains for us to special-case).
  let idx = 0
  let openFenceAt = -1
  for (;;) {
    const nl = tail.indexOf('\n', idx)
    const end = nl < 0 ? tail.length : nl
    const trimmed = tail.slice(idx, end).trim()
    if (trimmed.startsWith('```') || trimmed.startsWith('~~~')) {
      if (openFenceAt < 0) openFenceAt = idx
      else return { html: renderMarkdown(tail), cache: undefined, pendingMs: 0 }
    }
    if (nl < 0) break
    idx = nl + 1
  }
  if (openFenceAt < 0) return { html: renderMarkdown(tail), cache: undefined, pendingMs: 0 }
  const fenceEnd = tail.indexOf('\n', openFenceAt)
  const head = tail.slice(0, openFenceAt)
  const fenceInfo = tail
    .slice(openFenceAt, fenceEnd < 0 ? tail.length : fenceEnd)
    .replace(/^\s*(?:`{3,}|~{3,})/, '')
    .trim()
  const language = normalizeFenceLanguage(fenceInfo)
  const code = fenceEnd < 0 ? '' : tail.slice(fenceEnd + 1)
  const knownLang = language && hljs.getLanguage(language) ? language : ''
  const cls = knownLang ? ` class="hljs language-${escapeHtml(knownLang)}"` : ''
  const hl = highlightStreamCode(code, knownLang, cache, now)
  const codeHtml = `<pre><code${cls}>${hl.html}</code></pre>`
  // Concatenating the two fragments before one sanitize pass keeps the safety
  // contract identical to renderMarkdown (single whitelist boundary).
  return {
    html: DOMPurify.sanitize(renderMarkdown(head) + codeHtml, PURIFY_OPTS),
    cache: hl.cache,
    pendingMs: hl.pendingMs,
  }
}

export function renderStreamTail(tail: string): string {
  return renderStreamTailWithState(tail).html
}

// markdownStableBoundary returns the byte offset of the longest prefix of text
// that consists of fully closed markdown blocks. Everything after this offset
// is the "live tail" that may still be growing (an open paragraph / list /
// fenced code block). Streaming rendering caches the prefix and only re-renders
// the tail — the dominant cost in a long stream is re-sanitizing and re-parsing
// the whole buffer on every tick, which this avoids.
//
// Implemented as a lightweight line scan (not marked.lexer): lexer is O(n) and
// ~200x slower than this scan, and it would dominate the per-tick cost it is
// meant to eliminate. The scan is deliberately conservative — a boundary is
// only advanced past text that is provably closed (a blank line outside a code
// fence, or a closed fence). Underestimating the stable prefix only costs a
// slightly longer tail re-render; overestimating would drop content, so the
// conservative direction is the safe one. The final turn-end render is still a
// full parse, which is the correctness backstop.
export function markdownStableBoundary(text: string): number {
  return scanBoundary(text, 0, false, 0).boundary
}

// Incremental variant for the streaming hot path. A full re-scan of the whole
// buffer on every tick is O(n) per tick (O(n²) over a long message) — wasteful
// for an append-only stream where the boundary can only move forward.
//
// The cache commits scan state only at a LINE START position: every line that
// ended with "\n" in the previous text has final content, so its fence/boundary
// decision can never change under append-only growth. The final UNTERMINATED
// line is deliberately left uncommitted (e.g. an empty-looking partial line may
// still grow into a fence opener), which is what makes the incremental snapshot
// provably equivalent to a full re-scan: a scan resumed at any line start with
// the (inFence, lastBoundary) pair a full scan would have had there is a suffix
// of that full scan. Non-prefix input (edited/rewound text) falls back to a full
// scan transparently.
export interface BoundaryCache {
  text: string // the text this snapshot was computed from
  resumePos: number // line-start offset; all lines before it are committed
  fenceAtResume: boolean // fence state a full scan would have at resumePos
  boundaryAtResume: number // lastBoundary committed before resumePos
}

export function markdownStableBoundaryCached(
  text: string,
  cache: BoundaryCache | undefined,
): { end: number; cache: BoundaryCache } {
  let out
  if (cache && text.startsWith(cache.text)) {
    out = scanBoundary(text, cache.resumePos, cache.fenceAtResume, cache.boundaryAtResume)
  } else {
    out = scanBoundary(text, 0, false, 0)
  }
  return { end: out.boundary, cache: out.cache(text) }
}

// Shared line-scan core. `start` must be 0 or a line-start offset, with
// (inFence0, boundary0) the committed state a scan of the prefix would yield.
function scanBoundary(
  text: string,
  start: number,
  inFence0: boolean,
  boundary0: number,
): { boundary: number; cache: (fullText: string) => BoundaryCache } {
  let inFence = inFence0
  let lastBoundary = boundary0
  // State at the start of the currently-scanned line (the snapshot point).
  let lineStart = start
  let fenceAtLine = inFence0
  let boundaryAtLine = boundary0
  const n = text.length
  let i = start
  while (i <= n) {
    const nl = text.indexOf('\n', i)
    const lineEnd = nl < 0 ? n : nl
    const line = text.slice(i, lineEnd)
    const trimmed = line.trim()
    // Fenced code block: ``` or ~~~ (marked allows up to 3 spaces of indent;
    // trim() covers the common cases).
    const isFence = trimmed.startsWith('```') || trimmed.startsWith('~~~')
    if (isFence) {
      inFence = !inFence
      if (!inFence) {
        // The fence closed: the whole code block is stable.
        lastBoundary = nl < 0 ? n : nl + 1
      }
    } else if (!inFence && trimmed === '') {
      // A blank line outside a code fence is a block boundary.
      lastBoundary = nl < 0 ? n : nl + 1
    }
    if (nl < 0) {
      // Final unterminated line: commit state from BEFORE it (the line may
      // still grow and change classification on the next append).
      const cacheFence = fenceAtLine
      const cacheBoundary = boundaryAtLine
      const cacheLine = lineStart
      return {
        boundary: lastBoundary,
        cache: (fullText) => ({
          text: fullText,
          resumePos: cacheLine,
          fenceAtResume: cacheFence,
          boundaryAtResume: cacheBoundary,
        }),
      }
    }
    i = nl + 1
    lineStart = i
    fenceAtLine = inFence
    boundaryAtLine = lastBoundary
  }
  // Unreachable (the loop always breaks at nl<0); keep the compiler honest.
  return {
    boundary: lastBoundary,
    cache: (fullText) => ({
      text: fullText,
      resumePos: lineStart,
      fenceAtResume: fenceAtLine,
      boundaryAtResume: boundaryAtLine,
    }),
  }
}
