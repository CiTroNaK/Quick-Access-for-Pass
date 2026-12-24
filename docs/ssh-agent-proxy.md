# Authorize SSH signing with Touch ID

Use SSH Agent Proxy to require authorization when a local app asks to sign with an SSH key stored in Proton Pass. Quick Access runs its own SSH agent; it does not use the `pass-cli ssh-agent` daemon. This integration is optional and never hands private keys to clients.

## Enable the proxy

1. Open **Settings → SSH**.
2. Enable **Enable SSH proxy**.
3. Add the following entry to `~/.ssh/config`:

```sshconfig
Host *
	IdentityAgent "~/.ssh/quick-access-agent.sock"
```

4. Start an SSH operation, such as `git fetch` in an SSH-backed repository.
5. Approve the request when Quick Access shows its authorization prompt.

Quick Access listens at `~/.ssh/quick-access-agent.sock`. It offers the SSH key items found by the last sync, without authorization. Signing requires a decision. A matching cached approval can avoid another prompt, while a cached denial rejects the request.

If you upgrade from a version that forwarded to Proton Pass's agent, your SSH configuration stays the same. The **Upstream socket** setting is gone, and Quick Access stops the daemon it started on the default socket once. A daemon on a custom socket keeps running. Keys appear after the first sync with the new version.

## Offline signing and key memory

After approval, Quick Access uses an authorized usable [Offline Mode](offline-mode.md) copy of the key item when one exists, without calling Pass CLI. Otherwise it reads the item with `pass-cli item view`. A key that is not in memory, has no usable copy and cannot be read because Pass CLI is unavailable is refused without a prompt.

Keys read through Pass CLI, and passphrase-protected keys from offline copies, stay decrypted in memory so later signatures are fast. Unencrypted keys with an offline copy are read again for each signature. There is no timer. Memory is revoked when:

- Quick Access locks, or the Mac locks or sleeps
- you log out, sign in again or reset the session, or Pass CLI reports a lost or unreadable session
- the SSH or Run proxy stops, you change the SSH vault filter, or you save a Run profile
- Quick Access quits

The inactivity auto-lock takes effect at the next use. After each successful sync, keys whose item changed, was deleted or is outside the SSH vault filter are removed from memory. Removing an offline copy, turning off a vault or folder, or purging offline data removes every key unlocked from an offline copy. Keys read through Pass CLI stay. Wiping memory is best effort.

## Supported keys

- Ed25519, ECDSA (P-256, P-384, P-521) and RSA (`ssh-rsa`, `rsa-sha2-256` and `rsa-sha2-512` signatures)
- OpenSSH private keys, unencrypted or encrypted with bcrypt and `aes256-ctr`, `aes256-cbc` or `aes256-gcm@openssh.com`
- unencrypted RSA PEM keys (PKCS#1 or PKCS#8)

The passphrase of an encrypted key must be in the item's own extra fields. Text or hidden fields named like a passphrase or password are tried first, then other hidden fields.

DSA, security-key (`sk-`), certificate and post-quantum keys, and encrypted PEM keys, are not offered. **Settings → SSH → Show Keys…** lists each key as **Available offline**, **Needs Pass CLI** or **Unsupported key type**. The agent refuses `ssh-add`, locking and protocol extensions.

## Limit exposed vaults

In **Settings → SSH**, select the vaults that the proxy can expose. Use this filter when unrelated vaults contain SSH keys you do not want clients to see.

## Review approvals and denials

1. Open **Settings → SSH → Manage SSH decisions…**.
2. Review the requesting app, command or host context, key fingerprint, and expiration.
3. Use **Remove** on a decision you no longer want.
4. Use **Done** or Escape to close the sheet.

Both approvals and denials can be remembered for a selected duration. The short in-memory session cache and persistent decisions use the same app, command or host, and key context. A different command or host approval cannot override a matching denial.

## Review BatchMode probes

For noninteractive requests such as `ssh -o BatchMode=yes`, review SSH probe decisions in the main SSH settings. BatchMode probes are denied by default and handled separately from ordinary authorization prompts. Decisions are keyed by fingerprint and host.

## Adjust requester details

Use **Settings → Integrations** for terminal names and optional Herdr pane details. Use **Show command for apps** in SSH settings for the separate per-app command-display behavior.

The prompt remains usable without extra metadata. Display labels and pane details never change authorization or remembered decisions. See [Terminal-host context](terminal-hosts.md) for lookup limits and privacy rules.

## Restore missing keys or blocked signing

1. Confirm **Enable SSH proxy** is on.
2. Check that `IdentityAgent` names `~/.ssh/quick-access-agent.sock`.
3. Sync, so new or changed SSH key items are listed, and check them with **Show Keys…**.
4. Check the SSH status row in Settings. It shows as degraded while Pass CLI is logged out or failing; keys with an offline copy can still sign. A sign-out by [Signed in only while in use](pass-cli.md#signed-in-only-while-in-use) is expected and does not degrade it.
5. Review vault filters and remembered denials.

If a GUI app differs from Terminal, review that app's command-display and remembered-decision settings. Do not assume a terminal approval covers the GUI app.

The socket is local and owner-only. Clients receive signatures, never private keys. Quick Access stores private keys on disk only inside encrypted Offline Mode copies that you selected. See the [security policy](../SECURITY.md) for the shared authorization and requester-presentation limits.
