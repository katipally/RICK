# Security policy

## Reporting a vulnerability

Do not open a public issue, pull request or discussion for a security problem.

Report it privately through GitHub:

1. Open the [Security tab](https://github.com/katipally/RICK/security) of the repository.
2. Choose **Report a vulnerability**, or go straight to [the report form](https://github.com/katipally/RICK/security/advisories/new).
3. Fill in the form. Only you and the maintainer can see it.

If the form is not available, open a public issue that says only that you have a security report and contains no details. The maintainer will reply with a way to continue privately.

## What to include

- What the problem is and what an attacker gains from it.
- The Rick version (Settings, General, Advanced, About, version line), your macOS version and your Mac model.
- The steps to reproduce it, or a proof of concept.
- Which part is affected, if you know: the app, the engine, the `rick` command, the shell sandbox, approvals, the computer-use driver, the iPhone link or an MCP server connection.
- Redact API keys, tokens and personal data from anything you attach.

## Scope

In scope:

- Anything in this repository that ships in Rick: the macOS app, the `rick` command line tool, the engine and its helpers, the iPhone companion and the Rust driver in `Driver/`.
- Ways around the safety checks Rick documents: the approval cards, the Seatbelt shell sandbox, the engine's same-team client check, Keychain handling, and the redaction in diagnostics reports.
- Leaks of data that [docs/privacy.md](docs/privacy.md) says stays on the Mac.
- Prompt injection that gets Rick to act without the approval it should have asked for.

Out of scope:

- Bugs in third-party software that Rick uses. Report those upstream. If Rick makes one worse, tell us.
- Problems that need an already-compromised Mac, or physical access to an unlocked one.
- Behavior of a model or provider you connected, such as wrong answers.
- Forks, or builds signed with someone else's certificate, where the problem comes from the change.

## Supported versions

Rick is early software. Only the latest release and the current `main` branch get fixes.

## What to expect

This is a one-person project, so there is no formal response time. Reports are read, and the reporter is told what is decided. A fix is released first and described publicly afterward, with credit if you want it.
