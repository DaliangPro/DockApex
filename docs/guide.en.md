# DockApex User Guide

[Back to the project page](../README.en.md) · [中文](guide.md)

How each feature works, in detail. For an overview, see the [project page](../README.en.md). The interface is in Chinese; quoted labels below are translations.

## iPhone-style folders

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

## Look and feedback

- Magnification on hover, name labels, running indicators, launch bounce and unread badges, just like the system Dock.
- Icons darken when pressed, as in the native Dock; when an app can't be found, its icon shows the native Dock's gray question mark.
- When an app draws its Dock icon with its own Dock tile plug-in (for example after you change its icon inside the app), the bar shows that icon too.
- Size, magnification (and its size), running indicators, launch animation and whether windows minimize into the application icon follow the options in System Settings › Desktop & Dock: change them there and the bar follows. While you drag the Size slider the bar's icons follow; after you let go the slider jumps back to a smaller position, because DockApex uses the hidden system Dock to aim minimized windows at the bar. You can also use the Size and Hover Magnification sliders on the Dock page of DockApex's settings, or drag a divider on the bar to resize it.

## Clicks and menus

- **Click an app**: opens it if it isn't running, switches to it if it is; if all its windows are minimized, one of them is restored.
- **Modifier clicks**: ⌘-click shows the item in Finder (file and folder items too); ⌥-click the current app to hide it, or another app to switch to it and hide the previous one; ⌘⌥-click switches to the app and hides all others.
- **Open a menu**: right-click, Control-click, or press and hold for about half a second. With the bar at the bottom, menus grow straight out of the bar's glass as one piece, and slide over when you right-click another icon. Submenus unfold beside the item when the pointer rests on it. Keep holding, drag onto a menu item and release to choose it; arrow keys, Return and Esc work too.
- **An app's right-click menu**: its current windows (◆ marks minimized ones, ✓ the current one), Keep in bar or Remove from bar, Open at Login, Show in Finder, Show All Windows, Hide and Quit; an app that isn't running has Open instead. Hold ⌥ to turn Hide into Hide Others and Quit into Force Quit (with a confirmation). Some apps leave their own processes running after they quit; those stay on the bar, and their menu adds Stop Running in Background (停止在后台运行). Finder stays first and can't be removed or quit; when it sits at the end of the bar, right-clicking it also shows buttons for Desktop, Documents and Downloads beside the icon, and you can choose which folders appear on the Dock page in settings.

## Window previews

![Window previews over TextEdit, showing its two windows](images/preview.png)

Rest the pointer on a running app and thumbnails of its windows pop up, minimized windows included with their real contents. Click a thumbnail to switch to that window (a minimized one is restored first), or × to close it. Works on the bar and inside folder panels.

## Drag and drop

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
  - AI finished: works with ProNotch, when its reminder style is set to “DockApex”. Turn it off on the Dock page in settings. “测试” (Test) next to the switch shows a sample that stays until you click it or “停止” (Stop).

## Switching windows

- **⌥Tab** switches between windows, so several windows of one app are told apart; the system's ⌘Tab is unchanged. A quick press goes back to the previous window. Keep holding ⌥ to see all windows in the middle of the screen, pick with Tab, the arrow keys (⇧ goes backwards) or the pointer, and release ⌥ to switch; Esc cancels.
- Windows on every desktop are listed, most recently used first, with their desktop shown on the right. Minimized and hidden windows come last and are restored when chosen.
- Turn it off on the Dock page in settings. If another app already uses ⌥Tab, that page says so.

## Files, folders, minimized windows and the Trash

- **Folder items**: click to list the contents, sorted by date modified by default or by name, up to 500 items. Click an item to open it; right-click to open it, show it in Finder, copy it or move it to the Trash; drag an item out; “Open in Finder” at the bottom opens the folder. Click a file item to open it.
- **Minimized windows**: each minimized window gets a slot in the right section, showing the window as it looked when minimized, with a small app icon in the lower-right corner; without Screen Recording permission it's a window frame holding the app's icon. Click to restore and switch to it; right-click for Show Window and Open / Switch App. If System Settings is set to minimize windows into the application icon, they aren't shown separately, same as the system.
- **Trash**: shows whether it's empty or full; click to open it; right-click to list what's inside, drag an item out to put it back, or empty the Trash with the button beside the icon, or at the lower right of the list when there's no room there (you're always asked to confirm).

## Widgets

