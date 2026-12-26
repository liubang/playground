import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { registerHooks } from 'node:module'
import ts from 'typescript'
import { createElement } from 'react'
import { renderToStaticMarkup } from 'react-dom/server'
// Production TS uses bundler-style extensionless imports. Resolve those to
// their source files for real controller regressions under Node's TS runner.
const sourceImports = registerHooks({
  resolve(specifier, context, nextResolve) {
    try {
      return nextResolve(specifier, context)
    } catch (error) {
      if (
        error.code !== 'ERR_MODULE_NOT_FOUND' ||
        !specifier.startsWith('.') ||
        /\.[a-z]+$/i.test(specifier)
      )
        throw error
      try {
        return nextResolve(`${specifier}.ts`, context)
      } catch (error) {
        if (error.code !== 'ERR_MODULE_NOT_FOUND') throw error
        return nextResolve(`${specifier}.tsx`, context)
      }
    }
  },
  load(url, context, nextLoad) {
    // AppController imports the existing toast/confirm components.
    if (!url.endsWith('.tsx')) return nextLoad(url, context)
    const { outputText } = ts.transpileModule(readFileSync(new URL(url), 'utf8'), {
      compilerOptions: { module: ts.ModuleKind.ESNext, jsx: ts.JsxEmit.ReactJSX },
    })
    return { format: 'module', source: outputText, shortCircuit: true }
  },
})
const {
  projectRenderItems,
  projectTurnIndex,
  combinedToolTime,
  readingAnchorTop,
  readProcessPreferences,
  writeProcessPreference,
  shouldHoldProcessOpen,
  snapshotBodyComplete,
  snapshotReadingHolds,
  continuesSnapshotRun,
  toolDelivery,
  runCmdResult,
  isReviewTool,
  revealedProcessRuns,
  hasToolDelivery,
} = await import('./toolGroups.ts')
const { analyzeAnswerMarkdown, projectAnswerMarkdown } = await import('./markdown.ts')
const { AppController, captureQueueClearTarget, captureStopTarget } =
  await import('../app/controller.ts')
const { TranscriptController } = await import('../app/transcript.ts')
const { PlanPanel } = await import('../components/blocks/PlanPanel.tsx')
sourceImports.deregister()

const owned = (b, runId = 'r', sourceMessageId = 'process') => ({ ...b, runId, sourceMessageId })
const finalBody = (id = 'final', runId = 'r', messageId = 'f') =>
  owned(
    { kind: 'assistant', id, v: 0, text: 'Complete final answer', sourceBodyComplete: true },
    runId,
    messageId,
  )
const closure = (run_id = 'r', outcome = 'succeeded', final_answer_message_ids = ['f']) => ({
  run_id,
  outcome,
  final_answer_message_ids,
})
const options = (patch = {}) => ({ closures: [closure()], activeRunIds: new Set(), ...patch })
const processProjection = (blocks, patch = {}, revealed = new Set()) =>
  projectRenderItems(freezeDeep(blocks), false, revealed, options(patch))

const readonlyNames = [
  'read_file',
  'list_dir',
  'glob',
  'grep',
  'search',
  'search_text',
  'web_fetch',
  'web_search',
  'kb_search',
  'kb_read',
  'read_skill',
]
const tool = (id, patch = {}) => ({
  kind: 'tool',
  id,
  v: 0,
  callId: `call-${id}`,
  toolName: 'read_file',
  completion: { status: 'success', duration_ms: 10 },
  ...patch,
})
const block = (kind, id = kind) => ({ kind, id, v: 0 })
const flatten = (items) =>
  items.flatMap((item) => (item.kind === 'block' ? [item.block] : item.tools))
const assertRefs = (items, input) => {
  const flat = flatten(items)
  assert.equal(flat.length, input.length)
  flat.forEach((value, i) => assert.equal(value, input[i]))
}
const freezeDeep = (value) => {
  if (value && typeof value === 'object') {
    Object.values(value).forEach(freezeDeep)
    Object.freeze(value)
  }
  return value
}

for (const name of readonlyNames) {
  test(`snapshot and live parity: ${name}`, () => {
    const live = [tool('a', { toolName: name }), tool('b', { toolName: name })]
    const snapshot = live.map((b) => ({
      ...b,
      diffArgs: { name, args: { path: '/file', content: 'text', new_string: 'text' } },
    }))
    for (const input of [freezeDeep(live), freezeDeep(snapshot)]) {
      const before = JSON.stringify(input)
      const items = projectRenderItems(input, false)
      assert.equal(JSON.stringify(input), before)
      assert.equal(items.length, 1)
      assert.equal(items[0].kind, 'tool-group')
      assert.equal(items[0].firstCallId, 'call-a')
      assertRefs(items, input)
    }
  })
}

for (const name of [
  'edit',
  'write',
  'run_cmd',
  'exec_session',
  'update_task',
  'view_image',
  'mcp__read_file',
  'READ_FILE',
  'read_file_extra',
  'unknown',
  '',
]) {
  test(`strict whitelist excludes ${JSON.stringify(name)}`, () => {
    const input = [tool('a'), tool('x', { toolName: name }), tool('b')]
    const items = projectRenderItems(input, false)
    assert.deepEqual(
      items.map((item) => item.kind),
      ['block', 'block', 'block'],
    )
    assertRefs(items, input)
  })
}

test('mixed whitelisted snapshot calls group in original order', () => {
  const input = freezeDeep(
    readonlyNames.map((name, i) =>
      tool(`mixed-${i}`, {
        toolName: name,
        diffArgs: { name, args: { path: '/file' } },
      }),
    ),
  )
  const items = projectRenderItems(input, false)
  assert.deepEqual(
    items.map((item) => item.tools.length),
    [8, 3],
  )
  assertRefs(items, input)
})

for (const name of ['edit', 'write']) {
  test(`same-name ${name} diffArgs never permits grouping`, () => {
    const input = [
      tool('a'),
      tool('x', {
        toolName: name,
        diffArgs: { name, args: { path: '/file', content: 'new', new_string: 'new' } },
      }),
      tool('b'),
    ]
    assert.ok(projectRenderItems(input, false).every((item) => item.kind === 'block'))
  })
}

for (const name of ['edit', 'write', 'grep', '', 'unknown']) {
  test(`mismatched diffArgs ${JSON.stringify(name)} stays visible`, () => {
    const input = [
      tool('a'),
      tool('x', { diffArgs: { name, args: { content: 'new' } } }),
      tool('b'),
    ]
    assert.deepEqual(
      projectRenderItems(input, false).map((item) => item.kind),
      ['block', 'block', 'block'],
    )
  })
}

for (const kind of [
  'user',
  'assistant',
  'stream',
  'reasoning',
  'thinking',
  'approval',
  'question',
  'notice',
  'fatal',
  'interrupted',
  'compact',
  'image',
  'artifact',
  'turn_summary',
]) {
  test(`never crosses ${kind} boundary`, () => {
    const input = [tool('a'), tool('b'), block(kind), tool('c'), tool('d')]
    const items = projectRenderItems(input, false)
    assert.deepEqual(
      items.map((item) => item.kind),
      ['tool-group', 'block', 'tool-group'],
    )
    assert.equal(items[1].block, input[2])
    assertRefs(items, input)
  })
}

test('active last turn stays ungrouped, including earlier successful tools before streaming', () => {
  const input = [
    block('user', 'old'),
    tool('a'),
    tool('b'),
    block('assistant', 'answer'),
    block('user', 'live'),
    tool('c'),
    tool('d'),
    block('stream'),
    tool('e'),
    tool('f'),
  ]
  const items = projectRenderItems(input, true)
  assert.equal(items[1].kind, 'tool-group')
  assert.ok(items.slice(2).every((item) => item.kind === 'block'))
  assertRefs(items, input)
  assert.equal(
    projectRenderItems(input, false).filter((item) => item.kind === 'tool-group').length,
    3,
  )
})

test('unknown active turn without user boundary conservatively excludes all tools', () => {
  assert.ok(projectRenderItems([tool('a'), tool('b')], true).every((item) => item.kind === 'block'))
})

for (const count of [0, 1, 2, 8, 9, 10, 16, 17, 25]) {
  test(`cap eight, minimum two, order and identity for ${count} tools`, () => {
    const input = freezeDeep(Array.from({ length: count }, (_, i) => tool(`b${i}`)))
    const before = JSON.stringify(input)
    const items = projectRenderItems(input, false)
    assertRefs(items, input)
    assert.equal(JSON.stringify(input), before)
    for (const item of items) {
      if (item.kind === 'tool-group') {
        assert.ok(item.tools.length >= 2 && item.tools.length <= 8)
        assert.equal(item.firstCallId, item.tools[0].callId)
        assert.equal(item.id, `tool-group:${item.tools[0].id}`)
      }
    }
    assert.deepEqual(
      items.map((item) => (item.kind === 'block' ? 1 : item.tools.length)),
      Array.from({ length: Math.ceil(count / 8) }, (_, i) => Math.min(8, count - i * 8)),
    )
  })
}

const exclusions = [
  ['missing callId', { callId: undefined }],
  ['empty callId', { callId: '' }],
  ['pending', { completion: undefined }],
  ...[
    undefined,
    '',
    'pending',
    'running',
    'error',
    'failed',
    'cancelled',
    'canceled',
    'unknown',
  ].map((status) => [`status ${String(status)}`, { completion: { status } }]),
  ['error message', { completion: { status: 'success', error_message: 'failed' } }],
  ['error', { completion: { status: 'success', error: 'failed' } }],
  [
    'image',
    { completion: { status: 'success', images: [{ media_type: 'image/png', data: 'x' }] } },
  ],
  ['artifact', { completion: { status: 'success', artifacts: [{ id: 'artifact' }] } }],
  ['diff', { diff: '+new' }],
  ['empty actual diff', { diff: '' }],
  [
    'inline approval receipt',
    { approvals: [{ kind: 'resolved', approvalId: 'review', decision: 'allow' }] },
  ],
]
for (const [label, patch] of exclusions) {
  test(`exclusion is a visible boundary: ${label}`, () => {
    const input = freezeDeep([tool('a'), tool('b'), tool('x', patch), tool('c'), tool('d')])
    const items = projectRenderItems(input, false)
    assert.deepEqual(
      items.map((item) => item.kind),
      ['tool-group', 'block', 'tool-group'],
    )
    assert.equal(items[1].block, input[2])
    assertRefs(items, input)
  })
}

test('empty rich arrays and empty error strings do not exclude successful text output', () => {
  const input = [
    tool('a', {
      completion: {
        status: 'success',
        images: [],
        artifacts: [],
        error: '',
        error_message: '',
        preview: 'preview',
        full_text: 'full output',
      },
    }),
    tool('b'),
  ]
  assert.equal(projectRenderItems(input, false)[0].kind, 'tool-group')
})

test('revealed ids split groups without mutating input or caller state', () => {
  const input = freezeDeep([tool('a'), tool('b'), tool('c'), tool('d'), tool('e')])
  const revealed = new Set(['c', 'not-present'])
  const items = projectRenderItems(input, false, revealed)
  assert.deepEqual(
    items.map((item) => item.kind),
    ['tool-group', 'block', 'tool-group'],
  )
  assert.equal(items[1].block, input[2])
  assertRefs(items, input)
  assert.deepEqual([...revealed], ['c', 'not-present'])
})

test('duration is combined tool time, including zero and fractional values', () => {
  const tools = freezeDeep([
    tool('a', { completion: { duration_ms: 0 } }),
    tool('b', { completion: { duration_ms: 1.5 } }),
    tool('c', { completion: { duration_ms: 20 } }),
  ])
  assert.equal(combinedToolTime(tools), 21.5)
})

for (const value of [undefined, null, -1, NaN, Infinity, -Infinity, '10']) {
  test(`invalid or incomplete duration ${String(value)} hides aggregate`, () => {
    assert.equal(
      combinedToolTime([tool('a'), tool('b', { completion: { duration_ms: value } })]),
      undefined,
    )
  })
}

test('empty tools or missing completion has no combined time', () => {
  assert.equal(combinedToolTime([]), undefined)
  assert.equal(combinedToolTime([tool('a', { completion: undefined })]), undefined)
})

test('finite individual durations cannot overflow combined time', () => {
  const large = (id) => tool(id, { completion: { duration_ms: Number.MAX_VALUE } })
  assert.equal(combinedToolTime([large('a')]), Number.MAX_VALUE)
  assert.equal(combinedToolTime([large('a'), large('b')]), undefined)
})

// Heights are supplied independently of projection, just as ResizeObserver can
// replace estimates without changing membership, versions or disclosure state.
const geometry = (items, heights) => {
  const offsets = []
  let total = 0
  for (const height of heights) {
    offsets.push(total)
    total += height + 20
  }
  return freezeDeep({ items, offsets, heights, total })
}

test('reading anchor survives regrouping and subsequent measurements of the same rows', () => {
  const input = [tool('a'), tool('b'), block('assistant', 'answer'), block('user', 'tail')]
  const singletons = geometry(
    projectRenderItems(input, false, new Set(['a', 'b'])),
    [100, 100, 300, 1000],
  )
  const groupedItems = projectRenderItems(input, false)
  const estimated = geometry(groupedItems, [44, 300, 1000])
  // Read 30px into the answer, then close search so the earlier tools regroup.
  const top = readingAnchorTop(singletons, estimated, 294, 24, 24, 12, 200)
  assert.equal(top, 118)
  // The summary wraps on a narrow viewport; projection and row ids are unchanged.
  const measured = geometry(groupedItems, [88, 300, 1000])
  const measuredTop = readingAnchorTop(estimated, measured, top, 24, 24, 12, 200)
  assert.equal(measuredTop, 162)
  const settled = geometry(groupedItems, [72, 300, 1000])
  assert.equal(readingAnchorTop(measured, settled, measuredTop, 24, 24, 12, 200), 146)
  assert.equal(estimated.heights[0], 44)
})

test('measurement changes after the reading row do not move the anchor', () => {
  const items = projectRenderItems([tool('a'), tool('b'), block('assistant')], false)
  const before = geometry(items, [44, 1000])
  const after = geometry(items, [44, 1500])
  assert.equal(readingAnchorTop(before, after, 34, 24, 24, 12, 200), 34)
  assert.equal(readingAnchorTop(before, before, 34, 24, 24, 12, 200), undefined)
})

test('collapsing the reading group clamps its intra-row position to the summary', () => {
  const items = projectRenderItems([tool('a'), tool('b'), block('assistant')], false)
  const expanded = geometry(items, [500, 1000])
  const collapsed = geometry(items, [44, 1000])
  assert.equal(readingAnchorTop(expanded, collapsed, 224, 24, 24, 12, 200), 67)
})

test('a reading singleton remains discoverable when folded into a group', () => {
  const input = [tool('a'), tool('b'), block('assistant')]
  const before = geometry(projectRenderItems(input, true), [100, 100, 1000])
  const after = geometry(projectRenderItems(input, false), [44, 1000])
  assert.equal(readingAnchorTop(before, after, 174, 24, 24, 12, 200), 54)
})

test('a gutter selects the next row and retains its screen position', () => {
  const items = projectRenderItems([tool('a'), tool('b'), block('assistant')], false)
  const before = geometry(items, [44, 1000])
  const after = geometry(items, [88, 1000])
  assert.equal(readingAnchorTop(before, after, 78, 24, 24, 12, 200), 122)
})

test('reading anchor respects changed padding and the new scroll limit', () => {
  const items = projectRenderItems([block('assistant', 'a'), block('assistant', 'b')], false)
  const before = geometry(items, [100, 1000])
  const after = geometry(items, [200, 1000])
  assert.equal(readingAnchorTop(before, after, 154, 24, 40, 12, 200), 270)
  const shortened = geometry(items, [44, 100])
  assert.equal(readingAnchorTop(before, shortened, 154, 24, 24, 12, 150), 70)
})

