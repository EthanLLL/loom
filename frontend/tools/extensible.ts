/**
 * Every component of the browser's UI made extensible, without a line of it
 * in the components themselves: at build time each top-level
 *
 *     export function Sidebar(props) { … }
 *
 * in a `.tsx` under `src/` becomes
 *
 *     export const Sidebar = extensible("Sidebar", Sidebar$orig); …
 *     function Sidebar$orig(props) { … }
 *
 * so a plugin can override it by name (`src/extend/registry.ts`, and
 * `docs/plugins.md` for plugin authors). A component written tomorrow is
 * extensible too. The name is the function's; shadcn's primitives in
 * `components/ui/` are `ui.<Name>`, since some share a name with Loom's own
 * (`Sidebar`). Two components of one name fail the build.
 *
 * The bindings go on the file's first line, before its imports — which are
 * hoisted anyway — and the functions they wrap are hoisted declarations, so a
 * component used at the top of its file before it is written (`memo(View)`)
 * still is defined, and every line keeps its number for the source maps.
 *
 * The iOS app's pages (`src/ios/`) load no plugins and are left as they are.
 */
import path from "node:path"
import type { Plugin } from "vite"

const DECL = /^(export\s+)?(default\s+)?function\s+([A-Z][A-Za-z0-9_]*)\s*(?=[<(])/gm

export function extensible(): Plugin {
  let src = ""
  // Name → file, to refuse a second component of the same name.
  const owners = new Map<string, string>()

  return {
    name: "loom-extensible",
    enforce: "pre",
    configResolved(config) {
      src = path.join(config.root, "src") + path.sep
    },
    transform(code, id) {
      const file = id.split("?")[0]
      if (!file.endsWith(".tsx") || !file.startsWith(src)) return null
      const rel = file.slice(src.length)
      if (rel.startsWith("ios" + path.sep)) return null
      const prefix = rel.startsWith(path.join("components", "ui") + path.sep) ? "ui." : ""

      const bindings: string[] = []
      const body = code.replace(DECL, (_m, exp: string | undefined, def: string | undefined, fn: string) => {
        const name = prefix + fn
        const owner = owners.get(name)
        if (owner && owner !== file) this.error(`two components named ${name}: ${owner} and ${file}`)
        owners.set(name, file)
        const binding = `const ${fn} = __loomExtensible(${JSON.stringify(name)}, ${fn}$orig);`
        bindings.push(exp ? (def ? `${binding} export default ${fn};` : `export ${binding}`) : binding)
        return `function ${fn}$orig`
      })
      if (bindings.length === 0) return null

      const head = `import { extensible as __loomExtensible } from "@/extend/registry"; ${bindings.join(" ")} `
      return { code: head + body, map: null }
    },
  }
}
