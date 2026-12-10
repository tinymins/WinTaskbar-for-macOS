# Changelog

All notable changes to WinTaskbar for macOS are documented here.

## [0.0.49] - 2026-12-10

### Fixed

- When a running app has no open windows, its taskbar icon no longer shows a running indicator or an empty “No open windows” preview. Clicking the icon (or opening it from the overflow menu, Win+T, or the jump list) now opens a new window, while hidden windows and windows on other desktop Spaces remain recognized and restorable.
- Fixed resolution flickering in full-size window peek when sharing frames with taskbar thumbnails, and eliminated panel transition flicker when moving between app previews.

## [0.0.48] - 2026-12-03

### Fixed

- Clicking a notification card or an important message now opens the original message when macOS provides the open action on the banner surrounding the message.
- If the original notification has expired and multiple copies of the same app are installed, WinTaskbar switches to the only running copy. This also works when a notification uses an alternate app name, such as Codex for ChatGPT.

## [0.0.47] - 2026-12-03

### Fixed

- Fixed a crash at startup or during a taskbar refresh when two running copies of the same app provided menu bar icons with the same identifier. WinTaskbar now shows both icons separately.

## [0.0.46] - 2026-12-02

### Fixed

- Using Win+Space to switch input sources in a text field no longer also opens or closes the Start menu.

## [0.0.45] - 2026-12-02

### Added

- Open About WinTaskbar from the app menu or Settings to check seven permissions and open their System Settings pages. Input Monitoring shows “Input listening available” when WinTaskbar can listen for shortcuts, including through Accessibility.

### Changed

- The Important messages panel shows the message count, loads rows as you scroll, and remembers which display you drag it to.
- Taskbar and Alt+Tab previews use smaller cached thumbnails. Full-size previews still request the original resolution, and failed captures are retried less often.

### Fixed

- Shortcut recording and keyboard identification stop capturing keys when you switch to another app.
- Mouse Enhancement only intercepts events needed by the enabled features. If macOS repeatedly times out the event handler, WinTaskbar restores normal scrolling. Use Refresh in Mouse Enhancement settings to try again.

## [0.0.44] - 2026-11-24

### Fixed

- Fix Alt+Tab recent-use ordering for apps such as iTerm2. If macOS cannot report the focused window and the foreground app has exactly one eligible visible window, WinTaskbar records that window as recently used.

## [0.0.43] - 2026-11-24

### Fixed

- Keep custom keyboard mappings after a restart, even if Karabiner-Elements is still starting or an external keyboard is unplugged.
- Refresh the input source list in the taskbar tray and Win+Space picker when input sources are added or removed in macOS, even while WinTaskbar is in the background.

## [0.0.42] - 2026-11-20

### Fixed

- Press the Windows key repeatedly to open and close the Start menu, even while it is animating.
- Type to search as soon as the Start menu opens, whether the search field is at the top or bottom.
- Closing the Start menu with the Windows key or Esc returns keyboard focus to the previous app’s text field, even when the Important messages panel is visible.

## [0.0.41] - 2026-11-17

### Added

- Enable Windows-style middle-click auto-scroll by default when Mouse Enhancement is on. Click the wheel once, release it, and move the pointer to scroll. Moving farther from the origin scrolls faster. Click again or press Esc to stop.
- Show a Windows-style origin marker and directional cursor during auto-scroll. Scroll the original window while the pointer moves freely.

### Changed

- Smooth scrolling now supports ToDesk mouse wheels and preserves their scroll direction.
- Reset wheel acceleration when a flick has finished scrolling, and fold the final line into the preceding frame for a smoother stop.
- Move window discovery off the main thread and reuse notification message layouts to reduce repeated work.

## [0.0.40] - 2026-11-12

### Fixed

- Close taskbar window previews when clicking elsewhere, typing, or switching applications, whether opened by hovering or clicking an app icon.
- Cancel delayed preview opening and switching when dismissed, preventing previews from reappearing.

## [0.0.39] - 2026-11-12

### Fixed