test('blocked plan shows waiting in the summary and the blocker only in details', (t) => {
  const { controller, flush } = webController(t)
  controller.store.set({ sessionId: 's' })
  controller.onRuntimeEvent({
    kind: 'plan.updated',
    session_id: 's',
    payload: {
      title: 'Publish',
      items: [
        { goal: 'Prepared', status: 'done' },
        { goal: 'Unrelated work', status: 'in_progress' },
        { goal: 'Sign in', status: 'blocked', blocker: '  Sign in before continuing.  ' },
        { goal: 'Verify', status: 'blocked' },
        { goal: 'Future step', status: 'future_status', blocker: 'Do not show' },
      ],
    },
  })
  flush()
  const { plan } = controller.store.get()
  const markup = renderToStaticMarkup(createElement(PlanPanel, { plan }))
  const summary = markup.match(/<summary>(.*?)<\/summary>/)?.[1]
  assert.ok(summary)
  assert.match(summary, /Waiting for user/)
  assert.match(summary, /Sign in/)
  assert.match(summary, /1\/5/)
  assert.match(summary, /pp-dot is-blocked/)
  assert.doesNotMatch(summary, /before continuing|In progress:/)
  assert.match(markup, /class="pp-blocker">Sign in before continuing\.<\//)
  assert.equal((markup.match(/class="pp-blocker"/g) ?? []).length, 1)
  assert.equal((markup.match(/<code>\/resume-task<\/code>/g) ?? []).length, 1)
  assert.match(markup, /pp-item is-todo[^>]*>.*Future step/)
  assert.doesNotMatch(markup, /Do not show/)

  const updated = { ...plan, items: plan.items.filter((it) => it.status !== 'blocked') }
  const working = renderToStaticMarkup(createElement(PlanPanel, { plan: updated }))
  assert.match(working, /In progress: <b>Unrelated work<\/b>/)
  assert.doesNotMatch(working, /Waiting for user/)
})

test('success hides process only, retaining all final body parts and rich deliveries', () => {
  const input = [
    owned(block('user')),
    owned(tool('t')),
    owned({ ...block('reasoning'), text: 'reason' }, 'r', 'f'),
    finalBody('part-one'),
    owned({ ...block('image'), data: 'image', sourceBodyComplete: true }, 'r', 'f'),
    finalBody('part-two'),
    owned(
      { ...block('artifact'), artifact: { id: 'image', size: 1 }, sourceBodyComplete: true },
      'r',
      'f',
    ),
  ]
  const before = JSON.stringify(input)
  const items = processProjection(input)
  assert.deepEqual(
    items.map((i) => i.id),
    ['user', 'process:r', 'part-one', 'image', 'part-two', 'artifact'],
  )
  assert.deepEqual(
    items[1].members.map((b) => b.id),
    ['t', 'reasoning'],
  )
  assert.equal(items[1].hidden, true)
  assert.equal(JSON.stringify(input), before)
  for (const item of items.filter((i) => i.kind === 'block'))
    assert.equal(
      item.block,
      input.find((b) => b.id === item.id),
    )
})

for (const outcome of [
  'failed',
  'cancelled',
  'canceled',
  'budget',
  'budget_exhausted',
  'unknown',
  '',
]) {
  test(`non-success ${outcome} keeps all original rows flat`, () => {
    const input = [owned(tool('a')), owned(tool('b')), finalBody()]
    const items = processProjection(input, { closures: [closure('r', outcome)] })
    assertRefs(items, input)
    assert.ok(items.every((i) => i.kind === 'block'))
  })
}

for (const patch of [
  { activeRunIds: new Set(['r']) },
  { unknownActivity: true },
  { closures: [closure('r', 'succeeded', [])] },
  { closures: [closure('r', 'succeeded', ['f', 'missing'])] },
  { closures: [closure('r', 'succeeded', [''])] },
]) {
  test(`incomplete contract or active request remains open: ${JSON.stringify(patch)}`, () => {
    const input = [owned(tool('a')), finalBody()]
    assertRefs(processProjection(input, patch), input)
  })
}

for (const badFinal of [
  finalBody('wrong-run', 'other'),
  { ...finalBody(), sourceBodyComplete: false },
  { ...finalBody(), text: '   ' },
  { ...finalBody(), sourceMessageId: undefined },
  owned({ ...block('reasoning'), text: 'not body', sourceBodyComplete: true }, 'r', 'f'),
]) {
  test(`missing/incomplete final never inferred from nearby answer: ${badFinal.id}`, () => {
    const input = [owned(tool('a')), badFinal]
    assertRefs(processProjection(input), input)
  })
}

test('completed tool errors, timeouts and cancellations are summarized without hiding the answer', () => {
  const input = [
    owned(tool('before')),
    owned(
      tool('failed-edit', {
        toolName: 'edit',
        diff: '+not applied',
        completion: { status: 'error' },
      }),
    ),
    owned(tool('timeout', { completion: { status: 'timeout' } })),
    owned(tool('error-field', { completion: { status: 'success', error: 'bad' } })),
    owned(tool('error-message', { completion: { status: 'success', error_message: 'bad' } })),
    owned(tool('cancelled', { completion: { status: 'cancelled', error_message: 'stop' } })),
    owned(tool('retry')),
    finalBody(),
    owned(tool('other-run', { completion: { status: 'error' } }), 'other'),
  ]
  const folded = processProjection(input)
  assert.deepEqual(
    folded.map((i) => i.id),
    ['process:r', 'final', 'other-run'],
  )
  const head = folded[0]
  assert.equal(head.hidden, true)
  assert.deepEqual(head.toolSummary, {
    total: 7,
    failed: 4,
    cancelled: 1,
    firstIssueId: 'failed-edit',
  })
  assert.equal(head.members[1], input[1])
  const expanded = processProjection(input, {}, new Set([head.toolSummary.firstIssueId]))
  assert.equal(expanded[0].hidden, false)
  assert.deepEqual(expanded[0].toolSummary, head.toolSummary)
  assertRefs(expanded.slice(1), input)
  assertRefs(processProjection(input, { closures: [closure('r', 'failed')] }), input)
})

test('command exit and signal failures are counted without treating stderr or clipped output as failure', () => {
  const input = [
    ...[
      '{"stdout":"","stderr":"expected warning","exit_code":0}',
      '{"stdout":"","stderr":"error","exit_code":1}',
      '{"stdout":"","stderr":"","signal":"SIGTERM"}',
      '{"stdout":"clipped',
    ].map((preview, i) =>
      owned(tool(`cmd-${i}`, { toolName: 'run_cmd', completion: { status: 'success', preview } })),
    ),
    finalBody(),
  ]
  const folded = processProjection(input)
  assert.deepEqual(
    folded.map((i) => i.id),
    ['process:r', 'final'],
  )
  assert.deepEqual(folded[0].toolSummary, {
    total: 4,
    failed: 2,
    cancelled: 0,
    firstIssueId: 'cmd-1',
  })
})

for (const unsafe of [
  tool('pending', { completion: undefined }),
  tool('missing status', { completion: {} }),
  tool('running', { completion: { status: 'running' } }),
  tool('unknown', { completion: { status: 'unknown' } }),
  tool('missing id', { callId: '' }),
  tool('unverified result', { completionUnverified: true, completion: { status: 'error' } }),
  block('thinking'),
  { ...block('reasoning'), live: true },
  block('approval'),
  block('question'),
  block('fatal'),
  block('interrupted'),
  { ...block('turn_summary'), cancelled: true },
]) {
  test(`unsafe same-run ${unsafe.id} prevents folding`, () => {
    const input = [owned(tool('a')), owned(unsafe), finalBody()]
    assertRefs(processProjection(input), input)
  })
}

test('legacy history with or without attribution retains previous projection', () => {
  for (const input of [
    [tool('a'), tool('b'), finalBody()],
    [owned(tool('a')), owned(tool('b')), finalBody()],
  ]) {
    assert.deepEqual(processProjection(input, { closures: [] }), projectRenderItems(input, false))
  }
})

test('same-run steer stays visible and expanded rows keep original order, without nested tool groups', () => {
  const input = [owned(tool('a')), owned(block('user', 'steer')), owned(tool('b')), finalBody()]
  const collapsed = processProjection(input)
  assert.deepEqual(
    collapsed.map((i) => i.id),
    ['process:r', 'steer', 'final'],
  )
  const expanded = processProjection(input, { expandedRunIds: new Set(['r']) })
  assert.deepEqual(
    expanded.map((i) => i.id),
    ['process:r', 'a', 'steer', 'b', 'final'],
  )
  assert.deepEqual(
    expanded.filter((i) => i.kind === 'block').map((i) => i.block),
    input,
  )
  assert.ok(expanded.every((i) => i.kind !== 'tool-group'))
})

test('single process member gets disclosure; pure QA does not', () => {
  assert.equal(processProjection([owned(tool('a')), finalBody()])[0].kind, 'process-head')
  assert.equal(processProjection([owned(block('user')), finalBody()]).length, 2)
})

test('complete process folds tool receipts and nonfinal media while preserving warnings and deliveries', () => {
  const approvals = [
    { kind: 'resolved', approvalId: 'auto', decision: 'allow', reason: 'Within scope' },
    { kind: 'resolved', approvalId: 'human', decision: 'deny' },
  ]
  const process = [
    owned(tool('a', { approvals })),
    owned({ ...block('notice'), text: 'info' }),
    owned(block('compact')),
    owned({ ...block('image'), data: 'image', sourceBodyComplete: true }),
    owned({ ...block('artifact'), artifact: { id: 'art', size: 1 }, sourceBodyComplete: true }),
    owned(tool('diff', { diff: '+new' }), 'r', 'f'),
    owned(tool('edit', { toolName: 'edit', diffArgs: { name: 'edit', args: {} } })),
    owned(
      tool('rich', { completion: { status: 'success', artifacts: [{ id: 'artifact', size: 1 }] } }),
    ),
  ]
  const input = [
    ...process,
    owned({ ...block('notice', 'warning'), text: 'warning', warn: true }),
    finalBody(),
    owned({ ...block('turn_summary'), changes: [] }),
  ]
  const before = JSON.stringify(input)
  const items = processProjection(input)
  assert.deepEqual(
    items.map((i) => i.id),
    [
      'process:r',
      'warning',
      'final',
      'image',
      'artifact',
      'delivery:diff',
      'delivery:edit',
      'delivery:rich',
      'turn_summary',
    ],
  )
  assert.deepEqual(items[0].members, process)
  assert.equal(items[0].members[0].approvals, approvals)
  assert.ok(!items.some((i) => i.kind === 'block' && i.block.kind === 'tool'))
  for (const item of items.filter((i) => i.kind === 'delivery-tool'))
    assert.equal(
      item.tool,
      input.find((b) => `delivery:${b.id}` === item.id),
    )
  assert.equal(JSON.stringify(input), before)
  const expanded = processProjection(input, { expandedRunIds: new Set(['r']) })
  assert.deepEqual(
    expanded.filter((i) => i.kind !== 'process-head').map((i) => i.block),
    input,
  )
  expanded
    .filter((i) => i.kind === 'block')
    .forEach((item, i) => assert.equal(item.block, input[i]))
})

test('a pending review pins its process open and a receipt releases the override', () => {
  const pending = {
    kind: 'pending',
    payload: { approval_id: 'review', call_id: 'call-a', args_hash: 'hash' },
  }
  const step = owned(tool('a', { approvals: [pending] }))
  const input = [step, finalBody()]
  const live = processProjection(input, { activeRunIds: new Set(['r']) })
  assertRefs(live, input)
  const restored = processProjection(input)
  assert.equal(restored[0].kind, 'process-head')
  assert.equal(restored[0].hidden, false)
  assert.equal(restored[0].awaitingApproval, true)
  assert.equal(restored[1].block, step)

  const done = processProjection([
    { ...step, approvals: [{ kind: 'resolved', approvalId: 'review', decision: 'deny' }] },
    finalBody(),
  ])
  assert.equal(done[0].hidden, true)
  assert.equal(done[0].awaitingApproval, false)
  assert.deepEqual(
    done.map((item) => item.id),
    ['process:r', 'final'],
  )
})

test('unowned process is never guessed; final refs and failures never cross runs', () => {
  const input = [
    tool('unknown'),
    owned(tool('a')),
    owned(tool('b'), 'other'),
    owned(block('fatal'), 'other'),
    finalBody(),
  ]
  const items = processProjection(input)
  assert.deepEqual(
    items.find((i) => i.kind === 'process-head').members.map((b) => b.id),
    ['a'],
  )
  assert.ok(items.some((i) => i.id === 'unknown'))
  assert.ok(items.some((i) => i.id === 'b'))
  const cross = processProjection([owned(tool('a')), owned(tool('b'), 'other')], { closures: [] })
  assert.ok(cross.every((i) => i.kind === 'block'))
})

test('search/repeated reveal expands the entire run each time without extracting a hit', () => {
  const input = [
    owned(tool('a')),
    owned(tool('b')),
    finalBody(),
    owned(tool('c'), 'other'),
    finalBody('f2', 'other', 'f2'),
  ]
  const opts = { closures: [closure(), closure('other', 'succeeded', ['f2'])] }
  for (let i = 0; i < 3; i++) {
    const items = processProjection(input, opts, new Set(['b']))
    assert.deepEqual(
      items.map((i) => i.id),
      ['process:r', 'a', 'b', 'final', 'process:other', 'f2'],
    )
    assert.equal(items[0].hidden, false)
    assert.equal(items[4].hidden, true)
  }
})

test('process reading anchor maps hidden member to header and header survives expansion', () => {
  const input = [owned(tool('a')), owned(tool('b')), finalBody()]
  const before = geometry(projectRenderItems(input, true), [100, 100, 1000])
  const collapsedItems = processProjection(input)
  const collapsed = geometry(collapsedItems, [28, 1000])
  assert.equal(readingAnchorTop(before, collapsed, 174, 24, 24, 12, 200), 51)
  const expanded = geometry(
    processProjection(input, { expandedRunIds: new Set(['r']) }),
    [28, 100, 100, 1000],
  )
  assert.equal(readingAnchorTop(collapsed, expanded, 34, 24, 24, 12, 200), 34)
  assert.equal(readingAnchorTop(expanded, collapsed, 224, 24, 24, 12, 200), 51)
})

test('closure arrival auto-collapse requires following, no selection, interaction or search', () => {
  for (const following of [false, true])
    for (const selected of [false, true])
      for (const interacted of [false, true])
        for (const searching of [false, true])
          assert.equal(
            shouldHoldProcessOpen(following, selected, interacted, searching),
            !following || selected || interacted || searching,
          )
})

test('all final IDs must resolve complete bodies; one incomplete body part blocks folding', () => {
  const input = [owned(tool('a')), finalBody(), finalBody('f2', 'r', 'f2')]
  assert.equal(
    processProjection(input, { closures: [closure('r', 'succeeded', ['f', 'f2'])] })[0].kind,
    'process-head',
  )
  const partial = [...input, { ...finalBody('partial'), sourceBodyComplete: false }]
  assertRefs(processProjection(partial), partial)
})

for (const rich of [
  { ...block('image'), data: 'image', mediaType: 'image/png', sourceBodyComplete: true },
  { ...block('artifact'), artifact: { id: 'delivery', size: 1 }, sourceBodyComplete: true },
]) {
  test(`final ${rich.kind}-only content folds process but retains delivery`, () => {
    const input = [owned(tool('a')), owned(rich, 'r', 'f')]
    assert.deepEqual(
      processProjection(input).map((i) => i.id),
      ['process:r', rich.id],
    )
    const incomplete = [input[0], { ...input[1], sourceBodyComplete: false }]
    assertRefs(processProjection(incomplete), incomplete)
  })
}

test('empty image and artifact references cannot resolve a final', () => {
  for (const rich of [
    { ...block('image'), data: ' ', sourceBodyComplete: true },
    { ...block('artifact'), artifact: { id: '', size: 0 }, sourceBodyComplete: true },
  ]) {
    const input = [owned(tool('a')), owned(rich, 'r', 'f')]
    assertRefs(processProjection(input), input)
  }
})

for (const status of [undefined, '', 'unknown', 'streaming', 'interrupted', 'draft', 'final']) {
  test(`snapshot status ${String(status)} is complete only for canonical final`, () => {
    const complete = snapshotBodyComplete({ id: 'f', role: 'assistant', status })
    assert.equal(complete, status === 'final')
    const input = [owned(tool('a')), { ...finalBody(), sourceBodyComplete: complete }]
    if (status === 'final') assert.equal(processProjection(input)[0].kind, 'process-head')
    else assertRefs(processProjection(input), input)
    assert.equal(snapshotBodyComplete({ id: 'f', role: 'user', status }), false)
  })
}

test('system/developer/unknown context never hides or resolves final references', () => {
  for (const role of ['system', 'developer', 'unknown', 'user']) {
    const context = owned({
      ...block('reasoning', role),
      text: 'visible context',
      sourceRole: role,
    })
    const input = [owned(tool('a')), context, finalBody()]
    assert.ok(processProjection(input).some((i) => i.id === role))
    const wrongRole = [owned(tool('a')), { ...finalBody(), sourceRole: role }]
    assertRefs(processProjection(wrongRole), wrongRole)
  }
})

for (const closures of [
  [closure('r', 'succeeded', ['f', 'f'])],
  [closure(), closure()],
  [closure(), closure('r', 'failed')],
  [closure('r', 'failed'), closure()],
  [closure(), closure('r', 'succeeded', ['other'])],
]) {
  test(`duplicate IDs or closures reject folding: ${JSON.stringify(closures)}`, () => {
    const input = [owned(tool('a')), finalBody()]
    assertRefs(processProjection(input, { closures: freezeDeep(closures) }), input)
  })
}

test('duplicate closure in another run never disables a unique safe run', () => {
  const items = processProjection([owned(tool('a')), finalBody()], {
    closures: [closure(), closure('other'), closure('other')],
  })
  assert.equal(items[0].kind, 'process-head')
})

test('deferred closure retains reading/selection/interaction hold through same-session resync', () => {
  const closures = freezeDeep([closure()])
  for (const [following, selected, holds] of [
    [false, false, []],
    [true, true, []],
    [true, false, ['r']],
  ]) {
    assert.deepEqual(
      snapshotReadingHolds(closures, closures, holds, ['r'], true, following, selected),
      ['r'],
    )
  }
  assert.deepEqual(snapshotReadingHolds(closures, closures, ['r'], ['r'], true, true, false), ['r'])
  assert.deepEqual(snapshotReadingHolds(closures, closures, ['r'], ['r'], false, false, true), [])
  // Explicitly collapsed, already resolved groups must not be overridden merely
  // because clicking their header detached the reader from bottom following.
  assert.deepEqual(snapshotReadingHolds(closures, closures, [], [], true, false, false), [])
})

test('same-run steer does not close review early; next-run prompt does', () => {
  const messages = freezeDeep([
    { id: 'a', role: 'assistant', metadata: { run_id: 'r' } },
    { id: 's', role: 'user', metadata: { run_id: 'r', prompt_kind: 'steer' } },
    { id: 'f', role: 'assistant', metadata: { run_id: 'r' } },
    { id: 'n', role: 'user', metadata: { run_id: 'other' } },
    { id: 'o', role: 'assistant', metadata: { run_id: 'other' } },
  ])
  assert.equal(continuesSnapshotRun(messages, 1, 'r'), true)
  assert.equal(continuesSnapshotRun(messages, 3, 'r'), false)
  const legacySteer = [{ id: 's', role: 'user' }, messages[2]]
  assert.equal(continuesSnapshotRun(legacySteer, 0, 'r'), true)
  assert.equal(continuesSnapshotRun([{ id: 'new', role: 'user' }], 0, 'r'), false)
})

test('runtime closure without final body remains open until complete snapshot content', () => {
  const process = owned(tool('a'))
  assertRefs(processProjection([process]), [process])
  const snapshot = [
    process,
    owned({ ...block('image'), data: 'image', sourceBodyComplete: true }, 'r', 'f'),
  ]
  assert.equal(processProjection(snapshot)[0].kind, 'process-head')
})

test('process preferences are scoped, bounded and defensive, storing no transcript content', () => {
  const previous = globalThis.localStorage
  let data = 'bad json'
  globalThis.localStorage = {
    getItem: () => data,
    setItem: (_, v) => {
      data = v
    },
  }
  try {
    assert.equal(readProcessPreferences('s').size, 0)
    data = '[]'
    for (let i = 0; i < 205; i++) writeProcessPreference('s', `r${i}`, true)
    assert.equal(JSON.parse(data).length, 200)
    assert.equal(readProcessPreferences('other').size, 0)
    writeProcessPreference('other', 'r204', false)
    assert.equal(readProcessPreferences('s').get('r204'), true)
    assert.equal(readProcessPreferences('other').get('r204'), false)
    globalThis.localStorage = {
      getItem: () => {
        throw new Error('denied')
      },
    }
    assert.equal(readProcessPreferences('s').size, 0)
    assert.doesNotThrow(() => writeProcessPreference('s', 'r', true))
  } finally {
    globalThis.localStorage = previous
  }
})

const controllerTest = (name, fn) =>
  test(name, (t) => {
    const previousRAF = globalThis.requestAnimationFrame
    globalThis.requestAnimationFrame = () => 0
    t.after(() => {
      globalThis.requestAnimationFrame = previousRAF
    })
    const io = {
      resolveApproval: async () => ({ resolved: true }),
      answerQuestion: async () => {},
      onError: (error) => {
        throw error
      },
    }
    return fn(new TranscriptController(io), t, io)
  })
const completedEvent = (message_id = 'M', text = 'Canonical final', request_id) => ({
  kind: 'model.response_completed',
  run_id: 'r',
  request_id,
  payload: { message_id, text },
})
const canonicalSnapshot = (parts = [{ kind: 'text', text: 'Canonical final' }]) => ({
  state: 'idle',
  event_seq: 10,
  messages: [{ id: 'M', role: 'assistant', status: 'final', metadata: { run_id: 'r' }, parts }],
  turn_closures: [closure('r', 'succeeded', ['M'])],
})

controllerTest(
  'turn index uses real openers and keeps only a completed answer preview',
  (controller) => {
    const text = (id, role, text, kind, run_id = 'r') => ({
      id,
      role,
      status: 'final',
      metadata: { run_id, kind },
      parts: [{ kind: 'text', text }],
    })
    const ideograph = '\u{2000B}'
    controller.applySnapshot({
      state: 'running',
      run_id: 'live',
      messages: [
        text('u1', 'user', `  First\n  ${ideograph.repeat(130)}`),
        text('steer', 'user', 'Steering prompt', 'steer'),
        text('budget', 'user', 'Synthetic wrap-up', 'budget_wrapup'),
        text('goal', 'user', 'Synthetic continuation', 'goal_continue'),
        text('plan', 'user', 'Synthetic reconciliation', 'plan_reconcile'),
        text('answer', 'assistant', `Final\n ${'a'.repeat(270)}`),
        text('progress', 'assistant', 'Progress is not the answer'),
        {
          id: 'u2',
          role: 'user',
          parts: [{ kind: 'image', image: { media_type: 'image/png', data: 'image' } }],
        },
        text('draft', 'assistant', 'Still working', undefined, 'live'),
      ],
      turn_closures: [closure('r', 'succeeded', ['answer'])],
    })
    const { blocks, closures } = controller.store.get()
    const opener = (id) => blocks.find((b) => b.sourceMessageId === id).id
    assert.deepEqual(projectTurnIndex(freezeDeep(blocks), closures, true), [
      {
        id: opener('u1'),
        prompt: `First ${ideograph.repeat(112)}…`,
        reply: `Final ${'a'.repeat(253)}…`,
      },
      { id: opener('u2'), prompt: 'Image message' },
    ])
  },
)

controllerTest('needs_user retains the answer when a new prompt resumes', (controller) => {
  const request = 'Sign in and send a new message to continue.'
  const progress = 'Not part of the answer'
  const message = (id, role, text, run_id = 'r', kind) => ({
    id,
    role,
    status: 'final',
    metadata: { run_id, kind },
    parts: [{ kind: 'text', text }],
  })
  const auth = {
    id: 'auth',
    role: 'assistant',
    status: 'final',
    metadata: { run_id: 'r' },
    parts: [
      { kind: 'tool_call', tool_call: { id: 'auth', name: 'read_file' } },
      { kind: 'tool_result', tool_result: { call_id: 'auth', status: 'error' } },
    ],
  }
  const messages = [
    message('prompt', 'user', 'Publish'),
    auth,
    message('reconcile', 'user', 'Check the plan', 'r', 'plan_reconcile'),
    message('context', 'assistant', 'Ready to publish.'),
    message('answer', 'assistant', request),
    message('progress', 'assistant', progress),
  ]
  const closed = closure('r', 'needs_user', ['context', 'answer'])
  controller.applySnapshot({ state: 'idle', messages, turn_closures: [closed] })
  const { blocks, closures } = controller.store.get()
  const answer = blocks.find((b) => b.sourceMessageId === 'answer')
  const rendered = controllerProjection(controller)
  const head = rendered.find((item) => item.kind === 'process-head')
  assert.equal(head.hidden, true)
  assert.equal(head.toolSummary.failed, 1)
  assert.equal(rendered.find((item) => item.id === answer.id).block, answer)
  assert.ok(rendered.some((item) => item.block?.sourceMessageId === 'context'))
  assert.ok(!rendered.some((item) => item.block?.sourceMessageId === 'progress'))
  assert.equal(projectTurnIndex(blocks, closures, false)[0].reply, request)

  controller.applySnapshot({
    state: 'running',
    run_id: 'next',
    messages: [...messages, message('next', 'user', 'Signed in. Continue.', 'next')],
    turn_closures: [closed],
  })
  assert.deepEqual(
    projectTurnIndex(controller.store.get().blocks, closures, true, {
      activeRunIds: new Set(['next']),
    }).map(({ prompt, reply }) => [prompt, reply]),
    [
      ['Publish', request],
      ['Signed in. Continue.', undefined],
    ],
  )

  for (const patch of [
    { closures: [{ run_id: 'r', outcome: 'needs_user' }] },
    { closures: [closure('r', 'needs_user', [])] },
    { closures: [closure('r', 'needs_user', { length: 1 })] },
    { closures: [closure('r', 'needs_user', ['answer', 'missing'])] },
    { closures: [closure('r', 'needs_user', ['answer', 'answer'])] },
    { closures: [closed, closure('r', 'failed', ['answer'])] },
    { activeRunIds: new Set(['r']) },
    { unknownActivity: true },
  ]) {
    const opts = options({ closures, ...patch })
    assertRefs(processProjection(blocks, opts), blocks)
    assert.equal(projectTurnIndex(blocks, opts.closures, false, opts)[0].reply, progress)
  }
  const dangling = blocks.map((b) => (b.kind === 'tool' ? { ...b, completion: undefined } : b))
  assertRefs(processProjection(dangling, { closures }), dangling)
  assert.equal(projectTurnIndex(dangling, closures, false)[0].reply, progress)
})

controllerTest('live steers do not add a turn, but the next started prompt does', (controller) => {
  const index = () => {
    const { blocks, closures, unknownActivity, activeRunIds } = controller.store.get()
    return projectTurnIndex(blocks, closures, unknownActivity || activeRunIds.length > 0)
  }
  controller.handleEvent({ kind: 'turn.started', payload: { prompt: 'First prompt' } })
  controller.handleEvent({
    kind: 'steer.injected',
    run_id: 'r',
    payload: { message_id: 'steer', text: 'Additional guidance' },
  })
  assert.deepEqual(
    index().map((turn) => turn.prompt),
    ['First prompt'],
  )
  controller.handleEvent(completedEvent())
  controller.handleEvent({
    kind: 'turn.finished',
    run_id: 'r',
    payload: { closure: closure('r', 'succeeded', ['M']) },
  })
  controller.handleEvent({
    kind: 'turn.started',
    run_id: 'r',
    payload: { prompt: 'Second prompt' },
  })
  assert.deepEqual(
    index().map(({ prompt, reply }) => [prompt, reply]),
    [
      ['First prompt', 'Canonical final'],
      ['Second prompt', undefined],
    ],
  )
})

controllerTest(
  'a jump into history holds reading through new response blocks until following resumes',
  (controller) => {
    controller.applySnapshot(canonicalSnapshot())
    controller.pinReadingPosition()
    controller.applySnapshot(canonicalSnapshot(), { preserveScroll: true })
    controller.handleEvent({
      kind: 'model.text_delta',
      run_id: 'live',
      payload: { delta: 'Draft' },
    })
    assert.equal(controller.store.get().following, false)
    controller.handleEvent({
      kind: 'model.reasoning_delta',
      run_id: 'live',
      payload: { delta: 'Interleaved reasoning' },
    })
    assert.equal(controller.store.get().following, false)
    controller.handleEvent({
      kind: 'model.response_completed',
      run_id: 'live',
      payload: { message_id: 'live-final', text: 'New answer' },
    })
    assert.equal(controller.store.get().following, false)
    controller.followNow()
    assert.equal(controller.store.get().following, true)
  },
)

controllerTest(
  'canonical snapshot followed by completed replay preserves rows, final and closures',
  (controller) => {
    controller.applySnapshot(freezeDeep(canonicalSnapshot()))
    const state = controller.store.get()
    const blocks = state.blocks
    const closures = state.closures
    const before = JSON.stringify(blocks)
    controller.handleEvent(completedEvent())
    controller.handleEvent(completedEvent('M', 'Replayed correction must not override snapshot'))
    assert.equal(controller.store.get().blocks, blocks)
    assert.equal(JSON.stringify(controller.store.get().blocks), before)
    assert.equal(controller.store.get().closures, closures)
    assert.equal(closures.length, 1)
    assert.equal(blocks[0].sourceMessageId, 'M')
    assert.equal(blocks[0].text, 'Canonical final')
  },
)

controllerTest(
  'rich canonical snapshot replay never appends text or hides final deliveries',
  (controller) => {
    controller.applySnapshot(
      canonicalSnapshot([
        { kind: 'image', image: { media_type: 'image/png', data: 'image' } },
        { kind: 'artifact_ref', artifact: { id: 'artifact', size: 1 } },
      ]),
    )
    const blocks = controller.store.get().blocks
    controller.handleEvent(completedEvent())
    assert.equal(controller.store.get().blocks, blocks)
    assert.deepEqual(
      blocks.map((b) => b.kind),
      ['image', 'artifact'],
    )
  },
)

controllerTest(
  'first live completion corrects draft canonically; identical repeats are no-ops',
  (controller) => {
    controller.handleEvent({
      kind: 'model.text_delta',
      run_id: 'r',
      payload: { delta: 'Partial draft' },
    })
    controller.handleEvent(completedEvent())
    const blocks = controller.store.get().blocks
    assert.equal(blocks.length, 1)
    assert.equal(blocks[0].text, 'Canonical final')
    assert.equal(blocks[0].sourceMessageId, 'M')
    controller.handleEvent(completedEvent())
    controller.handleEvent(completedEvent())
    assert.equal(controller.store.get().blocks, blocks)
    controller.handleEvent({
      kind: 'turn.finished',
      run_id: 'r',
      payload: { closure: closure('r', 'succeeded', ['M']) },
    })
    assert.equal(controller.store.get().closures.length, 1)
    assert.equal(controller.store.get().blocks.filter((b) => b.sourceMessageId === 'M').length, 1)
  },
)

controllerTest(
  'old-server completions without message_id retain existing append semantics',
  (controller) => {
    // Explicitly omit ID (the helper default otherwise supplies it).
    const event = { kind: 'model.response_completed', run_id: 'r', payload: { text: 'Legacy' } }
    controller.handleEvent(event)
    controller.handleEvent(event)
    assert.equal(controller.store.get().blocks.filter((b) => b.text === 'Legacy').length, 2)
  },
)

for (const requestId of [undefined, 'newer-request']) {
  controllerTest(
    `canonical replay never consumes newer/unowned draft (${String(requestId)})`,
    (controller) => {
      controller.applySnapshot(canonicalSnapshot())
      controller.handleEvent({
        kind: 'model.reasoning_delta',
        run_id: 'r',
        request_id: requestId,
        payload: { delta: 'new reasoning' },
      })
      controller.handleEvent({
        kind: 'model.text_delta',
        run_id: 'r',
        request_id: requestId,
        payload: { delta: 'new draft' },
      })
      const blocks = controller.store.get().blocks
      const before = JSON.stringify(blocks)
      controller.handleEvent(completedEvent('M', 'Canonical final', 'older-request'))
      assert.equal(controller.store.get().blocks, blocks)
      assert.equal(JSON.stringify(blocks), before)
      controller.handleEvent(completedEvent('N', 'New final', requestId))
      assert.ok(controller.store.get().blocks.some((b) => b.sourceMessageId === 'M'))
      assert.ok(
        controller.store
          .get()
          .blocks.some((b) => b.sourceMessageId === 'N' && b.text === 'New final'),
      )
    },
  )
}

controllerTest(
  'replayed response clears only request-owned redundant drafts, retaining canonical rows',
  (controller) => {
    controller.applySnapshot(canonicalSnapshot())
    controller.handleEvent({
      kind: 'model.reasoning_delta',
      run_id: 'r',
      request_id: 'old',
      payload: { delta: 'replay reasoning' },
    })
    controller.handleEvent({
      kind: 'model.text_delta',
      run_id: 'r',
      request_id: 'old',
      payload: { delta: 'replay draft' },
    })
    controller.handleEvent(completedEvent('M', 'Canonical final', 'old'))
    // Sealed reasoning has no live pointer; it is intentionally not removed by
    // an ownership guess. The request-owned live stream is safely discarded.
    assert.equal(controller.store.get().blocks.filter((b) => b.kind === 'stream').length, 0)
    assert.equal(controller.store.get().blocks.filter((b) => b.sourceMessageId === 'M').length, 1)
  },
)

controllerTest(
  'duplicate completion clears matching live reasoning and thinking only',
  (controller) => {
    controller.applySnapshot(canonicalSnapshot())
    controller.handleEvent({
      kind: 'model.reasoning_delta',
      run_id: 'r',
      request_id: 'old',
      payload: { delta: 'replayed' },
    })
    controller.handleEvent(completedEvent('M', 'Canonical final', 'old'))
    assert.deepEqual(
      controller.store.get().blocks.map((b) => b.kind),
      ['assistant'],
    )
    controller.handleEvent({
      kind: 'tool.completed',
      run_id: 'r',
      request_id: 'new',
      payload: { call_id: 'missing' },
    })
    const blocks = controller.store.get().blocks
    controller.handleEvent(completedEvent('M', 'Canonical final', 'old'))
    assert.equal(controller.store.get().blocks, blocks)
    assert.ok(blocks.some((b) => b.kind === 'thinking'))
    controller.handleEvent(completedEvent('M', 'Canonical final', 'new'))
    assert.deepEqual(
      controller.store.get().blocks.map((b) => b.kind),
      ['assistant'],
    )
  },
)

controllerTest(
  'snapshot tool prepared/completed replay remains idempotent by call id',
  (controller) => {
    const snapshot = canonicalSnapshot([
      {
        kind: 'tool_call',
        tool_call: { id: 'call', name: 'read_file', arguments: { path: 'file' } },
      },
      { kind: 'tool_result', tool_result: { call_id: 'call', status: 'success', content: [] } },
      { kind: 'text', text: 'Canonical final' },
    ])
    controller.applySnapshot(snapshot)
    const count = controller.store.get().blocks.length
    controller.handleEvent({
      kind: 'tool.prepared',
      run_id: 'r',
      payload: { call_id: 'call', tool_name: 'read_file' },
    })
    controller.handleEvent({
      kind: 'tool.completed',
      run_id: 'r',
      payload: { call_id: 'call', status: 'success' },
    })
    assert.equal(controller.store.get().blocks.filter((b) => b.kind === 'tool').length, 1)
    assert.ok(controller.store.get().blocks.length <= count + 1) // existing next-step thinking semantics
  },
)

controllerTest(
  'canonical response registry resets with the session, not across same-session snapshot replay',
  (controller) => {
    controller.applySnapshot(canonicalSnapshot())
    controller.clear()
    controller.handleEvent(completedEvent())
    assert.equal(controller.store.get().blocks.length, 1)
  },
)

test('explicit run-owned successful live tool without source message folds only after verified final', () => {
  const liveTool = owned(tool('live'), 'r', undefined)
  liveTool.sourceMessageId = undefined
  const input = [liveTool, finalBody()]
  assert.equal(processProjection(input)[0].members[0], liveTool)
  for (const patch of [
    { activeRunIds: new Set(['r']) },
    { unknownActivity: true },
    { closures: [closure('r', 'succeeded', ['missing'])] },
  ])
    assertRefs(processProjection(input, patch), input)
})

test('nonfinal assistant and stream text join process while rich active runs stay reference-identical', () => {
  const input = [
    owned({ ...block('assistant', 'draft'), text: 'draft', sourceBodyComplete: true }),
    owned({ ...block('stream', 'stream-draft'), text: 'sealed stream', sourceBodyComplete: true }),
    owned(
      tool('rich-write', {
        toolName: 'write',
        diff: '+new',
        completion: {
          status: 'success',
          images: [{ media_type: 'image/png', data: 'i' }],
          artifacts: [{ id: 'artifact', size: 1 }],
        },
      }),
    ),
    finalBody(),
  ]
  const items = processProjection(input)
  assert.deepEqual(items[0].members, input.slice(0, 3))
  assert.deepEqual(
    items.map((i) => i.id),
    ['process:r', 'final', 'delivery:rich-write'],
  )
  assert.equal(items.at(-1).tool, input[2])
  assertRefs(processProjection(input, { activeRunIds: new Set(['r']) }), input)
  assertRefs(
    processProjection(input, { expandedRunIds: new Set(['r']) }).filter(
      (i) => i.kind !== 'process-head',
    ),
    input,
  )
})

controllerTest(
  'real live tool starts run-owned then folds after canonical final attribution and closure',
  (controller) => {
    controller.handleEvent({
      kind: 'tool.prepared',
      run_id: 'r',
      payload: {
        call_id: 'live-call',
        tool_name: 'write',
        target: 'file',
      },
    })
    controller.handleEvent({
      kind: 'tool.completed',
      run_id: 'r',
      payload: {
        call_id: 'live-call',
        status: 'success',
      },
    })
    assert.equal(
      controller.store.get().blocks.find((b) => b.kind === 'tool').sourceMessageId,
      undefined,
    )
    controller.handleEvent(completedEvent())
    controller.handleEvent({
      kind: 'turn.finished',
      run_id: 'r',
      payload: {
        closure: closure('r', 'succeeded', ['M']),
      },
    })
    const state = controller.store.get()
    const b = state.blocks.find((b) => b.kind === 'tool')
    assert.equal(b.runId, 'r')
    assert.equal(b.sourceMessageId, 'M')
    const items = projectRenderItems(state.blocks, false, new Set(), {
      closures: state.closures,
      activeRunIds: new Set(),
    })
    assert.ok(items.find((i) => i.kind === 'process-head').members.includes(b))
    assert.equal(items.find((i) => i.kind === 'delivery-tool').tool, b)
  },
)

for (const name of ['write', 'edit', 'apply_patch', 'multi_edit', 'MultiEdit', 'write_file']) {
  test(`${name} without diff keeps a delivery-only review unless summary has real changes`, () => {
    const write = owned(tool('write', { toolName: name }))
    for (const changes of [undefined, [], [{ path: 'file', added: 1, removed: 0 }]]) {
      const summary = owned({ ...block('turn_summary'), changes })
      const items = processProjection([write, finalBody(), summary])
      const delivery = items.find((i) => i.kind === 'delivery-tool')
      assert.equal(!!delivery, !changes?.length)
      if (delivery) {
        assert.equal(delivery.tool, write)
        assert.equal(delivery.review, true)
      }
      assert.equal(items.at(-1).block, summary)
    }
    const rich = {
      ...write,
      completion: { status: 'success', images: [{ media_type: 'image/png', data: 'x' }] },
    }
    const summary = owned({ ...block('turn_summary'), changes: [{ path: 'file' }] })
    const items = processProjection([rich, finalBody(), summary])
    assert.equal(items.find((i) => i.kind === 'delivery-tool').review, false)
    assert.equal(items.find((i) => i.kind === 'delivery-tool').tool, rich)
  })
}

for (const inline of [true, false]) {
  test(`tool delivery retains original ${inline ? 'inline' : 'artifact'} refs and inline priority`, () => {
    const images = [{ media_type: 'image/png', data: 'image' }]
    const artifacts = [
      { id: 'img', size: 1, media_type: 'image/png' },
      { id: 'file', size: 2 },
    ]
    const b = owned(
      tool('rich', { completion: { status: 'success', images: inline ? images : [], artifacts } }),
    )
    const result = toolDelivery(freezeDeep(b))
    if (inline) {
      assert.equal(result.images, images)
      assert.deepEqual(result.media, [])
    } else result.media.forEach((a, i) => assert.equal(a, artifacts[i]))
    const items = processProjection([b, finalBody()])
    assert.equal(items.at(-1).tool, b)
    assert.ok(!items.some((i) => i.kind === 'block' && i.block === b))
  })
}

test('stdout/stderr attachments retain exact text refs, complete JSON checks and inline priority', () => {
  const out = { id: 'out', size: 99, media_type: 'text/plain' }
  const err = { id: 'err', size: 30 }
  const file = { id: 'file', size: 1, media_type: 'application/pdf' }
  const command = {
    stdout: 'stdout preview',
    stderr: 'stderr preview',
    stdout_preview_truncated: true,
    stdout_artifact: { id: 'out', media_type: 'text/plain' },
    stderr_artifact: { id: 'err' },
  }
  const b = owned(
    tool('cmd', {
      toolName: 'run_cmd',
      completion: {
        status: 'success',
        full_text: JSON.stringify(command),
        artifacts: [out, err, file],
      },
    }),
  )
  const before = JSON.stringify(b)
  const delivery = toolDelivery(freezeDeep(b))
  assert.equal(delivery.attachments[0].artifact, out)
  assert.equal(delivery.attachments[1].artifact, err)
  assert.equal(delivery.media[0], file)
  assert.deepEqual(delivery.deliveryMedia, [file])
  assert.equal(delivery.command.truncated, true)
  assert.equal(JSON.stringify(b), before)
  assert.equal(processProjection([b, finalBody()]).at(-1).tool, b)
  assert.equal(runCmdResult('{"stdout":"partial'), null)
  assert.equal(runCmdResult('{"stdout":"missing stderr"}'), null)
  const mismatched = toolDelivery({ ...b, completion: { ...b.completion, artifacts: [file] } })
  assert.deepEqual(mismatched.attachments, [])
  const nonText = toolDelivery({
    ...b,
    completion: { ...b.completion, artifacts: [{ ...out, media_type: 'image/png' }] },
  })
  assert.deepEqual(nonText.attachments, [])
  const inline = toolDelivery({
    ...b,
    completion: { ...b.completion, images: [{ media_type: 'image/png', data: 'i' }] },
  })
  assert.equal(inline.attachments[0].artifact, out)
  assert.deepEqual(inline.media, [])
})

test('legacy weather chart stays in the answer before the footer, with files in processing details', () => {
  const command = (id, stdout) => {
    const artifact = { id: `stdout-${id}`, size: stdout.length, media_type: 'text/plain' }
    return owned(
      tool(id, {
        toolName: 'run_cmd',
        completion: {
          status: 'success',
          artifacts: [artifact],
          full_text: JSON.stringify({
            stdout,
            stderr: '',
            stdout_artifact: { id: artifact.id },
            exit_code: 0,
          }),
        },
      }),
    )
  }
  const chart = { id: 'chart', size: 193332, media_type: 'image/png' }
  const steps = [
    owned(tool('skill', { toolName: 'read_skill' })),
    owned(tool('glob', { toolName: 'glob' })),
    command('inspect', '7 2026-10-22 2026-10-28'),
    command('plot', 'Font check passed; chart saved'),
    owned(
      tool('present', {
        toolName: 'present_image',
        completion: { status: 'success', artifacts: [chart] },
      }),
    ),
    command('cleanup', 'cleaned'),
  ]
  const answer = {
    ...finalBody(),
    text: 'Weekly forecast.\n\n| Day | AQI |\n| --- | --- |\n| Friday | 100 |',
  }
  const summary = {
    ...block('turn_summary', 'summary'),
    runId: 'r',
    changes: [{ path: 'data.json' }],
  }
  const input = [block('user'), ...steps, answer, summary]
  const items = processProjection(input)
  assert.deepEqual(
    items.map((i) => i.id),
    ['user', 'process:r', 'final'],
  )
  assert.deepEqual(items[1].members, steps)
  assert.equal(items[2].block, answer)
  assert.deepEqual(
    items[2].answerMarkdown.map((p) => p.kind),
    ['markdown', 'image', 'markdown'],
  )
  assert.equal(items[2].answerMarkdown[0].tokens[0].type, 'paragraph')
  assert.equal(items[2].answerMarkdown[1].artifact, chart)
  assert.equal(items[2].answerMarkdown[2].tokens.at(-1).type, 'table')
  for (const index of [2, 3, 5]) {
    assert.equal(hasToolDelivery(steps[index]), false)
    assert.equal(toolDelivery(steps[index]).attachments.length, 1)
    assert.deepEqual(toolDelivery(steps[index]).deliveryMedia, [])
  }
  const expanded = processProjection(input, { expandedRunIds: new Set(['r']) })
  assert.deepEqual(
    expanded.map((i) => i.id),
    ['user', 'process:r', ...steps.map((s) => s.id), 'summary', 'final'],
  )
  assert.deepEqual(expanded.find((i) => i.id === 'present').block.completion.artifacts, [])
  assert.deepEqual(expanded.at(-1).answerMarkdown, items.at(-1).answerMarkdown)
  assert.equal(expanded.at(-1).layoutVariant, items.at(-1).layoutVariant)
  assertRefs(processProjection(input, { activeRunIds: new Set(['r']) }), input)
})

const chartRef = (id) => ({ id, size: 123, media_type: 'image/png' })
const chartTool = (artifact, modern = true) =>
  owned(
    tool(`present-${artifact.id}`, {
      toolName: 'present_image',
      completion: {
        status: 'success',
        preview: 'A tool receipt',
        artifacts: [artifact],
        image_reference: modern ? artifact.id : undefined,
      },
    }),
  )
const chartMarkdown = (id) => `![Trend **chart**](loom-image:${id})`
const imagesIn = (item) => (item?.answerMarkdown ?? []).filter((part) => part.kind === 'image')

function projectController(controller) {
  const { blocks, closures, activeRunIds, deferredClosureRunIds, unknownActivity } =
    controller.store.get()
  return projectRenderItems(blocks, false, new Set(), {
    closures,
    activeRunIds: new Set([...activeRunIds, ...deferredClosureRunIds]),
    unknownActivity,
  })
}

test('structured answer renders the chosen figure once without changing final text or other media', () => {
  const preview = chartRef('preview')
  const selected = chartRef('trend')
  const source = chartTool(selected)
  const other = chartTool(preview)
  const unrelated = { id: 'report', size: 30, media_type: 'text/plain' }
  const untypedCopy = { id: selected.id, size: selected.size }
  const writer = owned(
    tool('write', {
      toolName: 'write',
      completion: { status: 'success', artifacts: [unrelated, untypedCopy] },
    }),
  )
  const first = finalBody('opening', 'r', 'first')
  const answer = {
    ...finalBody(),
    text: `Takeaway.\n\n${chartMarkdown(selected.id)}\n\n[Source][ref]\n\n[ref]: https://example.test/`,
  }
  const copy = owned(
    { ...block('artifact', 'copy'), artifact: untypedCopy, sourceBodyComplete: true },
    'r',
    'f',
  )
  const input = [other, source, writer, first, answer, copy]
  const patch = { closures: [closure('r', 'succeeded', ['f', 'first'])] }
  const folded = processProjection(input, patch)
  assert.deepEqual(
    folded.map((i) => i.id),
    ['process:r', 'opening', 'final', 'delivery:write'],
  )
  assert.deepEqual(folded.at(-1).tool.completion.artifacts, [unrelated])
  const final = folded.find((i) => i.id === 'final')
  assert.equal(final.block, answer)
  assert.deepEqual(
    final.answerMarkdown.map((p) => p.kind),
    ['markdown', 'image', 'markdown'],
  )
  assert.deepEqual(imagesIn(final), [{ kind: 'image', artifact: selected, caption: 'Trend chart' }])
  const tail = final.answerMarkdown[2].tokens.find((t) => t.type === 'paragraph')
  assert.equal(tail.tokens[0].href, 'https://example.test/')
  const expanded = processProjection(input, { ...patch, expandedRunIds: new Set(['r']) })
  assert.equal(expanded.find((i) => i.id === other.id).block, other)
  assert.deepEqual(expanded.find((i) => i.id === source.id).block.completion, {
    ...source.completion,
    artifacts: [],
  })
  assert.deepEqual(
    expanded.find((i) => i.id === 'final'),
    final,
  )
  assert.deepEqual(source.completion.artifacts, [selected])
})

test('list, code, link and invalid image syntax never turn into displayed artifacts', () => {
  const image = chartMarkdown('trend')
  const invalid = [
    `Before ${image}`,
    `Before\n${image}`,
    `# Heading\n${image}`,
    `${image}\n## Heading`,
    `> ${image}`,
    `- item\n\n  ${image}`,
    `    ${image}`,
    `\\${image}`,
    `<!--\n\n${image}\n\n-->`,
    `\`${image}\``,
    `\`\`\`markdown\n\n${image}\n\n\`\`\``,
    `[${image}](https://example.test)`,
    '![Chart][ref]\n\n[ref]: loom-image:trend',
    '![Chart](loom-image:trend "Title")',
    '![Chart](<loom-image:trend>)',
    '![Chart](loom-image:tr%65nd)',
    '![](loom-image:trend)',
    '![Chart](loom-image:trend/other)',
    '![Chart](https://example.test/trend)',
  ]
  for (const text of invalid) {
    assert.equal(
      projectAnswerMarkdown(analyzeAnswerMarkdown(text), () => assert.fail(text)),
      undefined,
    )
  }
  const example = `\`\`\`markdown\n\n${image}\n\n\`\`\``
  assert.equal(analyzeAnswerMarkdown(example).hasImageReference, false)
  const valid = `# Heading\r\n\r\n![Chart [℃] &amp; **PM2.5**](loom-image:trend)\r\n\r\nTail.`
  assert.deepEqual(
    [...analyzeAnswerMarkdown(valid).references.values()],
    [{ id: 'trend', caption: 'Chart [℃] &amp; PM2.5' }],
  )
  assert.deepEqual(
    [...analyzeAnswerMarkdown(example + '\n\n' + image).references.values()],
    [{ id: 'trend', caption: 'Trend chart' }],
  )
})

test('no fallback for modern previews, ambiguous or referenced history, or unverified turns', () => {
  const chart = chartRef('trend')
  const modern = chartTool(chart)
  const legacy = chartTool(chart, false)
  const final = finalBody()
  const answer = { ...final, text: chartMarkdown(chart.id) }
  const image = owned({ ...block('image'), data: 'inline', sourceBodyComplete: true }, 'r', 'f')
  const examples = [
    [modern, final],
    [legacy, chartTool(chartRef('other'), false), final],
    [legacy, chartTool(chartRef('modern')), final],
    [legacy, { ...final, text: chartMarkdown('unknown') }],
    [legacy, final, image],
    [{ ...modern, runId: 'other' }, answer],
    [{ ...modern, toolName: 'view_image' }, answer],
    [{ ...modern, completion: { ...modern.completion, status: 'error' } }, answer],
    [{ ...modern, completion: { ...modern.completion, artifacts: [chartRef('other')] } }, answer],
    [{ ...modern, completion: { ...modern.completion, snapshotPresentOnlyIds: [] } }, answer],
    [answer, modern],
    [modern, { ...answer, sourceMessageId: 'progress' }, final],
  ]
  for (const blocks of examples) {
    const items = processProjection(blocks)
    assert.equal(items.flatMap(imagesIn).length, 0, blocks.map((b) => b.id).join(', '))
    assert.equal(
      items.some((i) => i.kind === 'delivery-tool' && i.tool.toolName === 'present_image'),
      false,
    )
  }
  for (const patch of [
    { closures: [] },
    { closures: [closure(), closure()] },
    { closures: [closure('r', 'failed')] },
    { closures: [closure('r', 'cancelled')] },
    { activeRunIds: new Set(['r']) },
    { unknownActivity: true },
  ]) {
    const items = processProjection([modern, answer], patch)
    assertRefs(items, [modern, answer])
    assert.equal(items.flatMap(imagesIn).length, 0)
  }
})

controllerTest(
  'live result and terminal snapshot both present the same selected image',
  (controller) => {
    const artifact = chartRef('trend')
    const text = `Takeaway.\n\n${chartMarkdown(artifact.id)}\n\nSource.`
    controller.handleEvent({
      kind: 'tool.started',
      run_id: 'r',
      payload: { call_id: 'p', tool_name: 'present_image' },
    })
    controller.handleEvent({
      kind: 'tool.completed',
      run_id: 'r',
      payload: {
        call_id: 'p',
        status: 'success',
        artifacts: [artifact],
        image_reference: artifact.id,
      },
    })
    controller.handleEvent(completedEvent('M', text))
    assert.equal(projectController(controller).flatMap(imagesIn).length, 0)
    controller.handleEvent({
      kind: 'turn.finished',
      run_id: 'r',
      payload: { closure: closure('r', 'succeeded', ['M']) },
    })
    const live = projectController(controller).flatMap(imagesIn)
    assert.deepEqual(
      live.map((p) => p.artifact),
      [artifact],
    )

    const snapshot = canonicalSnapshot([{ kind: 'text', text }])
    const row = (id, parts) => ({
      id,
      role: 'assistant',
      status: 'final',
      metadata: { run_id: 'r' },
      parts,
    })
    const call = row('call', [{ kind: 'tool_call', tool_call: { id: 'p', name: 'present_image' } }])
    const receipt = (flags) =>
      row('receipt', [
        {
          kind: 'tool_result',
          tool_result: {
            call_id: 'p',
            status: 'success',
            metadata: { image_reference: artifact.id },
            content: [{ kind: 'artifact_ref', artifact, ...flags }],
          },
        },
      ])
    const result = receipt({ present_only: true })
    controller.applySnapshot({ ...snapshot, messages: [call, result, ...snapshot.messages] })
    assert.deepEqual(projectController(controller).flatMap(imagesIn), live)
    for (const history of [
      [call, ...snapshot.messages, result],
      [call, receipt({ present_only: true, model_only: true }), ...snapshot.messages],
      [call, receipt({}), ...snapshot.messages],
    ]) {
      controller.applySnapshot({ ...snapshot, messages: history })
      assert.equal(projectController(controller).flatMap(imagesIn).length, 0)
    }
  },
)

test('repeated projection classifies immutable command completion only once', () => {
  let reads = 0
  const completion = {
    status: 'success',
    artifacts: [{ id: 'out', size: 10, media_type: 'text/plain' }],
    get full_text() {
      reads++
      return JSON.stringify({ stdout: 'cleaned', stderr: '', stdout_artifact: { id: 'out' } })
    },
  }
  const b = owned(tool('cmd', { toolName: 'run_cmd', completion }))
  for (let i = 0; i < 100; i++) {
    const items = projectRenderItems([b, finalBody()], false, new Set(), options())
    assert.deepEqual(
      items.map((item) => item.id),
      ['process:r', 'final'],
    )
  }
  assert.equal(reads, 1)
  // A new authoritative completion must be classified independently.
  const updated = {
    ...b,
    completion: {
      status: 'success',
      artifacts: [{ id: 'report', size: 20, media_type: 'application/pdf' }],
    },
  }
  assert.equal(hasToolDelivery(updated), true)
  assert.equal(hasToolDelivery({ ...b, toolName: 'resource' }), true)
})

test('clipped command JSON defers ambiguous logs without removing process refs or real media', () => {
  const out = { id: 'out', size: 10, media_type: 'text/plain' }
  const unknown = { id: 'unknown', size: 12 }
  const chart = { id: 'chart', size: 20, media_type: 'image/png' }
  for (const preview of ['{"stdout":"clipped', '{"stdout":"missing stderr"}', '']) {
    const b = owned(
      tool('cmd', {
        toolName: 'run_cmd',
        completion: {
          status: 'success',
          preview,
          artifacts: [out, unknown, chart],
        },
      }),
    )
    const delivery = toolDelivery(freezeDeep(b))
    assert.deepEqual(delivery.media, [out, unknown, chart])
    assert.deepEqual(delivery.deliveryMedia, [chart])
    assert.equal(hasToolDelivery(b), true)
    const logs = { ...b, completion: { ...b.completion, artifacts: [out, unknown] } }
    assert.equal(hasToolDelivery(logs), false)
    assert.deepEqual(
      processProjection([logs, finalBody()]).map((i) => i.id),
      ['process:r', 'final'],
    )
  }
})

test('explicit command file deliverables and final log references remain visible', () => {
  const log = { id: 'out', size: 10, media_type: 'text/plain' }
  const report = { id: 'report', size: 20, media_type: 'text/plain' }
  const b = owned(
    tool('cmd', {
      toolName: 'run_cmd',
      completion: {
        status: 'success',
        artifacts: [log, report],
        full_text: JSON.stringify({
          stdout: 'done',
          stderr: '',
          stdout_artifact: { id: 'out' },
        }),
      },
    }),
  )
  const finalLog = owned(
    { ...block('artifact', 'final-log'), artifact: log, sourceBodyComplete: true },
    'r',
    'f',
  )
  assert.deepEqual(toolDelivery(b).deliveryMedia, [report])
  assert.deepEqual(
    processProjection([b, finalBody(), finalLog]).map((i) => i.id),
    ['process:r', 'final', 'final-log', 'delivery:cmd'],
  )
})

test('multiple final messages/body parts across interleaved runs and steer anchor delivery once at last final', () => {
  const image = owned({ ...block('image', 'early-image'), data: 'i', sourceBodyComplete: true })
  const write = owned(tool('write', { toolName: 'write' }), 'r', 'f')
  const input = [
    image,
    finalBody('first'),
    owned(block('user', 'steer')),
    write,
    owned(tool('other-tool'), 'other'),
    finalBody('other-final', 'other', 'of'),
    finalBody('second', 'r', 'f2'),
    owned({ ...block('image', 'final-image'), data: 'f', sourceBodyComplete: true }, 'r', 'f2'),
    owned({ ...block('reasoning'), text: 'final reasoning' }, 'r', 'f2'),
    owned({ ...block('turn_summary'), changes: [] }),
  ]
  const opts = {
    closures: [closure('r', 'succeeded', ['f', 'f2']), closure('other', 'succeeded', ['of'])],
  }
  const items = processProjection(input, opts)
  assert.deepEqual(
    items.map((i) => i.id),
    [
      'process:r',
      'first',
      'steer',
      'process:other',
      'other-final',
      'second',
      'final-image',
      'early-image',
      'delivery:write',
      'turn_summary',
    ],
  )
  assert.equal(items.find((i) => i.id === 'early-image').block, image)
  assert.equal(new Set(items.map((i) => i.id)).size, items.length)
  for (const patch of [{ expandedRunIds: new Set(['r', 'other']) }]) {
    const expanded = processProjection(input, { ...opts, ...patch })
    assertRefs(
      expanded.filter((i) => i.kind !== 'process-head'),
      input,
    )
    assert.ok(!expanded.some((i) => i.kind === 'delivery-tool'))
  }
  const revealed = processProjection(input, opts, new Set(['early-image']))
  assert.equal(revealed.find((i) => i.id === 'process:r').hidden, false)
  assert.ok(!revealed.some((i) => i.kind === 'delivery-tool'))
})

controllerTest(
  'model_only resources stay private in process and delivery projection',
  (controller) => {
    controller.applySnapshot(
      canonicalSnapshot([
        { kind: 'tool_call', tool_call: { id: 'private', name: 'view_image', arguments: {} } },
        {
          kind: 'tool_result',
          tool_result: {
            call_id: 'private',
            status: 'success',
            content: [
              {
                kind: 'artifact_ref',
                model_only: true,
                artifact: { id: 'private-image', size: 10 },
              },
              { kind: 'text', text: 'audit' },
            ],
          },
        },
        { kind: 'artifact_ref', model_only: true, artifact: { id: 'private-body', size: 10 } },
        { kind: 'text', text: 'Canonical final' },
      ]),
    )
    const state = controller.store.get()
    const b = state.blocks.find((b) => b.kind === 'tool')
    assert.deepEqual(toolDelivery(b).media, [])
    const items = projectRenderItems(state.blocks, false, new Set(), {
      closures: state.closures,
      activeRunIds: new Set(),
    })
    assert.ok(
      !items.some(
        (i) => i.kind === 'delivery-tool' || (i.kind === 'block' && i.block.kind === 'artifact'),
      ),
    )
    assert.ok(items.find((i) => i.kind === 'process-head').members.includes(b))
  },
)

test('moved media and delivery tool anchors restore to original references when expanded', () => {
  const input = [
    owned(tool('write', { toolName: 'write' })),
    owned({ ...block('image'), data: 'i', sourceBodyComplete: true }),
    finalBody(),
    block('user', 'tail'),
  ]
  const collapsed = geometry(processProjection(input), [28, 100, 64, 340, 1000])
  const expanded = geometry(
    processProjection(input, { expandedRunIds: new Set(['r']) }),
    [28, 100, 340, 100, 1000],
  )
  // 10px inside the tool delivery and image rows maps to the actual original rows.
  assert.equal(
    readingAnchorTop(collapsed, expanded, collapsed.offsets[2] + 34, 24, 24, 12, 200),
    expanded.offsets[1] + 34,
  )
  assert.equal(
    readingAnchorTop(collapsed, expanded, collapsed.offsets[3] + 34, 24, 24, 12, 200),
    expanded.offsets[2] + 34,
  )
})

for (const name of ['apply_patch', 'multi_edit', 'MultiEdit', 'write_file']) {
  test(`historical mutation diffArgs ${name} provides review even without a known tool name`, () => {
    const b = owned(tool('history', { toolName: 'historical', diffArgs: { name, args: {} } }))
    assert.equal(isReviewTool(b), true)
    const items = processProjection([b, finalBody()])
    assert.equal(items.at(-1).tool, b)
    assert.equal(items.at(-1).review, true)
    const summary = owned({ ...block('turn_summary'), changes: [{ path: 'file' }] })
    assert.ok(!processProjection([b, finalBody(), summary]).some((i) => i.kind === 'delivery-tool'))
  })
}

test('temporary search/reveal projection never mutates inputs or persists run expansion', () => {
  const input = freezeDeep([
    owned(tool('review', { toolName: 'apply_patch' })),
    finalBody(),
    owned(tool('held'), 'reading'),
    finalBody('reading-final', 'reading', 'rf'),
  ])
  const closures = freezeDeep([closure(), closure('reading', 'succeeded', ['rf'])])
  const expandedRunIds = new Set(['reading'])
  const opts = { closures, activeRunIds: new Set(), expandedRunIds }
  const matches = new Set(['review'])
  const before = JSON.stringify(input)
  const searchRuns = revealedProcessRuns(input, matches)
  const temporary = new Set([...expandedRunIds, ...searchRuns])
  const searching = projectRenderItems(input, false, matches, {
    ...opts,
    expandedRunIds: temporary,
  })
  assert.equal(searching.find((i) => i.id === 'process:r').hidden, false)
  assertRefs(
    searching.filter((i) => i.kind !== 'process-head'),
    input,
  )
  assert.deepEqual([...expandedRunIds], ['reading'])
  assert.deepEqual([...matches], ['review'])
  assert.deepEqual([...searchRuns], ['r'])
  assert.equal(JSON.stringify(input), before)
  const closed = projectRenderItems(input, false, new Set(), opts)
  assert.equal(closed.find((i) => i.id === 'process:r').hidden, true)
  assert.equal(closed.find((i) => i.id === 'process:reading').hidden, false)
  assert.equal(closed.find((i) => i.kind === 'delivery-tool').tool, input[0])
  // Explicit reveal and reading holds still expand independently of search.
  const explicitlyRevealed = projectRenderItems(input, false, matches, opts)
  assert.equal(explicitlyRevealed.find((i) => i.id === 'process:r').hidden, false)
  assert.deepEqual([...expandedRunIds], ['reading'])
})

const controllerProjection = (controller, expandedRunIds = new Set()) => {
  const s = controller.store.get()
  return projectRenderItems(s.blocks, false, new Set(), {
    closures: s.closures,
    activeRunIds: new Set([...s.activeRunIds, ...s.deferredClosureRunIds]),
    unknownActivity: s.unknownActivity,
    expandedRunIds,
  })
}
const processSnapshot = () =>
  canonicalSnapshot([
    { kind: 'tool_call', tool_call: { id: 'call', name: 'read_file', arguments: {} } },
    { kind: 'tool_result', tool_result: { call_id: 'call', status: 'success', content: [] } },
    { kind: 'text', text: 'Canonical final' },
  ])
const finishEvent = (terminal = closure('r', 'succeeded', ['M']), sequence = 11) => ({
  kind: 'turn.finished',
  run_id: terminal.run_id,
  sequence,
  payload: { closure: terminal, changes: [{ path: 'file', created: true }] },
})

controllerTest('prepare failures fold consistently in live and shared snapshots', (controller) => {
  const error = { code: 'prepare_failed', message: 'unknown field "workdir"' }
  const calls = ['bad-1', 'bad-2', 'retry']
  for (const call_id of calls) {
    controller.handleEvent({
      kind: 'tool.prepared',
      run_id: 'r',
      payload: { call_id, tool_name: 'run_cmd' },
    })
    controller.handleEvent({
      kind: 'tool.completed',
      run_id: 'r',
      payload:
        call_id === 'retry'
          ? { call_id, status: 'success' }
          : { call_id, status: 'error', error_message: error.message },
    })
  }
  assert.ok(controllerProjection(controller).every((i) => i.kind === 'block'))
  controller.handleEvent(completedEvent())
  controller.handleEvent(finishEvent())
  const live = controllerProjection(controller).find((i) => i.kind === 'process-head')
  assert.equal(live.hidden, true)
  assert.deepEqual(live.toolSummary, {
    total: 3,
    failed: 2,
    cancelled: 0,
    firstIssueId: live.members[0].id,
  })

  const snap = canonicalSnapshot()
  const messages = calls
    .flatMap((id) => [
      { id: `call-${id}`, parts: [{ kind: 'tool_call', tool_call: { id, name: 'run_cmd' } }] },
      {
        id: `result-${id}`,
        parts: [
          {
            kind: 'tool_result',
            tool_result:
              id === 'retry'
                ? { call_id: id, status: 'success' }
                : { call_id: id, status: 'error', error },
          },
        ],
      },
    ])
    .map((message) => ({
      ...message,
      role: 'assistant',
      status: 'final',
      metadata: { run_id: 'r' },
    }))
  controller.applySnapshot({ ...snap, state: 'closed', messages: [...messages, ...snap.messages] })
  const shared = controllerProjection(controller)
  assert.deepEqual(
    shared.map((item) => item.kind),
    ['process-head', 'block'],
  )
  assert.equal(shared[0].hidden, true)
  assert.deepEqual(shared[0].toolSummary, {
    ...live.toolSummary,
    firstIssueId: shared[0].members[0].id,
  })
  const expanded = controllerProjection(controller, new Set(['r']))
  assert.deepEqual(
    expanded.filter((i) => i.block?.kind === 'tool').map((i) => i.block.callId),
    calls,
  )
  assert.equal(expanded[1].block.completion.error_message, error.message)
  assert.equal(shared[1].block.text, 'Canonical final')

  // A valid error differs from an unknown result or one paired across runs.
  const result = messages[1].parts[0].tool_result
  for (const metadata of [undefined, { run_id: 'other' }, { run_id: 'r' }]) {
    const carrier =
      metadata?.run_id === 'r'
        ? {
            ...messages[1],
            parts: [{ kind: 'tool_result', tool_result: { ...result, status: 'running' } }],
          }
        : { ...messages[1], metadata }
    controller.applySnapshot({ ...snap, messages: [messages[0], carrier, ...snap.messages] })
    assert.ok(controllerProjection(controller).every((item) => item.kind === 'block'))
  }
})

controllerTest(
  'legal snapshot watermark handoff replays identical terminal without lifecycle effects',
  (controller) => {
    const snapshot = processSnapshot()
    snapshot.turn_summaries = [{ run_id: 'r', changes: [{ path: 'file', created: true }] }]
    controller.applySnapshot(freezeDeep(snapshot))
    controller.setFollowing(false)
    const before = { ...controller.store.get() }
    assert.ok(controllerProjection(controller).some((i) => i.kind === 'process-head' && i.hidden))
    const event = finishEvent()
    assert.ok(event.sequence > snapshot.event_seq)
    controller.handleEvent(event)
    controller.handleEvent(finishEvent(undefined, 12))
    const after = controller.store.get()
    assert.equal(after.blocks, before.blocks)
    assert.equal(after.closures, before.closures)
    assert.equal(after.following, false)
    assert.equal(after.followSeq, before.followSeq)
    assert.deepEqual(after.readingClosureRunIds, [])
    assert.equal(after.blocks.filter((b) => b.kind === 'turn_summary').length, 1)
    assert.ok(controllerProjection(controller).some((i) => i.kind === 'process-head' && i.hidden))
  },
)

controllerTest(
  'live duplicate terminal is idempotent including changes and reading holds',
  (controller) => {
    controller.handleEvent({
      kind: 'tool.prepared',
      run_id: 'r',
      payload: { call_id: 'call', tool_name: 'read_file' },
    })
    controller.handleEvent({
      kind: 'tool.completed',
      run_id: 'r',
      payload: { call_id: 'call', status: 'success' },
    })
    controller.handleEvent(completedEvent())
    controller.handleEvent(finishEvent())
    const before = { ...controller.store.get() }
    controller.setFollowing(false)
    controller.handleEvent(finishEvent(undefined, 12))
    assert.equal(controller.store.get().blocks, before.blocks)
    assert.equal(controller.store.get().closures, before.closures)
    assert.equal(controller.store.get().following, false)
    assert.deepEqual(controller.store.get().activeRunIds, [])
    assert.deepEqual(controller.store.get().readingClosureRunIds, [])
    assert.ok(controllerProjection(controller).some((i) => i.kind === 'process-head'))
  },
)

for (const conflicting of [closure('r', 'failed', ['M']), closure('r', 'succeeded', ['Other'])]) {
  for (const fromSnapshot of [true, false]) {
    controllerTest(
      `terminal conflict stays conservative after ${fromSnapshot ? 'snapshot' : 'live'}: ${JSON.stringify(conflicting)}`,
      (controller) => {
        if (fromSnapshot) controller.applySnapshot(processSnapshot())
        else {
          controller.handleEvent({
            kind: 'tool.prepared',
            run_id: 'r',
            payload: { call_id: 'call', tool_name: 'read_file' },
          })
          controller.handleEvent({
            kind: 'tool.completed',
            run_id: 'r',
            payload: { call_id: 'call', status: 'success' },
          })
          controller.handleEvent(completedEvent())
          controller.handleEvent(finishEvent())
        }
        const blocks = controller.store.get().blocks
        controller.handleEvent(finishEvent(conflicting))
        controller.handleEvent(finishEvent())
        controller.handleEvent(finishEvent(conflicting))
        assert.equal(controller.store.get().blocks, blocks)
        assert.deepEqual(controller.store.get().closures, [
          closure('r', 'succeeded', ['M']),
          conflicting,
        ])
        assert.ok(controllerProjection(controller).every((i) => i.kind === 'block'))
        assertRefs(controllerProjection(controller), blocks)
      },
    )
  }
}

controllerTest(
  'old terminal replay never consumes a newer draft or clears its active run',
  (controller) => {
    controller.applySnapshot(processSnapshot())
    controller.handleEvent({ kind: 'turn.started', payload: { prompt: 'Next' } })
    controller.handleEvent({
      kind: 'model.text_delta',
      run_id: 'next',
      payload: { delta: 'New draft' },
    })
    controller.setFollowing(false)
    const before = { ...controller.store.get() }
    controller.handleEvent(finishEvent())
    controller.handleEvent(finishEvent(closure('r', 'failed', ['M'])))
    assert.equal(controller.store.get().blocks, before.blocks)
    assert.deepEqual(controller.store.get().activeRunIds, ['next'])
    assert.equal(controller.store.get().following, false)
    assert.ok(controller.store.get().blocks.some((b) => b.kind === 'stream' && b.runId === 'next'))
  },
)

for (const state of ['running', 'awaiting_approval', 'cancelling', 'booting']) {
  controllerTest(
    `authoritative snapshot current run has no assistant yet (${state})`,
    (controller) => {
      const snapshot = processSnapshot()
      snapshot.state = state
      snapshot.run_id = 'next'
      snapshot.messages.push({
        id: 'U',
        role: 'user',
        metadata: { run_id: 'next' },
        parts: [{ kind: 'text', text: 'Next prompt' }],
      })
      controller.applySnapshot(freezeDeep(snapshot))
      assert.deepEqual(controller.store.get().activeRunIds, ['next'])
      assert.equal(controller.store.get().unknownActivity, false)
      assert.ok(
        controllerProjection(controller).some((i) => i.kind === 'process-head' && i.runId === 'r'),
      )
      const old = controller.store
        .get()
        .blocks.find((b) => b.sourceMessageId === 'M' && b.kind === 'assistant')
      assert.ok(old.actions)
      controller.handleEvent({
        kind: 'model.text_delta',
        run_id: 'next',
        payload: { delta: 'Next answer' },
      })
      controller.handleEvent({
        kind: 'model.response_completed',
        run_id: 'next',
        payload: { message_id: 'N', text: 'Next answer' },
      })
      controller.handleEvent(finishEvent(closure('next', 'succeeded', ['N'])))
      assert.deepEqual(controller.store.get().activeRunIds, [])
      assert.equal(controller.store.get().unknownActivity, false)
      assert.equal(
        controller.store.get().blocks.find((b) => b.id === old.id),
        old,
      )
      assert.ok(
        controllerProjection(controller).some((i) => i.kind === 'process-head' && i.runId === 'r'),
      )
    },
  )
}

for (const laterUser of [false, true]) {
  controllerTest(
    `legacy snapshot never identifies a closed assistant as current (later prompt=${laterUser})`,
    (controller) => {
      const snapshot = processSnapshot()
      snapshot.state = 'running'
      if (laterUser)
        snapshot.messages.push({
          id: 'U',
          role: 'user',
          parts: [{ kind: 'text', text: 'Next prompt' }],
        })
      controller.applySnapshot(snapshot)
      assert.deepEqual(controller.store.get().activeRunIds, [])
      assert.equal(controller.store.get().unknownActivity, true)
      assert.ok(controllerProjection(controller).every((i) => i.kind === 'block'))
      controller.handleEvent({
        kind: 'model.response_completed',
        run_id: 'next',
        payload: { message_id: 'N', text: 'Next answer' },
      })
      controller.handleEvent(finishEvent(closure('next', 'succeeded', ['N'])))
      assert.deepEqual(controller.store.get().activeRunIds, [])
      assert.ok(
        controllerProjection(controller).some((i) => i.kind === 'process-head' && i.runId === 'r'),
      )
    },
  )
}

controllerTest(
  'legacy snapshot uses an unclosed assistant run, but not across an unknown new prompt',
  (controller) => {
    const snapshot = processSnapshot()
    snapshot.state = 'running'
    snapshot.turn_closures = []
    controller.applySnapshot(snapshot)
    assert.deepEqual(controller.store.get().activeRunIds, ['r'])
    assert.equal(controller.store.get().unknownActivity, false)
    controller.handleEvent(finishEvent())
    assert.deepEqual(controller.store.get().activeRunIds, [])
    snapshot.messages.push({
      id: 'U',
      role: 'user',
      parts: [{ kind: 'text', text: 'Unknown next turn' }],
    })
    controller.applySnapshot(snapshot)
    assert.deepEqual(controller.store.get().activeRunIds, [])
    assert.equal(controller.store.get().unknownActivity, true)
  },
)

for (const kind of ['goal_continue', 'plan_reconcile']) {
  controllerTest(
    `internal ${kind} snapshot notice folds, genuine steer stays outside, expansion is lossless`,
    (controller) => {
      const snapshot = processSnapshot()
      const final = snapshot.messages[0]
      snapshot.messages = [
        {
          id: 'P',
          role: 'assistant',
          status: 'final',
          metadata: { run_id: 'r' },
          parts: [{ kind: 'text', text: 'Intermediate' }],
        },
        {
          id: 'I',
          role: 'user',
          metadata: { run_id: 'r', kind },
          parts: [{ kind: 'text', text: 'Internal continuation' }],
        },
        {
          id: 'S',
          role: 'user',
          metadata: { run_id: 'r', prompt_kind: 'steer' },
          parts: [{ kind: 'text', text: 'Real steer' }],
        },
        final,
      ]
      controller.applySnapshot(freezeDeep(snapshot))
      const blocks = controller.store.get().blocks
      const internal = blocks.find((b) => b.sourceMessageId === 'I')
      const steer = blocks.find((b) => b.sourceMessageId === 'S')
      assert.equal(internal.kind, 'notice')
      assert.equal(internal.sourceRole, 'user')
      assert.equal(internal.sourcePromptKind, kind)
      assert.equal(steer.kind, 'user')
      const collapsed = controllerProjection(controller)
      assert.ok(collapsed.find((i) => i.kind === 'process-head').members.includes(internal))
      assert.ok(!collapsed.some((i) => i.id === internal.id))
      assert.ok(collapsed.some((i) => i.kind === 'block' && i.block === steer))
      const expanded = controllerProjection(controller, new Set(['r']))
      assertRefs(
        expanded.filter((i) => i.kind !== 'process-head'),
        blocks,
      )
      assert.ok(!blocks.some((b) => b.kind === 'turn_summary'))
      controller.applySnapshot({ ...snapshot, state: 'running', run_id: 'r', turn_closures: [] })
      assert.ok(controllerProjection(controller).every((i) => i.kind === 'block'))
    },
  )
}

controllerTest(
  'running snapshot with committed current closure still consumes its first lifecycle terminal',
  (controller) => {
    const snapshot = processSnapshot()
    snapshot.state = 'running'
    snapshot.run_id = 'r'
    controller.applySnapshot(snapshot)
    assert.deepEqual(controller.store.get().activeRunIds, ['r'])
    controller.handleEvent(finishEvent())
    assert.deepEqual(controller.store.get().activeRunIds, [])
    assert.equal(controller.store.get().closures.length, 1)
    assert.ok(controllerProjection(controller).some((i) => i.kind === 'process-head'))
    const blocks = controller.store.get().blocks
    controller.handleEvent(finishEvent())
    assert.equal(controller.store.get().blocks, blocks)
  },
)

controllerTest(
  'failed terminal followed by success remains conflicting, not last-wins',
  (controller) => {
    controller.handleEvent(completedEvent())
    controller.handleEvent(finishEvent(closure('r', 'failed', ['M'])))
    controller.handleEvent(finishEvent())
    controller.handleEvent(finishEvent())
    assert.deepEqual(controller.store.get().closures, [
      closure('r', 'failed', ['M']),
      closure('r', 'succeeded', ['M']),
    ])
    assert.ok(controllerProjection(controller).every((i) => i.kind === 'block'))
  },
)

controllerTest(
  'legacy unknown current run ignores old closed lifecycle replay until new terminal',
  (controller) => {
    const snapshot = processSnapshot()
    snapshot.state = 'running'
    controller.applySnapshot(snapshot)
    controller.handleEvent(finishEvent())
    assert.equal(controller.store.get().unknownActivity, true)
    assert.deepEqual(controller.store.get().activeRunIds, [])
    controller.handleEvent({ kind: 'model.text_delta', run_id: 'next', payload: { delta: 'Next' } })
    assert.deepEqual(controller.store.get().activeRunIds, ['next'])
    controller.handleEvent({
      kind: 'model.response_completed',
      run_id: 'next',
      payload: { message_id: 'N', text: 'Next' },
    })
    controller.handleEvent(finishEvent(closure('next', 'succeeded', ['N'])))
    assert.equal(controller.store.get().unknownActivity, false)
    assert.deepEqual(controller.store.get().activeRunIds, [])
  },
)

controllerTest(
  'internal prompts do not close the same-run file review before the final answer',
  (controller) => {
    const snapshot = processSnapshot()
    const final = snapshot.messages[0]
    snapshot.messages = [
      {
        id: 'P',
        role: 'assistant',
        status: 'final',
        metadata: { run_id: 'r' },
        parts: [{ kind: 'text', text: 'Intermediate' }],
      },
      {
        id: 'I',
        role: 'user',
        metadata: { run_id: 'r', kind: 'plan_reconcile' },
        parts: [{ kind: 'text', text: 'Reconcile' }],
      },
      final,
    ]
    snapshot.turn_summaries = [{ run_id: 'r', changes: [{ path: 'file' }] }]
    controller.applySnapshot(snapshot)
    const blocks = controller.store.get().blocks
    assert.equal(blocks.at(-1).kind, 'turn_summary')
    assert.equal(blocks.filter((b) => b.kind === 'turn_summary').length, 1)
    assert.ok(blocks.find((b) => b.sourceMessageId === 'M' && b.kind === 'assistant').actions)
    assertRefs(
      controllerProjection(controller, new Set(['r'])).filter((i) => i.kind !== 'process-head'),
      blocks,
    )
  },
)

controllerTest(
  'unknown user kinds and live steer stay user bubbles, never inferred from text',
  (controller) => {
    const snapshot = processSnapshot()
    snapshot.messages.unshift({
      id: 'U',
      role: 'user',
      metadata: { run_id: 'r', kind: 'unknown' },
      parts: [{ kind: 'text', text: 'Internal continuation' }],
    })
    controller.applySnapshot(snapshot)
    assert.ok(
      controllerProjection(controller).some(
        (i) => i.kind === 'block' && i.block.sourceMessageId === 'U' && i.block.kind === 'user',
      ),
    )
    controller.clear()
    controller.handleEvent({
      kind: 'steer.injected',
      run_id: 'r',
      payload: { text: 'Internal continuation' },
    })
    controller.handleEvent(completedEvent())
    controller.handleEvent(finishEvent())
    assert.ok(
      controllerProjection(controller).some((i) => i.kind === 'block' && i.block.kind === 'user'),
    )
  },
)

controllerTest('versioned queue replay and removal use IDs, not prompt text', (controller) => {
  const notices = () => controller.store.get().blocks.filter((b) => b.kind === 'notice')
  const texts = () => notices().map((b) => b.text)
  const queued = (sequence, revision, id, text, queue) =>
    controller.handleEvent({
      kind: 'steer.queued',
      sequence,
      payload: { revision, id, text, queue },
    })
  const dequeued = (sequence, revision, ids, reason) =>
    controller.handleEvent({ kind: 'steer.dequeued', sequence, payload: { revision, ids, reason } })

  controller.applySnapshot({
    event_seq: 100,
    queue_revision: 5,
    pending_prompts: [
      { id: 's1', text: 'same' },
      { id: 's2', text: 'same' },
      { id: 'f1', text: 'same', followup: true },
      { id: 'f2', text: 'same', followup: true },
    ],
    pending_steers: ['legacy mirror'],
    pending_followups: ['legacy mirror'],
  })
  const [s1, s2, f1, f2] = notices()
  assert.deepEqual(
    notices().map((b) => b.queuedPromptId),
    ['s1', 's2', 'f1', 'f2'],
  )
  assert.equal(s1.text, s2.text)
  assert.equal(f1.text, f2.text)

  queued(101, 5, 'f2', 'same', 'followup')
  dequeued(102, 5, ['s1'], 'cleared')
  assert.deepEqual(notices(), [s1, s2, f1, f2])

  dequeued(103, 6, ['s2'], 'withdrawn')
  dequeued(104, 7, ['f1'], 'next_turn')
  controller.handleEvent({ kind: 'turn.started', sequence: 105, payload: { prompt: 'same' } })
  assert.deepEqual(notices(), [s1, f2])

  dequeued(106, 8, ['s1'], 'next_step')
  queued(107, 9, 's3', 'same', 'steer')
  queued(108, 9, 's3', 'same', 'steer')
  const injected = { kind: 'steer.injected', payload: { message_id: 's1', text: 'same' } }
  controller.handleEvent(injected)
  controller.handleEvent(injected)
  assert.deepEqual(texts(), [f2.text, s1.text])
  assert.equal(controller.store.get().blocks.filter((b) => b.sourceMessageId === 's1').length, 1)

  dequeued(109, 10, ['s3', 'f2'], 'cleared')
  assert.deepEqual(texts(), [])
  controller.applySnapshot({ queue_revision: 10, pending_steers: ['legacy mirror'] })
  queued(110, 9, 's3', 'same', 'steer')
  assert.deepEqual(texts(), [])
})

function webController(t) {
  const frames = []
  const globals = {
    sessionStorage: { getItem: () => null },
    document: { querySelector: () => null },
    location: { hash: '' },
    window: { matchMedia: () => ({ matches: false }), getSelection: () => null },
    requestAnimationFrame: (cb) => frames.push(cb),
  }
  for (const [key, value] of Object.entries(globals)) {
    const previous = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, { configurable: true, value })
    t.after(() => {
      if (previous) Object.defineProperty(globalThis, key, previous)
      else delete globalThis[key]
    })
  }
  const controller = new AppController()
  const attached = t.mock.method(controller.stream, 'attach', () => {})
  const resync = t.mock.method(controller, 'resync')
  t.mock.method(controller, 'refreshSessions', async () => {})
  const flush = () => {
    for (const frame of frames.splice(0)) frame()
  }
  const queuedIds = () =>
    controller.transcript.store.get().blocks.flatMap((b) => b.queuedPromptId || [])
  return { controller, attached, resync, flush, queuedIds }
}

