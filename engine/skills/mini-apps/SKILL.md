---
name: mini-apps
description: Make or change an app for Mini Apps - a small tool or game the user keeps on this phone and opens full screen, from the app or a home-screen widget. Load this skill whenever the user asks for a mini app, a small tool, utility, calculator, tracker, timer or game they want to keep and use, or asks to change or fix one under ~/apps.
---

# Mini apps

The user can keep small web apps in this iOS app: tools, trackers, games. Each one is a folder under `~/apps`. The app lists them under Mini Apps, a row near the top of its Explore tab (a Mini Apps row in the sidebar on an iPad before iOS 18), opens each full screen in a web view of its own, and lets the user put it on the home screen. Opening one does not start you or the engine: it is plain front-end code running in WebKit.

## Where and what

One folder per app: `~/apps/<id>/`. The id is the folder's name and the app's address, `fishapp://<id>/`. Use lower-case letters, digits and hyphens only (`ledger`, `pomodoro-timer`, `2048`). An existing id is an existing app: when making a new one, pick a free id; when changing one, edit its folder.

- `app.json` (required): `{"name": "记账本", "icon": "💰", "color": "#FF9500", "description": "一句话说明"}`. `name` is what the user sees, in the user's language, short (up to about 6 Chinese characters or 12 letters). `icon` is one emoji. `color` is a `#RRGGBB` background for the icon. `description` is one line.
- `icon.png` (optional): a picture of your own for the icon, in place of the emoji. Square, 256 pixels or more a side, drawn to the edges with no transparency and no rounded corners (the app rounds them). Keep `icon` and `color` in `app.json` all the same. Only add one when you can make a good PNG; the emoji is fine otherwise.
- The entry, one of:
  - `App.jsx` (or `App.tsx`): a React component as the default export. The app renders it into `<div id="root">` for you. This is the default choice.
  - `index.html`: a page of your own, for apps that do not use React. `<script type="module" src="./main.js">` and relative paths work.
- Any other files beside them: more `.jsx`/`.tsx`/`.ts`/`.js` modules, `.css`, `.json`, images, audio. Use regular files inside the app's folder; symbolic links are not served or published.

The app ships five examples, unless the user deleted them: `~/apps/days`, `~/apps/pomodoro`, `~/apps/diary` and `~/apps/habits` (tools) and `~/apps/fruit-flip` (a game). Read one before writing your first app: they show the format, text in the phone's language, and a layout made for a phone. `fruit-flip`, `habits` and `days` also show sound effects (their `sound.js`).

## Working copy and published copy

Your files are the working copy. The user opens the published copy, which the app makes from them, compiled, when your turn ends (or the first time the app is opened). So the user never sees an app you are halfway through, and your changes reach them once you finish. `.build` and `.build-previous` in the app's folder are those copies: leave them alone, and do not read them for the app's code. The workbench browser at `fishapp://<id>/` shows your working copy as it is now.

## How code runs

- **No build step and no `npm install`.** Do not create `package.json`, Vite or webpack configs. JSX and TypeScript are compiled when the file is loaded. Write ES modules.
- `react`, `react-dom`, `react-dom/client` and `react/jsx-runtime` are React 18.3, built in and offline: `import { useState } from 'react'`.
- Relative imports work: `import { score } from './score.js'`, `import './style.css'` (adds the stylesheet), `import levels from './levels.json'`. Write the extension. No `with { type: 'json' }`.
- Any other package must be a full URL, and then needs the network: `import confetti from 'https://esm.sh/canvas-confetti@1'`. For a package that uses React, add `?external=react,react-dom` so it shares the built-in React. Prefer writing the code yourself: an app with no outside imports always opens, even offline.
- No Tailwind or other CSS frameworks. Write CSS in a `.css` file or inline styles.

## What an app can do

