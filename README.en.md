# DockApex

**No matter how many apps you have, one Dock holds them all.**

[Download](https://github.com/DaliangPro/DockApex/releases/latest) · [User guide](docs/guide.en.md) · [中文](README.md)

![DockApex: an open folder panel above the bar](docs/images/hero.png)

DockApex is a bar that replaces the macOS Dock. Its look and feel are calibrated against the system Dock, so there's nothing to relearn. On top of that it adds app folders, 14 widgets, window previews, ⌥Tab window switching and a shelf for files.

Requires Apple Silicon and macOS 14 or later. Free and open source. The interface is in Chinese.

## What it does

| Feature | In a sentence |
| --- | --- |
| **[App folders](#app-folders)** | Drag one app onto another, as on an iPhone, and you have a folder |
| **[Widgets](#widgets)** | Weather, calendar, timer, AI usage, system status and more: 14 kinds, right on the Dock |
| **[Window previews](#window-previews)** | Rest the pointer on an app to see all its windows, and click one to switch |
| **[⌥Tab window switching](#tab-window-switching)** | Every window on every desktop in one place, picked by its picture |
| **[Files at hand](#files-at-hand)** | Park files on the shelf, or hold one near the Dock to AirDrop it |
| **[Folders and Trash](#folders-and-trash)** | Browse folders from the Dock and drag files back out of the Trash |
| **[Notices](#notices)** | Download done, timer finished, AI finished: a small strip grows from the matching icon |
| **[Right-click menus](#right-click-menus)** | List windows, hide others, force quit, stop background leftovers |
| **[Position and displays](#position-and-displays)** | One bar per display, or one that follows the pointer; bottom, left or right |
| **[Windows stay clear](#windows-stay-clear)** | Filled windows don't end up under the Dock |

## Built on the Dock you know

![The whole bar](docs/images/bar.png)

- Icon size, spacing, glass, magnification, launch bounce and unread badges match the system Dock; size and magnification follow System Settings › Desktop & Dock.
- Pinned apps and folders on the left, running and recent apps in the middle, and widgets, minimized windows, folder items and the Trash on the right.
- On first launch your pinned apps, folders, icon size and magnification come along.
- Menus and panels grow straight out of the Dock's glass as one piece (macOS 26 and later, with the bar at the bottom).
- Follow the system's light or dark appearance, or keep the Dock in one of them. A slider in Settings sets how opaque the glass is (macOS 26 and later); the refraction at its edges stays the same.
- Quit DockApex and the system Dock is back as it was.

## App folders

- **Create**: drag an app onto the center of another and release. Drag more apps in to add them. Two folders can be merged.
- **Use**: click a folder, then an app inside. Arrow keys and typing the start of a name work too.
- **Organize**: drag to reorder inside the panel, or drag an app out to take it out of the folder. An .app dragged from Finder works as well.
- **At a glance**: the folder icon shows up to nine of its apps, a dot when any is running, and their unread counts added up.
- An app running inside a folder doesn't take a second spot on the Dock.

## Widgets

![The 14 widgets as they look on the bar](docs/images/widgets.en.png)

Right-click an empty part of the bar and choose Add Widget (添加小组件), or pick one in settings, where you can see how each looks. Widgets are as tall as app icons and are dragged around the same way; most come in small and medium.

| Widget | On the Dock | When opened |
| --- | --- | --- |
| **Today** | The date and your next two events, counting down from 30 minutes before | Today's events and to-dos; join Tencent Meeting, Feishu, Zoom and others with one click |
| **Clock** | The time in large digits, with the weekday and date below | Time and time difference for up to 6 cities |
| **Timer** | Click to start, click to pause; rings when done | Common lengths, custom lengths, a stopwatch |
| **Day countdown** | Days left until a date that matters | Up to 10 dates; birthdays and the like can repeat every year |
| **System status** | CPU or memory, shown as a water level | Which apps use the most, with a button to quit them |
| **Overview** | CPU and memory side by side; the large size adds the battery | Battery, network speed, busiest apps |
| **AI usage** | How much Claude, Codex, Grok and Antigravity quota is used, and when it resets | Usage for each of their time windows |
| **Device batteries** | What's left in your headphones, mouse and keyboard | One row per device; left, right and case for headphones |
| **File shelf** | Drop files here to keep them handy | Drag out, AirDrop, zip or move; new screenshots and downloads arrive on their own |
| **Shortcuts** | One, two or four buttons that run your shortcuts | Runs right away; icons and colors can be changed |
| **Quick controls** | Whether keep awake, dark mode and desktop icons are on | Switch them, lock the screen, Night Shift, the screen saver, how long to stay awake |
| **Sound** | Scroll over it to change the volume | Switch output and input devices, mute |
| **Weather** | Temperature, conditions, high and low | The next hours and days; up to 6 cities, swipe between them |
| **External disks** | Appears only while a disk is connected | Free space and eject, and which app is in the way when a disk won't eject |

![Ten widgets with their panels open](docs/images/panels.png)

<sub>Events, usage, devices and other contents in these pictures are sample data.</sub>

## Window previews

![Window previews over TextEdit, showing its two windows](docs/images/preview.png)

Rest the pointer on a running app to see each of its windows, minimized ones included. Click one to switch to it, or × to close it. It works for apps inside folders too.

Minimized windows stay on the right side of the Dock as pictures of themselves; click to restore one.

## ⌥Tab window switching

The system's ⌘Tab switches between apps. ⌥Tab switches between windows, so several windows of one app are easy to tell apart.

- Press it quickly to go back to the previous window.
- Keep holding ⌥ to see the windows on every desktop in the middle of the screen; pick with Tab, the arrow keys or the pointer, and release to switch.
- Minimized and hidden windows are listed as well, and are restored when chosen.

## Files at hand

- **File shelf**: drag files here, change windows, drag them out again. The originals aren't touched.
- **Drop zone**: hold a file near the Dock for a moment and two targets appear, the shelf and AirDrop.
- **Open with an app**: drop files on an app icon, including apps inside a folder.
- **Into a folder**: drop files on a folder on the Dock; they're moved on the same disk and copied across disks, or hold ⌥ or ⌘ to decide yourself.

## Folders and Trash

- **Folders**: click one to list its contents, then open, copy or drag items out, sorted by date or name.
- **Trash**: right-click to see what's inside, drag something out to get it back, or empty it (you're always asked first).
- **Finder**: right-click it for buttons to Desktop, Documents and Downloads, which you can swap for your own folders in settings.

## Notices

When something happens, a small strip grows from the matching icon and goes away after a few seconds. Nothing appears in full screen or while a menu or panel is open.

- Download done: shows the file's name and size; click to open it (you need to have used the file shelf once).
- Timer finished: click to stop the ringing.
- AI finished: works with ProNotch, and grows from the app it was running in.

## Right-click menus

- An app's menu lists each of its windows, along with keeping it in the bar, opening at login, showing in Finder, hiding and quitting.
- Hold ⌥ to turn Hide into Hide Others and Quit into Force Quit. Force Quit appears by itself when an app stops responding.
- Some apps leave processes behind after they quit; you can stop those from the menu.
- ⌘-click shows an app in Finder, ⌥-click switches to it and hides the previous one, and ⌘⌥-click hides all others.

## Position and displays

- Bottom, left or right, with optional auto-hide.
- On the main display, a specific one, every display, or following the pointer.
- Drag a divider to resize the bar, or use the slider in settings.
- Undo the last layout change from the menu.
- Keyboard control and VoiceOver are supported.

## Windows stay clear

With the system Dock hidden, apps that are already open think the bottom of the screen is free and stretch their windows all the way down. DockApex pulls those windows back outside the bar and moves small floating bars, such as voice input, out of the way. Shortened windows get their original size back when you quit.

Uninstalled apps leave the Dock on their own; reinstall one within 30 minutes and it returns to its old spot or folder.

For how each feature works in detail, see the [user guide](docs/guide.en.md).

## Installation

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
- **Update**: when a new version is out you get a notification, and the menu gains a Download New Version (下载新版本) item that opens the download page; you can also click Check for Updates (检查更新) on the General page in settings. Download the new DMG, quit DockApex, then drag the new version into Applications to replace the old one. Your folders, settings and granted permissions are kept.
- **Uninstall**: quit it, then drag “DockApex” from Applications to the Trash. Folders and settings live in `~/Library/Application Support/DockApex` and preferences in `~/Library/Preferences/io.daliang.dockfolders.plist`; delete those too if you no longer need them. Remove the login item in System Settings › General › Login Items.

## Privacy

- Folders, pinned order and preferences stay on your Mac. The app goes online for three things only: update checks, the Weather widget and the AI Usage widget.
- **Update checks**: at launch and once a day after that, it asks GitHub for the latest version number, or jsDelivr if GitHub can't be reached. No personal information is attached, and nothing is downloaded automatically.
- **Weather**: with Weather on the bar, it asks Open-Meteo for the weather, sending a location rounded to about 10 km; when you search for a city, the name you type goes to Open-Meteo and Apple's place-name service; when you use your current location, Apple's service looks up the city name. Without the widget, no weather is fetched.
- **AI usage**: with AI Usage on the bar, it runs the Claude, Codex and Antigravity command lines every 15 minutes to ask for usage and reads the Grok command line's log; the plan name also comes from Claude's command line. It doesn't read your login credentials, and results aren't saved to disk.
- The data folder also holds an activity log (recording things like the names of apps you opened or switched to and folder names; it rolls over at about 5 MB and keeps 3 files) and a daily layout backup (7 kept), all local.
- In everyday use, Screen Recording is used only for window previews, ⌥Tab and minimized-window thumbnails, and images stay in memory, never written to disk or uploaded:
  - Window previews: only while you hover, that app's windows are captured one by one as small thumbnails; each is dropped when its window closes or the app quits, and everything is cleared once there are more than 64.
  - ⌥Tab: only while you hold ⌥ and the panel is open, one image of each listed window is captured, including windows on other desktops and minimized ones; a quick press captures nothing. Each is dropped when its window closes or the app quits, and at most 64 are kept.
  - Minimized-window thumbnails: one small image is captured automatically after a window is minimized, and one for each window already minimized at launch; each is dropped when the window is restored or closed, or the app quits.
- An app's own Dock tile plug-in runs in a separate helper process that doesn't get DockApex's Accessibility or Screen Recording permissions.

## FAQ

**Where did the system Dock go?**\
It's set to auto-hide (with a 1-second delay) and moved to the display the bar is on, so minimized windows still shrink toward that display. DockApex intercepts pointer movement at the screen edge so it can't be pulled out. All of this is restored when you quit DockApex.

**The app hung or crashed. How do I get my Dock back?**\
When DockApex quits unexpectedly (including a crash), the recovery helper running alongside it restores the system Dock. If it hangs without quitting, force quit DockApex in Activity Monitor first, and the recovery helper takes over. If it still isn't back, open DockApex again: on launch it first restores whatever the last session left unfinished, then quit it normally. With a build from source you can also double-click `RestoreDock.command` in the project folder; it quits a running DockApex first and doesn't need the app's UI or Accessibility permission.

**Why do all my minimized windows come back when I quit or restart DockApex?**\
The system Dock has to be reloaded when DockApex starts and when it quits, and reloading the system Dock restores every minimized window.

**Why did my window get shorter on its own?**\
That's DockApex keeping windows clear of the bar: a window that reaches under the bar is pulled back outside it (made narrower when the bar is on the left or right). A newly opened app may fill the screen first and then get shortened. Once you resize the window yourself, DockApex stops adjusting it for reaching under the bar; shortened windows go back to their original size when you quit DockApex.

**An unpinned app stays on the bar after quitting.**\
That's “recent apps”. Turn off “Show recent apps” (显示最近使用的 App) on the Dock page in settings, or right-click that icon and choose Remove from bar.

**Where are my folders and settings stored?**\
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

## Build from source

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

## License

[MIT](LICENSE)
