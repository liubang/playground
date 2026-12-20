// api.ts — REST wrapper (docs/WEB_DESIGN.md §3.4).
// Uniform: Bearer header, wire error-model parsing, global 401 → gate redirect,
// idempotency keys.
// Logic is one-to-one with the old static/js/api.js; only types were added.

import type { ApprovalDecision } from './events'
import type {
  ApprovalMode,
  ConfigEnvelope,
  DirBrowseResult,
  EnvironmentReport,
  MazeData,
  McpServerStatus,
  ModelCatalog,
  PutConfigResult,
  RevertOutcome,
  RunChangeStatsResponse,
  SecretRef,
  SessionApprovalMode,
  SessionSummary,
  SetModelResult,
  SetReasoningResult,
  ShareCreateResult,
  ShareEndpoint,
  SkillListResult,
  Snapshot,
  StopTurnResult,
  Workspace,
  WorkspaceFileContent,
  WorkspaceFileList,
  WorkspaceFileSearchResult,
  WorkspaceGitDiff,
  WorkspaceGitStatus,
} from './types'

// ConditionalResult is the shape returned by validators that speak
// If-None-Match: either "unchanged" (keep the cache) or fresh data + ETag.
export interface ConditionalResult<T> {
  notModified: boolean
  etag: string
  data?: T
}

export class ApiError extends Error {
  status: number
  code: string

  constructor(status: number, code: string, message?: string) {
    super(message || code || `HTTP ${status}`)
    this.status = status
    this.code = code || ''
  }
}

export interface ApiOptions {
  getToken: () => string
  onUnauthorized: () => void
}

