# DESIGN.md: F1 admin panel

> A pit wall for the infra team: every number visible at a glance, red only where it says "F1", colour only where it says something.

Applies to `admin/index.html` (served by `admin/app.py` on web-01 / web-02 behind caddy-01).

## 1. Visual Theme & Atmosphere

**Style**: F1 Pit Wall (mix of the *Dark Tech* and *Swiss Grid* style seeds)
**Keywords**: carbon, timing screen, telemetry, precise, calm, dense, live
**Tone**: technical, trustworthy, quietly sporty, NOT neon, NOT gamer RGB, NOT marketing page
**Feel**: the timing monitors on an F1 pit wall: black glass, white monospaced numbers, one red stripe, purple for the fastest lap.

**Interaction Tier**: L1 refined static (no scroll-reveal; data must be visible the moment it arrives)
**Dependencies**: CSS only + plain JavaScript. No CDN, no web fonts, no images: the server's CSP is
`default-src 'self'` and the page is one self-contained file.

## 2. Color Palette & Roles

```css
:root {
  color-scheme: dark;

  /* Backgrounds */
  --bg: #0b0c0e;                 /* page */
  --surface: #131417;            /* cards */
  --surface-alt: #1b1d21;        /* insets: status pill, caddy box, tooltip base */
  --surface-hover: #24272c;      /* hovered rows, bar tracks, chips */

  /* Borders */
  --border: #26292e;             /* card + table lines */
  --border-hover: #34383f;       /* hovered cards, strong dividers, chart baseline */
  --grid: #202328;               /* chart gridlines: quieter than borders */

  /* Text */
  --text: #eceef1;               /* values, names */
  --text-secondary: #9aa0a8;     /* labels (dt), section headings */
  --text-tertiary: #6b7178;      /* hints, column headers, axis labels */

  /* Accent: brand only, never data */
  --accent: #e10600;             /* race red: top stripe, section ticks, primary KPI */
  --accent-hover: #ff2a1f;

  /* Data */
  --series-1: #3a9bf0;           /* the one data colour: chart bars, share bars, "you are here" */
  --best: #b56cff;               /* fastest lap (F1 timing purple) */

  /* Semantic: status only */
  --success: #1fbf4a;
  --warning: #f5b014;
  --error: #ef4444;

  /* RGB variants for rgba() */
  --bg-rgb: 11, 12, 14;
  --accent-rgb: 225, 6, 0;
  --series-1-rgb: 58, 155, 240;
  --error-rgb: 239, 68, 68;
}
```

**Color Rules:**
- All colours come from these variables; no hex values in component CSS. The chart SVG reads them with `getComputedStyle`.
- Red (`--accent`) marks the brand and section ticks only. It never encodes data, so it can't be confused with `--error`.
- A data series is always `--series-1`. Green / yellow / red mean healthy / degraded / down and nothing else.
- Purple appears exactly once per table: the single fastest lap.
- Text contrast on `--surface` is at least 4.5:1 for `--text-secondary`. `--text-tertiary` is used only for hints and labels, never for values.

## 3. Typography Rules

**Font Stack** (local system fonts; the CSP forbids loading Google Fonts):
```css
--font-sans: system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
--font-mono: ui-monospace, "SF Mono", "JetBrains Mono", "Cascadia Mono", Consolas, "Liberation Mono", monospace;
```

| Role | Font | Size | Weight | Line Height | Letter Spacing |
|------|------|------|--------|-------------|----------------|
| Page title (H1) | sans | 1rem (16px) | 700 | 1.3 | .01em |
| KPI value | mono | 2.125rem (34px) | 600 | 1.15 | -.02em |
| Section heading (H2) | sans | .75rem (12px), uppercase | 700 | 1.3 | .08em |
| Node name (H3) | mono | .9375rem (15px) | 700 | 1.3 | — |
| Body / dt | sans | .875rem (14px) | 400 | 1.5 | — |
| Label / column header | sans | .6875rem (11px), uppercase | 600 | 1.3 | .06em |
| Numbers / code / dd | mono | .8125rem (13px) | 400 | 1.5 | — (tabular-nums) |