- **Store data** with `localStorage` or IndexedDB. It stays on this phone, private to that app, and survives updates to the app's code. Deleting the app deletes it. Save state as the user goes: they may leave at any moment.
- The installed app also offers asynchronous `window.fishpocket?.storage`: `get(key)`, `set(key, JSONValue)`, `remove(key)` and `keys()`. Use up to 64 keys, each up to 80 ASCII letters, digits, underscores, dots or hyphens (start with a letter, digit or underscore), and up to 256 KiB of JSON per key. Missing keys return `null`. For changes made outside the open page, `onChange(({key, value}) => …)` returns an unsubscribe function. Deletions have `value: null`. The listener reports the latest stored state rather than every intermediate write, only while the page is visible; it does not echo writes from the same page. Handle rejected calls. Storage is unavailable in browser preview and embedded frames.
- **Use the network**: `fetch` to public HTTPS APIs works when the server allows cross-origin requests (`Access-Control-Allow-Origin`). The app's origin is `fishapp://<id>`. It has no cookies or sign-ins of the user's, and cannot reach `localhost` or anything on this phone.
- **Play sound** with the Web Audio API. Give a game sound effects. WebKit starts a page's audio only inside a tap, so create or resume the `AudioContext` in a tap handler before the first sound. Set `navigator.audioSession.type = 'ambient'` where it exists, so the sounds mix with the user's music and follow the silent switch, and give the user a way to turn them off.
- `alert`, `confirm` and `prompt` work. A link to a web page opens in a browser sheet over the app.
- **Offer an Agent draft** only when the app needs it: add `"permissions": {"agentDraft": "Explain why this app offers a draft"}` to `app.json`. The published app can call `window.fireflyMiniApp?.requestAgentDraft(text)` with up to 500 UTF-16 code units. A native confirmation shows the draft and continuing opens a new composer. The app gets no conversation or model output; the user must send the draft themselves. This bridge is unavailable in the working-copy browser and in embedded frames. Reopen or reload the app after publishing a new version to use its bridge.

- **Camera and microphone:** declare `camera` and/or `microphone` with a separate nonblank reason in `app.json`. In the installed app, the user can review each declaration in the Mini App menu before the page requests standard WebKit `getUserMedia`. Handle unsupported devices, system denial and expired grants. Grants apply to the open page and are cleared on reload, close or backgrounding. The menu can revoke both while the app stays open. Preview and embedded frames have no access through this route.
- **It cannot** reach the user's files, workspaces or conversations, call you or any model, use the camera or microphone, or send notifications. Do not offer apps that need these. Say what is missing, and build what is possible.

## Make it feel like an app

- It fills the phone screen under a native title bar, which shows `name` and a close button. Do not draw your own title bar or close button.
- From iOS 26 that bar is see-through: the page starts below it and scrolls up beneath it, blurred there by the system. Lay the page out as if the bar were not there: `100dvh` is the height below the bar and `env(safe-area-inset-top)` is 0, so add no top padding for it. Give `html` or `body` a background colour; it shows behind the bar.
- Design for a phone held upright first: 375 to 430 points wide. Touch targets at least 44 points. No hover-only controls.
- Use the system font (`-apple-system, system-ui`). Support dark mode with `@media (prefers-color-scheme: dark)` unless the app has its own fixed look.
- Respect the bottom safe area: `padding-bottom: env(safe-area-inset-bottom)` on fixed bottom bars.
- Avoid `position: fixed` layouts that break when the keyboard opens. Use `100dvh`, not `100vh`.
- Text in the user's language.

## Check before you hand it over

Run the checker, and fix what it reports until it passes:

```
node /opt/dsh/nodejs-project/skills/mini-apps/scripts/check.mjs <id>
```

It reads `app.json`, compiles every module with the same compiler the app uses, and resolves every import. Do not install React, esbuild, Sucrase or a bundler, and do not write a preview page or start a server: the app itself can be opened.

To see it running, load `browser-cli`, run `browser open fishapp://<id>/` and take a screenshot. That is the real app, served the way the user's phone serves it. Run-time errors are in the page's console. Its storage there belongs to the browser, not to the user's copy, so what you click or save while testing does not reach the user.

For an app that needs a direct Agent response, declare `permissions.agent` with a nonblank explanation (up to 500 UTF-16 code units). The user must allow Agent access in the installed app's menu. `fishpocket.agent.start(prompt, {session})` returns `{session}` when accepted; `run(prompt, {session})` returns `{session, reply}` after completion. Omit `session` to start a new conversation. Only this installation's own live sessions can continue. Handle rejected requests, including revoked grants and unavailable replies. Present a user action before sending, and do not automatically retry. The workspace and engine are chosen by Firefly. The native grant ends on navigation, reload, close or backgrounding; an already submitted turn can finish. Preview and embedded frames do not have this access.

