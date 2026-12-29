import { lazy, StrictMode, Suspense } from 'react'
import { createRoot } from 'react-dom/client'
import './fonts.css'
import './index.css'
// Global too, the iOS app's pane included.
import './App.css'
import './theme'
import { checkNames, loadPlugins } from './extend/plugins'
import { surface } from './native'
import { registerWorker } from './push'
import { fitToKeyboard } from './viewport'

// The iOS app sizes its web view itself, keyboard included, and has no
// service worker to give push to.
if (surface === null) {
  fitToKeyboard()
  registerWorker()
}

// Each surface loads only its own code: the iOS app's pane has no use for
// the browser's whole layout, nor the browser for its. The browser's
// plugins run first: an override must be in place before the component it
// overrides loads (see `extend/registry.ts`).
const Root =
  surface === 'pane'
    ? lazy(() => import('./ios/Pane').then((m) => ({ default: m.NativePane })))
    : lazy(() =>
        loadPlugins()
          .then(() => import('./App.tsx'))
          .finally(checkNames),
      )

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <Suspense>
      <Root />
    </Suspense>
  </StrictMode>,
)