function permissionController(t) {
  const fixture = webController(t)
  const { controller } = fixture
  controller.store.set({ view: 'app' })
  t.mock.method(controller.api, 'snapshot', async () => ({ state: 'idle' }))
  const request = { mode: 'request-approval', full_access_allowed: true }
  const automatic = { mode: 'auto-review', full_access_allowed: false }
  const get = t.mock.method(controller.api, 'getSessionApprovalMode', async (id) =>
    id === 'a' ? request : automatic,
  )
  const mode = () => controller.store.get().sessionApprovalMode
  return { ...fixture, get, mode, request, automatic }
}

test('session permissions reject delayed GETs across navigation and POST', async (t) => {
  const { controller, get, mode, request, automatic } = permissionController(t)
  const old = Promise.withResolvers()
  get.mock.mockImplementationOnce(() => old.promise)
  await controller.openSession('a')
  assert.equal(mode(), null)
  await controller.openSession('b')
  assert.deepEqual(mode(), automatic)
  await controller.openSession('a')
  assert.deepEqual(mode(), request)
  old.resolve(automatic)
  await old.promise
  assert.deepEqual(mode(), request)

  const beforePost = Promise.withResolvers()
  get.mock.mockImplementationOnce(() => beforePost.promise)
  const refreshing = controller.refreshApprovalMode()
  const post = t.mock.method(controller.api, 'setSessionApprovalMode', async () => automatic)
  await controller.pickApprovalMode('a', 'auto-review')
  beforePost.resolve(request)
  await refreshing
  assert.deepEqual(post.mock.calls[0].arguments, ['a', 'auto-review', false])
  assert.deepEqual(mode(), automatic)
})

