import { Component, createElement, type ComponentType, type ReactNode } from "react"

/**
 * Which components plugins override, and with what.
 *
 * Every component of the browser's UI passes through `extensible` as its
 * module loads (`tools/extensible.ts` does it at build time). The plugins
 * have all been activated by then — `main.tsx` loads them before the UI — so
 * the answer is final: a component nobody overrides is returned as it is, and
 * costs nothing. One that is overridden is replaced by the plugins' layers,
 * the first plugin's innermost, each given the one beneath as `Original`.
 *
 * A layer that throws while rendering falls back to its `Original`, for that
 * place on the page, until the page is reloaded; see `failures`.
 */

export type Override<P = any> = (props: P & { Original: ComponentType<P> }) => ReactNode

type Layer = { plugin: string; render: Override }

const layers = new Map<string, Layer[]>()
const known = new Set<string>()
let sealed = false

export type Failure = { plugin: string; component: string; error: unknown }
export const failures: Failure[] = []
const failed = new Set<() => void>()

/** Called for every failure from now on. */
export function onFailure(listener: () => void) {
  failed.add(listener)
  return () => void failed.delete(listener)
}

export function fail(f: Failure) {
  console.error(`[loom plugin ${f.plugin}] ${f.component}:`, f.error)
  failures.push(f)
  for (const l of failed) l()
}

export function override(plugin: string, name: string, render: Override) {
  if (sealed) throw new Error(`override("${name}") after the UI loaded: only while activate() runs`)
  if (typeof render !== "function") throw new Error(`override("${name}"): not a function`)
  layers.set(name, [...(layers.get(name) ?? []), { plugin, render }])
}

/** No more overrides: the UI's modules are about to load. */
export function seal() {
  sealed = true
}

/** Every component's name the UI has loaded so far. */
export const names = () => [...known].sort()

/** Overridden names no component has, after the UI has loaded: a typo, or a component renamed. */
export const unmatched = () => [...layers.keys()].filter((n) => !known.has(n))

export function extensible<P extends object>(name: string, Original: ComponentType<P>): ComponentType<P> {
  known.add(name)
  // The registry's name in React's devtools, which is the one to override.
  ;(Original as { displayName?: string }).displayName ??= name
  return (layers.get(name) ?? []).reduce<ComponentType<P>>((inner, layer) => wrap(name, layer, inner), Original)
}

function wrap<P extends object>(name: string, layer: Layer, Inner: ComponentType<P>): ComponentType<P> {
  const Overridden = (props: P) => createElement(Boundary, { name, layer, Inner, props })
  Overridden.displayName = `${name}[${layer.plugin}]`
  return Overridden as ComponentType<P>
}

type BoundaryProps = { name: string; layer: Layer; Inner: ComponentType<any>; props: object }

class Boundary extends Component<BoundaryProps, { failed: boolean }> {
  state = { failed: false }

  static getDerivedStateFromError() {
    return { failed: true }
  }

  componentDidCatch(error: unknown) {
    fail({ plugin: this.props.layer.plugin, component: this.props.name, error })
  }

  render() {
    const { layer, Inner, props } = this.props
    return this.state.failed
      ? createElement(Inner, props)
      : createElement(layer.render, { ...props, Original: Inner })
  }
}