- Fix freezing while dragging notification settings sliders, and prevent numeric fields in notification settings and rule editors from changing unfinished input. Apply current numeric input before Preview or Save.
- Preserve Alt-Tab recent-window ordering when switching native window tabs, and refresh window classification when the focused or main window changes.
- Give the Start menu power button a square hover and click area with even margins.

### Changed

- Start quick wheel flicks at 1× and add 0.25× per consecutive flick, keeping the multiplier constant within each flick and resetting after a 0.8-second pause or direction change. The speed control now sets the fast scrolling multiplier limit.

## [0.0.38] - 2026-10-29

### Fixed

- Fix excessive scrolling caused by smooth scrolling frames reusing the original wheel delta.

### Changed

- Use one native line as the baseline for slow wheel input. Preserve the system's accelerated distance during fast scrolling before applying the fast scrolling multiplier.
- Remove the minimum scroll step setting and clarify that the speed control is a fast scrolling multiplier. Keep the scroll response control.

## [0.0.37] - 2026-10-28

### Added

- Add a dedicated Mouse Enhancement settings page with its own switch, disabled by default and independent of the taskbar.
- Add smooth wheel scrolling with gradual acceleration and deceleration, adjustable minimum step, speed, and response, two-decimal input fields, and a reset to defaults.
- Add vertical and horizontal scrolling reversal, preventing double reversal on axes already reversed by Karabiner-Elements.
- Add per-application exclusions and temporary pause. Preserve trackpad and continuous scrolling, and pass recognized ToDesk and Screen Sharing input through without smoothing or reversal.

### Fixed

- Remove the delay when opening Mouse Enhancement settings caused by densely spaced slider tick marks, while retaining two-decimal adjustment precision.

### Usage notes

- Mouse enhancement requires Accessibility permission. Avoid having another scrolling enhancer process the same input at the same time.
- Some remote-control tools hide their input source. If scrolling changes while this Mac is remotely controlled, temporarily pause mouse enhancement.

## [0.0.36] - 2026-10-14

### Added

- Show real Bluetooth power and connection status, list paired devices, and connect or disconnect devices from quick settings.
- Use the same split control as Wi-Fi: the left side toggles Bluetooth power and the right arrow opens the device list. Show permission, pending-operation, timeout, and error states.

### Performance

- Share window captures and fresh frames between taskbar previews, Peek, and Alt-Tab to avoid duplicate capture work.
- Target a 40 fps taskbar-preview refresh cadence, accounting for capture time and preventing overlapping refreshes.

### Fixed

- Reject web addresses when collecting recent local documents instead of relying on system-dependent URL-to-file-path conversion.

### Usage notes

- Bluetooth access requires permission. Pair new devices in System Settings; some devices and audio connections still require system controls.

## [0.0.35] - 2026-10-12

### Fixed

- Show notification screen-edge glow on every connected display and close all glow windows together when the effect ends or is suspended.
- Limit the effect-duration slider for glow, center text, and large text to 0.50–5.00 seconds with 0.01-second steps and two decimal places. Allow longer durations through the input field without the previous one-hour cap.
- Replace the glow flash-count stepper with a slider from 1 to 5 in steps of 1 and an input field for larger positive integers, removing the previous 20-flash cap.

## [0.0.34] - 2026-10-10

### Fixed

- Complete Simplified Chinese translations across Settings, onboarding, taskbar and Start menus, quick settings, keyboard layouts, shortcut editing, Run, clipboard history, and calendar controls.
- Localize option values, shortcut actions and conflicts, alert sound names, dynamic status messages, application menus, and confirmation dialogs while preserving stored configuration values and user-provided names.

## [0.0.33] - 2026-10-10

### Added

- Add a full-screen glow flash count of 1–20 within the total effect duration, defaulting existing configurations to 2 flashes. Preserve one gentle pulse when the system's Reduce Motion setting is enabled.

### Changed

- Group shared notification output settings by type below trigger rules, and show the effective inherited parameters when a rule has no custom settings for that output.
- Start all shared output sections collapsed, make the entire section header clickable with hover and pressed feedback, and place rule output and customization switches together with custom parameters shown when needed.