test('full access requires confirmation for the same session and respects its policy', async (t) => {
  const { controller, get, mode, request, automatic } = permissionController(t)
  const full = { mode: 'full-access', full_access_allowed: true }
  const post = t.mock.method(controller.api, 'setSessionApprovalMode', async () => full)
  const confirm = t.mock.fn(async () => true)
  await controller.pickApprovalMode('a', 'full-access', confirm) // draft has no target
  await controller.openSession('b')
  await controller.pickApprovalMode('b', 'full-access', confirm) // disallowed by the backend
  assert.equal(confirm.mock.callCount(), 0)
  assert.equal(post.mock.callCount(), 0)

  await controller.openSession('a')
  await controller.pickApprovalMode('a', 'full-access')
  await controller.pickApprovalMode('a', 'full-access', async () => false)
  assert.equal(post.mock.callCount(), 0)
  const confirmation = Promise.withResolvers()
  const abandoned = controller.pickApprovalMode('a', 'full-access', () => confirmation.promise)
  await controller.openSession('b')
  await controller.openSession('a')
  confirmation.resolve(true)
  await abandoned
  assert.equal(post.mock.callCount(), 0)
  assert.deepEqual(mode(), request)

  const write = Promise.withResolvers()
  post.mock.mockImplementationOnce(() => write.promise)
  const applying = controller.pickApprovalMode('a', 'full-access', confirm)
  await Promise.resolve() // confirmation completed; POST is in flight
  assert.deepEqual(post.mock.calls[0].arguments, ['a', 'full-access', true])
  await controller.openSession('b')
  write.resolve(full)
  await applying
  assert.deepEqual(mode(), automatic)

  await controller.openSession('a')
  controller.store.set({ sessionState: 'running' })
  const confirmedBefore = confirm.mock.callCount()
  await controller.pickApprovalMode('a', 'full-access', confirm)
  assert.equal(confirm.mock.callCount(), confirmedBefore)
  assert.equal(post.mock.callCount(), 1)
  controller.store.set({ sessionState: 'idle' })
  const refetch = Promise.withResolvers()
  get.mock.mockImplementationOnce(() => refetch.promise)
  post.mock.mockImplementationOnce(async () => {
    throw new Error('Isolation is now required')
  })
  await controller.pickApprovalMode('a', 'full-access', confirm)
  assert.equal(mode(), null, 'a failed POST cannot be treated as successful')
  const send = t.mock.method(controller.api, 'submitPrompt', async () => ({}))
  await controller.submitPrompt('not under an unverified mode')
  assert.equal(send.mock.callCount(), 0)
  const restricted = { ...request, full_access_allowed: false }
  refetch.resolve(restricted)
  await refetch.promise
  assert.deepEqual(mode(), restricted)
})

