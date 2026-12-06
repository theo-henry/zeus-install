# Zeus notification bridge, version 1

This document is the contract between the Zeus app (native macOS shell, `app/Sources/Zeus/TabNotifier.swift`) and the Zeus pages that show the notification settings: the settings of the main chat and of the Zeus Editor pages of zeus-editor.
A page can use the bridge without reading the Swift code.
The app and zeus-editor ship separately: a page must work with an app that has no notification bridge.

## What the app does

When Zeus is done in a chat tab, or a question waits for an answer, the tab gets a mark in Apolix Nebula Pink (#F4ACB7):

| Case | Mark | Banner text |
| --- | --- | --- |
| Done | A dot that pops in (a small spring), then stays still | `Zeus finished` |
| A question, a permission prompt, or a terminal dialog waits for an answer | The same dot, with a slow, soft glow pulse (a 2 s cycle) until the person opens the tab | `Zeus has a question` |
| Done, and a background shell or task still runs | A hollow ring | `Zeus finished - a background task is still running` |

- When the background task ends while the tab still has its ring, the ring fills into the still dot.
  No second sound or banner comes.
- A tab that has a mark gets no second sound or banner for another done reply.
  A question after a done reply alerts again.
- The person opens the tab: the mark goes, and the banner of the tab leaves Notification Center.
- With each new mark, the app plays the sound of the settings at their volume and shows a macOS banner.
  The banner itself has no sound, so that one mark never plays two sounds; the app plays its sound also when banners are off.
  As in other Mac apps, "Play sound for notification" off in System Settings > Notifications > Zeus turns off this sound; the preview of the settings still plays.
  "Allow notifications" off there (a denied permission) also turns off this sound; before the first permission question, the sound plays.
  The title of the banner is the tab name, its icon is the Zeus app icon, and its body is the text in the table.
  A click on the banner brings Zeus to the front and selects that tab.
- With "Reduce motion" on in the Accessibility settings of macOS, the marks fade in instead of the spring, and the dot fades in over the ring instead of the fill.
  The glow of a question still pulses, because it does not move.

### When

The setting `when` decides when the mark, the sound, and the banner come:

- `"unseen"` ("Only when I'm not looking", the default): the mark shows on a tab that the person does not view (a tab that is not selected).
  The sound and the banner come only when the tab is not the one in front: another tab is selected, another window is the main window, the window is minimized or covered, or Zeus is in the background.
- `"always"`: as `"unseen"`, and the sound and the banner also come for the tab in front.

The selected tab never shows a mark.
While Zeus is in the background, its selected tab still gets the sound and the banner once; the person sees that tab when Zeus comes to the front, or when they select another tab.

## Detection

At document start, in the main frame of every Zeus page, the app sets:

```js
window.zeusApp.notify = { version: 1 }
```

The object is frozen.
A page that sets its own `window.zeusApp` keeps `notify` (the app adds it back).

Rules:

1. A page shows its Notifications settings only when `window.zeusApp?.notify?.version >= 1`.
   Outside the app, and with an older app, there is no `notify`: the page hides the Notifications entry.
2. A new version number comes only when the meaning of an existing message or event changes.
   New message types, new event types, and new fields in an event do not change it.
3. A page must ignore event types and fields that it does not know.

## Transport

- Page to app: `window.webkit.messageHandlers.zeusApp.postMessage(message)`, where `message` is a plain object with a `type` that starts with `notify-`.
  Only the main frame of a page on `127.0.0.1` or `localhost` can post; the app ignores other frames and other hosts.
  A same-origin frame (such as the editor inside the chat) relays its messages through the top page, as with the speech bridge.
- App to page: the app calls `window.zeusNotify?.onEvent?.(event)` in the page's main frame, as the speech bridge calls `window.zeusSpeech?.onEvent?.(event)`.
  The page defines `window.zeusNotify = { onEvent(event) { ... } }`.
  A same-origin frame gets the events through the top page.
- The app answers each message with a `notify-settings` event to the page that sent it.
- After each change of the settings or of the banner permission, every chat page and every page that posted a `notify-` message before gets a `notify-settings` event.
  A page posts `notify-settings` when it loads to get the state and to get the later events.

## Messages from the page

| Message | Fields | What the app does |
| --- | --- | --- |
| `notify-settings` | none | Answers with the current state |
| `notify-settings-set` | any subset of `enabled`, `when`, `sound`, `soundId`, `volume`, `banners` | Saves the valid fields, then answers; after a change, every page gets the new state |
| `notify-sound-preview` | `soundId`, `volume` | Plays that sound once at that volume, then answers |
| `notify-banner-permission-request` | none | Asks macOS for the banner permission when `banners` is on and the permission is not determined, then answers |

Details:

- `notify-settings-set` fields:
  - `enabled`: boolean; `false` turns off the marks, the sounds, and the banners, and removes the marks that show.
  - `when`: `"unseen"` or `"always"`.
  - `sound`: boolean.
  - `soundId`: one of the `sounds[].id` values of the state.
  - `volume`: an integer from 0 to 100.
  - `banners`: boolean.
- A field with a value that is not valid does not change, and the answer to the sender has an `error` field that names it.
  The other fields of the message still apply.
  A number is not a boolean, and a fraction or a number outside 0 to 100 is not a volume.
- `notify-sound-preview` plays also when the notifications or the sound are off.
  An unknown `soundId` plays the sound of the settings; a missing or invalid `volume` uses the volume of the settings; volume 0 plays nothing.
- `notify-banner-permission-request`: post it when the person turns banners on and `bannerPermission` is `"not-determined"`.
  macOS shows its permission question only once; after that, the person changes the permission in System Settings > Notifications > Zeus.
  The app asks for banners and the sound, so System Settings > Notifications > Zeus has "Play sound for notification".
  Zeus 0.1.17 and earlier asked for banners only; when the app finds that permission, it asks again with the sound, and macOS adds that setting (off) without a question.
  Those users turn it on in System Settings to hear the sound of the alerts; `macSound` tells the page when it is off.
  The app also asks by itself before its first banner, when banners are on and the permission is not determined.
  The app reads the permission again each time it comes to the front, so a change in System Settings reaches the pages.

## The `notify-settings` event

```js
{
  type: "notify-settings",
  settings: {
    enabled: true,
    when: "unseen" | "always",
    sound: true,
    soundId: "zeus-chime",
    volume: 50,              // 0 to 100
    banners: true
  },
  sounds: [
    { id: "zeus-chime", label: "Zeus chime" },
    { id: "glass", label: "Glass" },
    { id: "tink", label: "Tink" },
    { id: "pop", label: "Pop" },
    { id: "purr", label: "Purr" },
    { id: "ping", label: "Ping" }
  ],
  bannerPermission: "granted" | "denied" | "not-determined",
  macSound: "on" | "off" | "none",
  error?: "Not a valid value: volume."   // only to the sender of a notify-settings-set with a value that is not valid
}
```

- The values above are the defaults of a new user: on, sound on, the Zeus chime at volume 50, banners on, only when not looking.
- `sounds` lists the Zeus chime (a soft two-note chime in the app bundle, under 0.5 s) and the soft sounds of macOS that this Mac has, in this order.
  Show them in this order, with their `label`.
- When `bannerPermission` is `"denied"`, banners do not show even with `banners: true`; tell the person to allow them in System Settings.
- `macSound` is "Play sound for notification" in System Settings > Notifications > Zeus: `"none"` while the banner permission is not granted or macOS shows no sound setting for Zeus.
  When it is `"off"`, the alerts play no sound even with `sound: true`; tell the person to turn it on in System Settings > Notifications > Zeus.
  It is also `"none"` when `bannerPermission` is `"denied"`, and then the alerts play no sound too.
  An older app sends no `macSound`: read a missing value as `"none"`.

Typical session of the Notifications settings:

```text
page -> app   {type: "notify-settings"}
app  -> page  {type: "notify-settings", settings: {...}, sounds: [...], bannerPermission: "not-determined"}
page -> app   {type: "notify-sound-preview", soundId: "glass", volume: 30}
app  -> page  {type: "notify-settings", ...}                   (the sound plays once)
page -> app   {type: "notify-settings-set", soundId: "glass", volume: 30}
app  -> every page  {type: "notify-settings", settings: {..., soundId: "glass", volume: 30}, ...}
page -> app   {type: "notify-banner-permission-request"}
app  -> every page  {type: "notify-settings", ..., bannerPermission: "granted"}   (after the person answers macOS)
```

## Storage

The app keeps the settings in its user defaults (`notifyEnabled`, `notifyWhen`, `notifySound`, `notifySoundID`, `notifyVolume`, `notifyBanners`).
A missing or damaged value has its default.
A saved sound that this Mac does not have is the Zeus chime.

## Activity events (app internal)

The marks come from a script that the app adds to the chat page and to the Zeus Editor frame of its wireframe panel (`app/Sources/Zeus/TabActivity.swift`).
It reads the live events that the pages already get, and posts `{type: "tab-activity", kind: "done" | "question" | "background-ended", background?: true}`.
A chat turn is done with `background: true` when Claude Code's status (the `status` of the launcher event) is `"shell"`; the status going from `"shell"` to `"idle"` is `background-ended`.
Pages do not post these messages.