### Fixed

- Retain Alt-Tab thumbnails for all live windows, including minimized windows and windows on other desktops, instead of evicting them when many windows are open; remove entries only after their windows close.
- Always dismiss the Start menu when opening Settings from it, including when the Settings window is already open.

## [0.0.32] - 2026-10-08

### Added

- Add a Taskbar setting to control whether clicking the focused application's taskbar icon minimizes its window. The option is enabled by default; disabling it keeps the focused window open when its icon is clicked.

### Fixed

- Restore the status lines beneath taskbar app icons in Mac highlight style, including running, active, and attention indicators. Keep the lines visible independently of the icon's press animation while preserving their drag animations.

## [0.0.31] - 2026-09-30

### Added

- Add ordered desktop notification rules matching application names and message regular expressions, with a fixed fallback for unmatched messages.
- Add combinable notification cards, center text, large text, screen-edge glow, countdowns, sound or speech, and an important-message list, with shared defaults, per-rule styling, and cooldowns.
- Add draggable alert positions, adjustable text-alert width limits and important-message list sizing, plus newest-first important messages with timestamps and individual dismiss controls.
- Open alerts through the original notification action when available, falling back to the source application; allow rules to hide system banners without deleting messages from Notification Center.
- Add automatic taskbar hiding in fullscreen and per-application options for complete hiding and shortcut suspension; separate Taskbar, System Tray, and Fullscreen & Apps settings into dedicated pages.

### Fixed

- Base Alt-Tab ordering on actual focus instead of window stacking order, skip the current window by default, and ignore background or stale focus callbacks so Chrome DevTools cannot repeatedly force a switch back to the current browser window.
- Include windows from native fullscreen Spaces and other desktops in Alt-Tab and taskbar previews while excluding inactive window records.
- Keep incomplete notification cards, neighboring notifications, and system control labels out of captured message content.
- Correct important-message hover feedback and dismiss-button visibility after scrolling and layout changes, and improve long-text display and position stability during dragging and resizing.

### Usage notes

- Notification capture requires Accessibility permission and visible macOS notification banners; Focus and other system settings may prevent capture. Alerts and important messages remain in memory only and are cleared on exit.

## [0.0.30] - 2026-09-23

### Added

- Add a dedicated Input Adaptation settings page for Windows keyboard behavior, connected-keyboard identification, and external mouse scrolling.
- Add a per-device external mouse option that keeps trackpads using macOS Natural scrolling while applying standard vertical-wheel direction through Karabiner-Elements.
- Allow the logical Windows key to use Control, Command, or Option, and show the physical keys that produce the selected Alt-Tab modifier on each connected keyboard.

### Fixed

- Remember external keyboard mappings across USB disconnects, reconnects, and port changes by migrating legacy location-based profiles to stable device identities.
- Preserve each keyboard's effective modifier layout when changing the logical Windows key, and migrate Alt-Tab to follow the recorded Alt key without overwriting later manual choices.
- Keep cold-start taskbar window previews in appearance order instead of reversing newly discovered windows.
- Improve activation of mirrored macOS status items by resolving their live native windows, delivering a native click, and restoring the pointer after event delivery.

## [0.0.29] - 2026-09-22

### Added

- Add a Karabiner-Elements-backed Windows keyboard mode that maps the built-in keyboard's modifier keys to Windows-style Ctrl, Win, and Alt roles while preserving Terminal shortcuts.
- Back up conflicting Karabiner mappings before enabling Windows keyboard mode and restore the previous configuration when the mode is disabled.

### Performance

- Reuse cached Alt-Tab thumbnails and window capabilities, refreshing only missing data and newly created windows.

### Fixed

- Exclude macOS system dialogs, floating utility windows, and other non-switchable surfaces from Alt-Tab while retaining standard application windows and dialogs.
- Keep Alt-Tab open while a Karabiner-remapped physical modifier remains held, preventing the switcher from immediately closing in Windows keyboard mode and Windows App sessions.