test('a draft prompt cannot be delivered to a session opened during creation', async (t) => {
  const { controller } = permissionController(t)
  const creating = Promise.withResolvers()
  t.mock.method(controller.api, 'createSession', () => creating.promise)
  const send = t.mock.method(controller.api, 'submitPrompt', async () => ({}))
  const sending = controller.submitPrompt('draft')
  await controller.openSession('b')
  creating.resolve({ session_id: 'new' })
  await sending
  assert.equal(controller.store.get().sessionId, 'b')
  assert.equal(send.mock.callCount(), 0)
  assert.equal(controller.store.get().sessionApprovalMode.mode, 'auto-review')
})

test('the first draft prompt retains its write lock and uses the new session permissions', async (t) => {
  const { controller, mode, request } = permissionController(t)
  controller.store.set({ curModelRef: 'p/full' })
  const create = t.mock.method(controller.api, 'createSession', async () => ({ session_id: 'a' }))
  const change = t.mock.method(controller.api, 'setSessionApprovalMode', async () => request)
  const setReasoning = t.mock.method(controller.api, 'setReasoning', async () => ({}))
  const started = Promise.withResolvers()
  const receipt = Promise.withResolvers()
  const send = t.mock.method(controller.api, 'submitPrompt', (id) => {
    started.resolve(id)
    return receipt.promise
  })
  const accepted = t.mock.fn()
  const sending = controller.submitPrompt('draft', [], false, accepted)
  assert.equal(controller.store.get().promptSubmitting, true)
  await controller.pickReasoning(null, 'high')
  assert.equal(await started.promise, 'a')
  assert.equal(controller.store.get().sessionId, 'a')
  assert.equal(controller.store.get().promptSubmitting, true)
  assert.deepEqual(mode(), request)
  assert.equal(change.mock.callCount(), 0)
  await controller.pickReasoning('a', 'high')
  await controller.submitPrompt('duplicate')
  assert.equal(create.mock.callCount(), 1)
  assert.equal(setReasoning.mock.callCount(), 0)
  assert.equal(send.mock.callCount(), 1)
  assert.equal(accepted.mock.callCount(), 0)
  receipt.resolve({})
  await sending
  assert.equal(accepted.mock.callCount(), 1)
  assert.equal(controller.store.get().promptSubmitting, false)
})

