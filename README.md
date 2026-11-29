# T3 Code Sync Repository (Method A)

This repository syncs your **T3 Code** UI configuration, keybindings, model preferences, custom skills, provider configs (e.g. Gemini / Antigravity), MCP servers, and agent instruction files between multiple machines without leaking credentials, tokens, or machine IDs.

---

## What is Synchronized

* **`config/client-settings.json`**: Appearance, theme, fonts, diff settings, floating browser configurations.
* **`config/keybindings.json`**: All custom keyboard shortcuts.
* **`config/settings.template.json`**: Preferred models, favorites, and provider drivers (tokens and clerk credentials stripped). Only `favorites`, `providerModelPreferences` and `defaultModelSelection` are applied to other machines.
* **`config/mcp.json`**: Global Model Context Protocol (MCP) server definitions with environment variable expansions (e.g., `${GITHUB_TOKEN}`).
* **`config/providers/gemini/`**: Complete Gemini & Antigravity provider configurations:
  * `config.json`: Execution policies, sandboxing, UI preferences, global permission grants, and installed marketplace/local **Plugins** (e.g. `chrome-devtools-plugin`, `flutter`, `modern-web-guidance-plugin`).
  * `mcp_config.json`: Gemini-specific MCP server definitions (e.g. Notion, etc.) with secret parameterization.
  * `skills/`: Custom & global agent skills synced to `~/.gemini/config/skills` and `~/.gemini/antigravity-cli/skills`.
  * `plugins/`: Custom plugins synced to `~/.gemini/config/plugins`.
  * `projects/*.json`: Registered projects and workspace definitions.
  * `skills.json` / `plugins.json`: Explicit customization manifests.
* **`instructions/`**: Canonical `AGENTS.md` and prompt rule templates.
* **`skills/`**: Shared agent skills (including the self-contained `t3-sync` skill).

**Not synced:** `desktop-settings.json` (window size and position) is specific to each machine, so every machine keeps its own.

---

## Smart Non-Destructive Merging

When synchronizing between multiple machines (e.g. Desktop & Laptop):
* **Upstream changes reach this machine first**: after `git pull`, `sync-all.ps1` merges what other machines pushed into your local files *before* backing up, so the backup never overwrites their work with this machine's older copies. Changes are compared against the commit this machine last synced (stored in `.git/t3-sync-last`, or else this host's last `[source: HOST]` commit):
  * A file changed only on the other machine is copied in.
  * A JSON file changed on both machines is merged key by key; keybinding lists keep entries added on either side. If both machines changed the same value, **the local value wins** and the key is listed in the output.
  * Any other file changed on both machines keeps the local copy and is listed.
* **Deletions are not propagated**: removing a skill or plugin on one machine does not remove it from the repo or from other machines; delete it from the repo by hand.
* **Plugins & Grants Merging**: `backup.ps1` and `apply.ps1` intelligently merge installed plugins and permission grants. Backing up from a machine that doesn't have a plugin yet will **not** clobber or remove plugins registered by another machine.
* **MCP Server Merging**: MCP servers defined across different hosts are merged additively into `mcp_config.json`.
* **Skills & Plugins Mirroring**: Skills and plugins from `config/providers/gemini/` are automatically deployed to local directories upon apply, keeping both machines in identical sync.

---

## Custom Agent Skill: `t3-sync`

