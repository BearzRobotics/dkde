# Email (and text) reminders

Asked 2026-12-23: can reminders also go out by email or text, or is that too complicated?

Status: planned, not started. Today every reminder (events, and to-dos with a due time) is a desktop notification from the panel (`src/panel/reminders.zig` through `common.notify`).

## Email

- Optional per event or to-do ("also email me"), off by default; nothing is sent until the person adds a mail account.
- An SMTP account (host, port, user, TLS) in Settings > Online accounts, password in the keyring like the CalDAV password. A local `sendmail` or `msmtp` may be used instead.
- Sent from the panel's reminder timer, so it only happens while the person is logged in. Sending when the computer is off needs a server: the CalDAV server's own alarm emails (some servers do this from an iCalendar VALARM with ACTION:EMAIL, which the sync would then carry).
- Needs a TLS SMTP client (STARTTLS and implicit TLS), an outbox so a failed send is retried and never sent twice, and a clear "last sent" status.

## Text messages

- Only through an email-to-text gateway address given as a recipient (many carriers have shut these down), so no extra code once email exists.
- No paid SMS service (Twilio and similar) unless the owner asks for one explicitly: it needs an account and key and sends the reminder text to a third party.