const modelSettingsModels = [
  { provider: 'p', name: 'full', modalities: ['text', 'image'] },
  { provider: 'p', name: 'fixed', modalities: ['text'] },
]

function modelSettingsProjection(controller) {
  const {
    curModelRef,
    curReasoning,
    reasoningOverridden,
    reasoningFallbackFrom,
    window,
    imagesEnabled,
  } = controller.store.get()
  return {
    curModelRef,
    curReasoning,
    reasoningOverridden,
    reasoningFallbackFrom,
    window,
    imagesEnabled,
  }
}

test('a model settings write blocks other changes and sending without losing the draft', async (t) => {
  const { controller } = permissionController(t)
  controller.store.set({
    defaultModelRef: 'p/full',
    curModelRef: 'p/full',
    models: modelSettingsModels,
  })
  controller.composerText = 'still editing'
  const restore = t.mock.fn()
  controller.onComposerRestore = restore
  const creation = Promise.withResolvers()
  const started = Promise.withResolvers()
  const receipt = Promise.withResolvers()
  const create = t.mock.method(controller.api, 'createSession', () => creation.promise)
  const send = t.mock.method(controller.api, 'submitPrompt', async () => ({}))
  const model = t.mock.method(controller.api, 'setModel', async () => ({}))
  const reasoning = t.mock.method(controller.api, 'setReasoning', (...args) => {
    started.resolve(args)
    return receipt.promise
  })

  await controller.pickModel(null, 'p/full')
  await controller.pickReasoning(null, 'default')
  assert.equal(create.mock.callCount(), 0, 'keeping the draft defaults does not create a session')
  const applying = controller.pickReasoning(null, 'high')
  assert.equal(controller.store.get().modelSettingPending, 'reasoning')
  await controller.pickModel(null, 'p/fixed')
  await controller.submitPrompt('draft')
  assert.equal(create.mock.callCount(), 1)
  assert.equal(model.mock.callCount(), 0)
  assert.equal(send.mock.callCount(), 0)

  creation.resolve({ session_id: 'a' })
  assert.deepEqual(await started.promise, ['a', 'high'])
  assert.equal(controller.store.get().sessionId, 'a')
  assert.equal(controller.store.get().modelSettingPending, 'reasoning')
  assert.equal(controller.composerText, 'still editing')
  assert.equal(
    restore.mock.callCount(),
    0,
    'adopting the session must not clear the input or attachments',
  )
  await controller.pickReasoning('a', 'low')
  await controller.submitPrompt('draft')
  assert.equal(reasoning.mock.callCount(), 1)
  assert.equal(send.mock.callCount(), 0)

  receipt.resolve({ Effective: { effort: 'high' }, Overridden: true, event_seq: 1 })
  await applying
  assert.equal(controller.store.get().modelSettingPending, null)
  assert.equal(controller.store.get().curReasoning, 'high')
  await controller.submitPrompt('draft')
  assert.deepEqual(send.mock.calls[0].arguments.slice(0, 2), ['a', 'draft'])
})

test('a draft model choice cannot change a session opened while creating it', async (t) => {
  const { controller } = permissionController(t)
  controller.store.set({ curModelRef: 'p/full', defaultModelRef: 'p/full' })
  const creation = Promise.withResolvers()
  t.mock.method(controller.api, 'createSession', () => creation.promise)
  const setModel = t.mock.method(controller.api, 'setModel', async () => ({}))
  const choosing = controller.pickModel(null, 'p/fixed')
  await controller.openSession('b')
  creation.resolve({ session_id: 'a' })
  await choosing
  assert.equal(controller.store.get().sessionId, 'b')
  assert.equal(controller.store.get().modelSettingPending, null)
  assert.equal(controller.store.get().curModelRef, 'p/full')
  assert.equal(setModel.mock.callCount(), 0)
})