**Typography Rules:**
- Every number that changes is monospaced and tabular, so columns don't jump on refresh.
- Names that come from systems (tables, accounts, IPs, hostnames) are mono; human descriptions are sans.
- Headings stay small: hierarchy comes from the red tick, uppercase and spacing, not from size.
- **NEVER use**: decorative or display fonts, serif faces, web-font `@import`s, Comic Sans, Papyrus.

**Text Decoration** (per `text-decoration-rules.md`; the style is closest to *minimal*, with no hero):
- H1: no gradient, no shadow. A red `/` divider glyph only.
- Section H2: no gradient or shadow; a 3 × 11 px red tick before the text (the "small section heading" rule).
- Body, values: no decoration.

## 4. Component Stylings

### Cards
```css
.card { background: linear-gradient(180deg, var(--surface), rgba(var(--bg-rgb), .6)); border: 1px solid var(--border);
        border-radius: 12px; padding: 18px 20px; transition: border-color .2s; }
.card:hover { border-color: var(--border-hover); }                    /* highlight, never lift */
.card:focus-within { border-color: var(--border-hover); }
.card-h h2::before { content: ""; display: inline-block; width: 3px; height: 11px; background: var(--accent);
                     border-radius: 2px; margin-right: 9px; }
```

### KPI tile
```css
.kpi .label { font-size: 12px; color: var(--text-secondary); font-weight: 600; }
.kpi .value { font: 600 34px/1.15 var(--font-mono); letter-spacing: -.02em; }
.kpi .hint  { font-size: 12px; color: var(--text-tertiary); }
.kpi.primary { border-color: rgba(var(--accent-rgb), .35); }           /* the one red-tinted tile */
.kpi.primary:hover { border-color: rgba(var(--accent-rgb), .6); }
```

### Navigation (top bar)
```css
.topbar { position: sticky; top: 0; z-index: 10; background: rgba(var(--bg-rgb), .8);
          backdrop-filter: blur(10px); border-bottom: 1px solid var(--border); }
.topbar::before { content: ""; display: block; height: 3px;
                  background: linear-gradient(90deg, var(--accent), rgba(var(--accent-rgb), .25) 60%, transparent); }
```
There are no links in the bar: the panel is one page. The bar holds the title, "last packet" and the status pill.

### Status pill / badge
```css
.status { display: inline-flex; align-items: center; gap: 10px; padding: 7px 14px 7px 12px; border-radius: 999px;
          background: var(--surface-alt); border: 1px solid var(--border-hover); font-weight: 600; font-size: 13px; }
.status[data-state="good"] { border-color: rgba(31, 191, 74, .45); }  /* derived from --success */
.status[data-state="warn"] { border-color: rgba(245, 176, 20, .45); }  /* derived from --warning */
.status[data-state="bad"]  { border-color: rgba(var(--error-rgb), .5); }
.dot { width: 9px; height: 9px; border-radius: 50%; background: currentColor; }
.dot.live::after { /* expanding ring, 1.8 s, see section 7 */ }
```
`.chip` (session type) is a neutral badge: `--surface-hover` background, `--text-secondary`, 6 px radius, 12 px / 600.
`.tag` ("you are here now") is the data-coloured badge: `rgba(var(--series-1-rgb), .14)` background with `--series-1` text.

### Tables
```css
th { color: var(--text-tertiary); font: 600 11px/1.3 var(--font-sans); letter-spacing: .06em; text-transform: uppercase; }
th, td { padding: 9px 10px; border-bottom: 1px solid var(--border); text-align: left; }
tbody tr:hover { background: rgba(255, 255, 255, .025); }              /* rows: background change only */
td.num { text-align: right; font: 13px var(--font-mono); font-variant-numeric: tabular-nums; }
td .sub { color: var(--text-tertiary); font-size: 12px; }              /* description under a system name */
td.empty { color: var(--text-tertiary); text-align: center; padding: 22px; }
.best { color: var(--best); font-weight: 700; }
```

