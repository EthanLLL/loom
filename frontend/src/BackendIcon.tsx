import { useId } from "react"
import type { AgentBackend } from "./api"

/**
 * What a session's row shows of it: at rest, its agent at work, or a turn
 * finished that nobody has looked at yet.
 */
export type IconState = "idle" | "running" | "unread"

/**
 * Which engine runs a conversation, as its own mark: Claude Code's pixel
 * critter, Codex's cloud with a prompt, Kiro's ghost and Antigravity's arch (lobe-icons; the
 * arch's colour version is a dozen blurred blobs, so here its shape in Google's colours). The
 * binding is permanent and they behave differently, so the chat's header always says which one
 * it is.
 */
export function BackendIcon({ backend, state = "idle" }: { backend: AgentBackend; state?: IconState }) {
  if (backend === "kiro") return <Kiro state={state} />
  if (backend === "antigravity") return <Antigravity state={state} />
  if (backend === "codex") return <Codex state={state} />
  return <ClaudeCode state={state} />
}

const LABELS: Record<IconState, string> = { idle: "", running: ", working", unread: ", finished and unread" }

function Mark({
  name,
  state,
  viewBox,
  children,
}: {
  name: string
  state: IconState
  viewBox: string
  children: React.ReactNode
}) {
  const label = name + LABELS[state]
  return (
    // Named for screen readers only: a `<title>` would be the browser's own
    // tooltip too, a second one over the sidebar rail's.
    <svg className="backend-icon size-[18px] shrink-0" viewBox={viewBox} role="img" aria-label={label}>
      {children}
    </svg>
  )
}

// Antigravity's arch: at work it lifts off on pulses of its field; unread,
// the gravity off, it sits back with a leg crossed and swinging.
const ARCH =
  "M21.751 22.607c1.34 1.005 3.35.335 1.508-1.508C17.73 15.74 18.904 1 12.037 1 5.17 1 6.342 15.74.815 21.1c-2.01 2.009.167 2.511 1.507 1.506 5.192-3.517 4.857-9.714 9.715-9.714 4.857 0 4.522 6.197 9.714 9.715z"
const PULSE = "M8.5 18.2 Q12 20.6 15.5 18.2"

function Antigravity({ state }: { state: IconState }) {
  const gradient = useId()
  const mask = useId()
  const fill = `url(#${gradient})`
  const defs = (
    <linearGradient id={gradient} gradientUnits="userSpaceOnUse" x1="2" x2="22" y1="20" y2="4">
      <stop stopColor="#00B95C" />
      <stop offset=".35" stopColor="#3186FF" />
      <stop offset=".7" stopColor="#FC413D" />
      <stop offset="1" stopColor="#FBBC04" />
    </linearGradient>
  )

  if (state === "running") {
    return (
      <Mark name="Antigravity" state={state} viewBox="0 -2 24 27">
        <defs>{defs}</defs>
        <g className="bi-ag-bob">
          <path fill={fill} d={ARCH} />
        </g>
        <path className="bi-ag-pulse" d={PULSE} fill="none" stroke="var(--bi-field)" strokeWidth="1.8" strokeLinecap="round" />
        <path className="bi-ag-pulse bi-late" d={PULSE} fill="none" stroke="#00B95C" strokeWidth="1.6" strokeLinecap="round" />
      </Mark>
    )
  }

  if (state === "unread") {
    return (
      <Mark name="Antigravity" state={state} viewBox="0 0 24 24">
        <defs>
          {defs}
          {/* Where the crossed leg passes in front of the body. */}
          <mask id={mask}>
            <rect x="0" y="0" width="24" height="24" fill="white" />
            <path d="M8.8 15.2 Q13.2 13.6 16.8 14.4" fill="none" stroke="black" strokeWidth="5.2" strokeLinecap="round" />
          </mask>
        </defs>
        <line x1="2.5" y1="22.3" x2="21.5" y2="22.3" stroke="var(--bi-floor)" strokeWidth="1.3" strokeLinecap="round" />
        <g className="bi-ag-sway">
          <path
            fill={fill}
            mask={`url(#${mask})`}
            d="M8.4 3.4 C11.8 3.1 13.3 8.2 12.1 13.2 C11.6 15.0 14.2 15.6 14.3 18.2 L14.4 20.8 C14.4 22.0 12.0 22.1 11.7 20.8 L11.3 18.0 C11.1 17.0 9.6 17.2 7.8 17.4 C4.6 17.7 3.0 15.6 3.7 11.8 C4.5 7.4 5.6 3.6 8.4 3.4 Z"
          />
          <g className="bi-ag-kick">
            <path
              fill="none"
              stroke={fill}
              strokeWidth="3.7"
              strokeLinecap="round"
              strokeLinejoin="round"
              d="M7.6 15.4 Q12.6 13.0 15.8 14.2 L20.8 11.2"
            />
          </g>
        </g>
      </Mark>
    )
  }

  return (
    <Mark name="Antigravity" state={state} viewBox="0 0 24 24">
      <defs>{defs}</defs>
      <path fill={fill} d={ARCH} />
    </Mark>
  )
}