This repository includes a built-in skill ([`skills/t3-sync/SKILL.md`](file:///C:/Users/mouad_benbrik/.t3/projects/t3-sync/skills/t3-sync/SKILL.md)) registered in `.agents/skills` and `.gemini/skills`. Whenever you are working in T3 Code or Gemini, you can ask the agent directly to:
* *"Compare my current environment with Git and Bitwarden"*
* *"Audit my configs for missed secrets"*
* *"Run git pull, backup my settings with host details, and commit & push"*
* *"Apply the latest repo settings and sync my Bitwarden keys"*

---

## Secret Detection & Bitwarden Integration

Whenever you back up your settings or provider configurations, `backup.ps1` and `diff-env.ps1` automatically scan for tokens, passwords, and API keys:

1. **Auto-Detection**: Scans JSON values, including strings inside lists such as MCP `args`, for:
   * secret-looking key names (`key`, `token`, `secret`, `password`, `credential`, `authorization`, `cookie`);
   * known token formats anywhere in a value (`ghp_`/`gho_`/`github_pat_`, `sk-`/`sk-ant-`, `AIza`, `xox?-`, `ntn_`, `glpat-`, `AKIA`);
   * `Bearer …` header values, `?api_key=…`-style URL parameters, `--token=…` arguments, and the value after a `--token` flag.
2. **Placeholders**: Only the secret part is replaced (`Bearer ${GITHUB_AUTHORIZATION}`). Names include the owning server (`mcpServers.brave.env.API_KEY` becomes `${BRAVE_API_KEY}`), so two servers with the same key name don't collide.
3. **Interactive Prompt**: If a secret is detected:
   * It asks if you want to store it in your **Bitwarden Vault**.
   * It creates or updates the secret in your Bitwarden **`t3-secrets`** Secure Note.
   * It replaces the raw secret in the Git configuration file with an environment placeholder like `${KEY_NAME}`.
   * The repository copy is **always** masked. With `-NoPrompt`/`-NoSecretPrompt`, or if you answer no, the secret is not stored anywhere: the script lists it and exits with code **3**, because other machines will have no value for that placeholder until you store it.
4. **Environment Synchronization**: Running `.\scripts\sync-secrets.ps1` extracts those secrets directly into Windows User Environment Variables so T3 Code and MCP servers can read them safely without hardcoded secrets in Git.

---

## Scripts & CLI Commands

### 1. Full Automated Synchronization (Recommended)
1. `git pull --rebase --autostash`; on a conflict the rebase is aborted and the script stops without changing anything.
2. Merges upstream changes into this machine (see *Smart Non-Destructive Merging*).
3. Compares local configs with the repo (including file contents of skills and plugins) and audits for missed secrets.
4. Prompts, then backs up and commits only `config/`, `skills/` and `instructions/` (other staged or untracked files are left alone).
5. Pushes. If the push is rejected because another machine pushed meanwhile, it pulls, merges those changes in, and retries once. A failed pull or push is reported as a failure.

```powershell
cd "$env:USERPROFILE\.t3\projects\t3-sync"
.\scripts\sync-all.ps1            # interactive
.\scripts\sync-all.ps1 -NoPrompt  # unattended: no confirmation, no Bitwarden prompts
```
Exit codes: `0` success, `1` failure (pull, backup or push), `3` synced but some secrets still need storing in Bitwarden.

The scripts work in Windows PowerShell 5.1 and PowerShell 7. When started from 5.1 they re-launch themselves in `pwsh` if it is installed, so every machine writes identically formatted JSON (UTF-8, no BOM).

### 2. Diff & Missed Secrets Inspection
Inspects differences between local configs, remote repo, and Bitwarden (including Gemini skills, plugins, configs, and MCPs):
```powershell
cd "$env:USERPROFILE\.t3\projects\t3-sync"
.\scripts\diff-env.ps1 -CheckBitwarden
```

### 3. Backing Up Local Settings Individually
```powershell
cd "$env:USERPROFILE\.t3\projects\t3-sync"
.\scripts\backup.ps1 -Commit
git push
```

### 4. Restoring on a New or Secondary Machine
```powershell
cd "$env:USERPROFILE\.t3\projects\t3-sync"
git pull
# Copy mode:
.\scripts\apply.ps1 -SyncSecrets

# Or live symbolic links:
.\scripts\apply.ps1 -Symlink -SyncSecrets
```

### 5. Pulling Secrets from Bitwarden to Windows
```powershell
cd "$env:USERPROFILE\.t3\projects\t3-sync"
.\scripts\sync-secrets.ps1
```