test('remote model fallback is atomic and an older reply cannot overwrite it', async (t) => {
  const { controller, flush, attached } = permissionController(t)
  controller.store.set({ models: modelSettingsModels })
  const fullWindow = { effective: 100_000 }
  const fixedWindow = { effective: 32_000 }
  let snapshot = {
    state: 'idle',
    event_seq: 20,
    model_name: 'full', // legacy snapshots do not carry the provider
    reasoning_effort: 'medium',
    window: fullWindow,
  }
  t.mock.method(controller.api, 'snapshot', async () => snapshot)
  await controller.openSession('a')
  assert.equal(controller.store.get().curModelRef, 'p/full')
  const before = modelSettingsProjection(controller)

  const receipt = Promise.withResolvers()
  t.mock.method(controller.api, 'setReasoning', () => receipt.promise)
  const choosing = controller.pickReasoning('a', 'high')
  const observed = []
  const unsubscribe = controller.store.subscribe(() =>
    observed.push(modelSettingsProjection(controller)),
  )
  const emit = (kind, sequence, payload) => {
    controller.onRuntimeEvent({ session_id: 'a', kind, sequence, payload })
    flush()
  }
  const fallback = {
    effective: { effort: 'off' },
    overridden: false,
    fallback_from: 'high',
    model: { provider: 'p', name: 'fixed', window: fixedWindow },
  }
  const pinned = {
    effective: { effort: 'high' },
    overridden: true,
    model: { provider: 'p', name: 'full', window: fullWindow },
  }
  const restricted = {
    curModelRef: 'p/fixed',
    curReasoning: 'off',
    reasoningOverridden: false,
    reasoningFallbackFrom: 'high',
    window: fixedWindow,
    imagesEnabled: false,
  }
  emit('reasoning.changed', 23, fallback)
  unsubscribe()
  assert.deepEqual(observed, [restricted])
  receipt.resolve({
    Effective: pinned.effective,
    Overridden: true,
    model: pinned.model,
    event_seq: 22,
  })
  await choosing
  assert.deepEqual(modelSettingsProjection(controller), restricted)

  emit('context.usage', 21, { occupancy_tokens: 123 })
  assert.equal(
    controller.store.get().occupancy,
    123,
    'settings sequences do not advance the stream cursor',
  )
  await controller.openSession('a') // same-session snapshot captured before the model switch
  assert.deepEqual(modelSettingsProjection(controller), restricted)
  assert.deepEqual(attached.mock.calls.at(-1).arguments, ['a', 20])

  emit('reasoning.changed', 24, pinned)
  assert.deepEqual(modelSettingsProjection(controller), {
    ...before,
    curReasoning: 'high',
    reasoningOverridden: true,
  })
  snapshot = { ...snapshot, event_seq: 1 }
  // Use the real resync implementation for an invalidated broker cursor.
  controller.resync.mock.restore()
  await controller.resync('server.resync')
  assert.deepEqual(modelSettingsProjection(controller), before)
  emit('reasoning.changed', 2, { ...pinned, model: { provider: 'p', name: 'full' } })
  assert.equal(controller.store.get().curReasoning, 'high')
  assert.equal(
    controller.store.get().window,
    null,
    'an event without a window clears the previous model window',
  )
})

test('the snapshot reasoning dial can lead the transcript cursor and replace stale catalog options', async (t) => {
  const { controller, attached, flush } = permissionController(t)
  const oldOptions = { levels: ['off', 'medium', 'high'], default_effort: 'medium' }
  const newOptions = { levels: ['off', 'medium'], default_effort: 'medium' }
  controller.store.set({ models: [{ provider: 'p', name: 'full', reasoning: oldOptions }] })
  t.mock.method(controller.api, 'snapshot', async () => ({
    state: 'idle',
    provider_name: 'p',
    model_name: 'full',
    event_seq: 20,
    model_settings_seq: 22,
    reasoning_effort: 'medium',
    reasoning_fallback_from: 'high',
    reasoning_options: newOptions,
  }))
  await controller.openSession('a')
  assert.deepEqual(attached.mock.calls.at(-1).arguments, ['a', 20])
  const current = () => controller.store.get()
  assert.deepEqual(current().modelReasoning, newOptions)
  assert.equal(current().reasoningFallbackFrom, 'high')

  const emit = (kind, sequence, payload) => {
    controller.onRuntimeEvent({ session_id: 'a', kind, sequence, payload })
    flush()
  }
  const restored = {
    effective: { effort: 'high' },
    overridden: true,
    model: { provider: 'p', name: 'full', reasoning: oldOptions },
  }
  emit('reasoning.changed', 21, restored)
  emit('context.usage', 22, { occupancy_tokens: 123 })
  assert.equal(current().occupancy, 123)
  assert.equal(current().curReasoning, 'medium')
  assert.deepEqual(current().modelReasoning, newOptions)

  emit('reasoning.changed', 23, restored)
  assert.equal(current().curReasoning, 'high')
  assert.equal(current().reasoningFallbackFrom, '')
  assert.deepEqual(current().modelReasoning, oldOptions)
})

test('live reviews stay in their tool step; automatic reviews never settle a human waiter', async (t) => {
  const { controller, flush } = permissionController(t)
  await controller.openSession('b') // auto-review; human-only requests still arrive
  const emit = (kind, payload, run_id = 'run') => {
    controller.onRuntimeEvent({ session_id: 'b', run_id, kind, payload })
    flush()
  }
  const transcript = controller.transcript
  const blocks = () => transcript.store.get().blocks
  const step = (callId) => blocks().find((b) => b.kind === 'tool' && b.callId === callId)
  const approval = { approval_id: 'human', call_id: 'call', args_hash: 'hash' }
  const resolved = { approval_id: 'human', call_id: 'call', decision: 'deny' }
  const auto = {
    approval_id: 'auto',
    call_id: 'auto-call',
    decision: 'allow',
    reviewer: 'auto_review',
    reason: '  Within the workspace.  ',
  }

  emit('turn.started', { prompt: 'working' }, '')
  emit('tool.prepared', { call_id: 'auto-call', tool_name: 'read_file' })
  emit('tool.prepared', { call_id: 'call', tool_name: 'write', diff: '+hello' })
  const toolId = step('call').id
  transcript.setFollowing(false)
  emit('approval.resolved', auto)
  const afterAuto = blocks()
  emit('approval.resolved', auto)
  assert.equal(blocks(), afterAuto)
  assert.deepEqual(step('auto-call').approvals, [
    {
      kind: 'resolved',
      approvalId: 'auto',
      decision: 'allow',
      reviewer: 'auto_review',
      actor: undefined,
      reason: 'Within the workspace.',
    },
  ])
  assert.equal(controller.store.get().sessionState, 'running')
  assert.equal(transcript.store.get().following, false)

  emit('approval.requested', approval)
  const [pending] = step('call').approvals
  assert.deepEqual(pending, { kind: 'pending', payload: approval })
  assert.equal(controller.store.get().sessionState, 'awaiting_approval')
  emit('approval.resolved', auto)
  emit('approval.resolved', { ...resolved, reviewer: 'auto_review' }) // overlapping ID
  emit('approval.resolved', { ...resolved, reviewer: 'human' }, 'other-run')
  emit('approval.resolved', { ...resolved, call_id: 'auto-call', reviewer: 'human' })
  assert.equal(step('call').approvals[0], pending)
  assert.equal(step('call').approvals[1].reviewer, 'auto_review')
  assert.equal(controller.store.get().sessionState, 'awaiting_approval')

  const response = Promise.withResolvers()
  const post = t.mock.method(controller.api, 'resolveApproval', () => response.promise)
  const submission = transcript.resolveApproval('human', 'deny')
  assert.equal(step('call').approvals[0].resolving, true)
  await transcript.resolveApproval('human', 'allow')
  assert.equal(post.mock.callCount(), 1)
  assert.deepEqual(post.mock.calls[0].arguments, [
    'b',
    'human',
    { callId: 'call', argsHash: 'hash', decision: 'deny' },
  ])
  response.resolve({ resolved: true })
  await submission
  assert.equal(step('call').approvals[0].actor, 'you')

  const result = { ...resolved, reviewer: 'human', actor: 'desktop', reason: '  Not requested  ' }
  emit('approval.resolved', result)
  assert.equal(controller.store.get().sessionState, 'running')
  assert.equal(step('call').id, toolId)
  assert.equal(step('call').diff, '+hello')
  assert.deepEqual(step('call').approvals[0], {
    kind: 'resolved',
    approvalId: 'human',
    decision: 'deny',
    reviewer: 'human',
    actor: 'desktop',
    reason: 'Not requested',
  })
  emit('approval.requested', approval) // replay must not recreate a waiter
  assert.equal(transcript.hasPendingApprovals, false)
  assert.ok(blocks().every((b) => b.kind !== 'approval' && b.kind !== 'resolved'))
  assert.equal(blocks().filter((b) => b.kind === 'thinking').length, 1)
})

const approvalToolMessage = (run_id, target) => ({
  id: `message-${run_id}`,
  role: 'assistant',
  status: 'final',
  metadata: { run_id },
  parts: [
    { kind: 'tool_call', tool_call: { id: 'call', name: 'write', arguments: { path: target } } },
  ],
})

controllerTest(
  'snapshot and live replays isolate approvals when runs reuse a provider call ID',
  (c) => {
    const pending = { approval_id: 'current', call_id: 'call', args_hash: 'current-hash' }
    const history = { approval_id: 'past', call_id: 'call', decision: 'allow', run_id: 'past' }
    const snap = freezeDeep({
      state: 'awaiting_approval',
      run_id: 'current',
      messages: [
        approvalToolMessage('past', 'past.txt'),
        approvalToolMessage('current', 'current.txt'),
      ],
      pending_requests: [{ kind: 'approval', approval: pending }],
      approval_results: [
        history,
        history,
        { ...history, approval_id: 'ambiguous', run_id: undefined },
      ],
    })
    const blocks = () => c.store.get().blocks
    const tools = () => blocks().filter((b) => b.kind === 'tool')
    c.applySnapshot(snap)
    assert.deepEqual(
      tools().map((b) => b.approvals.map((a) => a.kind)),
      [['resolved'], ['pending']],
    )
    assert.equal(tools()[0].approvals[0].approvalId, 'past')
    assert.deepEqual(tools()[1].approvals[0].payload, pending)

    const before = blocks()
    const decision = { approval_id: 'current', call_id: 'call', decision: 'deny' }
    assert.equal(
      c.handleEvent({ kind: 'approval.resolved', run_id: 'past', payload: decision }),
      false,
    )
    assert.equal(blocks(), before)
    assert.equal(
      c.handleEvent({ kind: 'approval.resolved', run_id: 'past', payload: history }),
      false,
    )
    assert.equal(blocks(), before, 'replaying a receipt with no optional metadata is a no-op')
    const result = { ...decision, actor: 'web', reason: 'Not needed' }
    c.handleEvent({ kind: 'approval.resolved', run_id: 'current', payload: result })
    assert.equal(tools()[0], before[0])
    assert.equal(tools()[1].id, before[1].id)
    assert.equal(tools()[1].approvals[0].reason, 'Not needed')
    assert.equal(c.hasPendingApprovals, false)

    // A resync can project overlapping durable results and waiters. The result
    // wins, and a replayed tool preparation and decision do not add duplicates.
    c.applySnapshot(
      {
        ...snap,
        state: 'running',
        approval_results: [...snap.approval_results, { ...result, run_id: 'current' }],
      },
      { preserveScroll: true },
    )
    c.handleEvent({
      kind: 'tool.prepared',
      run_id: 'current',
      payload: { call_id: 'call', tool_name: 'write' },
    })
    c.handleEvent({ kind: 'approval.resolved', run_id: 'current', payload: result })
    c.handleEvent({
      kind: 'tool.completed',
      run_id: 'current',
      payload: { call_id: 'call', status: 'error' },
    })
    assert.equal(tools().length, 2)
    assert.deepEqual(
      tools().map((b) => b.approvals.map((a) => a.approvalId)),
      [['past'], ['current']],
    )
    assert.equal(tools()[0].completion, undefined)
    assert.equal(tools()[1].completion.status, 'error')
    assert.ok(blocks().every((b) => b.kind !== 'approval' && b.kind !== 'resolved'))
  },
)

controllerTest(
  'unmatched waiters stay actionable, and join only the matching tool when it arrives',
  async (c, t, io) => {
    const pending = { approval_id: 'request', call_id: 'call', args_hash: 'hash' }
    const emit = (kind, payload, run_id = 'next') => c.handleEvent({ kind, payload, run_id })
    const blocks = () => c.store.get().blocks
    c.applySnapshot({
      state: 'awaiting_approval',
      run_id: 'next',
      messages: [approvalToolMessage('previous', 'different.txt')],
      pending_requests: [{ kind: 'approval', approval: pending }],
    })
    assert.equal(blocks()[0].approvals, undefined)
    assert.deepEqual(blocks()[1].approval.payload, pending)

    const missing = { approval_id: 'missing', call_id: 'no-tool', args_hash: 'other-hash' }
    emit('approval.requested', missing)
    const post = t.mock.method(io, 'resolveApproval', async () => ({ resolved: true }))
    await c.resolveApproval('missing', 'deny')
    assert.deepEqual(post.mock.calls[0].arguments, [missing, 'deny'])
    assert.deepEqual(
      blocks().map((b) => b.kind),
      ['tool', 'approval'],
    )

    emit('tool.started', { call_id: 'call', tool_name: 'write' })
    emit('tool.prepared', { call_id: 'call', tool_name: 'write', diff: '+context' })
    assert.deepEqual(
      blocks().map((b) => b.kind),
      ['tool', 'tool'],
    )
    assert.equal(blocks()[0].approvals, undefined)
    assert.equal(blocks()[1].diff, '+context')
    assert.deepEqual(blocks()[1].approvals[0].payload, pending)

    // The result arrives before its tool and an obsolete request overlaps it.
    const receipt = { approval_id: 'early', call_id: 'later', decision: 'allow', reviewer: 'human' }
    emit('approval.resolved', receipt)
    emit('approval.requested', { ...receipt, args_hash: 'ignored' })
    assert.equal(blocks().length, 2)
    emit('tool.prepared', { call_id: 'later', tool_name: 'write' })
    assert.equal(blocks()[2].approvals[0].kind, 'resolved')
    assert.equal(blocks()[2].approvals[0].approvalId, 'early')
  },
)

controllerTest(
  'same-binding resync keeps the POST in flight; its error restores the inline waiter',
  async (c, t, io) => {
    const pending = { approval_id: 'request', call_id: 'call', args_hash: 'hash' }
    const snap = {
      state: 'awaiting_approval',
      run_id: 'run',
      messages: [approvalToolMessage('run', 'file.txt')],
      pending_requests: [{ kind: 'approval', approval: pending }],
    }
    const approval = () => c.store.get().blocks.find((b) => b.kind === 'tool').approvals[0]
    const response = Promise.withResolvers()
    const onError = t.mock.method(io, 'onError', () => {})
    const post = t.mock.method(io, 'resolveApproval', () => response.promise)
    c.applySnapshot(snap)
    const sending = c.resolveApproval('request', 'allow')
    c.applySnapshot(snap, { preserveScroll: true })
    assert.equal(approval().resolving, true)
    await c.resolveApproval('request', 'deny')
    assert.equal(post.mock.callCount(), 1)
    const error = Object.assign(new Error('Stale approval'), { code: 'binding_mismatch' })
    response.reject(error)
    await sending
    assert.equal(onError.mock.calls[0].arguments[0], error)
    assert.equal(approval().resolving, undefined)
    assert.deepEqual(approval().payload, pending)

    const retry = Promise.withResolvers()
    post.mock.mockImplementationOnce(() => retry.promise)
    const resending = c.resolveApproval('request', 'allow')
    c.handleEvent({
      kind: 'approval.resolved',
      run_id: 'run',
      payload: { approval_id: 'request', call_id: 'call', decision: 'deny', actor: 'terminal' },
    })
    retry.reject(error)
    await resending
    assert.equal(approval().decision, 'deny')
    assert.equal(approval().actor, 'terminal')
    assert.equal(
      onError.mock.callCount(),
      1,
      'a superseded POST cannot restore the waiter or show an error',
    )
  },
)

controllerTest(
  'snapshot and live questions keep their own card, binding and answered/skipped notices',
  async (c, t, io) => {
    const question = { question_id: 'q', text: 'Which option?', options: [{ label: 'First' }] }
    const answer = { selected: ['First'], custom_text: '', skipped: false }
    const pending = { approval_id: 'review', call_id: 'call', args_hash: 'hash' }
    c.applySnapshot({
      state: 'awaiting_approval',
      run_id: 'run',
      messages: [approvalToolMessage('run', 'file.txt')],
      pending_requests: [
        { kind: 'question', question },
        { kind: 'approval', approval: pending },
      ],
    })
    const blocks = () => c.store.get().blocks
    const [step, card] = blocks()
    assert.equal(step.approvals[0].kind, 'pending')
    assert.equal(card.kind, 'question')
    assert.equal(card.payload, question)
    c.handleEvent({
      kind: 'approval.resolved',
      run_id: 'run',
      payload: { approval_id: 'review', decision: 'allow' },
    })
    assert.equal(blocks()[1], card)
    assert.equal(blocks().length, 2)

    const reply = Promise.withResolvers()
    const post = t.mock.method(io, 'answerQuestion', () => reply.promise)
    const sending = c.answerQuestion('q', answer, false)
    assert.equal(blocks()[1].resolving, true)
    assert.deepEqual(post.mock.calls[0].arguments, ['q', answer])
    reply.resolve({})
    await sending
    assert.equal(blocks()[1].id, card.id)
    assert.equal(blocks()[1].text, 'Question answered')

    c.handleEvent({
      kind: 'question.asked',
      run_id: 'run',
      payload: { ...question, question_id: 'q2' },
    })
    c.handleEvent({
      kind: 'question.answered',
      run_id: 'run',
      payload: { question_id: 'q2', skipped: true },
    })
    assert.equal(blocks()[2].text, 'Question skipped')
    assert.equal(blocks()[0].approvals[0].decision, 'allow')
  },
)

controllerTest('a read-only history shows tool receipts without creating pending requests', (c) => {
  const snap = {
    ...processSnapshot(),
    state: 'closed',
    approval_results: [
      {
        approval_id: 'history',
        call_id: 'call',
        run_id: 'r',
        reviewer: 'human',
        decision: 'allow',
        actor: 'desktop',
        reason: 'Confirmed for this call',
      },
    ],
  }
  c.applySnapshot(freezeDeep(snap))
  assert.equal(c.hasPendingApprovals, false)
  const blocks = c.store.get().blocks
  assert.deepEqual(
    blocks.map((b) => b.kind),
    ['tool', 'assistant'],
  )
  assert.equal(controllerProjection(c)[0].hidden, true)
  const [head, toolRow] = controllerProjection(c, new Set(['r']))
  assert.equal(head.hidden, false)
  assert.equal(toolRow.block, blocks[0])
  assert.equal(toolRow.block.approvals[0].actor, 'desktop')
  assert.equal(toolRow.block.approvals[0].reason, 'Confirmed for this call')
})

test('automatic review reason styles preserve lines and wrap long tokens', () => {
  const css = readFileSync(new URL('../styles/blocks.css', import.meta.url), 'utf8')
  const copy = css.match(/\.resolved-copy\s*\{([^}]+)\}/)?.[1] || ''
  const reason = css.match(/\.resolved-reason\s*\{([^}]+)\}/)?.[1] || ''
  assert.match(copy, /min-width:\s*0;/)
  assert.match(copy, /overflow-wrap:\s*anywhere;/)
  assert.match(reason, /display:\s*block;/)
  assert.match(reason, /white-space:\s*pre-line;/)
})

