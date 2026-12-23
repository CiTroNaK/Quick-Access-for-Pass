# Run Proxy reference

Run Proxy returns configured environment variables to the trusted `qa-run` helper after peer verification and authorization. It listens on the owner-only socket `~/.local/share/quick-access/run.sock`.

The [setup guide](run-proxy.md) covers profiles, aliases, executable wrappers, and decision removal.

## Profiles and secret resolution

A profile maps environment-variable names to a field of a Pass item. Each mapping is bound to the vault ID, item ID and field, chosen with **Add from Pass…**. Typed `pass://` references are not offered for new mappings.

Built-in fields are bound by kind, and custom fields by name, including their section. A renamed custom field must be picked again.

For `qa-run --profile github-cli -- gh auth status`, Quick Access resolves the profile and returns approved values. The helper then starts `gh auth status` with those variables in its environment.

### Preparation and release

Quick Access reads each mapped item once per request, unless its values are still cached. It first checks synced metadata: an item that was moved to trash, deleted or moved to another vault is not read, and its variable needs re-picking. Otherwise it reads the item from its authorized usable [Offline Mode](offline-mode.md) copy when one exists, without calling Pass CLI, otherwise with `pass-cli item view`. It does not use `pass-cli run`. An offline read does not mark the item as used in Proton Pass.

Items are read and every field is checked before the authorization prompt. Values are released only after approval, after a revocation check and inside each offline copy's release check. A lock during the prompt that leaves Quick Access locked denies the request, and so does removing an offline copy or changing the profile. Any other lock or revocation during the prompt also denies it, even after Touch ID succeeds. The one exception is an inactivity timeout noticed only when you approve: Quick Access then reads the items again, without a second prompt, and releases nothing read before it.

If any mapping fails, the command gets no environment. The error sent to `qa-run` contains only the variable name and one category: needs re-picking, unavailable or field missing.

### Memory cache

A profile can cache values read through Pass CLI in memory for its configured duration. Values from offline copies and one-time codes are never cached: each request computes a current code, reading its item again when needed. A one-time code field set to **URI** can be cached. Cached values are reused only while synced metadata still lists their item as active in its vault; otherwise the profile's cache is cleared and the variable needs re-picking. Locking Quick Access or the Mac, sleep, logout or session reset, a lost Pass CLI session, saving a profile, stopping the Run or SSH proxy and changing the SSH vault filter clear the cache. The inactivity auto-lock takes effect at the next use. The cache is separate from authorization decisions. Wiping memory is best effort.

### Migrating typed references

Mappings saved by earlier versions are converted at launch and after each successful sync, using synced metadata:

- Vault and item are IDs only when both look like IDs, otherwise the exact vault name and item title.
- The field is matched case-insensitively against Pass CLI's field names and aliases.
- A reference whose vault or item is not synced yet waits and is retried.
- A reference that is unparseable, ambiguous, points to an inactive item or names an unknown field needs re-picking. It is never bound automatically later.
- A stored value without `pass://` is passed through unchanged. A reference with surrounding text needs re-picking.

### Limitations

- Fields in identity extra sections, and in SSH key or Wi-Fi item sections, cannot be bound. References to them need re-picking and no replacement can be picked.
- Picked extra (custom) TOTP fields resolve to the current code, and the picker offers no URI choice for them. A migrated `?totp=uri` reference keeps the URI.
- Custom fields are offered only when they had a value at the last sync.

## Peer verification and requester identity

Run rejects unverified clients. Accepted clients are trusted signed apps and the bundled `qa-run` helper.

A verified helper uses parent attribution for its requesting app identity. The helper itself does not become an authorization identity. A detached helper retains identifier `unknown`, even if display metadata suggests a terminal name.

Unverified requests fail before prompt-context lookup. [Terminal-host context](terminal-hosts.md) describes the separate display-only mappings and Herdr lookup.

## Exact-command scope

The prompt defaults to **Exact command**. Exact identity includes the complete ordered arguments received from `qa-run`: executable string, flags, values, empty arguments, and argument boundaries.

Matching uses literal UTF-8 bytes without normalization or shell parsing. `gh api "user repos"` differs from `gh api user repos`. Changes in argument order or grouping also produce a different identity.

The human-readable command text preserves boundaries with quoting and escaping where needed. It is display text, not a shell command or matching key.

App identity and profile remain separate authorization checks. Exact scope does not bind the working directory, environment, or executable contents. The same executable string can later name a changed binary. Version commands such as `gh --version` are not automatically approved.

## Prefixes and decision precedence

**Broader scope** choices use command-prefix matching and require explicit selection. They can match commands with different arguments. Existing broad approvals and denials remain valid without migration or reset.

Lookup checks exact scope first, then prefixes from narrowest to broadest, across session and persistent decisions. A broad session approval cannot override a more specific persistent denial. Session wins only within the same scope.

Approval and denial support the existing durations, including Forever. **Do Not Remember** avoids persistence but still uses a 10-second in-memory burst cache for either outcome.

An initially matching denial prevents secret resolution. A queued request is checked again before its prompt. A newly matching queued denial prevents release to the helper but cannot undo resolution that already happened. Released values cannot be recalled.

## Stored command text

Exact matching uses `exact-argv-v1` and the unchanged full SHA256 digest over received arguments. The digest is not encryption and is not shown in Settings.

Remembered decisions also store the full received command text in the encrypted Run authorization table. Caller-supplied arguments can contain tokens or passwords. This persistence is not guaranteed redacted or secret-free.

Resolved profile variables, fetched Pass secrets, and offline snapshots never enter that text. Full command text does not enter public logs, FTS, UserDefaults, App Group storage, or an unencrypted sidecar. Explicit broader prefixes retain their literal value.

Settings shows the stored text and a localized **Exact command**, **Command prefix**, or **Unknown matching type** description. Rows also show outcome, profile, and expiration. Typed app, profile, type, and value determine matching and uniqueness. Stable row IDs determine selection and removal. Labels never authorize.

## Migration and removal

The v14 migration removes only strictly valid legacy exact-v1 fingerprint-only decisions because their command text cannot be recovered. Malformed exact-looking values, literal prefixes, and other rows remain prefix decisions.

Removing an exact row does not guarantee a new prompt. Another broad decision or live burst-cache entry can still apply. The [decision-management steps](run-proxy.md#remove-a-remembered-decision) cover removal without changing Run profiles.

The [Run Proxy security boundary](../SECURITY.md#run-proxy-authorization-boundary) defines the persistence and release limits.
