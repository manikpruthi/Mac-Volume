# Design plan

A menu bar mixer and a nonactivating volume indicator. The output selector is the heading. A broad fader with a persistent round thumb sits above a scrolling list of active apps. Keep the device and master level stationary while the list changes.

Click the speaker to mute, drag the track or use arrow keys to adjust it. The output heading opens the device menu. The ellipsis menu holds launch at login and Quit (⌘Q). Escape dismisses the mixer. On fixed outputs without system audio access, replace unavailable controls with a short explanation and a single Settings action. Keep the native master available on writable devices. When access is granted and the list is empty, explain where new app rows come from.

Aim for the feel of a physical control. The pointer sets the value immediately. Animate the arrival of the panel and the response to a mute click, never delay the readout. Respect Reduce Motion.

## Accessibility revocation

Only an active intercepting media-key tap needs the 250 ms main-run-loop trust check. A revoked tap may stop receiving events. On loss, invalidate the timer and Mach port, remove the event source and surface the permission action without prompting again. Native outputs and listen-only diagnostics do not start this timer. The interval is a target, since a busy main thread can delay delivery.