- **Add and arrange**: right-click an empty part of the bar and choose Add Widget (添加小组件). Each small widget is as big as an app icon; widgets that come in several sizes can be resized from their right-click menu. Drag to reorder, and drag off the bar or choose Remove from bar to remove. When the bar is on the left or right, widgets are always small.
- **In settings**: the Widgets (小组件) page shows a sample bar and every size of the selected widget side by side; click a size to use it.
- **Open**: click a widget and its panel grows out of the bar. Press Esc, click outside or click it again to close.
- **System Status**: CPU or memory, shown as a water level that turns orange above 80%. The CPU panel shows memory, network speed and the busiest apps; the memory panel lists every open app, highest first. Hover a row to quit that app.
- **Overview**: CPU and memory together, plus the battery in the large size.
- **File Shelf**: drop files here to keep them handy, then drag them out, AirDrop, zip or move them. New screenshots and downloads are added automatically and leave after an hour. Only file locations are stored; originals aren't touched unless you choose to move them.
- **Today**: the date plus your next two events, with a countdown from 30 minutes before and one click to join a Tencent Meeting, Feishu or Zoom call. The panel can also show reminders that are due today or overdue.
- **External Disks**: appears only while a disk is connected; shows free space and ejects disks.
- **Shortcuts**: one, two or four buttons that run your shortcuts.
- **AI Usage**: how much of your Claude, Codex, Grok and Antigravity quota is used, updated every 15 minutes. Each one shows its most-used limit by default; to keep an eye on a particular one (5-hour, 7-day, or Gemini and Claude in Antigravity), open the panel and click its row, or choose it in Settings. Click the row again to go back to what was shown before. Each tool's command line must be installed and signed in; Grok's number updates only when you use its command line.
- **Quick Controls**: shows keep awake, dark mode, desktop icons and lock screen at a glance. Click it to open the panel and switch them there; the panel adds Night Shift, the screen saver and how long to stay awake.
- **Sound**: scroll over it to change the volume; the panel mutes and switches output and input devices.
- **Weather**: current conditions, with hourly and daily forecasts in the panel. Up to 6 cities; swipe to switch between them. Updated every half hour.
- **Clock**: the time in large digits on white, with a line below for the weekday (in red) and the date; the panel shows up to 6 cities.
- **Timer**: click to start or pause; right-click for 5, 10 or 25 minutes, a custom length or a stopwatch. It stops when you quit DockApex.
- **Device Battery**: battery levels of headphones, mice, keyboards and other accessories, as reported by the system. Hidden when nothing is connected.
- **Countdown**: days left until dates that matter, up to 10, optionally repeating every year.

## Apps that are uninstalled, moved or reinstalled

- An uninstalled app leaves the bar and its folder after about 10 seconds; reinstall it within 30 minutes and it returns to its old spot or folder.
- A moved or reinstalled app is switched to its new location after about 5 seconds. If the disk it lives on isn't connected (an external drive, say), it isn't removed.

## Windows stay clear of the bar

Once the system Dock is hidden, apps that are already running assume there's no Dock at the bottom and stretch their windows all the way down. DockApex shortens filled, tiled or overlapping windows so they end outside the bar (or narrows them when the bar is on the left or right); a large window that reaches under the bar is moved instead when there's room on the other side. Small floating bars from third-party apps (such as a voice-input bar) that reach into the bar are moved out of the way, and so are the voice bars of input methods; after moving one, DockApex waits until you stop typing and its windows are closed, then restarts the input method once so the voice bar stays clear on its own, at most once every 5 minutes. Double-clicking a title bar to zoom still toggles between the original size and filled.

None of this happens when auto-hide is on or when an app is full screen on that display. When you quit DockApex, shortened windows go back to their original size; floating bars that were moved stay where they are.

## Settings and displays

Click the four-squares icon in the menu bar to open settings, undo a layout change, change the Dock position, open About or quit. Right-clicking an empty part of the bar shows the same menu with Add Widget on top. The settings window has four pages (Dock, Groups, Widgets, General); the main options are:

- Undo layout change: in the menu; one step only, and changing settings such as position or icon size also counts as a step
- Position: bottom, left, right
- Display: main display; all displays (one bar per display); follow the pointer (push the pointer against the edge of another display for about 0.35 seconds and the bar moves there); or a specific display (if it's disconnected, the bar falls back to the main display and returns when it's reconnected)
- Auto-hide: move the pointer to the screen edge to reveal it. The bar on a display also hides automatically while an app is full screen there
- Show recent apps: up to 3; turn it off and unpinned apps disappear from the bar when they quit
- Size and hover magnification: two sliders, and the bar follows while you drag. Size is how big icons normally are; Hover Magnification is how big an icon grows when the pointer rests on it. All the way left turns magnification off, and it also changes the Magnification setting in System Settings
- Appearance (外观): follow the system, light or dark. With a fixed choice the bar, menus, panels, icons and widgets all switch together, while the settings window and the menu bar menu keep following the system
- Glass (玻璃): drag to set how opaque the bar, menus and panels are. All the way left is fully clear and all the way right is about 80% opaque; the refraction at the edges stays the same (macOS 26 and later)
- Open at login (登录时打开): start DockApex when you log in
- Check for updates (检查更新): at the bottom of the General page. DockApex also checks at launch and once a day; when a new version is out you get a notification and a Download New Version (下载新版本) item in the menu. It only opens the download page and never installs anything by itself
- Project page (项目主页): at the bottom of the General page, opens the project on GitHub. About DockApex (关于 DockApex) in the menu shows the same link along with the version and author

## Keyboard and accessibility

- **Folder panels**: ← → move one item, ↑ ↓ move a row, Home / End jump to the ends; Return or Space opens; type the start of a name to jump to it; Control-Return opens the menu; Esc closes.
- **Folder item lists**: ↑ ↓ and Home / End move, Return opens, Esc closes.
- VoiceOver: icons on the bar and in panels are buttons that read out their names and badge counts, and on the bar whether the app is running.