// Codex's cloud with its prompt: at work the cursor blinks and the chevron
// nudges; unread, the prompt has become a tick.
const CLOUD =
  "M9.064 3.344a4.578 4.578 0 012.285-.312c1 .115 1.891.54 2.673 1.275.01.01.024.017.037.021a.09.09 0 00.043 0 4.55 4.55 0 013.046.275l.047.022.116.057a4.581 4.581 0 012.188 2.399c.209.51.313 1.041.315 1.595a4.24 4.24 0 01-.134 1.223.123.123 0 00.03.115c.594.607.988 1.33 1.183 2.17.289 1.425-.007 2.71-.887 3.854l-.136.166a4.548 4.548 0 01-2.201 1.388.123.123 0 00-.081.076c-.191.551-.383 1.023-.74 1.494-.9 1.187-2.222 1.846-3.711 1.838-1.187-.006-2.239-.44-3.157-1.302a.107.107 0 00-.105-.024c-.388.125-.78.143-1.204.138a4.441 4.441 0 01-1.945-.466 4.544 4.544 0 01-1.61-1.335c-.152-.202-.303-.392-.414-.617a5.81 5.81 0 01-.37-.961 4.582 4.582 0 01-.014-2.298.124.124 0 00.006-.056.085.085 0 00-.027-.048 4.467 4.467 0 01-1.034-1.651 3.896 3.896 0 01-.251-1.192 5.189 5.189 0 01.141-1.6c.337-1.112.982-1.985 1.933-2.618.212-.141.413-.251.601-.33.215-.089.43-.164.646-.227a.098.098 0 00.065-.066 4.51 4.51 0 01.829-1.615 4.535 4.535 0 011.837-1.388z"
const CURSOR = "M12.546 13.909a.637.637 0 000 1.272h3.636a.637.637 0 100-1.272h-3.636z"
const CHEVRON =
  "M8.462 9.23a.637.637 0 00-1.106.631l1.272 2.224-1.266 2.136a.636.636 0 101.095.649l1.454-2.455a.636.636 0 00.005-.64L8.462 9.23z"

function Codex({ state }: { state: IconState }) {
  const gradient = useId()
  const mask = useId()
  const fill = `url(#${gradient})`
  const defs = (
    <linearGradient id={gradient} gradientUnits="userSpaceOnUse" x1="12" x2="12" y1="3" y2="21">
      <stop stopColor="#B1A7FF" />
      <stop offset=".5" stopColor="#7A9DFF" />
      <stop offset="1" stopColor="#3941FF" />
    </linearGradient>
  )

  if (state === "running") {
    return (
      <Mark name="Codex" state={state} viewBox="0 -1 24 26">
        <defs>
          {defs}
          <mask id={mask}>
            <rect x="0" y="-2" width="24" height="28" fill="white" />
            <path className="bi-cx-nudge" fill="black" d={CHEVRON} />
            <path className="bi-cx-blink" fill="black" d={CURSOR} />
          </mask>
        </defs>
        <g className="bi-cx-float">
          <path fill={fill} mask={`url(#${mask})`} d={CLOUD} />
        </g>
      </Mark>
    )
  }

  if (state === "unread") {
    return (
      <Mark name="Codex" state={state} viewBox="0 0 24 24">
        <defs>
          {defs}
          <mask id={mask}>
            <rect x="0" y="0" width="24" height="24" fill="white" />
            <path
              className="bi-cx-tick"
              d="M8.0 12.2 L10.7 14.9 L16.2 9.1"
              fill="none"
              stroke="black"
              strokeWidth="2.1"
              strokeLinecap="round"
              strokeLinejoin="round"
            />
          </mask>
        </defs>
        <path fill={fill} mask={`url(#${mask})`} d={CLOUD} />
      </Mark>
    )
  }

  return (
    <Mark name="Codex" state={state} viewBox="0 0 24 24">
      <defs>{defs}</defs>
      <path fill={fill} d={CLOUD + CURSOR + CHEVRON} />
    </Mark>
  )
}

