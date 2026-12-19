# What's new in 1.8.0

[Русская версия](whats-new-1.8.ru.md)

For the people who use the CRM and the admins who set it up. Installing the
update is described in the
[setup guide](setup-guide.md#updating-from-17x-to-180).

## For everyone

- **Everyone signs in once more after the update.** The first sign-in
  usually also asks for a code sent by email.
- **Safer sign-in.** A new password needs at least 12 characters, and very
  common passwords are refused. Your current password keeps working. In
  **Profile → Account** you see the devices you're signed in on, and can sign
  out one of them or all.
- **Faster lists.** The player list opens faster, especially with a lot of
  data. Long lists now go page by page.
- **Clearer message statuses.** An email or SMS that failed says why. A
  message that couldn't be sent for an hour is marked as not sent, instead of
  reaching the player late.
- **Easier support.** Error messages carry a **Reference** number. Copy it and
  send it to support: it leads straight to the problem.

## Calls

- **Dialing campaigns (Voiso).** Pick players or leads, the phone lines, the
  managers and the calling hours. The CRM dials, connects answered calls to a
  manager and shows the progress. It can send a message after a missed call or
  after a conversation. Try a small campaign first.
- **Live calls.** Team leads, project managers and admins see the calls in
  progress and get the Voiso codes to listen in or join.
- **Call notes.** Add a note to any call, with or without a call result.

## For admins

- **Several email and SMS channels in one project**, each with its own name
  and countries. One of them is the default.
- **More ways to connect providers:** any SMTP server for email, and SMS or
  phone providers with a simple HTTP API. For anything else, your developers
  can build a small bridge from our public contract; the one for phone systems
  is still a beta.
- **Find problems yourself.** Send a test message, and see a channel's latest
  requests and what your game platform sent or had refused.
- **End all sessions** of a user in **Settings → Users**.

## For the super admin

- **System page.** It says whether the installation works, and what to do when
  it doesn't.
- **Licence in the panel.** Paste a new key on the **License** page; no restart.
  An expired licence no longer stops the CRM: everything works for 14 more
  days, then sending, calls, bonus grants and campaigns pause until a new key
  is entered.
- **News about new versions** by email and in the panel.

## For the server administrator

- **Safer updates.** The update checks the server first, makes a way back
  before it changes the database, and can return to the previous version.
- **Monitoring** (optional): dashboards, logs and alerts by email. See
  [Monitoring](monitoring.md).
- **Nightly backups** of the bundled database into your storage bucket. See
  [Backups and restore](backups.md).
