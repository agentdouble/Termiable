# Password for Agents — native browser adapter

Mimpli and Password for Agents remain independent repositories and releases.
Mimpli builds without the PFA checkout, Swift modules or extension. The adapter
speaks `mimpli-v1` to the separately installed macOS companion. The authoritative
contract lives in `agentdouble/password-for-agents`, `docs/NativeBrowserProtocol.md`.

- PFA owns the dedicated Keychain item, account and grant policy, app admission,
  pending captures, one-use approvals, redaction and fixed JavaScript login/capture.
- Mimpli owns the native key button/panel, authenticated IPC client, CEF isolated
  world, real AppKit submission intent, origin restriction and pane/tab ownership.
- `NativePasswords` has no browser/terminal dependency. `ChromiumPasswords` is the
  browser adapter. MCP exposes `browser_accounts` and `browser_login`, never UI
  management, the private broker messages, JavaScript or a credential field.

## User flow

Open the browser key → Connecter Password for Agents → native macOS unlock and
pairing confirmation in the companion. Existing saved accounts appear immediately.
Enable Agents only for chosen accounts. Enable “Retenir mes connexions sur ce site”
before a manual sign-in; save the resulting proposal explicitly. Saving a login
never grants agent access.

Agents list opaque account references, open the saved origin in an owned tab, call
`browser_login`, then read to confirm the website session. Protected clicks/fills
need a one-use native decision. MFA, passkeys, CAPTCHA, nonstandard forms and
protected screenshots/keyboard/dialog actions require the user.

A protected click or fill brings its owned tab and native key panel forward inside
Mimpli. The browser transport allows the companion's 45-second one-use decision
to finish before its response deadline. A response timeout is reported separately
from a missing controller; read the tab before retrying an uncertain action.

An off-origin sign-in redirect stays blocked and shows its destination origin in
the tab and agent result. The user can choose “Ouvrir ce site” in the native browser
to release this tab's account lease and continue. This does not authorize credentials
on the destination, persist a new grant, or relax popup origin restrictions. Redirect
paths and query parameters remain native data and are omitted from the agent notice.

Popups inherit the exact-origin navigation restriction before their first load,
including redirects and nested popups. They receive no account lease. An inherited
`about:blank` window stays protected even if the opener writes content into it;
agent content actions are denied until it loads the authorized site and obtains
its own lease. Closing it remains available.

After initial use, a locked, missing, incompatible or unpaired broker fails closed
for agent content actions. Disconnecting does not clear this requirement or site
cookies. Reconnect the companion to resume browsing. Public browsing works without
PFA before initial connection. The dedicated CEF profile is shared: avoid concurrent
different accounts for the same site. Revocation prevents broker commands, not a
website sign-out. Free-form code under the same macOS user remains outside this
bounded-tool protection.

## Identity and upgrades

The socket server's kernel PID must be the signed PFA application, Team LJ44JWQ586.
PFA derives Mimpli's designated code requirement and canonical path from its kernel
peer PID. A native user decision pairs that identity; bundle ID or PID arguments
cannot grant admission. Dev and stable IDs are separate. Default ad-hoc Dev builds
pin the exact code hash and need pairing again after rebuild; a stable Developer ID
requirement survives valid updates. The existing Chrome admission policy is separate.
Protocol mismatch gives an actionable update error instead of a fallback channel.

## Tests

`swift test` covers protocol compatibility, non-blocking UI polling, owned-tab checks
and the browser components. The disposable native journey requires each repository
explicitly, only for testing:

```sh
swift build --product MimpliPasswordsFixture
# In the independent PFA checkout: swift build --product pfa-native-fixture
python3 scripts/test-passwords-integration.py --pfa /path/to/password-for-agents
```

Both fixture executables are debug-only and excluded from application bundles.
The PFA fixture always uses MemoryVault and fake identities/credentials; the CEF
fixture uses its own app ID, profile and socket. There is no production environment
flag to bypass signature verification or redirect the credential socket. Use
`--leave-open` for a native UI/capture check at 390 points and stop it via the
printed disposable `stop` path.
Add `--leave-open --navigation-preview` to inspect the blocked destination and
exercise the native handoff at 390 points using only the disposable test sites.
The journey checks popup redirects against a second loopback origin, nested and
same-origin popups, separate leases and denied reads/images/keys on blank popups.
