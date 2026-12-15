# MacTool Palladium — Design System

## Summary
MacTool is a macOS menu-bar utility platform with a unified plugin system. Palladium is a calm, precise, native-feeling design language: system-blue primary actions, dense-but-breathing desktop layouts, master–detail split views, and floating glass panels for ephemeral tasks. Every surface (host settings, plugin management, command palette, vault, review editor) shares the same tokens, controls, and voice. Light and dark variants are first-class; layouts must survive narrow windows by stacking panes.

## Colors
| Token | Light | Dark | Use |
|---|---|---|---|
| primary | #0071E3 | #0A84FF | Primary buttons, selection, focus rings |
| primary-hover | #0060C9 | #409CFF | Hover on primary |
| background | #F5F5F7 | #1C1C1E | Window background |
| surface | #FFFFFF | #2C2C2E | Cards, panes, list rows |
| surface-sunken | #F5F5F7 | #232325 | Notes blocks, result boxes |
| text-primary | #1D1D1F | #F5F5F7 | Headings, body |
| text-secondary | #6E6E73 | #A1A1A6 | Captions, hints, meta labels |
| border | #E3E3E8 | #48484A | Card borders, dividers |
| border-strong | #D2D2D7 | #5A5A5E | Tab underlines, input borders |
| success | #248A3D | #30D158 | Unlocked/running states |
| success-bg | #D6F2DD | #14401F | Success badges |
| warning | #B25E00 | #FFB84D | Degraded sync, update notices |
| warning-bg | #FFF4D6 | #3D3512 | Warning badges/banners |
| danger | #D92D20 | #FF6961 | Destructive actions and errors |
| danger-bg | #FDECEC | #3A1717 | Error banners |
| info-bg | #EEF2FF | #26264A | Tags, info badges |

Rules: primary blue reserved for the one main action per view; danger text only on destructive controls; status is never conveyed by color alone (always icon + text).

## Typography
- Display (window titles): SF Pro Semibold 20px/24px
- Title (pane headers): SF Pro Semibold 15px/20px
- Body: SF Pro Regular 13px/18px
- Caption/Hint: SF Pro Regular 12px/16px, text-secondary
- Mono: SF Mono 12px/16px for IDs, keys, fingerprints, endpoints, paths
Sentence case labels; Chinese UI strings follow the same scale. Numbers in tables use tabular figures where available.

## Shape, spacing, elevation
- Corner radius: controls 8px, cards/panes 12px, badges pill (999px), floating panels 14px.
- Spacing: 4pt grid — 8/12/16/20/24; card padding 14–16px; row gaps 6–10px.
- Borders 1px (border token) instead of shadows on flat surfaces; floating panels (command palette, quick search, pin popover) use soft shadow + slight translucency.
- macOS window chrome: traffic-light buttons top-left, toolbar height ~52px, sidebar width 240–260px.

## Components
- Buttons: primary (blue fill), secondary (surface + border), danger (red text/border), destructive confirm turns solid red with label “再次点击确认…” on second click and disables during execution.
- Toggles/switches for enable state; checkboxes inline with label on same row.
- State badges: pill with dot + text — 已解锁 (success), 已锁定 (danger tint), 未初始化/待审阅 (warning), 运行中 (green dot + caption).
- Tabs: underline-less segmented tab bar with active pill/surface; aria-selected synced; keyboard roving tabindex.
- Sidebar rows: SF Symbol icon + name + right-aligned status caption or badge (has-update, running).
- Hotkey recorder: keyboard-key chips (⌥⌘P) in a bordered field; click to record, × to clear, ↩ restore default.
- Master–detail: selectable list cards (title, subtitle meta, tag pills) with 2px primary focus/selection ring; detail pane with definition-grid meta, notes block, field rows.
- Data tables: sticky header, bordered cells, mono for IDs, horizontally scrollable on narrow widths.
- Forms: labeled stacked fields, inline-check rows, validation errors inline in a result box + status line (error tone).
- Banners/notices: tinted surface with icon, title, detail expander, dismiss; pending-approval banner uses warning tint.
- Empty/locked states: centered icon, title, one primary action (Touch ID 解锁).
- Skeleton of every window: toolbar → status line → content → footer hints (keyboard shortcuts).

## Interaction principles
- Keyboard-first: ⌘K palette, ⌥⌘P vault, ⌥⇧P quick search, ↑↓↵ navigation, visible focus rings in primary blue.
- Destructive actions always two-step confirm in-page; async actions disable their trigger and ignore duplicates.
- Async results never overwrite a success message with a follow-up refresh error.
- Reduced-motion respected; transitions 150ms ease-out max.
