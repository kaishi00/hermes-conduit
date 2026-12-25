# Animation libraries

A reference list of motion and loader libraries Eric collected (2026-11-29),
what each is good for, and where it could go in Conduit. Nothing here is
adopted yet; this page keeps the links and the reasoning so a later change
can start from it. Facts were checked on 2026-11-29 (npm registry and each
README); sizes and dates move, so check again before adopting one.

## The short list

| Library | Use it for | Where |
| --- | --- | --- |
| [Motion](https://github.com/motiondivision/motion) | Springs, enter and exit, layout and reorder animation, drag | Desktop (`motion/react`) |
| [thinking-orbs](https://github.com/Schoolees/thinking-orbs) | A small state orb for working, connecting, searching, listening, composing | Desktop, ported natively to the phone and Watch |
| [SVG Spinners](https://github.com/n3r4zzurr0/svg-spinners) | Copy one or two CSS-animated spinners as the house spinner | Desktop, website (copied SVG, no dependency) |

Everything else is skipped for now (see below) because Motion already covers
it, it's unmaintained, or its license doesn't fit.

## Libraries

### Motion (formerly Framer Motion)

- https://github.com/motiondivision/motion, https://motion.dev
- MIT. Very active (v14 in Nov 2026).
- React (`motion/react`) and a framework-free `animate()`, `inView()` and
  `scroll()` for plain JS.
- Size: the React package is tree-shaken; `LazyMotion` with `m` components
  starts at a few kB and loads its feature bundles on demand. The vanilla
  `animate` mini build is a few kB. Check motion.dev's size page for current
  numbers.
- Reduced motion: `<MotionConfig reducedMotion="user">` at the root drops
  transform and layout animation when the OS asks for less motion, and
  `useReducedMotion()` covers the rest.
- Why it's the one general library: it does springs (so react-spring isn't
  needed), drag and pan with velocity (most of what use-gesture does), exit
  animation through `AnimatePresence` (CSS can't animate something React
  unmounts), and `layout` animation for lists that reorder (what auto-animate
  does), with one API across the desktop.
- Its springs take `visualDuration` and `bounce`, the same two numbers as
  SwiftUI's `.spring(duration:bounce:)`. Shared motion tokens (one "panel"
  spring, one "list" spring) can then mean the same thing on the phone and the
  desktop.

### thinking-orbs

- https://github.com/Schoolees/thinking-orbs (framework-free fork of
  https://github.com/Jakubantalik/thinking-orbs; the original is on npm as
  `thinking-orbs`).
- MIT. Young (created July 2026), one maintainer. The fork isn't on npm.
- Canvas 2D, no dependencies, custom element or imperative API. Nine states
  (`idle`, `working`, `connecting`, `searching`, `solving`, `listening`,
  `composing`, `responding`, `shaping`), dot and contour variants, 32 to 128
  px, light and dark, pauses offscreen and in background tabs, honours reduced
  motion, gives each state an accessible label.
- Its states line up with Conduit's own: a turn working, reconnecting to a
  dashboard, a web search tool, a call listening, a reply streaming.
- If adopted, vendor the source with its license (as the phone does with the
  liquid orb shader) rather than depend on a git URL, so a rename or deletion
  upstream can't break a build.
- The phone and Watch get the same look by porting the drawing code to SwiftUI
  `Canvas` inside a `TimelineView(.animation)`: Canvas 2D calls map almost
  line for line. CarPlay can't run custom views, so there it would be frames
  drawn into the state artwork, as `CarPlayVoiceArtwork` already does.

### ldrs

- https://github.com/GriffinJohnston/ldrs, https://uiball.com/ldrs
- MIT. Last published Oct 2025.
- Dozens of loaders as web components or React components.
- Skip as a dependency; keep as a catalogue. Conduit needs one or two loaders
  that look like Conduit, not a menu of styles.

### SVG Spinners

- https://github.com/n3r4zzurr0/svg-spinners
- MIT. Plain SVG files, nothing to install.
- Use the CSS-animated versions, not the SMIL ones: the app's and the site's
  `prefers-reduced-motion` rules stop CSS animation but not SMIL.

### anime.js

- https://github.com/juliangarnier/anime, https://animejs.com
- MIT. Active (v4.5, Nov 2026).
- Strong timelines and SVG tools, framework-free.
- Skip: it overlaps Motion, and using both means two animation APIs. It would
  be the pick only for the website, which needed no library at all (see
  Website below).

### react-spring

- https://github.com/pmndrs/react-spring
- MIT. Active (v10).
- Skip: Motion's springs cover it.

### AutoAnimate

- https://github.com/formkit/auto-animate
- MIT. Active (v0.11). One hook or call animates a list's adds, removes and
  moves.
- Skip: Motion's `layout` does the same where we'd want it, with control over
  which items move. Neither suits the virtualised chat transcript.

### use-gesture

- https://github.com/pmndrs/use-gesture
- MIT. Last published March 2024.
- Skip: Motion's drag and pan cover the desktop's needs (reorder, swipe away),
  and the desktop already has its own column divider and Ctrl+scroll handling.
  Revisit only for pinch on a trackpad.

### Flubber

- https://github.com/veltman/flubber
- MIT. Last published 2022, effectively finished.
- Morphs between two SVG shapes with different point counts (a mic into a stop
  square). Its interpolator can feed Motion. Keep as a reference for icon
  morphs; on the phone the native answer is
  `contentTransition(.symbolEffect(.replace))` on SF Symbols, or a `Shape`
  with `animatableData` when the point counts match.