### Bars (fill level / share)
```css
.bar { height: 6px; background: var(--surface-hover); border-radius: 3px; overflow: hidden; }
.bar > div { height: 100%; background: var(--series-1); transition: width .6s ease; }
.bar.warn > div { background: var(--warning); }   /* >= 75 % disk */
.bar.crit > div { background: var(--error); }     /* >= 90 % disk */
```

### Server node (load balancer)
```css
.node { border: 1px solid var(--border); border-radius: 10px; padding: 14px 16px; transition: border-color .3s, box-shadow .3s; }
.node:hover { border-color: var(--border-hover); }
.node.here { border-color: var(--series-1); background: rgba(var(--series-1-rgb), .05);
             box-shadow: inset 0 0 0 1px var(--series-1), 0 0 24px rgba(var(--series-1-rgb), .12); }
.node.down { border-color: rgba(var(--error-rgb), .5); background: rgba(var(--error-rgb), .04); }
```

### Buttons (none on the page today; use this if one is ever added)
```css
.btn { font: 600 13px var(--font-sans); padding: 10px 16px; min-height: 44px; border-radius: 8px; cursor: pointer;
       background: var(--surface-alt); color: var(--text); border: 1px solid var(--border-hover); transition: background .15s, border-color .15s; }
.btn:hover { background: var(--surface-hover); }
.btn:active { transform: translateY(1px); }
.btn:focus-visible { outline: 2px solid var(--series-1); outline-offset: 2px; }
.btn:disabled { opacity: .45; cursor: not-allowed; }
```

### Links
```css
a { color: var(--series-1); text-decoration: none; text-underline-offset: 3px; }
a:hover { text-decoration: underline; }
a:focus-visible { outline: 2px solid var(--series-1); outline-offset: 2px; border-radius: 3px; }
```

### Error banner, tooltip, code
- Error: `rgba(var(--error-rgb), .1)` background, `.55` border, red "!" disc, light-red text; shown with `display:flex`.
- Tooltip: `--surface-hover` background, `--border-hover` border, 8 px radius, shadow `0 8px 24px rgba(0,0,0,.4)`, value in bold mono.
- Inline code: mono 12 px on `--surface-hover`, 5 px radius.

## 5. Layout Principles

**Container:** max width 1440 px, centred; padding 24 px top, 28 px sides, 40 px bottom (14 px sides on mobile).

**Spacing Scale:** 4 / 8 / 12 / 14 / 18 / 20 / 24. Gap between cards and rows: 20 px. Card padding: 18 × 20 px.

**Page order (most urgent first):**
1. Top bar: title, last packet, status
2. KPI row: packets/s · DB size · connections · packets today
3. Chart (packets per minute, 30 min) | collector details
4. Load balancer: caddy-01 → web-01 / web-02
5. Latest runs
6. Where it is stored | packet types
7. Database connections
8. Footer: served by, updated, refresh interval

**Grid:**
```css
main   { display: grid; gap: 20px; }
.kpis  { display: grid; gap: 20px; grid-template-columns: repeat(auto-fit, minmax(200px, 1fr)); }
.split { display: grid; gap: 20px; grid-template-columns: minmax(0, 1.6fr) minmax(0, 1fr); }
.halves{ display: grid; gap: 20px; grid-template-columns: repeat(auto-fit, minmax(380px, 1fr)); }
.lb-flow { display: grid; gap: 20px; grid-template-columns: auto 1fr; }
```

## 6. Depth & Elevation

| Level | Treatment | Use |
|-------|-----------|-----|
| Flat | border only (`--border`) | cards, tables, nodes |
| Inset | `--surface-alt` fill + `--border-hover` | status pill, caddy-01 box |
| Highlight | inset 1 px `--series-1` ring + 24 px soft blue glow | the server that answered you |
| Floating | `0 8px 24px rgba(0,0,0,.4)` | chart tooltip only |
| Sticky | translucent `--bg` + 10 px backdrop blur | top bar |

Depth comes from borders and fills, not from shadows. A dense dashboard with drop shadows on every card looks muddy.

