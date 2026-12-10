# cs2tility

A lightweight Windows system tray utility for Counter-Strike 2 and other games. It automatically boosts **NVIDIA Digital Vibrance** whenever specified games or applications are running (each with its own `0-100%` level), and restores your driver's stock (default) vibrance level as soon as they close. It can also disable any CPU cores and set the process priority for chosen apps while they run, and it includes a **CS2 Region Selector** to block Counter-Strike 2 server regions on a world map.

---

## Quick Start

### Option 1: Run from PowerShell (Recommended)

Open PowerShell (or Windows Terminal) and copy/paste the code below & press enter:

```powershell
Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile -ExecutionPolicy Bypass -Command "irm ''https://raw.githubusercontent.com/ranalli/cs2tility/refs/heads/main/cs2tility.ps1'' | iex"'
exit
```

> **Note:** Avoid running `irm | iex` from the `Win + R` Run dialog. Launching PowerShell commands directly from Windows Explorer (`Win + R`) triggers strict behavioral heuristics in antivirus tools like ESET (`PowerShell/Runner.E`). Running from an open PowerShell terminal avoids this.

### Option 2: Download and Run Locally (Antivirus-Friendly Fallback)

If your security software blocks in-memory `irm | iex` execution on new repositories, download the script to `%LOCALAPPDATA%\cs2tility` first and launch it normally. Open PowerShell (or Windows Terminal) and copy/paste the code below & press enter:

