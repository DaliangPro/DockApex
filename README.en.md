# DockApex

**No matter how many apps you have, one Dock holds them all.**

![DockApex: an open folder panel above the bar](docs/images/hero.png)

[中文](README.md)

The interface is in Chinese; quoted labels below are translations.

DockApex is a bar that replaces the macOS Dock. Its look, sizing and feel are calibrated against the system Dock, and it adds iPhone-style folders: put apps of one kind into a single slot, so one spot holds several apps, one click away.

## Why

The macOS Dock can't group apps into folders. As you install more apps, the Dock either keeps growing and its icons keep shrinking, or you take apps out of it and dig through Launchpad whenever you need them. DockApex lets the Dock hold everything while keeping the look and habits you already have.

## A look at the bar

![The whole bar](docs/images/bar.png)

The bar has three sections separated by dividers: on the left, pinned apps and folders, each folder icon showing thumbnails of its apps; in the middle, running apps that aren't pinned and recent apps; on the right, minimized windows, file and folder items, and the Trash. A dot under an icon means the app is running. Icon size, spacing and the floating glass backdrop are calibrated against the system Dock, and icons shrink automatically when there are many of them.

## Features

### iPhone-style folders

- **Create**: drag an app onto the center of another app and slow down (a fast pass doesn't count). The target grows a folder backdrop and shows “Release to create a group”; release and the folder is made and opens right away. New folders are named “New group” (新分组). Dropping near an icon's edge reorders instead.
- **Add**: drag an app onto the center of a folder (“Release to add to the group”). While a folder panel is open, you can also drag an app from the bar straight into the panel and drop it where you want. Dragging an .app from Finder works the same way. Drag one folder onto another and they merge, keeping the target's name. An app can be in only one folder.
- **Open**: click a folder and a panel unfolds beside it (above it when the bar is at the bottom), with a small arrow pointing at the folder, three apps per row, scrolling when it doesn't fit. Clicking a running app switches to it and closes the panel; an app that isn't running bounces in the panel, and the panel closes once it launches (or after three bounces).
- **Close**: press Esc, click outside the panel, click the folder again, or switch to another app.
- **Organize**: drag to reorder inside the panel. Drag an app out of the panel: onto a gap in the bar to take it out of the folder and pin it there; onto the center of another app to make a new folder with it; anywhere off the bar and it springs back. “Remove group” (移除分组) in a member's right-click menu takes that app out of the folder and back onto the bar.
- **Right-click an app in a folder**: its menu opens up right above that icon; the rows above move up while the icon and everything below stay put. Right-click it again, click elsewhere or press Esc to close the menu.
- **Right-click a folder**: Open; “Edit / Rename group…”, which opens the Groups page in settings; “Ungroup”, which puts the members back where the folder was, in order.
- **Remove a folder**: drag the folder icon off the bar and confirm; the folder and its apps leave the bar (the apps aren't uninstalled, and “Undo layout change” brings them back).
- **Manage folders**: the Groups (分组) page in settings lists every folder. Open one to rename it, drag to reorder, add apps with the plus button or by dragging an .app from Finder, remove an app with the minus button that appears on hover, or ungroup it. Apps that can't be found are marked as moved or missing. The plus button below the list makes a new folder.
- **No duplicates**: when an app inside a folder is running, the folder shows a running dot instead of adding another icon to the bar. A folder's badge is the sum of its apps' unread counts.

### Look and feedback

- Magnification on hover, name labels, running indicators, launch bounce and unread badges, just like the system Dock.
- Icons darken when pressed, as in the native Dock; when an app can't be found, its icon shows the native Dock's gray question mark.
- When an app draws its Dock icon with its own Dock tile plug-in (for example after you change its icon inside the app), the bar shows that icon too.
- Size, magnification (and its size), running indicators, launch animation and whether windows minimize into the application icon follow the options in System Settings › Desktop & Dock: change them there and the bar follows. While you drag the Size slider the bar's icons follow; after you let go the slider jumps back to a smaller position, because DockApex uses the hidden system Dock to aim minimized windows at the bar. You can also use the Size and Hover Magnification sliders on the Dock page of DockApex's settings, or drag a divider on the bar to resize it.

### Clicks and menus

- **Click an app**: opens it if it isn't running, switches to it if it is; if all its windows are minimized, one of them is restored.
- **Modifier clicks**: ⌘-click shows the item in Finder (file and folder items too); ⌥-click the current app to hide it, or another app to switch to it and hide the previous one; ⌘⌥-click switches to the app and hides all others.
- **Open a menu**: right-click, Control-click, or press and hold for about half a second. With the bar at the bottom, menus grow straight out of the bar's glass as one piece, and slide over when you right-click another icon. Submenus unfold beside the item when the pointer rests on it. Keep holding, drag onto a menu item and release to choose it; arrow keys, Return and Esc work too.
- **An app's right-click menu**: its current windows (◆ marks minimized ones, ✓ the current one), Keep in bar or Remove from bar, Open at Login, Show in Finder, Show All Windows, Hide and Quit; an app that isn't running has Open instead. Hold ⌥ to turn Hide into Hide Others and Quit into Force Quit (with a confirmation). Finder stays first and can't be removed or quit; when it sits at the end of the bar, right-clicking it also shows buttons for Desktop, Documents and Downloads beside the icon, and you can choose which folders appear on the Dock page in settings.

### Window previews

![Window previews popping up over Tabbit; both windows are minimized](docs/images/preview.png)

Rest the pointer on a running app and thumbnails of its windows pop up, minimized windows included with their real contents. Click a thumbnail to switch to that window (a minimized one is restored first), or × to close it. Works on the bar and inside folder panels.

### Drag and drop

- **Reorder and remove**: drag icons to reorder; drag one off the bar and release when it says “Release to remove from the bar” to remove it. Press Esc while dragging to cancel.
- **Apps from Finder**: drop an .app on a gap in the bar to pin it there, or on the center of an icon to make or join a folder.
- **File and folder items**: drop files or folders on an empty part of the bar to add them to the right section.
- **Open files with an app**: drop files onto an app icon (including apps inside a folder panel) to open them with that app.
- **Into a folder**: files dropped on a folder item are moved when they're on the same disk and copied across disks (USB drives, network volumes and so on); hold ⌥ to always copy or ⌘ to always move.
- **Into the Trash**: drop files on the Trash to move them there.
- **Drop zone**: hold a file near the bar for a moment and two targets grow above the File Shelf: “Put on the shelf” and AirDrop. Neither touches the original file. It needs the File Shelf on the bar and the bar at the bottom, and doesn't appear when you're just passing by, are over another icon, or are dragging an app.
- **Notices**: a small strip grows from the matching icon and goes away after 4 seconds. Nothing pops up in full screen or while a menu or panel is open.
  - Downloads: when a file lands in the Downloads folder, the strip shows its name and size; click to open it. You need to have used the File Shelf once.
  - Timer finished: stays up while the timer is ringing; click to stop.
  - AI finished: works with ProNotch, when its reminder style is set to “DockApex”. Turn it off on the Dock page in settings.

### Switching windows

- **⌥Tab** switches between windows, so several windows of one app are told apart; the system's ⌘Tab is unchanged. A quick press goes back to the previous window. Keep holding ⌥ to see all windows in the middle of the screen, pick with Tab, the arrow keys (⇧ goes backwards) or the pointer, and release ⌥ to switch; Esc cancels.
- Windows on every desktop are listed, most recently used first, with their desktop shown on the right. Minimized and hidden windows come last and are restored when chosen.
- Turn it off on the Dock page in settings. If another app already uses ⌥Tab, that page says so.

### Files, folders, minimized windows and the Trash

- **Folder items**: click to list the contents, sorted by date modified by default or by name, up to 500 items. Click an item to open it; right-click to open it, show it in Finder, copy it or move it to the Trash; drag an item out; “Open in Finder” at the bottom opens the folder. Click a file item to open it.
- **Minimized windows**: each minimized window gets a slot in the right section, showing the window as it looked when minimized, with a small app icon in the lower-right corner; without Screen Recording permission it's a window frame holding the app's icon. Click to restore and switch to it; right-click for Show Window and Open / Switch App. If System Settings is set to minimize windows into the application icon, they aren't shown separately, same as the system.
- **Trash**: shows whether it's empty or full; click to open it; right-click to list what's inside, drag an item out to put it back, or empty the Trash with the button beside the icon, or at the lower right of the list when there's no room there (you're always asked to confirm).

### Widgets

- **Add and arrange**: right-click an empty part of the bar and choose Add Widget (添加小组件). Each small widget is as big as an app icon; widgets that come in several sizes can be resized from their right-click menu. Drag to reorder, and drag off the bar or choose Remove from bar to remove. When the bar is on the left or right, widgets are always small.
- **In settings**: the Widgets (小组件) page shows a sample bar and every size of the selected widget side by side; click a size to use it.
- **Open**: click a widget and its panel grows out of the bar. Press Esc, click outside or click it again to close.
- **System Status**: CPU or memory, shown as a water level that turns orange above 80%. The CPU panel shows the last minute, network speed and the busiest apps; the memory panel lists every open app, highest first. Hover a row to quit that app.
- **Overview**: CPU and memory together, plus the battery in the large size.
- **File Shelf**: drop files here to keep them handy, then drag them out, AirDrop, zip or move them. New screenshots and downloads are added automatically and leave after an hour. Only file locations are stored; originals aren't touched unless you choose to move them.
- **Today**: the date plus your next two events, with a countdown from 30 minutes before and one click to join a Tencent Meeting, Feishu or Zoom call. The panel can also show reminders that are due today or overdue.
- **External Disks**: appears only while a disk is connected; shows free space and ejects disks.
- **Shortcuts**: one, two or four buttons that run your shortcuts.
- **AI Usage**: how much of your Claude, Codex, Grok and Antigravity quota is used, updated every 15 minutes. Each tool's command line must be installed and signed in; Grok's number updates only when you use its command line.
- **Quick Controls**: keep awake, dark mode, desktop icons and lock screen; the panel adds Night Shift, the screen saver and how long to stay awake.
- **Sound**: scroll over it to change the volume; the panel mutes and switches output and input devices.
- **Weather**: current conditions, with hourly and daily forecasts in the panel. Up to 6 cities; swipe to switch between them. Updated every half hour.
- **Clock**: a clock face, or the time and date; the panel shows up to 6 cities.
- **Timer**: click to start or pause; right-click for 5, 10 or 25 minutes, a custom length or a stopwatch. It stops when you quit DockApex.
- **Device Battery**: battery levels of headphones, mice, keyboards and other accessories, as reported by the system. Hidden when nothing is connected.
- **Countdown**: days left until dates that matter, up to 10, optionally repeating every year.

### Apps that are uninstalled, moved or reinstalled

- An uninstalled app leaves the bar and its folder after about 10 seconds; reinstall it within 30 minutes and it returns to its old spot or folder.
- A moved or reinstalled app is switched to its new location after about 5 seconds. If the disk it lives on isn't connected (an external drive, say), it isn't removed.

### Windows stay clear of the bar

Once the system Dock is hidden, apps that are already running assume there's no Dock at the bottom and stretch their windows all the way down. DockApex shortens filled, tiled or overlapping windows so they end outside the bar (or narrows them when the bar is on the left or right); a large window that reaches under the bar is moved instead when there's room on the other side. Small floating bars from third-party apps (such as a voice-input bar) that reach into the bar are moved out of the way. Double-clicking a title bar to zoom still toggles between the original size and filled.

None of this happens when auto-hide is on or when an app is full screen on that display. When you quit DockApex, shortened windows go back to their original size; floating bars that were moved stay where they are.

### Settings and displays

Click the four-squares icon in the menu bar to open settings, undo a layout change, change the Dock position or quit. Right-clicking an empty part of the bar shows the same menu with Add Widget on top. The settings window has four pages (Dock, Groups, Widgets, General); the main options are:

- Undo layout change: in the menu; one step only, and changing settings such as position or icon size also counts as a step
- Position: bottom, left, right
- Display: main display; all displays (one bar per display); follow the pointer (push the pointer against the edge of another display for about 0.35 seconds and the bar moves there); or a specific display (if it's disconnected, the bar falls back to the main display and returns when it's reconnected)
- Auto-hide: move the pointer to the screen edge to reveal it. The bar on a display also hides automatically while an app is full screen there
- Show recent apps: up to 3; turn it off and unpinned apps disappear from the bar when they quit
- Size and hover magnification: two sliders, and the bar follows while you drag. Size is how big icons normally are; Hover Magnification is how big an icon grows when the pointer rests on it. All the way left turns magnification off, and it also changes the Magnification setting in System Settings
- Open at login (登录时打开): start DockApex when you log in

### Keyboard and accessibility

- **Folder panels**: ← → move one item, ↑ ↓ move a row, Home / End jump to the ends; Return or Space opens; type the start of a name to jump to it; Control-Return opens the menu; Esc closes.
- **Folder item lists**: ↑ ↓ and Home / End move, Return opens, Esc closes.
- VoiceOver: icons on the bar and in panels are buttons that read out their names and badge counts, and on the bar whether the app is running.

## Privacy

- Folders, pinned order and preferences stay on your Mac. Apart from the Weather widget and the command lines that AI Usage runs, the app doesn't go online (settings only has a link that opens the GitHub page). With Weather on the bar, it asks Open-Meteo for the weather, sending a location rounded to about 10 km; when you search for a city, the name you type goes to Open-Meteo and Apple's place-name service; when you use your current location, Apple's service looks up the city name. Without the widget, no weather is fetched. With AI Usage on the bar, it runs the Claude, Codex and Antigravity command lines every 15 minutes to ask for usage and reads the Grok command line's log; the plan name also comes from Claude's command line. It doesn't read your login credentials, and results aren't saved to disk.
- The data folder also holds an activity log (recording things like the names of apps you opened or switched to and folder names; it rolls over at about 5 MB and keeps 3 files) and a daily layout backup (7 kept), all local.
- In everyday use, Screen Recording is used only for window previews, ⌥Tab and minimized-window thumbnails, and images stay in memory, never written to disk or uploaded:
  - Window previews: only while you hover, that app's windows are captured one by one as small thumbnails; each is dropped when its window closes or the app quits, and everything is cleared once there are more than 64.
  - ⌥Tab: only while you hold ⌥ and the panel is open, one image of each listed window is captured, including windows on other desktops and minimized ones; a quick press captures nothing. Each is dropped when its window closes or the app quits, and at most 64 are kept.
  - Minimized-window thumbnails: one small image is captured automatically after a window is minimized, and one for each window already minimized at launch; each is dropped when the window is restored or closed, or the app quits.
- An app's own Dock tile plug-in runs in a separate helper process that doesn't get DockApex's Accessibility or Screen Recording permissions.

## Getting started

### 1. Download and install

Requires Apple Silicon and macOS 14 or later.

Download the latest `DockApex-<version>.dmg` from [Releases](https://github.com/DaliangPro/DockApex/releases), open it, and drag “DockApex” into the Applications folder next to it.

### 2. First launch

The app isn't notarized by Apple, so macOS says it can't verify the developer the first time you open it:

1. Double-click “DockApex” in Applications and click Done in the alert.
2. Open System Settings › Privacy & Security, find the note about “DockApex” near the bottom, click Open Anyway, and confirm.

After that it opens normally. The system Dock hides itself and the bar appears on the side where the system Dock was; your pinned apps, the files and folders on the Dock's right side, the icon size and the magnification setting come along, with Finder pinned first. On first launch it adds itself to your login items so it starts when you log in.

After launch, wake or connecting a display, if the hidden system Dock isn't on the display with the bar, DockApex borrows the pointer for about 1.2 seconds to push it there.

Opening DockApex again while it's running opens the settings window. Only one copy can run at a time: another copy (such as a build from source) opened while it's running quits right away.

### 3. Grant permissions

Turn these on in System Settings › Privacy & Security. Without them, the related features simply don't work; the General page in settings shows which are allowed:

| Permission | Used for |
| --- | --- |
| Accessibility | Keeping windows clear of the bar, moving floating bars, listing and switching windows, unread badges, detecting full screen, menus |
| Screen Recording | Window previews, ⌥Tab, minimized-window thumbnails |
| Calendar, Reminders | The Today widget; asked only when needed |
| Location Services | The Weather widget, asked only when you choose to use your current location; you can pick a city instead |
| Automation › Finder | Listing and emptying the Trash; asked the first time you use it |

### 4. Quit, update and uninstall

- **Quit**: click the four-squares icon in the menu bar, or right-click an empty part of the bar, and choose Quit (退出). The system Dock is restored on quit.
- **Update**: download the new DMG, quit DockApex, then drag the new version into Applications to replace the old one. Your folders, settings and granted permissions are kept.
- **Uninstall**: quit it, then drag “DockApex” from Applications to the Trash. Folders and settings live in `~/Library/Application Support/DockApex` and preferences in `~/Library/Preferences/io.daliang.dockfolders.plist`; delete those too if you no longer need them. Remove the login item in System Settings › General › Login Items.

### Build from source

Requires Apple Silicon, macOS 14 or later, Xcode command line tools (Swift 6) and Python 3.

```bash
git clone https://github.com/DaliangPro/DockApex.git
cd DockApex
bash build.sh
open build/DockFolders.app
```

A build from source keeps folders and settings in `Data/` inside the project folder, and the app bundle records where the project folder is. Don't move or rename the project folder; if you do, run `bash build.sh` again.

To run the tests first:

```bash
swift test -c release --scratch-path build/tests --cache-path build/package-cache
```

To make an installer yourself, run `bash package.sh`; it writes `build/release/DockApex-<version>.dmg`.

## FAQ

**Where did the system Dock go?**
It's set to auto-hide (with a 1-second delay) and moved to the display the bar is on, so minimized windows still shrink toward that display. DockApex intercepts pointer movement at the screen edge so it can't be pulled out. All of this is restored when you quit DockApex.

**The app hung or crashed. How do I get my Dock back?**
When DockApex quits unexpectedly (including a crash), the recovery helper running alongside it restores the system Dock. If it hangs without quitting, force quit DockApex in Activity Monitor first, and the recovery helper takes over. If it still isn't back, open DockApex again: on launch it first restores whatever the last session left unfinished, then quit it normally. With a build from source you can also double-click `RestoreDock.command` in the project folder; it quits a running DockApex first and doesn't need the app's UI or Accessibility permission.

**Why do all my minimized windows come back when I quit or restart DockApex?**
The system Dock has to be reloaded when DockApex starts and when it quits, and reloading the system Dock restores every minimized window.

**Why did my window get shorter on its own?**
That's DockApex keeping windows clear of the bar: a window that reaches under the bar is pulled back outside it (made narrower when the bar is on the left or right). A newly opened app may fill the screen first and then get shortened. Once you resize the window yourself, DockApex stops adjusting it for reaching under the bar; shortened windows go back to their original size when you quit DockApex.

**An unpinned app stays on the bar after quitting.**
That's “recent apps”. Turn off “Show recent apps” (显示最近使用的 App) on the Dock page in settings, or right-click that icon and choose Remove from bar.

**Where are my folders and settings stored?**
The installed app keeps them in `~/Library/Application Support/DockApex/`; a build from source keeps them in `Data/` inside the project folder. That covers folders, pinned order, preferences and a daily layout backup (7 kept). Nothing is uploaded. The login item flag is stored in `~/Library/Preferences/io.daliang.dockfolders.plist`.

## Caveats

- The app only changes the system Dock's auto-hide, its delay and its icon size (so minimized windows land at the bar), and leaves its pinned items alone. Original values are recorded first and restored on quit, so please quit it normally.
- A few helper processes run alongside the app and quit with it (restoring the system Dock, reading the window list, drawing apps' own Dock icons). On first launch it adds itself to your login items (turn this off with “Open at login” in settings or in System Settings); no background services are installed.
- Private interfaces it uses include the Dock's reserved screen area (SkyLight), CoreDock, and Accessibility window numbers. A macOS update may break them.

## Known limitations

- Only one display can have a system-reserved area; in “all displays” mode the others rely on window adjustment.
- Apps that are already running can't see the bar's reserved space, so their windows are corrected after the fact and may briefly overlap the bar.
- On macOS 26 and later, with the bar at the bottom, menus, folders, widget panels and window previews grow out of the bar's glass; with the bar on the left or right, panels are a separate piece of the same glass. Menus on a side bar still use the system's arrow menu, and older systems (or when an interface is unavailable) use a system popover. Local measurements show a temporary graphics-memory increase of about 250–280 MB while those two appear, which is released afterwards.
- Some custom Dock tiles and full-screen / Spaces combinations aren't fully covered yet.

## License

[MIT](LICENSE)