## [0.0.28] - 2026-09-20

### Added

- Add first-run onboarding with independent Taskbar and AllTab choices, leaving both features disabled until selected.
- Add a taskbar setting that hides running applications without open windows.
- Add keyboard selection and confirmation while searching the Start menu.

### Performance

- Commit quick Alt-Tab switches before presenting the overlay, while keeping longer switch sessions responsive with cached thumbnails and background refreshes.
- Use the system compositor's live material for the Alt-Tab backdrop instead of capturing and blurring screen snapshots.

### Fixed

- Prevent repeated Alt-Tab presentations from progressively blurring their own backdrop, and adapt the live material, window cards, titles, controls, borders, and placeholders to Light and Dark appearances.
- Balance Alt-Tab rows by visual width, fit smaller window sets to their content, and keep dense layouts within the available taskbar work area.
- Track physical modifier release reliably and activate WinTaskbar-owned windows on the main thread.
- Ignore stale Dock work-area state when reserving taskbar space.

## [0.0.27] - 2026-09-20

### Added

- Add a fast Windows 11-style minimize and restore transition when clicking a focused single-window app on the taskbar.
- Add a setting that automatically disables the custom minimize transition during active macOS Screen Sharing or Remote Management sessions.

### Performance

- Skip snapshot capture and transition rendering while remotely connected, hiding and restoring the app immediately to keep remote interaction responsive.

## [0.0.26] - 2026-09-18

### Fixed

- Distinguish missing Location permission from a disconnected Wi-Fi interface: show an unknown-status question mark and an explicit location-access prompt instead of reporting the network as available.

## [0.0.25] - 2026-09-17

### Added

- Add automatic English and Chinese localization to the project website, with real taskbar hover-preview examples for ChatGPT, Finder, and Visual Studio Code.

### Performance

- Keep Alt-Tab activation observation and Accessibility queries off the main thread, update selection without rebuilding the grid, and isolate rapid switch sessions.
- Render the acrylic backdrop before presenting Alt-Tab to avoid visible material changes during opening.

### Fixed

- Reconcile taskbar space as soon as a focused-window observer attaches, so windows that are already maximized when WinTaskbar launches or when an application becomes active immediately avoid the taskbar.
- Prevent outside-click dismissal from activating a selected Alt-Tab window, and align the website taskbar and hover previews with the real application.

## [0.0.24] - 2026-09-17

### Added

- Add a Windows 11-style Alt-Tab switcher with configurable modifier keys, MRU window ordering, hold-to-cycle behavior, and mouse selection.
- Add compact hover controls for minimizing, maximizing or restoring, and closing supported windows.

### Performance

- Present cached window thumbnails and acrylic content immediately, then refresh captures and Accessibility capabilities in the background.
- Build the current switcher layout before presentation and disable opening rescaling to prevent thumbnail moire and screen flicker.

### Fixed

- Adapt thumbnail size to the window count, keep dense lists within five full rows plus an overflow title row, and use a consistently thin scrollbar.
- Center the switcher within the usable area after excluding the taskbar, including taskbars placed on either side of the screen.
- Dismiss Alt-Tab without switching windows when clicking outside it, while preserving hover highlighting, compact controls, borders, and pressed feedback.
- Respect fullscreen state and window geometry during window actions, make shortcut capture exclusive, invoke Mission Control directly, and close Start when opening Settings.

## [0.0.23] - 2026-09-07

### Fixed

- Match window previews, activation, and close actions by stable window identity, preventing duplicate previews and avoiding ambiguous same-title or overlapping window actions.
- Refresh window thumbnails and Aero Peek continuously while previews are open so live content, movement, and resizing stay in sync.

## [0.0.22] - 2026-09-03

### Performance

