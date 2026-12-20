// useMazeData.ts — shared maze fetch for the maze tab and the trace
// view's rhythm strip. Fetches /maze on session switch; tool activity and
// turn transitions trigger a debounced refetch while the run is live.

import { useCallback, useEffect, useRef, useState } from 'react'
import type { AppController } from '../../app/controller'
import { useStore } from '../../store/store'
import type { MazeData } from '../../protocol/types'

const REFRESH_DEBOUNCE_MS = 800

export function useMazeData(controller: AppController) {
  const sessionId = useStore(controller.store, (s) => s.sessionId)
  const sessionState = useStore(controller.store, (s) => s.sessionState)
  const turnCount = useStore(controller.store, (s) => s.turnCount)
  const usage = useStore(controller.store, (s) => s.usage)
  const mazeActivity = useStore(controller.store, (s) => s.mazeActivity)
  const [data, setData] = useState<MazeData | null>(null)
  const [error, setError] = useState('')
  const [loading, setLoading] = useState(false)
  const seqRef = useRef(0)
  const previousActivity = useRef<{ sessionId: string | null; fields: unknown[] } | null>(null)

  const refresh = useCallback(
    async (sid: string, showLoading: boolean) => {
      const seq = ++seqRef.current
      if (showLoading) setLoading(true)
      try {
        const d = await controller.api.maze(sid)
        if (seqRef.current !== seq) return // session switched; drop the stale response
        setData(d)
        setError('')
      } catch (e) {
        if (seqRef.current !== seq) return
        setError((e as Error).message || 'Failed to load')
      } finally {
        // The latest request always owns the loading flag — not just the one
        // that set it. A showLoading=true initial fetch superseded by a
        // debounced refetch would otherwise never be cleared (the superseded
        // request's guard fails, the superseding one had showLoading=false),
        // leaving the UI spinning forever.
        if (seqRef.current === seq) setLoading(false)
      }
    },
    [controller],
  )

  // Session switch: full refetch and view-state reset. data is cleared first
  // — otherwise the previous session's maze flashes under the new one (and,
  // worse, its non-null leftover would arm the activity-refetch effect below
  // during the initial fetch window).
  useEffect(() => {
    setData(null)
    setError('')
    if (!sessionId) return
    void refresh(sessionId, true)
  }, [sessionId, refresh])

  // Activity during the initial request must schedule a follow-up as well.
  // Track the last dispatched activity (not the last render), so cancelling
  // the debounce for another transition does not lose the refresh intent.
  useEffect(() => {
    const fields = [mazeActivity, usage, turnCount, sessionState]
    const observed = previousActivity.current
    if (observed?.sessionId !== sessionId) {
      previousActivity.current = { sessionId, fields }
      return
    }
    if (!sessionId || fields.every((value, i) => value === observed.fields[i])) return
    const t = setTimeout(() => {
      previousActivity.current = { sessionId, fields }
      void refresh(sessionId, false)
    }, REFRESH_DEBOUNCE_MS)
    return () => clearTimeout(t)
  }, [mazeActivity, usage, turnCount, sessionState, sessionId, refresh])

  return { sessionId, data, error, loading }
}
