# Winget-AutoUpdate Config (5-Day Release Maturity Filter & Custom Mods)

Centralized management repository for [Winget-AutoUpdate (WAU)](https://github.com/Romanitho/Winget-AutoUpdate). This repository dynamically generates an `excluded_apps.txt` file containing package IDs of software updated within the last **5 days** (release maturity), hosts custom pre/during/post-install **Mods**, and publishes a web Site Index hub with standardized installation scripts and a 30-day change history via GitHub Actions & GitHub Pages.

> 🌐 **Web Site Index Hub:** [https://itiggy.github.io/winget-autoupdate-config/](https://itiggy.github.io/winget-autoupdate-config/)  
> Visit the Site Index to download both installer files (`install.cmd` + `install.ps1`) with **1-click**, copy terminal installation snippets, or inspect live rule statistics and the **30-day Sync & Change History**.

---

## 🚀 How It Works

The site is built and deployed directly to **GitHub Pages via GitHub Actions** (`actions/deploy-pages`) on every push to `main`, every **288 minutes (~5 hours)** (`00:07`, `04:55`, `09:43`, `14:31`, `19:19 UTC`), and on manual `workflow_dispatch` — keeping the `main` branch completely free of automated bot commits (with an automatic 45-day keepalive guard so GitHub never disables the cron schedule).

```
┌─────────────────────────────────────────────────────────────┐
│ Layer 1: WAU Default Exclusions                             │
│ Downloaded from WAU repo (with local cached fallback)       │
├─────────────────────────────────────────────────────────────┤
│ Layer 2: Custom User Exclusions                             │
│ Static list defined in config/user_excluded_apps.txt        │
├─────────────────────────────────────────────────────────────┤
│ Layer 3: 5-Day Release Maturity Filter                      │
│ Dynamically fetched from microsoft/winget-pkgs GitHub API   │
└─────────────────────────────────────────────────────────────┘
                              │
                              ▼
     GitHub Pages Artifact (_site/) → actions/deploy-pages
   ├── list/excluded_apps.txt
   ├── list/history.json (rolling 30-day diffs & runtimes)
   ├── mods/index.html & synced WAU templates
   └── index.html (live stats + 30-day Change History UI)
```

1. **Layer 1 (Default Exclusions)**: Downloads official default exclusions from WAU repository (e.g. browsers, Office, Teams). If unreachable, uses the local fallback in [`config/default_excluded_apps.txt`](config/default_excluded_apps.txt).
2. **Layer 2 (User Exclusions)**: Custom blocked apps defined in [`config/user_excluded_apps.txt`](config/user_excluded_apps.txt).
3. **Layer 3 (5-Day Rule)**: Queries GitHub API for commits to `microsoft/winget-pkgs` within the last 5 days and extracts package IDs.
4. **Diffs & Change History**: Each workflow run compares against the previously deployed `excluded_apps.txt`, appends added/removed packages and exact runtimes to `list/history.json` (30-day rolling window), and publishes a GitHub Actions Job Summary alongside the interactive history viewer on `index.html`.

---

## 📁 Repository Structure

- [`index.html`](index.html): Web Site Index dashboard & 30-day Sync & Change History viewer served via GitHub Pages.
- [`mods/`](mods): Custom PowerShell scripts, Winget parameter mods (`*-custom.txt`, `*-override.txt`, `*-arguments.txt`), and tracked fallback copies of Romanitho's default WAU templates/functions (`_*`, refreshed live during each Pages build) served via `MODSPATH`.
- [`config/user_excluded_apps.txt`](config/user_excluded_apps.txt): File for your permanent custom app exclusions.
- [`config/default_excluded_apps.txt`](config/default_excluded_apps.txt): Tracked fallback copy of WAU default exclusions.
- [`install/install.cmd`](install/install.cmd) & [`install/install.ps1`](install/install.ps1): One-click installer scripts configured with remote GitHub Pages URLs.
- [`scripts/Update-ExcludedApps.ps1`](scripts/Update-ExcludedApps.ps1): PowerShell 5.1 script generating the exclusion list, diffs, 30-day history, and Pages staging directory (`-SiteOutputDir`).
- [`.github/workflows/update-excluded-apps.yml`](.github/workflows/update-excluded-apps.yml): GitHub Actions workflow building and deploying GitHub Pages (`actions/deploy-pages`).

> **GitHub Pages Setup Note:** Under **Settings → Pages → Build and deployment → Source**, ensure **GitHub Actions** is selected.

---

## ⚙️ Winget-AutoUpdate Configuration (`LISTPATH` & `MODSPATH`)

To configure Winget-AutoUpdate on client PCs to fetch your rules and mods:

- **LISTPATH:**
  ```text
  https://itiggy.github.io/winget-autoupdate-config/list/
  ```
- **MODSPATH:**
  ```text
  https://itiggy.github.io/winget-autoupdate-config/mods/
  ```

---

## 🛠️ Workstation Download & Installation

### Option 1: 1-Click Download via Site Index (Web Browser)
Visit [https://itiggy.github.io/winget-autoupdate-config/](https://itiggy.github.io/winget-autoupdate-config/) and click **"Download Installer Bundle (cmd + ps1)"**.  
Both `install.cmd` and `install.ps1` will be downloaded cleanly to your downloads folder with exact **UTF-8 / UTF-8 BOM** and **CRLF (`\r\n`)** encodings.

Double-click `install.cmd` (auto-elevates to Administrator).

### Option 2: Direct Terminal Download (PowerShell)
Run this command in Windows PowerShell:
```powershell
'cmd', 'ps1' | ForEach-Object { Invoke-WebRequest -UseBasicParsing -Uri "https://itiggy.github.io/winget-autoupdate-config/install/install.$_" -OutFile "install.$_" }
```

### Run Generator Locally
```powershell
pwsh ./scripts/Update-ExcludedApps.ps1 -DaysThreshold 5 -SiteOutputDir ./_site -Verbose
```