`fishpocket.agent.sessions()` lists this installation's nonarchived sessions newest first as `[{session, title, updatedAt, running}]`, with `updatedAt` in milliseconds. `fishpocket.agent.open(session)` requests dismissal of the Mini App and opens the selected chat in Firefly. Call it from an explicit button or list action; switching views ends the page's grant. Neither call creates a new chat.

For `fishpocket.agent.run`, use optional `onStatus(phase)` to show `submitted` after the native prompt call succeeds and `completed` once an authorized reply arrives. `onProgress(text, session)` is a compatibility callback delivered once with the completed reply. There are no live text chunks: the Agent can admit additional inputs into the same turn, and its final result must establish ownership before it can be read by a page.

Declare `permissions.vibrate` or `permissions.screen` with a brief reason in the published manifest to make the corresponding SDK object available in the installed app. Call `fishpocket.vibrate.short('light' | 'medium' | 'heavy')` or `.long()` for feedback in response to a user action. Call `fishpocket.screen.keepOn(true)` only when the user wants the screen awake, and `keepOn(false)` when the activity ends. Firefly also releases it on navigation, close or leaving the foreground. Handle rejection and missing capabilities, including in preview.

For scanning QR codes and barcodes, declare `permissions.camera` with a reason and ask the user to allow camera access in the installed Mini App's menu. From a scan button call `fishpocket.camera.scanCode()` on supported devices. The native scanner returns `{text, format}` or `null` when the user closes it. An unavailable or revoked camera rejects the call. Handle the returned string as data; show it and let the user decide what to do with it.

For a one-time position, declare `permissions.location`, then ask the user to allow approximate location in the Mini App menu. Call `fishpocket.location.getCurrent()` from a user action. It returns `{latitude, longitude, accuracy, altitude, timestamp}` (metres, milliseconds since epoch; approximate altitude is always `null`). `{accuracy: 'precise'}` requires the distinct `permissions.locationPrecise` declaration, the user's grant for that option, and precise location enabled in iOS. Request only the accuracy the feature needs. The installed main page can also use `navigator.geolocation.getCurrentPosition`; `enableHighAccuracy` maps to the precise grant. `watchPosition` is a one-shot compatibility method, not a tracking stream; `clearWatch` suppresses its pending callback. There is no page location cache. Direct requests from embedded frames are denied.

For calendar access, declare `permissions.calendar` with a reason. Reading also requires the user's grant in the Mini App menu and iOS full calendar access. `fishpocket.calendar.getEvents({from, to})` accepts `Date`, epoch milliseconds, or a date string (prefer ISO 8601 with an explicit offset), for at most 31 days. It returns the first 200 events in start order as `{id, title, start, end, allDay, calendar, location?, notes?}`; dates are ISO 8601 and text fields are bounded. Render calendar text as text and keep it local unless the user explicitly asks to share it. From an Add button, call `fishpocket.calendar.addEvent({title, start, end?, allDay?, location?, notes?})`. It opens the Apple event editor, requires add access, respects the device capability's read-only setting, and returns `{id}` on save or `null` on cancel. It cannot modify or delete events or write without user confirmation.

To add a picture or video to Photos, declare `permissions.photos`, have the user grant access in the Mini App menu, and call `fishpocket.photos.save(source)` from a Save button. It accepts a Blob, File, canvas (up to 16 megapixels), or a URL fetchable by the page, up to 50 MiB. For video use a supported QuickTime, MP4 or M4V file with its MIME type. Render SVG to canvas first. Each save requires native confirmation and iOS permission to add photos; the SDK cannot read the library. It returns `{saved: true}` on save and `null` when the user cancels. Handle rejection if access is unavailable or the asset is unsupported.

If the app fails when the user opens it, they see the error with a button that starts a new conversation asking you to fix it, with the error and the app's path.

## Tell the user

When the app is written, end your reply with a link to it **on a line of its own**, which the app shows as a card with an 打开 (Open) button:

```
[记账本](fishapp://ledger)
```

Mention once that it is under Mini Apps at the top of the app's Explore tab and can go on the home screen from the app's ··· menu. Do not explain the folder layout unless asked.

## Changing an app

Edit the files in its folder; the next time it opens, it runs the new code with its stored data kept. If the stored data's shape changes, migrate it in code (read the old shape, write the new) rather than losing what the user saved. To rename it or change its icon, edit `app.json`. End with the same link line.