## 7. Animation & Interaction

**Motion Philosophy**: motion only tells you something changed; it never hides data.
**Tier**: L1

### Dependencies
None (CSS + vanilla JS).

### Entrance Animation
```css
@keyframes rise { from { opacity: 0; transform: translateY(6px); } to { opacity: 1; transform: none; } }
main > * { animation: rise .45s cubic-bezier(.2, .7, .2, 1) both; }
main > *:nth-child(2) { animation-delay: .04s; }  /* … up to ~.24s; once, on load */
```
While waiting for the first response, KPI values show a skeleton pulse (`.skeleton`).

### Scroll Behavior
None on purpose: no reveal, no parallax. The top bar is sticky.

### Live data changes
- **Number roll:** KPI values count from the old to the new value in 600 ms (`requestAnimationFrame`, ease-out).
- **Bars:** width transitions over .6 s.
- **Load balancer switch:** `.node.here` border / glow transitions over .3 s, so the move between web-01 and web-02 is visible.
- **Live dot:** expanding ring every 1.8 s while the collector or server is up; static when down.

### Hover & Focus States
```css
.card:hover, .node:hover { border-color: var(--border-hover); }
tbody tr:hover { background: rgba(255, 255, 255, .025); }
.chart-hit:hover + tooltip  /* bar hovered: tooltip with time and count; the bar brightens */
:focus-visible { outline: 2px solid var(--series-1); outline-offset: 2px; }
```
Chart bars are keyboard reachable (`tabindex="0"`, focus shows the same tooltip).

### Reduced Motion
```css
@media (prefers-reduced-motion: reduce) {
  *, *::before, *::after { animation: none !important; transition: none !important; }
}
```
In JS the number roll is skipped when `matchMedia('(prefers-reduced-motion: reduce)')` matches.

## 8. Do's and Don'ts

### Do
- Put status first: the pill in the top bar answers "is data coming in?" without scrolling.
- Show units and age next to numbers ("12 s ago", "of 48 GB").
- Explain system names in plain words underneath (table descriptions, "game PC via the Educloud VPN").
- Use the same colour for the same meaning everywhere.
- Keep every column of numbers right-aligned, mono and tabular.
- Show an explicit empty state ("Nothing yet", "Nobody right now") instead of a blank table.
- Let wide tables scroll horizontally inside their card on small screens.

### Don't
- ❌ Load anything from outside (fonts, CDNs, images): the CSP blocks it and the page breaks silently.
- ❌ Use red for data or decoration other than the brand stripe and section ticks.
- ❌ Hide data behind scroll-reveal, tabs or accordions.
- ❌ Lift cards on hover or add drop shadows to every card.
- ❌ Use gradient or glowing text.
- ❌ Use emoji as icons; use simple glyphs, CSS shapes or inline SVG.
- ❌ Hard-code hex values in component CSS or the chart: read the variables.
- ❌ Change the API calls or the order of the load-balancer requests (through the load balancer first, then both nodes).
- ❌ Insert server data with `innerHTML`; use `textContent`.

## 9. Responsive Behavior

**Breakpoints:**
| Name | Width | Key Changes |
|------|-------|-------------|
| Desktop | > 1000 px | 4 KPI tiles in a row, chart + collector side by side, storage + types side by side |
| Tablet | 600–1000 px | KPIs 2 × 2, chart above collector, caddy box above the nodes (< 800 px) |
| Mobile | < 600 px | everything one column, 14 px side padding, tables scroll horizontally |

**Touch Targets:** minimum 44 × 44 px for anything clickable (today only chart bars, which use the full column height).
**Collapsing Strategy:** grids collapse with `auto-fit` / `minmax`; the top bar wraps onto two lines; nothing is hidden.

```css
@media (max-width: 1000px) { .split { grid-template-columns: 1fr; } }
@media (max-width: 800px)  { .lb-flow { grid-template-columns: 1fr; } }
@media (max-width: 600px)  { main, .topbar .in { padding-left: 14px; padding-right: 14px; } .halves { grid-template-columns: 1fr; } }
```