// Kiro's ghost: at work it swoops along, blinking, wisps trailing; unread,
// a lantern floats beside it.
const GHOST =
  "M4.594 6.677C6.67-2.226 18.746-2.211 21.16 6.632c.353 1.297 1.725 7.582-1.673 13.747-1.545 2.797-5.841 5.49-6.99 1.883C8.6 25.477 3.315 24.1 5.789 18.609l-.318.143c-3.57 1.305-3.863-1.208-3.173-2.513.45-.84.727-1.335.937-1.897.353-.975.458-1.568.593-2.498.27-1.837.277-3.607.765-5.167z"
const EYES =
  "M12.964 6.687a.92.92 0 00-.81.428c-.217.323-.33.825-.33 1.462 0 .705.15 1.89 1.14 1.89h.008c.757 0 1.214-.705 1.214-1.89 0-.622-.127-1.125-.367-1.455a1.014 1.014 0 00-.855-.435zM17.044 6.687a.92.92 0 00-.81.428c-.217.323-.33.825-.33 1.462 0 .705.15 1.89 1.14 1.89h.008c.757 0 1.215-.705 1.215-1.89 0-.622-.128-1.125-.368-1.455a1.014 1.014 0 00-.855-.435z"
const KIRO = "#9046FF"

function Kiro({ state }: { state: IconState }) {
  const lantern = useId()
  const mask = useId()

  if (state === "running") {
    return (
      <Mark name="Kiro" state={state} viewBox="-2 -2 27 27">
        <defs>
          <mask id={mask}>
            <rect x="-4" y="-4" width="32" height="32" fill="white" />
            <path className="bi-kr-blink" fill="black" d={EYES} />
          </mask>
        </defs>
        <circle className="bi-kr-wisp" cx="2.5" cy="16.5" r="1.5" fill="#A855F7" />
        <circle className="bi-kr-wisp bi-late" cx="3.2" cy="12.5" r="1.15" fill="#C084FC" />
        <g className="bi-kr-swoop">
          <path fill={KIRO} mask={`url(#${mask})`} d={GHOST} />
        </g>
      </Mark>
    )
  }

  if (state === "unread") {
    return (
      <Mark name="Kiro" state={state} viewBox="0.5 -0.5 27.5 25.5">
        <defs>
          <radialGradient id={lantern} cx="45%" cy="42%" r="60%">
            <stop offset="0%" stopColor="#FEF08A" />
            <stop offset="55%" stopColor="#FACC15" />
            <stop offset="100%" stopColor="#EAB308" />
          </radialGradient>
        </defs>
        <path fill={KIRO} fillRule="evenodd" d={GHOST + EYES} />
        <g className="bi-kr-lantern">
          <circle className="bi-kr-halo" cx="22.8" cy="14.6" r="5.2" fill="var(--bi-glow)" />
          <circle cx="22.8" cy="9.1" r="1.0" fill="none" stroke="#78350F" strokeWidth="0.9" />
          <rect x="20.7" y="10.0" width="4.2" height="1.35" rx="0.55" fill="#78350F" />
          <ellipse cx="22.8" cy="14.6" rx="3.85" ry="3.9" fill={`url(#${lantern})`} stroke="var(--bi-rib)" strokeWidth="0.75" />
          <path
            d="M21.4 11.1 Q20.4 14.6 21.4 18.1 M24.2 11.1 Q25.2 14.6 24.2 18.1"
            fill="none"
            stroke="var(--bi-rib)"
            strokeWidth="0.65"
            opacity="0.65"
          />
          <rect x="21.0" y="18.1" width="3.6" height="1.25" rx="0.5" fill="#78350F" />
          <path d="M22.8 19.3 L22.8 22.3" stroke="#F59E0B" strokeWidth="1.4" strokeLinecap="round" />
        </g>
      </Mark>
    )
  }

  return (
    <Mark name="Kiro" state={state} viewBox="0 0 24 24">
      <path fill={KIRO} fillRule="evenodd" d={GHOST + EYES} />
    </Mark>
  )
}

