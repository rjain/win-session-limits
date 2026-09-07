# SessionLimits

Daily screen-time quotas and curfew hours for **Windows local accounts**, administered from PowerShell.

Built because nothing off the shelf fit: Microsoft Family Safety requires Microsoft accounts, `net user /times` has no concept of a quota, and the free alternatives all run in user context where a standard user can end them from Task Manager.

No service to write, no dependencies, no licence fee. Everything below ships with Windows.

---

## What it does

- **Daily quota** per user, per day of week (e.g. 90 minutes every day, or 60 weekdays / 180 weekends).
- **Curfew** windows per day (e.g. usable only 08:00–20:00). Windows may wrap past midnight.
- **Warnings** at 15 / 5 / 1 minutes: audible alarm plus a full-screen overlay across all monitors.
- **Forced sign-out** when either limit runs out.
- **Idle time excluded** — no keyboard or mouse input means the clock pauses.
- **Administrators never enforced**, resolved by well-known SID.
- **Tamper-resistant** against a standard (non-admin) user: they cannot stop the scheduler, edit the config, alter the ledger, or escape by changing the clock or timezone.

## Requirements

Windows 10 / 11 **Pro** (Home lacks `msg.exe`), PowerShell 5.1, and an administrator account for setup.

---

## Design

The key realisation: **Task Scheduler is already a tamper-resistant host.** A standard user cannot stop the Task Scheduler service, modify a task they do not own, or kill a `SYSTEM` process. Writing a Windows service adds nothing.

Two tasks, because they must run in different places:

| Task | Runs as | Trigger | Job |
|---|---|---|---|
| `SessionLimits\Enforce` | `SYSTEM` | every 1 min | accounting, decisions, `logoff` |
| `SessionLimits\Notify-<user>` | that user, interactive | on demand | sound + overlay |

**Why the split:** session 0, where `SYSTEM` tasks run, is non-interactive — it has no audio endpoint and no desktop. A warning sound played from there is silently discarded. The notifier must run *inside* the user's own session.

This means the user *can* kill the notifier. That is fine by design: warnings are courtesy, enforcement is not. `Enforce` signs them out regardless.

Built entirely from in-box tools: `quser` (sessions + idle), `msg.exe` (fallback warning), `logoff`, `net user /times` (optional curfew backstop), `icacls`.

### Layout

```
C:\ProgramData\SessionLimits\bin\      code (standard users cannot write)
C:\ProgramData\SessionLimits\
    config.json                      policy      - Users ACE removed
    state.json                       ledger      - Users ACE removed
    sessionlimits.log                events      - Users ACE removed
    public\                          status + warning payloads - Users may READ
```

`public\` is the only window a restricted user can see, and it exposes their own balance, never policy.

---

## Install

```powershell
git clone https://github.com/rjain/win-session-limits.git
cd win-session-limits
.\Install.cmd          # self-elevates; add -SyncLogonHours for the LSA curfew backstop
```

`Install.cmd` handles UAC and execution policy itself, so no flags are needed. It is idempotent — re-run it to upgrade.

Then add a user and verify:

```powershell
& 'C:\ProgramData\SessionLimits\bin\sl.cmd'      # elevated console with the module loaded

Add-SLUser  -User alex -WeekdayMinutes 90 -WeekendMinutes 90
Set-SLCurfew -User alex -Day All -Window 08:00-20:00
Disable-SLUser -User alex                      # observe before enforcing
```

Re-run `Install.cmd` after `Add-SLUser` so the new user's `Notify` task is registered.

> **Run with `Disable-SLUser` for a day first.** Accounting keeps running, nobody is signed out. Compare `Used` against real usage before trusting it. Enforcement ends sessions and destroys unsaved work — earn confidence first.

---

## Usage

Install creates a **"SessionLimits Admin" desktop shortcut** — it opens an elevated PowerShell, loads the module, prints the status table, and leaves you at a working prompt. That is the easiest way in.

Otherwise, `sl` works from any shell (elevated or not) and handles elevation, execution policy and module loading for you:

```powershell
sl                                          # interactive console
sl Get-SLStatus                             # single command
sl Grant-SLBonus -User alex -Minutes 30     # with arguments
```

And because the module is published to a `PSModulePath` location, any **elevated** prompt can just call the commands directly — PowerShell auto-loads them — provided execution policy is not `Restricted`.

`sl-help` prints everything. `sl-menu` is the interactive version. `Get-Help <command> -Full` for detail.

```powershell
Get-SLStatus                                          # dashboard

Grant-SLBonus  -User alex -Minutes 30                 # today only; re-arms warnings
Suspend-SLUser -User alex -Hours 3                    # lift quota AND curfew, self-expiring
Resume-SLUser  -User alex

Set-SLQuota    -User alex -Day All     -Minutes 90    # Mon..Sun | Weekday | Weekend | All
Set-SLQuota    -User alex -Day Weekend -Minutes 180
Set-SLCurfew   -User alex -Day All -Window 24h        # 24h disables curfew
Set-SLIdleThreshold -Minutes 2

