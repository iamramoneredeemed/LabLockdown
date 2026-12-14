# LabLockdown: locking down the lab PCs

For 18 Windows 11 Pro lab PCs that are Entra ID joined (no Intune). Each PC has one Entra standard
account for students (pines01 to pines18 @divineacademy.com). `LabStudent` is a local test account.

## Files

| File | Purpose |
|---|---|
| `LabLockdown.ps1` | The script that does all the work. |
| `Run-LabLockdown.cmd` | Right-click > **Run as administrator** to apply the lockdown. |
| `Remove-LabLockdown.cmd` | Right-click > **Run as administrator** to undo everything on a PC. |

## What students get vs. what admins get

Student restrictions go into Windows' built-in **"Non-Administrators" local Group Policy**, so they apply
only to accounts that are **not** local administrators, whether local or Entra ID (`AzureAD\...`).
No user names are involved, so pines01 to pines18 are covered automatically. Your admin accounts
(local or M365) see a normal PC.

| Area | Student (non-admin) | Admin |
|---|---|---|
| Wallpaper, themes, colours, screen saver | Locked (optional forced wallpaper) | Normal |
| Settings app & Control Panel (fonts, sleep, display, accounts, apps) | Blocked | Normal |
| Task Manager, Registry Editor, Event Viewer, MMC consoles, msconfig | Blocked | Normal |
| Command Prompt / PowerShell / Terminal | Blocked (use `-AllowCommandLine` for coding classes) | Normal |
| Run box, recent files, Start "recently added", search history | Off | Normal |
| Event logs (Application, System, Setup, PowerShell) | Can't read or clear | Normal |
| Edge/Chrome | History, cookies and downloads list cleared on exit; no saved passwords, autofill, browser sign-in or sync | Normal |
| Installing software / anything needing admin rights | UAC asks for **admin** credentials (or silently denies with `-BlockElevationPrompts`) | Normal |
| Activity History, Windows Recall | Off for everyone | Off |
| Sleep / screen-off timers | Enforced (defaults: screen off 15 min, sleep 60 min, password on wake) | Enforced; change by re-running the script |
| Leftovers from the previous student | **Wiped at every restart**: profiles of accounts matching `-StudentAccounts` are deleted | Admin profiles never touched |
| Changing the shared password | "Change a password" removed from Ctrl+Alt+Del | Normal |

## Deploying to the 18 PCs

There's no Intune, so this is done once per PC, either at the keyboard or over remote desktop.

1. Copy the `LabLockdown` folder to a USB stick.
2. **Test on one PC first** (see the checklist below).
3. On each PC, sign in with an **admin** account, then right-click `Run-LabLockdown.cmd` > **Run as administrator**.
4. Restart the PC.

To change options, edit the last line of `Run-LabLockdown.cmd`, for example:

```
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0LabLockdown.ps1" -SleepMinutes 30 -WallpaperPath "%~dp0wallpaper.jpg"
```

| Option | Effect |
|---|---|
| `-StudentAccounts 'pines*','LabStudent'` | Name patterns of student accounts (the default). Only used to keep them out of Administrators and to choose which profiles are wiped. |
| `-WallpaperPath file` | Forces this image as the student wallpaper. |
| `-DisplayOffMinutes n` / `-SleepMinutes n` | Power timers (0 = never). |
| `-AllowCommandLine` | Let students use cmd, PowerShell and Terminal. |
| `-BlockElevationPrompts` | Students never get an admin password prompt; requests are just denied. |
| `-NoProfileReset` | Keep the student profile between restarts. |
| `-Remove` | Undo everything. |

Re-running the script is safe. It updates the settings and keeps the record of the original values, so `-Remove` still restores them.

## Test checklist (do this on one PC before rolling out)

Sign in as the PC's **pinesNN** Microsoft 365 account and confirm:

- [ ] Right-click desktop > Personalize does nothing or shows a "restrictions" message
- [ ] Settings and Control Panel won't open
- [ ] Ctrl+Shift+Esc (Task Manager) is blocked
- [ ] Win+R does nothing; typing `regedit` or `eventvwr` in Start is blocked
- [ ] Installing a program asks for an **admin** username and password
- [ ] Browse a few sites in Edge, close Edge, reopen it: history is empty
- [ ] Ctrl+Alt+Del has no "Change a password" option
- [ ] Save a file to Desktop, restart, sign in again: the file is gone
- [ ] For pinesNN: first sign-in after a restart takes a little longer (new profile). Check that it's
      acceptable and that no Windows Hello PIN setup or OneDrive setup screen gets in the way.

Then sign in as an **admin** and confirm everything works normally.

## How admins adjust things later

- **Easiest:** edit the options and re-run the script.
- **Click-through:** run `mmc` > File > Add/Remove Snap-in > **Group Policy Object Editor** > Browse >
  **Users** tab > **Non-Administrators**. Every student setting appears there under User Configuration
  and can be changed by hand.
- **Let a teacher read event logs without being an admin:** add them to the local **Event Log Readers** group.
- **Logs:** `C:\ProgramData\LabLockdown\` (admin-only) contains `LabLockdown.log` and `ProfileReset.log`.

## Notes for Entra ID accounts

- Entra users show up as `AzureAD\pines01@divineacademy.com`, with SIDs starting `S-1-12-1-`. Their profile
  folder is usually `C:\Users\pines01` (sometimes `pines01.DIVINEACADEMY`). The profile wipe checks the
  folder name and the account name, and never deletes a profile that is in use or belongs to a direct
  member of Administrators.
- Make sure **no admin account name matches `pines*`**, because those profiles would be wiped.
- A student can still change the pinesNN password on the web (myaccount.microsoft.com). To prevent
  that, block self-service password change for these accounts in Entra.
- **If you add Intune later,** Intune policies override these local settings where they overlap. Move
  the settings into Intune at that point, rather than running both.

## Limits you should know about (Windows 11 Pro without Intune)

- **App blocking is by file name.** A determined student could copy `powershell.exe`, rename it,
  and run it. The copy still has only student rights, so it can't change system settings or read
  the locked logs, but true app allow-listing needs **App Control for Business / AppLocker**, and
  that's much easier to manage with Intune.
- **Per-user installs:** some apps (and fonts, via right-click > Install) can be installed into
  the student's own profile without admin rights. They only last until the next restart, because
  the profile is wiped.
- **Restart between classes** to get a clean slate. Signing out alone clears browser data and
  recent files, but not files saved to the Desktop or Downloads.
- **The Microsoft Store** can't be fully blocked by policy on the Pro edition.
- **Admin accounts:** on an Entra-joined PC, the local admins are the Entra Global Admins,
  "Microsoft Entra joined device local administrators", and the person who joined the device. Make sure at
  least one of those can sign in before you start. Consider **Windows LAPS** for a per-PC admin password.

**Longer term:** many Microsoft 365 Education plans include **Intune for Education**. With it, you could
push all of this to the 18 PCs (and any future ones) from one web console instead of visiting each PC.