// Claude Code's critter, as drawn for each state: idle as it stands, running
// with arms and feet swinging, unread over a coffee that steams. Pixels on a
// 16 × 16 grid, the critter from row 3 down (the room above is the steam's).
const RUN_A =
  "M2 3h12v2h-12zM2 5h3v2h-3zM6 5h6v2h-6zM13 5h1v2h-1zM0 7h16v2h-16zM2 9h12v2h-12zM3 11h1v1h-1zM5 11h1v1h-1zM10 11h1v1h-1zM12 11h1v1h-1zM2 12h1v1h-1zM5 12h1v1h-1zM9 12h1v1h-1zM12 12h1v1h-1z"
const RUN_B =
  "M2 3h12v2h-12zM0 5h5v2h-5zM6 5h6v2h-6zM13 5h3v2h-3zM2 7h12v4h-12zM3 11h1v1h-1zM5 11h1v1h-1zM10 11h1v1h-1zM12 11h1v1h-1zM3 12h1v1h-1zM6 12h1v1h-1zM10 12h1v1h-1zM13 12h1v1h-1z"
const COFFEE: [string, string][] = [
  [
    "#D97757",
    "M2 3h12v2h-12zM2 5h2v1h-2zM5 5h5v1h-5zM2 6h1v1h-1zM4 6h1v1h-1zM6 6h4v1h-4zM0 7h10v2h-10zM15 7h1v1h-1zM14 8h2v1h-2zM2 9h12v2h-12zM3 11h1v2h-1zM5 11h1v2h-1zM10 11h1v2h-1zM12 11h1v2h-1z",
  ],
  ["#6F4325", "M10 5h4v1h-4z"],
  ["#FFFFFF", "M10 6h3v3h-3zM14 6h1v2h-1z"],
  ["#D9D3CB", "M13 6h1v3h-1z"],
]
const STEAM = "#A89F94"

function ClaudeCode({ state }: { state: IconState }) {
  if (state === "idle") {
    return (
      <svg className="backend-icon size-[18px] shrink-0" viewBox="0 -3 16 16" role="img" aria-label="Claude Code">
        <title>Claude Code</title>
        <path
          fill="#D97757"
          fillRule="evenodd"
          d="M2 0h12v4h2v2h-2v2h-1v2h-1v-2h-1v2h-1v-2h-4v2h-1v-2h-1v2h-1v-2h-1v-2h-2v-2h2zM4 2v2h1v-2zM11 2v2h1v-2z"
        />
      </svg>
    )
  }

  const label = state === "running" ? "Claude Code, working" : "Claude Code, finished and unread"
  return (
    <svg
      className="backend-icon frames size-[18px] shrink-0"
      viewBox="0 0 16 16"
      shapeRendering="crispEdges"
      role="img"
      aria-label={label}
      // A step, then the next: the walk brisk, the steam slow.
      style={{ "--frame": state === "running" ? "640ms" : "1600ms" } as React.CSSProperties}
    >
      <title>{label}</title>
      {state === "running" ? (
        <>
          <path className="frame-a" fill="#D97757" d={RUN_A} />
          <path className="frame-b" fill="#D97757" d={RUN_B} />
        </>
      ) : (
        <>
          {COFFEE.map(([fill, d]) => (
            <path key={fill} fill={fill} d={d} />
          ))}
          <path className="frame-a" fill={STEAM} d="M12 1h1v1h-1zM11 2h1v1h-1z" />
          <path className="frame-b" fill={STEAM} d="M11 1h1v1h-1zM12 2h1v1h-1z" />
        </>
      )}
    </svg>
  )
}
