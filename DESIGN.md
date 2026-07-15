# DESIGN.md

This document exists so that you (or an AI assistant you're working with) can
understand, modify, or rebuild logkeeper without repeating the mistakes made
while building it.

It contains the complete specification, the reasoning behind each decision, and
the failure modes discovered by actually running the thing. The reasoning
matters more than the code: several parts of logkeeper look arbitrary until you
know what they're defending against.

**Using this with an AI:** paste this whole file into the conversation, along
with `.claude/hooks/logkeeper.sh`. It is written to be sufficient context on its
own.

A narrative account of how these decisions were reached is in the
[development notes](https://www.markmatsu.com/en/articles/claude-logkeeper-development-notes);
this document is the distilled version.

---

## 1. What the tool does

Claude Code stores each session as JSONL at
`~/.claude/projects/<encoded-project-path>/<session-id>.jsonl`, where the
encoded path is the absolute project path with every non-alphanumeric character
replaced by `-`. `claude --resume` reads those files to restore a session.

In GitHub Codespaces this directory lives in the container's home, not in
`/workspaces`. A container rebuild wipes it; deleting the Codespace wipes it
permanently. There is no server-side history to recover from: Anthropic may
retain data internally under a retention policy, but there is no user-facing way
to pull a Codespace session back, and the claude.ai chat history is a separate
store from Claude Code. **The local JSONL is the only copy.**

logkeeper backs it up automatically, to a private GitHub repository, in two
layers.

## 2. The constraint that determines everything: transcripts contain secrets

**A Claude Code JSONL transcript is not just your prompts and the model's
replies. It contains, verbatim, the contents of every file the agent read and
the output of every command it ran.**

In practice this means a transcript can contain API keys, cloud credentials,
database connection strings, auth tokens, and personal data pulled from a
database during debugging. Anything the agent saw is in there.

Two consequences:

- Never commit a raw transcript in plaintext, not even to a private repo. Git
  history is permanent; removing a leaked secret later requires a history
  rewrite.
- The danger is concentrated in the **tool-call** parts of the transcript. The
  human prompts and the assistant's prose are comparatively safe. The file dumps
  and command outputs are where secrets live.

That asymmetry is the reason for the two-layer design. **If you change one thing
in this tool, do not change this.**

## 3. The two layers

| Path | Contents | Who can read it |
|---|---|---|
| `transcripts/<repo>/<date>-<session>.md` | Plaintext Markdown. **Only** user messages and assistant text. Every `tool_use` and `tool_result` block stripped. | Anyone with repo access. Meant for reading and team sharing. |
| `raw/<repo>/<session>.jsonl.age` | The complete JSONL, `age`-encrypted. | Only holders of a private key. |
| `index.json` | Session metadata: session id, repo, date, paths, and `encrypted: true/false`. | For a viewer. |

Restoring the raw layer into `~/.claude/projects/<encoded-path>/` makes the
session reappear in `claude --resume`.

The extraction filter (in `logkeeper.sh`, step 4) is the security boundary. It
selects only entries whose `type` is `user` or `assistant`, and within those,
only content blocks whose `type` is `text`. Everything else is dropped. **If you
modify this filter, test it against a transcript containing a fake secret in a
`tool_result` and confirm the secret does not appear in the output.**

## 4. Encryption

Use [`age`](https://github.com/FiloSottile/age). Do not hand-roll crypto, and do
not encrypt files directly with RSA: RSA can only encrypt a few hundred bytes.
Real file encryption is hybrid (a symmetric key encrypts the data, and that key
is wrapped with the asymmetric key). `age` does this correctly.

`age` encrypts to **multiple recipients at once**, and each recipient decrypts
with their own private key. There is no shared secret to distribute. This is
what makes team use practical:

- Onboarding: the member generates a keypair locally, sends you only the
  `age1...` public key, and you add one line to `.claude/logkeeper.pub`.
- Offboarding: remove the line. Logs saved *after* that are no longer decryptable
  by them. **Honest limitation:** logs saved *before* removal remain decryptable
  with their old key if they kept the ciphertext. To fully rotate, re-encrypt the
  `raw/` tree to the new recipient list.
- `age` also accepts SSH public keys as recipients, and GitHub publishes every
  user's SSH keys at `https://github.com/<user>.keys` — so a team can skip age
  key generation entirely.

**The private key is generated on a trusted local machine and never leaves it.**
Never commit it; never put it in a Codespaces secret. A private key stored in
GitHub sits next to the ciphertext, which defeats the encryption entirely.

## 5. Trigger: Claude Code hooks, not git hooks

logkeeper runs from Claude Code's `Stop` (fires after every assistant response)
and `SessionEnd` hooks, configured in `.claude/settings.json`.

Three things to know, each of which was a wrong turn first:

**Do not try to use `/export`.** It's an interactive slash command inside the
Claude Code REPL and cannot be invoked from an external script. Parse the JSONL
directly instead — all the data is there anyway.

**Do not use a git commit hook.** The motivating problem is "the container might
vanish at any moment." History accumulates during exploration, *before* any
commit, so a commit-time trigger leaves the most valuable window unprotected.
`Stop` means an abrupt container death costs only the in-flight response.

**Use the `transcript_path` the hook gives you.** The hook receives JSON on
stdin containing `transcript_path` and `session_id`. Do not implement "find the
newest .jsonl in the project directory" — with two concurrent sessions in one
project, that heuristic mixes them up. The hook is handed the exact path, so
sessions can never be confused.

## 6. Configuration

Environment variables take precedence over files.

| Variable | Meaning | File fallback |
|---|---|---|
| `LOGKEEPER_REPO` | Destination `owner/name`. Must be private. | `.claude/logkeeper.conf` |
| `LOGKEEPER_PUBKEY` | age recipient public key(s), whitespace/newline separated. | `.claude/logkeeper.pub` |
| `LOGKEEPER_GH_TOKEN` | PAT for pushing to the logs repo. | (none) |

**The token variable must not be named `GH_TOKEN`.** See §8.

## 7. Error behavior

Three distinct modes, and the distinctions are deliberate:

**Hard stop** (refuse to save anything) when: a required binary is missing, no
destination repo is configured, or **the destination repo is public**. The public
check uses `gh repo view --json visibility` when `gh` is authenticated;
otherwise it falls back to an unauthenticated `GET
https://api.github.com/repos/<repo>` where HTTP 200 *proves* the repo is public
(404 means private-or-nonexistent, which is allowed through — the push will fail
loudly if the repo doesn't exist). This is a hard stop because "save anyway"
would publish transcripts, which is the worst possible outcome.

**Graceful degradation** when no valid age key is found, or encryption fails.
The plaintext transcript is still saved, and in place of the encrypted JSONL,
`raw/<repo>/<session>.ENCRYPTION-ERROR.txt` is written containing the error and
how to fix it. **Rationale:** errors printed in a Codespaces terminal are easily
missed; an error file sitting in the logs repo is not. When a valid key later
appears, the next save deletes the error note and writes the real ciphertext.

**Quiet failure** everywhere else — see §8, "silent failures."

## 8. Failure modes discovered by running it

These are the parts you cannot derive from a specification. Each one cost real
debugging time.

### `GH_TOKEN` is a name already claimed by other tools

The obvious way to give git a token is a Codespaces secret named `GH_TOKEN`. It
works, and it is a trap: `GH_TOKEN` is picked up automatically by both `gh` and
`git` for **every** operation. Set it, and your ordinary `git push` to your
working repo starts authenticating with the logs-repo PAT, failing with "Write
access not granted" — using a token you deliberately gave minimal permissions.

Widening the PAT to cover the working repo "fixes" this by throwing away the
least-privilege property that made a fine-grained token worth using. The correct
fix is to stop using the magic name: `LOGKEEPER_GH_TOKEN`, read first by the
hook, with `GH_TOKEN`/`GITHUB_TOKEN` accepted only as fallbacks. Ordinary pushes
then keep using the Codespace's default token.

*Lesson: an environment variable is a namespace shared with every tool on the
box, and some names are spoken for.*

### git does not use your token by itself

Setting `LOGKEEPER_GH_TOKEN` is not enough. A bare `https://github.com/...` clone
or push URL relies on git's ambient credentials, which in a Codespace are scoped
to the *working* repo. `gh auth status` succeeding is a red herring — that's
`gh`'s auth, not `git`'s.

The hook must build an authenticated URL:
`https://x-access-token:${TOKEN}@github.com/${LOGKEEPER_REPO}.git`. It must also
handle the first push into an empty repo by setting the upstream branch
(`git push -u origin <branch>`).

Diagnostic tell: `warning: You appear to have cloned an empty repository`
immediately before the push failure. This is why the hook captures git's stderr
to a file and prints the real message rather than a generic "push failed" —
**keep that behavior when modifying error handling.**

### Codespaces secrets with no repository access are injected nowhere

A freshly created Codespaces secret has empty "Repository access" (the list shows
"0 repositories"), and such a secret is injected into **no** Codespace. Symptom:
`LOGKEEPER_REPO env var is not set` even though you created it.

There are two similarly-named settings and confusing them is the most common
setup failure:

| Setting | Location | Select |
|---|---|---|
| **Codespaces secret** → Repository access | Settings → Codespaces → Secrets | the **working** repo (which Codespaces receive the value) |
| **Fine-grained PAT** → Repository access | Developer settings → Tokens | the **logs** repo (what the token may write to) |

Selecting the logs repo on the *secret* is the trap: you never run a Codespace
from the logs repo, so the value goes nowhere. Secrets are also injected only at
container start, so a restart is required after changing them.

### `set -e` plus a broken third-party apt repo bricks setup

The Codespaces `universal` image ships an apt repo (yarn) with an expired
signing key, which makes `apt-get update` return a non-zero exit code even though
the packages you need are available. With `set -euo pipefail` at the top of
`setup.sh`, that aborts the whole script before installing `age` and `jq`, and
Codespace creation reports failure.

`setup.sh` therefore **deliberately does not use `set -e`**. It tolerates a noisy
`apt-get update`, retries the install tolerating unsigned repos as a fallback,
reports what is still missing, and **always exits 0**. A setup convenience script
must never leave the environment in a failed state over something incidental.

*If you add steps to `setup.sh`, preserve this property.*

### Failures are silent, and that is a deliberate trade

logkeeper writes all messages to **stderr and nothing to stdout**. Hook stderr is
only surfaced in Claude Code's transcript view (`Ctrl+O`) or under `--debug`, and
in a browser-based Codespace with the VS Code extension you will realistically
never see it. **The symptom of a broken logkeeper is simply that no new files
appear in the logs repo.**

Claude Code does offer a proper channel: a hook may return JSON on stdout with a
`systemMessage` field, which Claude Code displays. **We deliberately do not use
it.** Claude Code *parses* hook stdout as JSON. This script shells out to `git`,
`age`, `jq`, and `curl`; if any of them ever emits an unexpected line on stdout,
the JSON is corrupted and the session breaks. Keeping stdout inert means the
backup tool cannot damage the session it's backing up. The cost is quiet
failures, which the README documents honestly.

**If you are tempted to add `systemMessage` output, understand this trade first.**
If you do it, you must guarantee that nothing else in the script can ever write
to stdout.

The better fix belongs elsewhere: a viewer showing "last transcript saved N hours
ago" would make a stalled backup obvious without touching stdout.

### The JSONL format is internal and unversioned

Anthropic's docs state the entry format may change between versions and warn
against scripts that parse it directly. The extraction filter therefore
**silently ignores unknown entry types** rather than failing. Preserve that
forward-compatibility property. Expect to update the filter if a breaking change
lands.

## 9. Files

```
.claude/settings.json         hooks: Stop + SessionEnd -> bash "$CLAUDE_PROJECT_DIR/.claude/hooks/logkeeper.sh"
.claude/hooks/logkeeper.sh    the entire tool (bash; needs jq, age, git, curl)
.claude/logkeeper.conf        optional; LOGKEEPER_REPO env var wins
.claude/logkeeper.pub         optional; LOGKEEPER_PUBKEY env var wins; one key per line, # comments ignored
.devcontainer/devcontainer.json
.devcontainer/setup.sh
```

`devcontainer.json` uses `mcr.microsoft.com/devcontainers/base:ubuntu` (first
build ~2-3 min). The `universal:2` image also works but takes ~10 min on first
build because it's several GB. Features: `node` (required by the Claude Code
feature — `base:ubuntu` has no Node.js), `anthropics/devcontainer-features/claude-code`,
`github-cli`.

**The shipped `devcontainer.json` is an example, not a drop-in replacement.**
Most people adopting logkeeper already run Claude Code in a Codespace and
already have their own `devcontainer.json` configured for their stack.
Overwriting it breaks their environment. When adding logkeeper to an existing
project, **merge** two things into their file: the `claude-code` and `github-cli`
features, and `&& bash .devcontainer/setup.sh` appended to their existing
`postCreateCommand`. Keep their `image` (add the `node` feature only if their
image lacks Node.js). Also note that devcontainer changes only take effect on a
rebuild or a fresh Codespace, never on a plain stop/start.

`logkeeper.sh` is structured in numbered steps (0-6) matching the flow: read hook
input → check prerequisites → refuse if public → resolve recipient keys → extract
plaintext → encrypt raw → push. Keep that structure if you extend it.

## 10. Ideas that were considered and rejected

- **Committing `~/.claude/projects` directly to a repo.** Rejected: transcripts
  contain secrets (§2). This is what led to the two-layer design.
- **Storing backups in S3 / R2 / Backblaze / rclone.** All workable (R2 and B2 are
  S3-compatible, so an `aws s3 sync` pipeline ports over by changing an
  endpoint; `rclone`'s `crypt` overlay encrypts client-side). Rejected only to
  keep everything inside GitHub, so installation is "copy two folders." If you
  want a different backend, the push step (§9, step 6) is the only part to
  replace.
- **A git `post-commit` or `pre-push` hook.** Rejected: see §5.
- **`systemMessage` for error visibility.** Rejected: see §8.
- **A private GitHub Pages viewer.** Not possible on personal accounts —
  access-controlled Pages is a GitHub Enterprise Cloud feature, and Pages is
  static, so it cannot read secrets. A viewer should instead be a static SPA that
  authenticates with GitHub OAuth, fetches the encrypted blobs via the API (repo
  ACL provides authorization), and **decrypts in the browser** with a key the
  user supplies locally. Neither the key nor the plaintext should ever leave the
  device.

## 11. If you want to extend this

Likely directions, and where to start:

- **A viewer.** The highest-value missing piece. Read `index.json`, render the
  plaintext transcripts, and surface "last saved" prominently to compensate for
  the silent-failure limitation (§8). For the raw layer, decrypt client-side.
- **A different storage backend.** Replace step 6 only. Keep the two-layer
  separation and the public-repo refusal.
- **Secret scanning before upload.** The plaintext layer excludes tool results,
  but still includes anything the user pasted into a prompt and any code the
  assistant quoted back. Running `gitleaks`/`trufflehog` over the extracted
  Markdown before pushing would close that gap.
- **Support for other agents (Codex, etc.).** The two-layer principle generalizes;
  only the transcript location and the extraction filter are Claude Code-specific.