### Vivus

- https://github.com/maxwellito/vivus
- MIT. Last published 2022.
- Draws SVG strokes on. Skip the library: the same effect is a few lines of
  CSS (`stroke-dashoffset`) or Motion's `pathLength`, and `.trim(from:to:)`
  on the phone. The idea is worth keeping for the gold-node icons and the
  Conduit mark on first launch or sign-in.

### Theatre.js

- https://github.com/theatre-js/theatre
- `@theatre/core` is Apache-2.0, but `@theatre/studio` (the editor) is
  AGPL-3.0. Last published May 2024. Large.
- Skip: it's for authoring cinematic sequences with a visual editor. The
  website's hero is already a rendered film, and shipping or bundling the
  studio would bring AGPL into the app.

## Where motion would go

### Desktop

- **Panels**: the glass island collapsing (Ctrl+\), the Work card, docked
  chats, sheets and over-window panes appear and vanish at once today because
  CSS can't animate an unmount. `AnimatePresence` with one shared panel spring.
- **Lists that reorder**: built in desktop#881 with no library
  (`state/listMotion.ts`, a small FLIP on the Web Animations API, as the
  panels did): the Bots sidebar and rail faces when a bot starts working or a
  group chat moves up, a chat moving up in Chats, Needs you cards easing in
  as they arrive and out once answered, Kanban cards gliding to another
  column. Rows carry `data-motion-key`; only transform and opacity move, a
  move under way carries on from where it is, and nothing moves on a list's
  first draw or under Reduce Motion. The phone's lists glide with
  `reorderMotion` (`Conduit/Theme.swift`): Chats (still while it scrolls),
  Bots Home's portraits and group chats, and the Needs you sheet. A phone
  Kanban card leaves one lane and arrives in the other rather than gliding
  across, since each lane scrolls by itself.
  Since #5373 and desktop#2533 also the Work panel's cards (one gliding from
  one section to another, on the phone once its swipe has closed) on both, the workstream names in the phone's bar over the
  composer, and the desktop sidebar's workstreams under a bot. A list inside
  another list's row moves its own rows (`data-motion-list`).
- **Bars around the message box**: the desktop's ease in and out since
  desktop#2533 (`state/dockMotion.ts`, and `components/Unfold.tsx` for what a
  bar or a Work card opens), as the phone's do.
- **A sent message**: leaves the composer on a short liquid thread, on the
  desktop since desktop#2520 (`state/sendMotion.ts`), on the phone with #5367.
- **Working indicators**: the work ring (`.work-ring`) and the background-work
  sweep (`.bot-side-working`) in `styles/app.css`, the streaming reply mark
  (`reply-breath`), and the rail's reconnecting mark. A small thinking orb
  could replace the sweep and the breathing mark, with the state named for
  screen readers.
- **Call level**: the phone's V2 call screen draws level bars
  (`V2CallLevelBars`), not the liquid glass orb, which only the legacy shell
  still shows. The desktop's call bar draws the same bars (desktop#889), so
  the two apps match; see the feature map entry A call's level bars.
- **Spinners**: the `spin` keyframe is used in several places; one copied SVG
  spinner keeps them alike.

### Website

- Built in hermes-conduit-website#28 with no library: IntersectionObserver,
  CSS transitions and the Web Animations API in `assets/v2/site.js` (a few
  dozen lines, where Motion's vanilla build would have been a vendored file
  to keep current; the desktop's panel motion, desktop#853, made the same
  call). Each section's blocks ease in once as they scroll into view, a beat
  apart, with what's on screen at load left alone; the whole app tour
  crossfades between screens from the direction of the tab picked. Only
  transform and opacity move. The site's global reduced-motion rule
  (`site.css`) turns CSS animation off, and the JS checks
  `matchMedia('(prefers-reduced-motion: reduce)')` itself, since that rule
  doesn't stop Web Animations.

### Phone, Watch and CarPlay (native, no libraries)

| Idea | SwiftUI |
| --- | --- |
| Springs | `.spring(duration:bounce:)`, `.snappy`, `.bouncy` (already used) |
| Enter, exit, reorder | `transition`, `matchedGeometryEffect`, list animations |
| Gesture physics | `DragGesture` velocity into `.interpolatingSpring(initialVelocity:)` |
| Path morphing | SF Symbol `.replace` transitions, `Shape` `animatableData` |
| Stroke drawing | `.trim(from:to:)` |
| Thinking orb | `Canvas` in `TimelineView(.animation)` (Watch too) |
| CarPlay | Pre-drawn frames in `CarPlayVoiceArtwork` only |

## Rules for any of this

- Respect reduced motion everywhere: `MotionConfig reducedMotion="user"` on
  the desktop, `accessibilityReduceMotion` on the phone, and a still state
  that still says what's happening (a static orb, the word "Working").
- An animated indicator is never the only signal: it carries a text label or
  `role="status"` / accessibility label, and it doesn't steal focus or move
  what a screen reader is reading.
- Animate transform and opacity, not layout properties, so many busy bots
  stay smooth (the work ring's comment already says this).
- One motion vocabulary across apps: the same spring names and numbers on the
  phone and the desktop, so a panel feels the same on both.
- Vendor small or young code with its license; depend on npm only for
  maintained packages.
