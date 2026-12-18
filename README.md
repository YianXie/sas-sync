# SAS Sync

A small native macOS app for Singapore American School students that brings three things into one window:

- **HS Daily Bulletin → short, personalized summaries.** You get a "⭐ For you" section, new items at the top, and everything else folded away.
- **Weekly SAS eNews → the same kind of summary.** The [eNews](https://www.sas.edu.sg/enews) is written for parents of every division; SAS Sync pulls out what matters to a high schooler.
- **Toddle assignments → Google Tasks.** It syncs Toddle calendar tasks and reminder/due-date emails into a "School" task list.

<img src="Resources/icon_preview.png" width="96" alt="SAS Sync icon">

## Features

- **Assignments:** open tasks are grouped as Overdue, Today, Tomorrow, Next 7 days and Later. Use **Sync Now** to pull from Toddle, and check off a task to complete it in Google Tasks.
- **Bulletins:** browse the last 60 days, read each summary in the app, and **Regenerate** any day with your current settings.
- **eNews:** the page at sas.edu.sg/enews is checked on Thursday/Friday afternoons (it's published the last school day of the week, usually Friday ~3:15 PM). Each issue is archived locally, so you can read the summary or the **Full eNews** for past weeks even after the page moves on. Posts that repeat from last week are tagged so the summary can focus on what's new.
- **Settings:** turn summary sections on or off, set item limits and the urgent-deadline window, add extra instructions, and edit an interests profile. You can also set the assignment look-ahead, choose notifications, and pause or resume each automatic job.
- **Pause (holidays):** the toolbar's Pause menu stops every automatic job at once — until you resume, or until a date, after which the Mac turns them back on by itself (a small `SAS Sync auto-resume` Hermes job checks every 15 minutes while a timed pause is active). Resuming restores exactly the jobs that were on.
- **Notifications:** clickable macOS pop-ups with a custom icon.
- **iPhone app:** read summaries, check off and sync assignments, regenerate summaries and change settings from your phone. The Mac still does the work; the phone connects to it over Wi-Fi or [Tailscale](https://tailscale.com).
- **Sign-in:** one Google sign-in covers everything. Gmail and Calendar access is read-only, and Tasks access is read/write.

## How it works

```
Gmail + Toddle calendar ──► backend/*.py ──► Hermes cron jobs ──► summary pages · Google Tasks · notifications
                                  ▲                                            │
                                  └──────── SAS Sync.app (SwiftUI) ◄───────────┘
```

| File | Purpose |
|---|---|
| `Sources/main.swift` | SwiftUI app; it calls `~/.hermes/scripts/sas_bulletin_cli.sh`, `sas_enews_cli.sh` and `sas_tasks_cli.sh` |
| `backend/sas_google.py` | Shared Google OAuth (one token) |
| `backend/sas_bulletin.py` | Fetches bulletins, tags sections NEW/REPEAT, renders HTML, handles regenerate requests |
| `backend/sas_enews.py` | Fetches and archives the weekly eNews page, splits it by section, tags posts NEW/REPEAT, handles regenerate requests |
| `backend/sas_tasks.py` | Syncs Toddle to the Google Tasks "School" list without duplicates, and handles completing tasks |
| `backend/sas_server.py` | Authenticated HTTP API for the iPhone app (runs as a LaunchAgent; wraps the same CLIs) |
| `Shared/Models.swift` | Data models shared by the Mac and iPhone apps |
| `iOS/` | iPhone app (Xcode project `iOS/SASSync.xcodeproj`) |
| `backend/cron-prompts.md` | The four [Hermes](https://hermes-agent.nousresearch.com) scheduled jobs |

## Requirements

- macOS 14+ and Xcode command-line tools (Swift)
- [Hermes Agent](https://hermes-agent.nousresearch.com) with the jobs in `backend/cron-prompts.md`
- Python with `google-auth-oauthlib`, `google-api-python-client` and `markdown`
- `brew install terminal-notifier`
- A Google Cloud OAuth "Desktop app" client with the Gmail, Calendar and Tasks APIs enabled, saved as `~/.hermes/google_client_secret.json`
- Toddle calendar subscribed in Google Calendar (with a calendar name containing "Toddle")

## Setup

```bash
cp backend/*.py backend/*.sh ~/.hermes/scripts/
chmod +x ~/.hermes/scripts/*.sh
./build.sh            # builds and installs ~/Applications/SAS Sync.app
```

Open the app and sign in with your school Google account. Put your own interests in `~/.hermes/sas_bulletins/profile.md` (Settings → Bulletin → Edit My Interests Profile).

## iPhone

1. On the Mac: **Settings → iPhone → Allow SAS Sync on my iPhone**. This installs `~/Library/LaunchAgents/com.ianxie.sassync.server.plist`, which serves `sas_server.py` on port 8787.
2. Open `iOS/SASSync.xcodeproj` in Xcode, choose your iPhone and your team under Signing & Capabilities, and press Run.
3. Scan the QR code from the Mac's iPhone tab with the Camera app and tap **Open in SAS Sync**.

The phone tries the Mac's `.local` name, its LAN IP, and its Tailscale IP, in that order. Every request needs the pairing token. **New Token** in the Mac app unpairs every phone. The Mac has to be awake. When it isn't, the phone shows the last copy it saved.

## Privacy

Your tokens, OAuth client secret, profile, settings and generated summaries stay local under `~/.hermes` and are never committed. The iPhone server only answers requests that carry the pairing token (stored in the iPhone Keychain and in `~/.hermes/sas_bulletins/server.json`). It uses plain HTTP, so use it on your home network or over Tailscale (which is encrypted), not on shared Wi-Fi.

## License

[MIT](LICENSE)
