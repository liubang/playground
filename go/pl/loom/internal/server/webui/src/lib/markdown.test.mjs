import test from 'node:test'
import assert from 'node:assert/strict'
import {
  highlightStreamCode,
  normalizeFenceLanguage,
  STREAM_HL_MAX_CHARS,
  STREAM_HL_NEWLINE_MS,
  STREAM_HL_SAME_LINE_MS,
} from './markdown.ts'

test('normalizeFenceLanguage extracts language token and drops plain/info metadata', () => {
  assert.equal(normalizeFenceLanguage('ts:linenos'), 'ts')
  assert.equal(normalizeFenceLanguage('swift title="Demo.swift"'), 'swift')
  assert.equal(normalizeFenceLanguage('Go'), 'go')
  assert.equal(normalizeFenceLanguage('plain'), '')
  assert.equal(normalizeFenceLanguage('plaintext'), '')
  assert.equal(normalizeFenceLanguage('   '), '')
})

test('highlightStreamCode highlights immediately on first chunk and throttles mid-line deltas with escaped suffix', () => {
  const t0 = 1_000
  const first = highlightStreamCode('const x = 1', 'ts', undefined, t0)
  assert.equal(first.pendingMs, 0)
  assert.ok(first.cache)
  assert.match(first.html, /hljs-keyword/)
  assert.match(first.html, /hljs-number/)

  // 20ms later on the same line: reuses cached highlighted prefix and escapes suffix safely.
  const mid = highlightStreamCode('const x = 1 + <tag>', 'ts', first.cache, t0 + 20)
  assert.equal(mid.pendingMs, STREAM_HL_SAME_LINE_MS - 20)
  assert.equal(mid.cache, first.cache)
  assert.ok(mid.html.startsWith(first.html))
  assert.ok(mid.html.endsWith(' + &lt;tag&gt;'))

  // A newline arriving after STREAM_HL_NEWLINE_MS re-highlights right away.
  const nextLine = highlightStreamCode(
    'const x = 1 + 2\nreturn x',
    'ts',
    first.cache,
    t0 + STREAM_HL_NEWLINE_MS,
  )
  assert.equal(nextLine.pendingMs, 0)
  assert.notEqual(nextLine.cache, first.cache)
  assert.match(nextLine.html, /<span class="hljs-keyword">return<\/span>/)

  // Same-line append after STREAM_HL_SAME_LINE_MS also re-highlights immediately.
  const settled = highlightStreamCode(
    'const x = 1 + 2\nreturn x + 42',
    'ts',
    nextLine.cache,
    t0 + STREAM_HL_NEWLINE_MS + STREAM_HL_SAME_LINE_MS,
  )
  assert.equal(settled.pendingMs, 0)
  assert.match(settled.html, /<span class="hljs-number">42<\/span>/)
})

test('highlightStreamCode falls back to escaped plain text for unknown languages or oversized blocks', () => {
  const unknown = highlightStreamCode('a < b', 'not-a-lang', undefined, 1_000)
  assert.equal(unknown.html, 'a &lt; b')
  assert.equal(unknown.cache, undefined)
  assert.equal(unknown.pendingMs, 0)

  const huge = 'let x = 1\n'.repeat(Math.ceil((STREAM_HL_MAX_CHARS + 10) / 10))
  const degraded = highlightStreamCode(huge, 'ts', undefined, 1_000)
  assert.equal(degraded.cache, undefined)
  assert.equal(degraded.pendingMs, 0)
  assert.ok(!degraded.html.includes('hljs-keyword'))
})