export function createApi({ getToken, onUnauthorized }: ApiOptions) {
  // rawReq issues the authenticated request and normalizes transport/401 errors;
  // it deliberately does NOT treat non-2xx as fatal so conditional-request
  // callers can inspect 304. Everything else goes through req() below.
  async function rawReq(
    method: string,
    path: string,
    body?: unknown,
    extraHeaders?: Record<string, string>,
  ): Promise<Response> {
    const headers: Record<string, string> = { Authorization: 'Bearer ' + getToken() }
    if (body !== undefined) headers['Content-Type'] = 'application/json'
    Object.assign(headers, extraHeaders || {})
    let res: Response
    try {
      res = await fetch(path, {
        method,
        headers,
        body: body !== undefined ? JSON.stringify(body) : undefined,
      })
    } catch (e) {
      throw new ApiError(0, 'network', (e as Error).message)
    }
    if (res.status === 401) {
      onUnauthorized()
      throw new ApiError(401, 'unauthenticated', 'token rejected')
    }
    return res
  }

  async function errorFrom(res: Response): Promise<ApiError> {
    let code = ''
    let message = ''
    try {
      const payload = await res.json()
      code = payload?.error?.code || ''
      message = payload?.error?.message || ''
    } catch {
      /* non-JSON error body */
    }
    return new ApiError(res.status, code, message || res.statusText)
  }

  async function req<T = unknown>(
    method: string,
    path: string,
    body?: unknown,
    extraHeaders?: Record<string, string>,
  ): Promise<T> {
    const res = await rawReq(method, path, body, extraHeaders)
    if (!res.ok) throw await errorFrom(res)
    if (res.status === 204) return null as T
    return res.json() as Promise<T>
  }

  async function sessionApprovalMode(
    id: string,
    method: 'GET' | 'POST',
    body?: { mode: ApprovalMode; confirm_full_access?: true },
  ): Promise<SessionApprovalMode> {
    const result = await req<SessionApprovalMode>(
      method,
      `/v1/sessions/${encodeURIComponent(id)}/approval-mode`,
      body,
      method === 'GET' ? { 'Cache-Control': 'no-cache' } : undefined,
    )
    const mode = result?.mode
    if (
      (mode !== 'request-approval' && mode !== 'auto-review' && mode !== 'full-access') ||
      typeof result.full_access_allowed !== 'boolean'
    ) {
      throw new Error('Invalid session permissions response')
    }
    return result
  }

  // getConditional performs a GET with an If-None-Match validator and reports
  // 304 explicitly (plus the fresh ETag) so callers can keep their cached copy.
  async function getConditional<T>(path: string, etag: string): Promise<ConditionalResult<T>> {
    const res = await rawReq('GET', path, undefined, etag ? { 'If-None-Match': etag } : undefined)
    if (res.status === 304) return { notModified: true, etag }
    if (!res.ok) throw await errorFrom(res)
    return {
      notModified: false,
      etag: res.headers.get('ETag') || '',
      data: (await res.json()) as T,
    }
  }

  return {
    metaVersion: () => req<{ version?: string }>('GET', '/v1/meta/version'),
    metaModels: () => req<ModelCatalog>('GET', '/v1/meta/models'),
    // Toolchain/PATH runtime report (the settings panel's Dev Environment card)
    metaEnvironment: () => req<EnvironmentReport>('GET', '/v1/meta/environment'),
    // Config (settings panel): GET returns {path, exists, revision, config}
    // (secrets redacted); PUT carries a revision optimistic lock — 409
    // config_conflict means the file was modified externally
    getConfig: () => req<ConfigEnvelope>('GET', '/v1/config'),
    putConfig: (revision: string, config: Record<string, unknown>) =>
      req<PutConfigResult>('PUT', '/v1/config', { revision, config }),
    // Reveal one stored secret's plaintext on demand (GET only sends masks);
    // ref = {kind, name, field}
    revealSecret: (ref: SecretRef) => req<{ value?: string }>('POST', '/v1/config/reveal', ref),
    // Aggregates skill directories across all workspaces (settings panel Skills tab)
    listSkills: () => req<SkillListResult>('GET', '/v1/skills'),
    // Disable/enable by name: writes to config's skills.disabled and hot-applies
    // (name-based, effective across workspaces); the response carries the latest
    // {revision, disabled, applied}
    setSkillDisabled: (name: string, disabled: boolean) =>
      req<{ revision?: string; disabled?: string[] }>(
        'PUT',
        `/v1/skills/${encodeURIComponent(name)}/disabled`,
        { disabled },
      ),
    // Delete a whole skill directory from disk by its SKILL.md path (server
    // restricts this to discovery roots; unrecoverable)
    deleteSkill: (path: string) => req('DELETE', '/v1/skills', { path }),
    // MCP server live status and reconnect (settings panel)
    listMcpServers: () => req<{ servers?: McpServerStatus[] }>('GET', '/v1/mcp/servers'),
    reconnectMcpServer: (name: string) =>
      req<McpServerStatus>('POST', `/v1/mcp/servers/${encodeURIComponent(name)}/reconnect`, {}),
    listSessions: (limit = 50, cursor = '', archived = false, workspaceId = '') => {
      const params = new URLSearchParams({ limit: String(limit) })
      if (cursor) params.set('cursor', cursor)
      if (archived) params.set('archived', '1')
      if (workspaceId) params.set('workspace_id', workspaceId)
      return req<{ sessions?: SessionSummary[]; next_cursor?: string }>(
        'GET',
        `/v1/sessions?${params}`,
      )
    },
    // workspaces (docs/WORKSPACE_DESIGN.md §8.1)
    listWorkspaces: () => req<{ workspaces?: Workspace[] }>('GET', '/v1/workspaces'),
    registerWorkspace: (rootPath: string, name: string) =>
      req<{ workspace: Workspace }>('POST', '/v1/workspaces', { root_path: rootPath, name }),
    // Delete workspace: cascades to all its sessions (live sessions are closed;
    // unrecoverable); the on-disk directory is left untouched. Deleting the
    // default workspace is allowed — the server re-pins the default to the
    // newest remaining workspace.
    deleteWorkspace: (id: string) => req('DELETE', `/v1/workspaces/${id}`),
    browseDirectories: (path: string) =>
      req<DirBrowseResult>('GET', `/v1/files/browse?path=${encodeURIComponent(path || '')}`),
    // Workspace right panel: file tree / file preview / git changes / diff (all
    // confined to the workspace root). The listing carries the previous ETag so
    // an unchanged directory revalidates to 304 instead of resending its JSON.
    listWorkspaceFiles: (
      id: string,
      path: string,
      showAll = false,
      etag = '',
    ): Promise<ConditionalResult<WorkspaceFileList>> =>
      getConditional<WorkspaceFileList>(
        `/v1/workspaces/${id}/files?path=${encodeURIComponent(path)}${showAll ? '&all=1' : ''}`,
        etag,
      ),
    readWorkspaceFile: (id: string, path: string) =>
      req<WorkspaceFileContent>(
        'GET',
        `/v1/workspaces/${id}/file?path=${encodeURIComponent(path)}`,
      ),
    workspaceGitStatus: (id: string) =>
      req<WorkspaceGitStatus>('GET', `/v1/workspaces/${id}/git/status`),
    workspaceGitDiff: (id: string, path: string, staged = false) =>
      req<WorkspaceGitDiff>(
        'GET',
        `/v1/workspaces/${id}/git/diff?path=${encodeURIComponent(path)}${staged ? '&staged=1' : ''}`,
      ),
    // Composer @ completion: fuzzy file search within the workspace
    searchWorkspaceFiles: (id: string, q: string) =>
      req<WorkspaceFileSearchResult>(
        'GET',
        `/v1/workspaces/${id}/files/search?q=${encodeURIComponent(q)}`,
      ),
    getSessionApprovalMode: (id: string) => sessionApprovalMode(id, 'GET'),
    setSessionApprovalMode: (id: string, mode: ApprovalMode, confirmFullAccess = false) =>
      sessionApprovalMode(id, 'POST', {
        mode,
        ...(mode === 'full-access' && confirmFullAccess ? { confirm_full_access: true } : {}),
      }),
    archiveSession: (id: string, archived: boolean) =>
      req('POST', `/v1/sessions/${id}/archive`, { archived }),
    deleteSession: (id: string) => req('DELETE', `/v1/sessions/${id}`),
    // Share links: creation is idempotent (repeat calls return the same token);
    // revoking invalidates the original link immediately
    shareSession: (id: string) => req<ShareCreateResult>('POST', `/v1/sessions/${id}/share`),
    revokeShare: (id: string) => req('DELETE', `/v1/sessions/${id}/share`),
    // LAN share listener (desktop): the toggle writes through to share.enabled
    // and hot-applies (immediate and persistent); servers without a ShareManager
    // (loom serve) return 404
    getShareEndpoint: () => req<ShareEndpoint>('GET', '/v1/share/endpoint'),
    setShareEndpoint: (enabled: boolean) =>
      req<{ endpoint?: ShareEndpoint }>('POST', '/v1/share/endpoint', { enabled }),
    // User feedback: thumbs-up=1 / thumbs-down=0 for a turn (run), recorded as a
    // Langfuse BOOLEAN score
    submitFeedback: (id: string, runId: string, value: 0 | 1, comment = '') =>
      req('POST', `/v1/sessions/${id}/feedback`, { run_id: runId, value, comment }),
    // createSession / resumeSession share POST /v1/sessions. createSession
    // takes an optional workspaceId (empty = the server's default workspace).
    createSession: (workspaceId = '') =>
      req<{ session_id: string }>(
        'POST',
        '/v1/sessions',
        workspaceId ? { workspace_id: workspaceId } : {},
      ),
    resumeSession: (id: string) => req('POST', '/v1/sessions', { resume: id }),
    snapshot: (id: string) => req<Snapshot>('GET', `/v1/sessions/${id}/snapshot`),
    // Execution-trace maze (shared by the trace tab and the compare view)
    maze: (id: string) => req<MazeData>('GET', `/v1/sessions/${id}/maze`),
    transcript: (id: string, after = 0, limit = 200) => {
      const params = new URLSearchParams({ after: String(after), limit: String(limit) })
      return req('GET', `/v1/sessions/${encodeURIComponent(id)}/transcript?${params}`)
    },
    submitPrompt: (
      id: string,
      prompt: string,
      idemKey: string,
      images: { media_type: string; data: string }[] = [],
      followup = false,
    ) =>
      req<{ steered?: boolean; queue_id?: string; queue_revision?: number }>(
        'POST',
        `/v1/sessions/${id}/prompts`,
        { prompt, ...(images.length ? { images } : {}), ...(followup ? { followup: true } : {}) },
        { 'Idempotency-Key': idemKey },
      ),
    stopTurn: (id: string, turnId: string, clearQueue: boolean) =>
      req<StopTurnResult>('POST', `/v1/sessions/${id}/stop`, {
        turn_id: turnId,
        clear_queue: clearQueue,
      }),
    cancelTurn: (id: string) => req('POST', `/v1/sessions/${id}/cancel`, {}),
    withdrawPrompt: (id: string, promptId: string) =>
      req<void>('DELETE', `/v1/sessions/${id}/prompts/${encodeURIComponent(promptId)}`),
    // Per-turn file revert (the turn-summary block's revert action): restores
    // the files one run mutated; conflicts report external modifications
    // that were overwritten (never silently clobbered)
    revertRun: (id: string, runId: string) =>
      req<RevertOutcome>('POST', `/v1/sessions/${id}/runs/${encodeURIComponent(runId)}/revert`, {}),
    /**
     * Per-turn review projection: per-path +/− stats and inline diffs of
     * ledger-before vs CURRENT workspace content (git-free). Stale after a
     * revert — call again (or let the controller invalidate its cache).
     */
    runChanges: (id: string, runId: string) =>
      req<RunChangeStatsResponse>(
        'GET',
        `/v1/sessions/${id}/runs/${encodeURIComponent(runId)}/changes`,
      ),
    setModel: (id: string, ref: string) => {
      const [provider, ...rest] = ref.split('/')
      return req<SetModelResult>('POST', `/v1/sessions/${id}/model`, {
        provider,
        model: rest.join('/'),
      })
    },
    setReasoning: (id: string, effort: string) =>
      req<SetReasoningResult>('POST', `/v1/sessions/${id}/reasoning`, { effort }),
    resolveApproval: (
      id: string,
      approvalId: string,
      {
        callId,
        argsHash,
        decision,
      }: { callId: string; argsHash: string; decision: ApprovalDecision },
    ) =>
      req<{ resolved: true }>(
        'POST',
        `/v1/sessions/${encodeURIComponent(id)}/approvals/${encodeURIComponent(approvalId)}`,
        { call_id: callId, args_hash: argsHash, decision, client: 'web' },
      ),
    answerQuestion: (id: string, questionId: string, answer: unknown) =>
      req('POST', `/v1/sessions/${id}/questions/${questionId}`, answer),
  }
}

export type Api = ReturnType<typeof createApi>