test('queue resync coalesces gaps and rejects stale snapshots', async (t) => {
  const { controller, attached, resync, flush } = webController(t)
  let next = Promise.resolve({
    event_seq: 100,
    queue_revision: 5,
    pending_prompts: [{ id: 'old', text: 'old' }],
  })
  const snapshot = t.mock.method(controller.api, 'snapshot', () => next)
  await controller.openSession('session')
  const notices = () =>
    controller.transcript.store
      .get()
      .blocks.filter((b) => b.kind === 'notice')
      .map((b) => b.text)
  const queued = (sequence, revision, id) =>
    controller.onRuntimeEvent({
      session_id: 'session',
      kind: 'steer.queued',
      sequence,
      payload: { id, revision, text: id },
    })
  const dequeued = (sequence, revision, ids) =>
    controller.onRuntimeEvent({
      session_id: 'session',
      kind: 'steer.dequeued',
      sequence,
      payload: { ids, revision, reason: 'cleared' },
    })

  const fresh = Promise.withResolvers()
  next = fresh.promise
  dequeued(101, 5, ['old']) // replay is not a gap
  queued(102, 7, 'after-gap') // revision 6 was lost
  dequeued(103, 8, ['old']) // already in the same render batch
  flush()
  assert.equal(resync.mock.callCount(), 1)
  assert.equal(snapshot.mock.callCount(), 2)
  await controller.resync('server.resync') // coalesces with the queue recovery
  assert.equal(snapshot.mock.callCount(), 2)
  assert.deepEqual(notices(), ['Steer queued: "old"'])

  fresh.resolve({
    event_seq: 102,
    queue_revision: 7,
    pending_prompts: [{ id: 'current', text: 'current' }],
  })
  await resync.mock.calls[0].result
  assert.deepEqual(attached.mock.calls.at(-1).arguments, ['session', 102])
  dequeued(103, 8, ['old']) // replay from where the fresh snapshot left off
  queued(104, 9, 'next')
  flush()
  assert.equal(snapshot.mock.callCount(), 2)
  assert.deepEqual(notices(), ['Steer queued: "current"', 'Steer queued: "next"'])

  // A dequeue with a missing predecessor must not remove a notice. A stale
  // response must not roll back to its old notices or reattach at its cursor.
  next = Promise.resolve({ event_seq: 102, queue_revision: 7 })
  dequeued(106, 11, ['current'])
  flush()
  await resync.mock.calls.at(-1).result
  assert.equal(snapshot.mock.callCount(), 3)
  assert.equal(attached.mock.callCount(), 2)
  assert.equal(controller.store.get().sessionLoading, false)
  assert.deepEqual(notices(), ['Steer queued: "current"', 'Steer queued: "next"'])
  await controller.resync('manual_retry') // still stale
  assert.equal(attached.mock.callCount(), 2)

  // A focus/online retry must fetch a snapshot, not resume the detached
  // stream at its last received cursor (which was already past the gap).
  controller.store.set({ view: 'app' })
  const ensureLive = t.mock.method(controller.stream, 'ensureLive')
  next = Promise.resolve({ event_seq: 106, queue_revision: 11 })
  controller.ensureSessionLive()
  await resync.mock.calls.at(-1).result
  assert.equal(ensureLive.mock.callCount(), 0)
  assert.deepEqual(attached.mock.calls.at(-1).arguments, ['session', 106])
  assert.deepEqual(notices(), [])

  // A response from before switching away and back must not win, even
  // when it is for the same ID and has a higher revision.
  const obsolete = Promise.withResolvers()
  next = obsolete.promise
  const recovering = controller.resync('manual_retry')
  next = Promise.resolve({ queue_revision: 0 })
  await controller.openSession('other')
  next = Promise.resolve({ event_seq: 110, queue_revision: 11 })
  await controller.openSession('session')
  obsolete.resolve({
    event_seq: 111,
    queue_revision: 12,
    pending_prompts: [{ id: 'obsolete', text: 'obsolete' }],
  })
  await recovering
  assert.deepEqual(attached.mock.calls.at(-1).arguments, ['session', 110])
  assert.deepEqual(notices(), [])
})

test('stop keeps the queue by default and a delayed clear uses the captured turn', async (t) => {
  const { controller, resync, flush, queuedIds } = webController(t)
  const first = {
    state: 'running',
    turn_id: 'turn_first',
    event_seq: 10,
    queue_revision: 1,
    pending_prompts: [{ id: 'msg_later', text: 'later', followup: true }],
  }
  const relayed = { state: 'running', turn_id: 'turn_next', event_seq: 14, queue_revision: 2 }
  let snapshot = first
  const conflict = Promise.withResolvers()
  const fetch = t.mock.method(globalThis, 'fetch', async (path, { method } = {}) => {
    if (path.endsWith('/snapshot')) return Response.json(snapshot)
    assert.equal(path, '/v1/sessions/sess_chat/stop')
    assert.equal(method, 'POST')
    return snapshot === first
      ? Response.json({ status: 'cancelling' }, { status: 202 })
      : conflict.promise
  })
  await controller.openSession('sess_chat')
  const target = captureStopTarget(controller.store.get())
  assert.equal(target.turnId, 'turn_first')
  await controller.stopTurn(target)
  assert.deepEqual(queuedIds(), ['msg_later']) // HTTP status is not a lifecycle/queue event
  assert.equal(controller.store.get().sessionState, 'running')

  snapshot = relayed
  controller.onRuntimeEvent({
    kind: 'steer.dequeued',
    sequence: 12,
    payload: { ids: ['msg_later'], revision: 2, reason: 'next_turn' },
  })
  controller.onRuntimeEvent({
    kind: 'turn.finished',
    sequence: 13,
    payload: { turn_id: 'turn_first' },
  })
  controller.onRuntimeEvent({
    kind: 'turn.started',
    sequence: 14,
    run_id: 'run_previous',
    payload: { turn_id: 'turn_next', prompt: 'later' },
  })
  flush()
  assert.equal(captureStopTarget(controller.store.get()).turnId, 'turn_next')
  const stopping = controller.stopTurn(target, true) // menu opened before the relay
  conflict.resolve(Response.json({ error: { code: 'turn_changed' } }, { status: 409 }))
  await stopping
  assert.equal(resync.mock.calls.at(-1).arguments[0], 'turn_changed')
  await resync.mock.calls.at(-1).result
  assert.equal(captureStopTarget(controller.store.get()).turnId, 'turn_next')
  assert.deepEqual(
    fetch.mock.calls
      .filter((c) => c.arguments[1].method === 'POST')
      .map((c) => JSON.parse(c.arguments[1].body)),
    [
      { turn_id: 'turn_first', clear_queue: false },
      { turn_id: 'turn_first', clear_queue: true },
    ],
  )
})

test('clear keeps the captured turn through cancelling and the idle relay boundary', async (t) => {
  const { controller, flush, queuedIds } = webController(t)
  const stop = t.mock.method(controller.api, 'stopTurn', async () => ({ status: 'idle' }))
  t.mock.method(controller.api, 'snapshot', async () => ({
    state: 'running',
    turn_id: 'turn_first',
    run_id: 'run_first',
    event_seq: 10,
    queue_revision: 1,
    pending_prompts: [{ id: 'msg_later', text: 'later', followup: true }],
  }))
  const state = () => controller.store.get()
  const clearTarget = () => captureQueueClearTarget(state(), controller.transcript.hasQueuedPrompts)
  const expected = { sessionId: 'sess_chat', turnId: 'turn_first' }
  await controller.openSession('sess_chat')
  controller.onRuntimeEvent({
    kind: 'run.cancel_requested',
    run_id: 'run_first',
    sequence: 11,
    payload: { turn_id: 'turn_first' },
  })
  controller.onRuntimeEvent({ kind: 'run.cancelled', run_id: 'run_first', sequence: 12 })
  flush()
  assert.equal(state().sessionState, 'cancelling')
  assert.equal(captureStopTarget(state()), null)
  assert.deepEqual(clearTarget(), expected)
  controller.onRuntimeEvent({
    kind: 'turn.finished',
    run_id: 'run_first',
    sequence: 13,
    payload: { turn_id: 'turn_first', cancelled: true },
  })
  flush()
  assert.equal(state().sessionState, 'idle')
  assert.equal(captureStopTarget(state()), null)
  assert.deepEqual(clearTarget(), expected)
  await controller.stopTurn(clearTarget(), true)
  assert.deepEqual(stop.mock.calls[0].arguments, ['sess_chat', 'turn_first', true])
  assert.deepEqual(queuedIds(), ['msg_later'])
  controller.onRuntimeEvent({
    kind: 'steer.dequeued',
    sequence: 14,
    payload: { ids: ['msg_later'], revision: 2, reason: 'cleared' },
  })
  flush()
  assert.equal(clearTarget(), null)
  assert.deepEqual(queuedIds(), [])
})

test('terminal frames from another turn cannot seal the current draft or stop controls', async (t) => {
  const { controller, flush } = webController(t)
  t.mock.method(controller.api, 'snapshot', async () => ({
    state: 'idle',
    event_seq: 20,
    queue_revision: 0,
  }))
  await controller.openSession('sess_chat')
  controller.onRuntimeEvent({
    kind: 'turn.started',
    run_id: 'run_old',
    sequence: 21,
    payload: { turn_id: 'turn_next', prompt: 'next' },
  })
  controller.onRuntimeEvent({
    kind: 'model.text_delta',
    run_id: 'run_next',
    sequence: 22,
    payload: { delta: 'current draft' },
  })
  flush() // dispatch the event batch
  flush() // commit the buffered stream text before comparing projections
  const before = controller.transcript.store.get().blocks
  assert.ok(before.some((b) => b.kind === 'stream' && b.text === 'current draft'))
  for (const event of [
    { kind: 'run.cancel_requested', sequence: 23, payload: { turn_id: 'turn_old' } },
    { kind: 'run.cancelled', sequence: 24, run_id: 'run_old' },
    { kind: 'runtime.fatal', sequence: 25, run_id: 'run_old', payload: { message: 'old failure' } },
    { kind: 'turn.finished', sequence: 26, payload: { turn_id: 'turn_old' } },
    { kind: 'turn.finished', sequence: 27, run_id: 'run_old' },
  ])
    controller.onRuntimeEvent(event)
  flush()
  assert.equal(controller.store.get().sessionState, 'running')
  assert.equal(captureStopTarget(controller.store.get()).turnId, 'turn_next')
  assert.equal(controller.transcript.store.get().blocks, before)
  assert.ok(before.some((b) => b.kind === 'stream'))
})

test('legacy cancel requires an explicit lack of fields and stops being available on modern SSE', async (t) => {
  const { controller, flush } = webController(t)
  const modern = { state: 'running', queue_revision: 0, run_id: 'run_not_a_turn' }
  const legacy = { state: 'running', pending_steers: ['old'] }
  const fetch = t.mock.method(globalThis, 'fetch', async (path) => {
    if (path.endsWith('/snapshot'))
      return Response.json(path.includes('sess_old') ? legacy : modern)
    return Response.json({ status: 'cancelling' }, { status: 202 })
  })
  const opening = controller.openSession('sess_new')
  assert.equal(captureStopTarget(controller.store.get()), null)
  await opening
  assert.equal(captureStopTarget(controller.store.get()), null)
  assert.equal(controller.transcript.promptQueueRevision, 0)

  await controller.openSession('sess_old')
  const oldTarget = captureStopTarget(controller.store.get())
  assert.deepEqual(oldTarget, { sessionId: 'sess_old', turnId: '' })
  await controller.stopTurn(oldTarget, true) // never silently downgrade a clear
  await controller.stopTurn(oldTarget)
  controller.onRuntimeEvent({
    kind: 'steer.queued',
    payload: { id: 'msg_1', revision: 1, text: 'new' },
  })
  assert.equal(captureStopTarget(controller.store.get()), null) // even before the event's rAF
  await controller.stopTurn(oldTarget)
  controller.onRuntimeEvent({
    kind: 'turn.started',
    payload: { turn_id: 'turn_live', prompt: 'new' },
  })
  flush()
  await controller.stopTurn(captureStopTarget(controller.store.get()))
  assert.deepEqual(
    fetch.mock.calls.filter((c) => c.arguments[1].method === 'POST').map((c) => c.arguments[0]),
    ['/v1/sessions/sess_old/cancel', '/v1/sessions/sess_old/stop'],
  )
})

test('stop-and-clear ACK does not remove notices or bypass a gap waterline', async (t) => {
  const { controller, attached, resync, flush, queuedIds } = webController(t)
  const initial = {
    state: 'running',
    turn_id: 'turn_1',
    event_seq: 10,
    queue_revision: 5,
    pending_prompts: [{ id: 'msg_clear', text: 'clear' }],
  }
  const preCommand = Promise.withResolvers()
  const fresh = Promise.withResolvers()
  let next = Promise.resolve(initial)
  const snapshot = t.mock.method(controller.api, 'snapshot', () => next)
  const stop = t.mock.method(controller.api, 'stopTurn', async () => ({
    status: 'cancelling',
    cleared_ids: ['msg_clear'],
  }))
  await controller.openSession('sess_chat')
  const target = captureStopTarget(controller.store.get())
  next = preCommand.promise
  controller.onRuntimeEvent({
    kind: 'steer.queued',
    sequence: 12,
    payload: { id: 'msg_gap', text: 'gap', revision: 7 },
  })
  flush()
  await controller.stopTurn(target, true)
  assert.deepEqual(stop.mock.calls[0].arguments, ['sess_chat', 'turn_1', true])
  assert.equal(snapshot.mock.callCount(), 2) // only one snapshot at a time
  assert.deepEqual(queuedIds(), ['msg_clear'])
  assert.equal(controller.transcript.promptQueueRevision, 5)
  next = fresh.promise
  preCommand.resolve({ ...initial, queue_revision: 7 })
  await Promise.resolve()
  assert.equal(snapshot.mock.callCount(), 3) // pre-ACK snapshot, even with rev 7, is not applied
  assert.equal(attached.mock.callCount(), 1)
  fresh.resolve({ event_seq: 11, queue_revision: 6 }) // past view's rev 5 but below gap's rev 7
  await resync.mock.calls.at(-1).result
  assert.equal(attached.mock.callCount(), 1)
  assert.deepEqual(queuedIds(), ['msg_clear'])

  next = Promise.resolve({ ...initial, event_seq: 13, queue_revision: 8, pending_prompts: [] })
  await controller.resync('manual_retry')
  assert.deepEqual(attached.mock.calls.at(-1).arguments, ['sess_chat', 13])
  assert.deepEqual(queuedIds(), [])
})

for (const conflict of [false, true]) {
  test(`withdraw targets one stable ID and reconciles ${conflict ? 'prompt_not_pending' : '204'}`, async (t) => {
    const { controller, resync, flush, queuedIds } = webController(t)
    const snapshot = {
      state: 'running',
      turn_id: 'turn_1',
      event_seq: 20,
      queue_revision: 2,
      pending_prompts: [
        { id: 'msg_keep', text: 'same' },
        { id: 'msg_withdraw', text: 'same' },
      ],
    }
    t.mock.method(controller.api, 'snapshot', async () => snapshot)
    const ack = Promise.withResolvers()
    const fetch = t.mock.method(globalThis, 'fetch', () => ack.promise)
    await controller.openSession('sess_chat')
    await controller.withdrawPrompt('sess_chat', 'msg_missing')
    assert.equal(fetch.mock.callCount(), 0)
    const withdrawing = controller.withdrawPrompt('sess_chat', 'msg_withdraw')
    const [path, { method, body }] = fetch.mock.calls[0].arguments
    assert.deepEqual(
      [path, method, body],
      ['/v1/sessions/sess_chat/prompts/msg_withdraw', 'DELETE', undefined],
    )
    if (conflict) {
      // The server won the race; no live dequeue was seen yet. Let only its
      // next snapshot remove the notice.
      const fresh = Promise.withResolvers()
      t.mock.method(controller.api, 'snapshot', () => fresh.promise)
      ack.resolve(Response.json({ error: { code: 'prompt_not_pending' } }, { status: 409 }))
      await withdrawing
      assert.equal(resync.mock.callCount(), 1)
      assert.deepEqual(queuedIds(), ['msg_keep', 'msg_withdraw'])
      fresh.resolve({
        ...snapshot,
        event_seq: 21,
        queue_revision: 3,
        pending_prompts: snapshot.pending_prompts.slice(0, 1),
      })
      await resync.mock.calls.at(-1).result
    } else {
      controller.onRuntimeEvent({
        kind: 'steer.dequeued',
        sequence: 21,
        payload: { ids: ['msg_withdraw'], revision: 3, reason: 'withdrawn' },
      })
      flush()
      ack.resolve(new Response(null, { status: 204 }))
      await withdrawing
      assert.equal(resync.mock.callCount(), 0) // delta already applied, no redundant snapshot
    }
    assert.deepEqual(queuedIds(), ['msg_keep'])
    assert.equal(controller.transcript.promptQueueRevision, 3)
    assert.equal(fetch.mock.callCount(), 1)
  })
}

controllerTest('empty versioned snapshot and persisted injection replay', (controller) => {
  controller.applySnapshot({ queue_revision: 0, pending_steers: ['legacy mirror'] })
  controller.handleEvent({ kind: 'steer.queued', payload: { text: 'legacy replay' } })
  assert.deepEqual(controller.store.get().blocks, [])

  controller.applySnapshot({
    queue_revision: 3,
    pending_prompts: [{ id: 'pending', text: 'same' }],
    messages: [{ id: 'injected', role: 'user', parts: [{ kind: 'text', text: 'same' }] }],
  })
  const before = controller.store.get().blocks
  controller.handleEvent({
    kind: 'steer.injected',
    payload: { message_id: 'injected', text: 'same' },
  })
  assert.equal(controller.store.get().blocks, before)
  assert.deepEqual(
    before.map((b) => b.kind),
    ['user', 'notice'],
  )
})

controllerTest('legacy text-only queue still drains on injection and turn start', (controller) => {
  controller.applySnapshot({ pending_steers: ['first', 'relay'], pending_followups: ['later'] })
  controller.handleEvent({ kind: 'steer.queued', payload: { queue: 'followup', prompt: 'last' } })
  controller.handleEvent({ kind: 'steer.injected', payload: { text: 'first' } })
  controller.handleEvent({ kind: 'turn.started', payload: { prompt: 'relay' } })
  controller.handleEvent({ kind: 'turn.started', payload: { prompt: 'later' } })
  const blocks = controller.store.get().blocks
  assert.deepEqual(
    blocks.filter((b) => b.kind === 'user').map((b) => b.text),
    ['first', 'relay', 'later'],
  )
  assert.equal(blocks.filter((b) => b.kind === 'notice').length, 1)
  const notice = blocks.find((b) => b.kind === 'notice')
  assert.match(notice.text, /"last"/)
  assert.equal(notice.queuedPromptId, undefined)
})

test('empty layouts and removed reading rows have no restorable anchor', () => {
  const before = geometry(projectRenderItems([block('assistant', 'old')], false), [1000])
  const after = geometry(projectRenderItems([block('assistant', 'new')], false), [1000])
  const empty = geometry([], [])
  assert.equal(readingAnchorTop(before, after, 34, 24, 24, 12, 200), undefined)
  assert.equal(readingAnchorTop(before, empty, 34, 24, 24, 12, 200), undefined)
  assert.equal(readingAnchorTop(empty, after, 0, 24, 24, 12, 200), undefined)
})