```powershell
mkdir "$env:LOCALAPPDATA\cs2tility" -Force | Out-Null
irm "https://raw.githubusercontent.com/ranalli/cs2tility/refs/heads/main/cs2tility.ps1" -OutFile "$env:LOCALAPPDATA\cs2tility\cs2tility.ps1"
Start-Process powershell -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$env:LOCALAPPDATA\cs2tility\cs2tility.ps1`""
```

---

## Features

**Full window with a sidebar (v4):** Dashboard, Apps, Counter-Strike 2, Tweaks, Network, Regions, Logs, Settings and About. The tray icon opens it; closing the window hides it and the app keeps running in the tray.

- **Dashboard:** vibrance state, live latency, number of blocked regions and whether a game session is active, plus a live table of your watched apps (status, PID, CPU, memory, priority, running time) and one-click **Launch CS2**, **Add CS2 to my list** and **Region Selector**.
- **Counter-Strike 2 page:**
  - **Launch options builder** for options that still work in CS2 (`-console`, `-high`, `-nojoy`, `-allow_third_party_software`, `-softparticlesdefaultoff`, `+exec autoexec`, `+fps_max N`, `-vulkan` and your own extras) with a **Copy** button for Steam's launch options box. CS:GO-era `-novid`, `-tickrate` and `-freq` are ignored by CS2 and are not offered.
  - **autoexec.cfg builder:** tick useful commands (FPS counter, the `cl_hud_telemetry_*` ping / frame time / packet-loss HUD, unrestricted `rate`, keep audio when alt-tabbed, and more), add your own lines and write the file into CS2's `game\csgo\cfg` folder. A file that cs2tility did not create is backed up as `autoexec.cfg.bak` first.
  - **Settings backup and restore:** zips your CS2 config, video settings and autoexec per Steam account into `%LOCALAPPDATA%\cs2tility\backups`. Restoring makes a safety backup first and refuses to run while CS2 is open.
- **Tweaks page (all optional, off by default, no administrator rights):**
  - While a watched app runs: switch to the High / Ultimate performance power plan (restored afterwards, even after a crash), turn off pointer acceleration (restored afterwards), lower the priority of background apps you list (never CS2, Steam or your watched apps).
  - Windows settings: Game Mode, turn off Game DVR / background recording, run `cs2.exe` on the high-performance GPU, disable fullscreen optimizations for `cs2.exe`. Untick to return to the Windows default.
- **Network page:** a live latency monitor (current, average, min, max, jitter and packet loss with a graph) for any host, **Flush DNS cache** and shortcuts to Windows network pages.

- **Light on resources:** only your watched process names are looked up (not every process), polling slows to every 5 seconds while no watched app is running, the window's refresh timers stop while it is hidden, and unused memory is handed back to Windows when the window closes.
- **Automatic Vibrance Switching:** Polls for your watched apps (every 2 seconds while one is running) and switches Digital Vibrance between the running app's vibrance level (`100%` by default) and stock.
- **Per-App Vibrance Toggle:** Each app in the list has its own **Vibrance** checkbox, so you can keep an app on the watch list (for example, for the Core 0 option) without it changing your vibrance.
- **Per-App Vibrance Level (0-100%):** Select one or more apps in the list and drag the slider under the list to set their Digital Vibrance. The **Level** column shows each app's value. If the app is already running, the change is applied live a moment after you stop dragging.
- **Foreground-Aware Level Selection:** If several vibrance-enabled apps are running at once, the one in the foreground decides the level. If none of them is in the foreground, the highest level among them is used.
- **Per-App CPU Core Control:** Open **Cores / Priority...** (button, or double-click a row) and untick any logical cores the app should not use. The **Cores Off** column lists them, and the **Disable Cores** checkbox switches that whole selection on or off for the app (processor affinity) without losing it. New apps start with Core 0 selected and the checkbox off. At least one core always stays enabled, and switching it off restores all cores.
- **Per-App Task Priority:** In the same dialog, choose `Idle`, `Below Normal`, `Normal`, `Above Normal` or `High` for the app's process priority (`Default` leaves it alone). The original priority is restored if you set it back to `Default`. `Realtime` is intentionally not offered.
- **CS2 Region Selector:** Open the **Regions** page and press **Open Region Selector** (or use **CS2 Region Selector...** in the tray menu) to see a world map of Valve's official CS2 server regions (the Steam Datagram Relay network) with your current ping to each one. Click a marker, or tick its row in the list, to block that region (for example Dallas or a specific European city), then press **Apply changes**. Blocked regions show a red marker, and the list can be sorted by name, code, ping or status. See [CS2 Region Selector](#cs2-region-selector) below for how it works.
- **NVIDIA Display Filtering:** Digital Vibrance is only applied to displays driven by an NVIDIA GPU via `nvapi64.dll`. Displays connected to integrated graphics (AMD/Intel iGPUs) are untouched.
- **AMD Radeon Support (dedicated GPUs only):** If a **dedicated** Radeon GPU is detected (through AMD's `atiadlxx.dll` display library), the same per-app level is also applied as **Saturation** on the displays connected to it: 0-100% is scaled onto the driver's saturation range (50% is roughly the stock value) and the previous value is restored when the app closes. Settings then shows an **Apply the vibrance level as Saturation** check box. AMD integrated graphics (iGPUs) are ignored and get no option. AMD's **Vivid Gaming** enhancement is not supported (see [AMD notes](#amd-notes)).
- **Extended and Legacy NvAPI Support:** Uses the extended Digital Vibrance API and automatically falls back to the legacy API when the extended call fails (seen on some newer GPUs). Your 0-100% value is scaled onto whichever range the driver reports.
- **System Tray Manager:** Double-click the tray icon (or right-click -> **Open / Manage list**) to add or remove `.exe` files from your watch list. Closing the window just hides it; the app keeps running in the tray, and the tray tooltip shows the current state (`Stock` or `Active (NN%)`).
- **Smart File Picker Start Folder:** When you click **Add...**, the picker opens in the folder containing `cs2.exe` if Counter-Strike 2 is found (running process or any Steam library folder) and `cs2.exe` is not yet in your list. Otherwise it opens in the last folder you picked an `.exe` from.
- **Check for Updates:** Open **Settings...** and press **Check for Updates...** to compare your installed version (shown in the window's title bar and on the About page) with the latest script published on GitHub. If a newer version exists you are asked whether to download it; the script is syntax-checked, replaces the running copy (and the autostart copy, if there is one), and the app restarts itself. Optionally tick **Check for updates at startup** in Settings for a silent check shortly after launch. Under it, **Install updates automatically** (available only while the startup check is on) downloads and installs a newer version without asking, then restarts the app. It waits if a game with vibrance active is running and tries again at the next start.
- **Single Instance:** Launching a second copy shows a notice instead of starting a duplicate.
- **Self-Installing:** On first run the script saves a copy of itself to `%LOCALAPPDATA%\cs2tility` (downloading it when started with `irm | iex`), adds a **cs2tility** shortcut to your Desktop and shows a welcome window with three check boxes (**Launch at Startup** and **Check for updates at startup** preselected, **Install updates automatically** off) that you confirm with **Continue**. The manager window then opens and asks whether cs2tility should find Counter-Strike 2 and add it for you; choose **No** to start with an empty list. You can change that later with **Launch at Startup** in Settings.
- **Settings Window:** Open it from the tray menu (**Settings...**) or **Settings** in the sidebar. It holds **Launch at Startup**, **Check for updates at startup** (with **Install updates automatically** under it), the **Check for Updates...** button, the **Logging** level (`Disabled`, `Info` or `Debug`), an **Open config and logs folder** button (opens Explorer on `%LOCALAPPDATA%\cs2tility` with `config.json` selected) and a small **Uninstall...** button.
- **Logging Levels:** `Disabled` writes no log. `Info` (default) records what the app does: apps detected and closed, vibrance changes, core and priority changes, list edits, update checks, Region Selector changes, install and uninstall steps and errors. `Debug` adds detailed diagnostics: the settings applied to each detected app, why a vibrance level was chosen, config saves, denied affinity/priority changes, update version comparison and environment details.
- **Custom Tray Icon with Built-In Fallback:** Uses a custom `cs2tility.ico` (or `cs2tility.png`) if you put one next to the script. Otherwise it downloads `vibrance.ico` from the root of this repository into `%LOCALAPPDATA%\cs2tility\` and uses that for the tray, the window and the shortcuts. If the download fails (for example, when offline), it falls back to a small icon embedded in the script, so no external image file is required.
- **Safe Restoration:** Automatically restores your stock vibrance level when exiting the tray app or logging off Windows.

---

## Usage

![cs2tility manager window with the Cores & Priority dialog open](screenshots/manager-window.png)

*The manager window with the **Cores / Priority...** dialog open for `cs2.exe`.*

1. Once launched, look for the **cs2tility** icon in your Windows system tray (near the clock).
2. **Double-click** the tray icon (or right-click and choose **Open / Manage list**) to open the manager window.
3. Open **Apps** in the sidebar and click **Add...** (or **Add CS2** to find Counter-Strike 2 automatically) and select any `.exe` files you want to trigger Digital Vibrance (for example, `cs2.exe`, `VALORANT-Win64-Shipping.exe`, or `javaw.exe`). New apps start with **Vibrance** on at `100%`.
4. Adjust each app in the list:
   - **Vibrance** checkbox: click to turn vibrance switching on or off for that app.
   - **Level** / slider: select one or more apps, then drag the slider (`0-100%`) to set their Digital Vibrance. You can also **double-click an app's Level** to open a small slider window for it (OK to apply, Cancel to keep the old value). The Level column is greyed out while an app's Vibrance checkbox is off.
   - **Disable Cores** checkbox: click to switch the cores listed under **Cores Off** on or off for that app while it runs. The **Cores Off** column is greyed out while the checkbox is off.
   - **Cores / Priority...** (or double-click a row): choose exactly which cores the app may *not* use, tick **Disable the unticked cores while the app runs** to activate them, and set the process priority. Select several apps first to apply the same settings to all of them.
5. To remove apps, select them and click **Remove** (or press `Delete`).
6. Optional: open the **Regions** page to block CS2 server regions you do not want to be matched into (see [CS2 Region Selector](#cs2-region-selector)).
7. Click **Settings** in the sidebar (or right-click the tray icon and choose **Settings...**) to turn **Launch at Startup** on or off, check for updates, or change the logging level.

> **Note:** Changing CPU affinity or priority can be denied for protected or anti-cheat processes unless the script is run elevated. Such failures are ignored silently and do not affect the vibrance feature.

---

## CS2 Region Selector

Counter-Strike 2 matchmaking connects through Valve's **Steam Datagram Relay (SDR)** network. The Region Selector lets you stop your PC from reaching the relays of regions you do not want, so matchmaking cannot place you on servers there.

**Using it**

1. Click **CS2 Regions...** in the manager window (or right-click the tray icon and choose **CS2 Region Selector...**).
2. The window loads Valve's current server list and pings every region. Markers on the map are coloured by ping (green up to 50 ms, gold up to 100 ms, orange above that, grey when there is no reply). Tick **Show ping on map** to print the ping next to each marker, or hover a marker for details.
3. Click a marker, or tick its row in the list, to mark a region as blocked. Blocked regions turn red with a white X, and a blue ring marks changes that have not been applied yet. Several servers in the same city are fanned out around the city so each one stays clickable.
4. Click **Apply changes**. Windows asks for administrator approval (UAC) because firewall rules can only be changed by an administrator. Only the firewall step is elevated, not the whole app.

Other buttons: **Refresh pings** (measure again), **Reload server list** (download Valve's list again), **Block all but closest** (marks every region except the one with the lowest ping, after you confirm; press **Apply changes** to finish; regions that did not answer a ping are blocked too), **Unblock all** (stages removal of every `CS2RegionPicker_*` rule; press **Apply changes** to finish).

**What it creates**

For every blocked region it adds two outbound **Block** rules in Windows Defender Firewall (all profiles, all programs, any port) that cover the region's relay IP addresses:

- `CS2RegionPicker_<region>_tcp_out`
- `CS2RegionPicker_<region>_udp_out`

These are the same names the older *CS2 Region Picker* tool used, so rules it created show up as already blocked and can be managed here. You can also see and delete them in **Windows Defender Firewall with Advanced Security** > **Outbound Rules**. If Valve changes a region's addresses later, the list shows **Blocked (refresh IPs)**, and **Apply changes** refreshes the rule.

**Good to know**

- **Rules are system-wide and stay in place** until you remove them. They apply to every program on the PC, not just CS2, and they do not depend on this app running. Use **Unblock all** (or the command in [Uninstall](#uninstall)) to remove them.
- Only traffic to Valve's relay addresses is blocked, so community servers reached by direct IP are not affected. Blocking nearby regions can leave matchmaking with only distant servers or make it slow to find a match.
- The ping shown is an ICMP ping to a few of each region's relays, so it is a close indicator of the in-game ping, not an exact match. Some regions (notably the China partner relays) may not answer pings.
- The server list comes from Valve's public SDR configuration (`api.steampowered.com`, app `730`) and is cached for 12 hours in `%LOCALAPPDATA%\cs2tility\sdr_config.json`. If you are offline, the last saved copy is used.
- The world map is a simplified outline built into the script, so it works offline.

---

## Configuration & Logs

All configuration and diagnostic logs are stored in `%LOCALAPPDATA%\cs2tility\`:

- **`config.json`**: Stores your watched applications list and their settings. Changes made in the manager window are saved automatically. Fields:
  - `TargetLevel` (default `100`): the default vibrance level given to newly added apps, and to apps from older configs that have no level of their own. You can edit it (0–100) in any text editor and restart the app.
  - `AutoCheckUpdates` (default `false`): whether to check GitHub for a new version shortly after startup (the **Check for updates at startup** option in Settings).
  - `AmdEnabled` (default `true`): apply the level as Saturation on a dedicated AMD GPU (only used when one is detected).
  - `AutoUpdate` (default `false`): install updates found by the startup check without asking. Only used while `AutoCheckUpdates` is `true`.
  - `LogLevel` (default `Info`): `Disabled`, `Info` or `Debug` (the **Logging** drop-down in Settings).
  - `FirstRunDone`: set to `true` once the first-run setup (local copy, Desktop shortcut, startup question) has been done. Set it to `false` to be asked again.
  - `LastPickDir`: the last folder you picked an `.exe` from, used as the file picker's start folder.
  - `Tweaks`: `PowerPlan`, `PointerAccel`, `LowerBackground`, `BackgroundApps` and `SavedPowerScheme` (the plan to restore; cs2tility sets and clears it itself).
  - `Cs2`: launch option choices, `+fps_max` value, `Vulkan`, `ExtraLaunch`, the autoexec commands you ticked and your own `CustomAutoexec` lines.
  - `Network`: `Target`, the host the latency monitor pings.
  - `Apps`: the watch list. Each entry has `Name` (process name without `.exe`), `Path`, `Vibrance` (`true`/`false`), `VibranceLevel` (`0`-`100`), `DisabledCores` (list of logical core numbers to disable, starting at `0`), `CoresEnabled` (`true`/`false`: whether those cores are actually disabled) and `Priority` (`Default`, `Idle`, `BelowNormal`, `Normal`, `AboveNormal` or `High`). Older configs with a `DisableCore0` flag or a `DisabledCores` list but no `CoresEnabled` are converted automatically.
- **`sdr_config.json`**: Cached copy of Valve's CS2 server list used by the Region Selector (refreshed after 12 hours or with **Reload server list**).
- **`cs2tility_log.txt`**: The log, as set by the **Logging** level (see above). It is rotated automatically at 1 MB.
- **`cs2tility.ps1`**: The installed copy of the script, saved on first run.

Example `config.json`:

```json
{
  "TargetLevel": 100,
  "LastPickDir": "C:\\Games",
  "AutoCheckUpdates": false,
  "Apps": [
    {
      "Name": "cs2",
      "Path": "C:\\Program Files (x86)\\Steam\\steamapps\\common\\Counter-Strike Global Offensive\\game\\bin\\win64\\cs2.exe",
      "DisabledCores": [0, 1],
      "CoresEnabled": true,
      "Priority": "High",
      "Vibrance": true,
      "VibranceLevel": 80
    }
  ]
}
```

---

## Upgrading from NV Vibrance Monitor

cs2tility is the new name of *NV Vibrance Monitor* and uses its own folder (`%LOCALAPPDATA%\cs2tility`). On first run it:

- copies your watch list and settings from `%LOCALAPPDATA%\NVVibrance\config.json` (the old files are left untouched);
- replaces the old `NVVibranceMonitor.lnk` Startup shortcut with a `cs2tility.lnk` one, so autostart keeps working;
- refuses to start while the old NV Vibrance Monitor is still running, since both would change your vibrance. Right-click its tray icon and choose **Exit** first.

The old version checks the old repository for updates, so it will not offer this release. Once cs2tility works for you, remove the old install by pasting this into PowerShell (it deletes the old script, config and log folder):

```powershell
Remove-Item "$env:LOCALAPPDATA\NVVibrance" -Recurse -Force -ErrorAction SilentlyContinue
```

Firewall rules created by the Region Selector keep their `CS2RegionPicker_*` names, so nothing needs to be redone.

---

## Uninstall

**Easiest:** open **Settings...** and press the small **Uninstall...** button at the bottom left. You must type `DELETE` to confirm, then choose whether to **keep your config and logs** or **delete everything**. It restores your stock vibrance, offers to remove any CS2 region blocks (administrator approval), removes the Startup, Desktop and Start Menu shortcuts, closes the app and deletes its files. A copy of the script you started from somewhere else, such as Downloads, is left for you to delete.

**Manual / command-line alternative:**

1. **Remove any CS2 region blocks first (only if you used the Region Selector).** Firewall rules are not deleted along with the app. In the app, open **CS2 Regions...**, click **Unblock all**, then **Apply changes**. Or run this in an **administrator** PowerShell:

   ```powershell
   Get-NetFirewallRule -DisplayName 'CS2RegionPicker_*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
   ```

2. **Exit the app.** Right-click the tray icon and choose **Exit**. This restores your stock vibrance level before the app closes.
3. **Remove everything with one command.** Open **PowerShell** and paste this single line. It stops any leftover copy, removes the Startup shortcut, and deletes the `%LOCALAPPDATA%\cs2tility` folder (the saved script copy, `config.json`, logs and any downloaded icon):

```powershell
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*cs2tility*' -and $_.ProcessId -ne $PID } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }; Start-Sleep -Seconds 1; Remove-Item "$([Environment]::GetFolderPath('Startup'))\cs2tility.lnk" -Force -ErrorAction SilentlyContinue; Remove-Item "$env:LOCALAPPDATA\cs2tility" -Recurse -Force -ErrorAction SilentlyContinue
```

> **Notes:**
> - If you saved `cs2tility.ps1` somewhere else (for example your Downloads folder), delete that file manually. The command above only removes the copy in `%LOCALAPPDATA%\cs2tility`.
> - If the app was force-closed while vibrance was boosted, it could not restore your stock level. Reset it in **NVIDIA Control Panel** > **Adjust desktop color settings** (or reboot) if the colors still look too saturated.
> - Any CPU core or priority changes the app made only last for the running game and are gone once that game restarts.

**Prefer to do it by hand?** Remove any region blocks (step 1), open **Settings...** and untick **Launch at Startup**, choose **Exit** from the tray menu, then delete the `%LOCALAPPDATA%\cs2tility` folder.

---

## AMD notes

- Only a **dedicated** Radeon GPU is used. The driver's own adapter type decides; if it cannot say, the model name is used (for example `Radeon RX ...`). Integrated graphics such as `AMD Radeon(TM) Graphics` or `Radeon 780M` are ignored, and Settings does not show the AMD option for them.
- AMD has no "Digital Vibrance" setting, so the level is applied as the display's **Saturation** (AMD Display Library, the same setting as *Custom Color > Saturation* in Radeon Software). 100% is the driver's maximum saturation, so use the slider with care.
- **Vivid Gaming** is not available: AMD only exposes it through its newer ADLX interface, which this script does not use.
- If you also use NVIDIA, both GPUs are handled at the same time.
- Check `cs2tility_log.txt` (log level **Debug**) for the line starting `AMD detection:` to see what was found.

---

## Requirements

- **OS:** Windows 10 or Windows 11 (64-bit)
- **PowerShell:** Windows PowerShell 5.1 or newer (built into Windows)
- **Hardware:** NVIDIA GPU with NVIDIA display drivers installed (`nvapi64.dll`), and/or a dedicated AMD Radeon GPU with AMD display drivers installed (Saturation control)

---

## Publishing a New Version (for maintainers)

The updater reads the version number from the `$script:AppVersion = 'x.y.z'` line near the top of `cs2tility.ps1` on the `main` branch. Before you push a new copy to GitHub, increase that number (for example `4.0.0` -> `4.1.0`). Installed copies only offer an update when the published version is higher than their own.
