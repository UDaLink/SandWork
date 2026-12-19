# Security Policy

SandWork handles your local files and API credentials, so security reports are taken seriously.

## Supported versions

| Version | Supported |
| ------- | --------- |
| 0.1.x   | Yes       |

## Reporting a vulnerability

Please **do not** open a public issue for security problems. Instead, use GitHub's private vulnerability reporting on the repository (Security → Report a vulnerability), or contact the maintainers directly if private reporting is unavailable.

Include:

- A description of the issue and its impact
- Steps to reproduce
- Affected version and macOS version
- Any suggested fix or mitigation

We aim to acknowledge reports within 72 hours and to publish a coordinated fix and advisory once a fix is available.

## Security model

- Source files are only read during reference/import and only written during an explicit, user-confirmed Push. Replace pushes create a timestamped backup first.
- All writes performed by the app or AI go through the workspace path guard and the local rule guard engine.
- API keys are stored in the macOS Keychain and never written to workspace files or logs.
- No telemetry is collected. File contents leave the machine only when the user configures a remote model provider.