// Gate.tsx — token onboarding page (first visit / 401). Rendered standalone, without the app shell.

import { memo, useState } from 'react'
import type { AppController } from '../app/controller'
import { useStore } from '../store/store'
import { LoomBrand } from './ui/LoomMark'

export const Gate = memo(function Gate({ controller }: { controller: AppController }) {
  const gateError = useStore(controller.store, (s) => s.gateError)
  const gateLocked = useStore(controller.store, (s) => s.gateLocked)
  const [token, setToken] = useState('')

  return (
    <div id="gate" className="gate-wrap">
      <form
        id="gate-form"
        className="gate"
        onSubmit={(e) => {
          e.preventDefault()
          const t = token.trim()
          if (!t) return
          controller.submitGateToken(t)
        }}
      >
        <div className="brand">
          <LoomBrand size={28} />
        </div>
        <p>Enter the serve token to connect.</p>
        <input
          id="gate-token"
          type="password"
          autoComplete="off"
          autoFocus
          placeholder="token"
          required
          hidden={gateLocked}
          value={token}
          onChange={(e) => setToken(e.target.value)}
        />
        <div id="gate-error" className="gate-error" hidden={!gateError}>
          {gateError}
        </div>
        <button
          className="btn btn-primary"
          type="submit"
          style={{ width: '100%' }}
          hidden={gateLocked}
        >
          Connect
        </button>
        <div className="hint">
          Stored in sessionStorage only.
          <br />
          The token is printed when <code>loom serve</code> first starts; you can also find{' '}
          <code>serve.token</code> in the loom data directory.
        </div>
      </form>
    </div>
  )
})