Enable-SLUser  -User alex
Disable-SLUser -User alex                             # keep counting, stop enforcing
Reset-SLToday  -User alex
```

The restricted user checks their own balance with:

```powershell
powershell -ExecutionPolicy Bypass -File "C:\ProgramData\SessionLimits\bin\MyTime.ps1"
```

Worth putting on their desktop. A limit you can check is a boundary; one you cannot is a computer that randomly signs you out.

---

## Configuration

`C:\ProgramData\SessionLimits\config.json` (elevated to edit; changes apply on the next tick).

| Key | Meaning |
|---|---|
| `timeZoneId` | **Pinned** zone for all policy evaluation. Set automatically at install. See *Clock tampering*. |
| `dayResetHour` | Hour the logical day rolls over. `4` = 04:00, so a session past midnight does not get a fresh allowance. |
| `idleThresholdMinutes` | Idle minutes before the clock pauses. |
| `warnMinutes` | Warning bands, e.g. `[15, 5, 1]`. |
| `exemptAdministrators` | Never enforce members of `S-1-5-32-544`. |
| `exemptSids` | Additional SIDs to skip. |
| `users.<name>.dailyMinutes` | Per-day quota, keys `Mon`–`Sun`. |
| `users.<name>.curfew` | Per-day window `HH:mm-HH:mm`, or `24h`. |
| `users.<name>.enabled` | Enforcement on/off; accounting continues either way. |

### How a minute is counted

Each tick, for every session in state **Active**:

1. Skip if not managed, disabled, suspended, an administrator, or if the SID will not resolve.
2. If idle ≥ threshold, **do not** increment.
3. `remaining = min(quota + bonus − used, minutes until curfew ends)`.
4. `remaining ≤ 0` → sign out. Otherwise fire any warning band just crossed.

Only `Active` sessions accrue time, so a user switched away via Fast User Switching is paused.

---

## Tamper resistance

Threat model: a **standard, non-admin user who actively tries to defeat it**.

| Attack | Outcome |
|---|---|
| Kill the enforcer | Cannot — `SYSTEM` process, and the scheduler service is not stoppable by them |
| Delete or disable the task | Cannot — tasks are ACL'd in `C:\Windows\System32\Tasks` |
| Edit config or ledger | Cannot — `Users` ACE removed from the data folder |
| Replace the scripts | Cannot — `C:\Program Files` denies standard-user writes |
| Kill the notifier | Succeeds, and changes nothing. Sign-out still happens, just unannounced |
| Set the clock back | Detected; ledger frozen. Also requires `SeSystemtimePrivilege` (admin-only) |
| Jump the clock forward | Day reset requires ≥ 20 h of real **UTC** elapsed |
| **Change the timezone** | No effect — see below |

### Clock tampering

Quota accounting counts **ticks**, never wall-clock deltas, so the counter itself was never manipulable.

The subtle one: `SeSystemtimePrivilege` is admin-only, but **`SeTimeZonePrivilege` is granted to `Users` by default**. A standard user cannot change the clock but *can* change the timezone, shifting local time by up to 26 hours — enough to jump the day boundary for a fresh quota and walk out of curfew.

Any screen-time tool evaluating policy against `Get-Date` is therefore bypassable by a standard user.

SessionLimits derives policy-local time from `UtcNow` plus the **pinned** `timeZoneId` in config. UTC is the trust anchor precisely because a standard user cannot move it.

### What this does *not* stop

- **Anyone with administrator rights.** They can disable everything. Ensure restricted users are standard accounts.
- **Booting another OS from USB** to edit the ledger offline. Needs BitLocker + a BIOS password + locked boot order.
- **A second admin account.** Audit that there is exactly one, with a strong password.

Without those, the software layer is theatre against a determined user. Decide whether that matters for your situation.

---

## Design decisions worth knowing

**Fails open on config errors, closed on tampering.** An unreadable config disables enforcement rather than locking everyone out. A detected clock rollback freezes the ledger rather than granting time.

**Identity by SID, never username.** Accounts get renamed. The Administrators group is resolved by well-known SID `S-1-5-32-544`, since the name is renameable and localized. Enumerated via ADSI, not `Get-LocalGroupMember`, which throws when the group holds an orphaned SID.

**Sign-out, not lock.** `WTSDisconnectSession` would preserve unsaved work, but is not reachable from a scheduled task without P/Invoke. Sign-out is destructive, which is exactly why the first warning is 15 minutes and must be actionable.

**Idle cannot tell "away" from "watching".** Idle is measured purely by input. A low threshold makes passive video watching nearly free; a high one charges the user for genuine breaks. 2–5 minutes is the sensible range. Detecting the difference needs foreground-window or audio-session inspection — deliberately not attempted.

**The atomic ledger** writes to `.tmp` then replaces, so a power cut costs one minute of accounting rather than the day's record.

---

## Troubleshooting

**Nothing is being counted.** Confirm the tick is alive — `state.json` is rewritten every minute:

```powershell
Get-Item C:\ProgramData\SessionLimits\state.json | Select-Object LastWriteTime
Get-ScheduledTask -TaskPath '\SessionLimits\' | Select-Object TaskName, State
```

`Enforce` must show `repeat=PT1M`.

**Warnings appear as a plain popup, no sound or overlay.** The `Notify-<user>` task is missing or failing. Re-run `Install.cmd` and check the verification block at the end.

**`Used` climbs while the user is idle.** Remember the first N minutes of any idle stretch always count — exclusion begins *after* the threshold. Lower it with `Set-SLIdleThreshold`.

**`cannot be loaded because running scripts is disabled`.** Use `sl.cmd` / `Install.cmd`; they pass `-ExecutionPolicy Bypass` themselves. This is a policy check, not a permissions one — elevation alone will not fix it.

**A user was signed out unexpectedly.** Check the log; every logoff records which limit ran out.

```powershell
Get-Content C:\ProgramData\SessionLimits\sessionlimits.log -Tail 40
```

---

## Uninstall

```powershell
.\Install.ps1 -Uninstall
```

Removes tasks and program files, and **leaves data in place** at `C:\ProgramData\SessionLimits`. If you used `-SyncLogonHours`, logon-hour restrictions survive uninstall — clear them separately:

```powershell
net user <name> /times:all
```

---

## Licence

MIT.