- Capture mirrored tray icons only while visible, share capture work, and adapt refresh frequency to changing content.
- Reuse unchanged tray frames and batch Accessibility reads to reduce image processing and status-item discovery overhead.
- Isolate clock updates from the taskbar, cache date formatting and text measurements, and build clock tooltips only when needed.
- Batch Dock badge queries by process ID and reuse the shared running-app list to reduce subprocess and application lookup overhead.
- Observe system status changes with a slower fallback refresh, and enable global pointer monitoring only while needed.

### Fixed

- Stop calendar work while its flyout is closed and pause date/time previews while the settings window is hidden, resuming with the current time and preserving the selected page and subpage when shown again.

## [0.0.21] - 2026-09-02

### Fixed

- Remove app icon tooltips from the taskbar so they no longer overlap window thumbnail previews, while preserving app accessibility labels.

## [0.0.20] - 2026-09-01

### Fixed

- Keep each app's window previews in first-seen order when WindowServer stacking changes, append newly discovered windows to the end, and remove IDs only after their windows close.

## [0.0.19] - 2026-08-31

### Fixed

- Keep a window preview group open after closing one of its windows, immediately remove and animate the closed thumbnail out of the group, and dismiss the preview only after its final window closes.
- Preserve the current thumbnail when macOS rejects the close request, and animate same-app preview resizing without reintroducing flashes during unchanged updates.

## [0.0.18] - 2026-08-31

### Fixed

- Keep taskbar and tray hover tooltips visible while WinTaskbar is inactive, including battery and mirrored status-item titles.
- Render single-line and multiline clock tooltips above the Fluent material layer with consistent text, padding, border, and appearance.
- Anchor tooltips to the taskbar's outer edge with the standard 8pt gap on every taskbar side, preventing the clock tooltip from overlapping the taskbar.
- Use the same tooltip surface and placement for Start, taskbar apps, overflow controls, system tray items, and the clock while preserving their accessibility labels.

## [0.0.17] - 2026-08-28

### Added

- Recreate the Windows 11 clock and calendar flyout with animated navigation, Chinese lunar dates, holidays, system events, and a Fluent-style event editor.
- Add Windows 11-style quick settings and input source panels with paged detail views for audio, battery, accessibility, and related controls.
- Add configurable Windows shortcut bindings, the Win+X quick-link suite, a standalone paged settings window, and Windows-style clock and date formatting options.
- Mirror third-party macOS status items into the taskbar tray with persistent overflow organization, draggable system items, and Windows-style hover titles.
- Add Windows-style taskbar auto-hide, Show Desktop strip behavior, and an expanded empty-area context menu.

### Fixed

- Stabilize window preview animation, sizing, click pinning, and Aero Peek switching while reducing unnecessary thumbnail and panel work.
- Refresh external status items incrementally off the main thread, forward composite item clicks reliably, and support wide labels without app-specific handling.
- Preserve attention indicators while auto-hidden, unmute audio when adjusting volume, retain terminal menu entries, and align Windows input-source switching behavior.

## [0.0.16] - 2026-08-26

### Fixed

- Match the app jump list's taskbar margin to the Windows-aligned 8pt spacing shared by the Start menu on every taskbar edge.

## [0.0.15] - 2026-08-26

### Fixed

- Isolate live drag position updates to the dragged icon overlay instead of recomputing the entire taskbar on every pointer event.
- Load window preview snapshots only when the target app's hover preview activates, removing synchronous Accessibility queries from app icon rendering.
- Preserve existing app icon views and cache their images during reorder layout changes, eliminating the full-row flash while dragging.
- Animate the dragged icon into its final taskbar slot before restoring its background and running indicator on release.

## [0.0.14] - 2026-08-26

### Added

- Animate the Start menu along the taskbar edge with Windows-style directional entrance, exit, easing, and subtle opacity transitions.
- Replace the native macOS Start button context menu with a Windows-style flyout and retained Power submenu.

### Fixed

- Anchor the Start menu and Start button context menu to the same taskbar corner with Windows-style screen and taskbar spacing.
- Wait for the Windows-default 400ms stable hover before showing the first app thumbnail preview, while preserving the shorter cross-app switch delay.
- Cancel pending thumbnail previews when the pointer leaves early and close all preview surfaces before opening the Start menu.

## [0.0.13] - 2026-08-26

### Fixed

- Reorder taskbar app icons live while dragging, with Fluent-style animated avoidance instead of a full taskbar refresh.
- Fade the dragged icon background and shrink its running indicator while keeping the icon attached to the pointer.
- Trigger avoidance when the dragged icon center crosses the target icon center, independent of where the icon was grabbed.
- Lock taskbar icon dragging to the taskbar axis so icons cannot be pulled away from the bar.

## [0.0.12] - 2026-08-26

### Fixed

- Restore the Quit action for running apps in Windows-style jump lists while keeping window Close actions separate.
- Keep newly pinned running apps in their current taskbar positions instead of immediately regrouping them.
- Retain pinned app icons after exit and let only unpinned exiting apps collapse the remaining taskbar items to the left.

## [0.0.11] - 2026-08-26

### Added

- Add Windows-style app jump lists positioned above their taskbar icons, with app, pin, shortcut, Finder, and close actions.
- Restore Recent project tracking from the original Demo behavior and show captured items at the top of app jump lists.

### Fixed

- Restore the original standalone shortcut management window instead of the incomplete replacement dialog.

## [0.0.10] - 2026-08-26

### Fixed

- Release app icon press feedback before performing window activation or minimization work.
- Keep multi-window app clicks visual-only while restoring, minimizing, or focusing an app with exactly one window according to its current state.
- Lengthen cross-app preview panel movement and resizing to make the acceleration and deceleration easier to perceive.

## [0.0.9] - 2026-08-26

### Fixed

- Smooth cross-app preview panel movement and resizing with a Fluent-style acceleration and deceleration curve.

## [0.0.8] - 2026-08-26

### Fixed

- Keep the first window preview immediate while requiring a short stable hover before switching an already visible preview to another app.
- Cancel stale preview switch tasks during fast taskbar pointer movement so only the final hovered app animates into place.

## [0.0.7] - 2026-08-26

### Fixed

- Keep the active window preview open when its taskbar app icon is clicked.
- Match the Start button's pressed scale, background, and release animation on taskbar app icons.

## [0.0.6] - 2026-08-26

### Fixed

- Delay the first Aero Peek activation by 300ms to prevent flashes when the pointer only passes over a window preview.
- Switch Aero Peek immediately between window previews after it has activated for the current hover session.

## [0.0.5] - 2026-08-26

### Fixed

- Reapply the saved system Dock hiding preference whenever WinTaskbar launches.
- Restore the system Dock on exit without clearing the preference used by the next launch.

## [0.0.4] - 2026-08-26

### Added

- Add an Exit action beside the system Dock control with a centered confirmation dialog.

### Fixed

- Reuse one animated window preview panel when moving between taskbar apps, preventing overlapping previews while smoothly adapting its position and size.
- Restore the system Dock when WinTaskbar exits after hiding it.

## [0.0.3] - 2026-08-25

### Fixed

- Show window previews immediately when hovering over a taskbar app while retaining a short dismissal delay.
- Match Windows preview thumbnail proportions and refine preview panel styling.

[0.0.48]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.47...v0.0.48
[0.0.47]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.46...v0.0.47
[0.0.44]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.43...v0.0.44
[0.0.20]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.19...v0.0.20
[0.0.19]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.18...v0.0.19
[0.0.18]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.17...v0.0.18
[0.0.14]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.13...v0.0.14
[0.0.13]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.12...v0.0.13
[0.0.12]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.11...v0.0.12
[0.0.11]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.10...v0.0.11
[0.0.10]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.9...v0.0.10
[0.0.9]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.8...v0.0.9
[0.0.8]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.7...v0.0.8
[0.0.7]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.6...v0.0.7
[0.0.6]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.5...v0.0.6
[0.0.5]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.4...v0.0.5
[0.0.4]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.3...v0.0.4
[0.0.3]: https://github.com/tinymins/WinTaskbar-for-macOS/compare/v0.0.2...v0.0.3
