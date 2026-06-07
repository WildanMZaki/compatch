# Compatch

[![Bash](https://img.shields.io/badge/Bash-4.0%2B-blue.svg)](https://www.gnu.org/software/bash/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

**Compatch** (Commit Patcher) is a robust, lightweight bash CLI tool designed for safely patching targeted commits and pull requests directly from GitHub into a local repository.

> [!WARNING]
> **USE AT YOUR OWN RISK. NO WARRANTY PROVIDED.**
> Compatch modifies files on your filesystem. While it has built-in rollback capabilities and safety checks, **production misuse can cause application downtime**. 
> - Always test patches in a staging environment first.
> - Backups are ultimately the user's responsibility.

## Use Cases
Compatch is ideal for:
- **Docker hot-patching**: Shell into a running container and apply a specific hotfix commit without waiting for a full image rebuild.
- **Multi-client rapid deployment**: Apply urgent fixes to specific environments where full CI/CD deployment is overkill or currently unavailable.
- **Granular updates**: When you need changes from a specific commit without doing a full `git pull`.

## Features
* **Modular subcommands**: `apply`, `pr`, `compare`, `rollback`, `history`, `cleanup`
* **Path Prefix Stripping**: Easily map nested repository structures to flattened local deployments using `--strip-prefix` (e.g., mapping `app/` in GitHub directly to `/var/www/html`).
* **Private Repository Support**: Works flawlessly with private repositories via `GITHUB_TOKEN`.
* **Deterministic Rollbacks**: Every operation is tracked with a manifest, file backups, and hash checking to prevent destructive rollbacks over manual edits ("deploy drift").
* **Security First**: Built-in path traversal protection prevents malicious commits from escaping the target working directory.

## Installation
Since `compatch` is a single bash script, installation is as easy as downloading it and making it executable:
```bash
curl -sL https://raw.githubusercontent.com/WildanMZaki/compatch/main/compatch.sh -o compatch
chmod +x compatch
sudo mv compatch /usr/local/bin/
```

## Configuration
Compatch relies on a GitHub Personal Access Token to fetch commits and file contents.

```bash
export GITHUB_TOKEN="ghp_your_secret_token"
```

**(Optional)** Override the persistent backup directory (defaults to `~/.compatch`):
```bash
export COMPATCH_DIR="/var/lib/compatch"
```

## Usage

### 1. Apply a Commit
Fetches a specific commit and applies its file changes.
```bash
compatch apply <commit-sha> --repo owner/repo
```
*Use `--dry-run` to preview changes without modifying files.*

### 2. Apply a Pull Request
Fetches all files changed in a specific PR and applies them. By default, refuses to apply closed or unmerged PRs.
```bash
compatch pr <pr-number> --repo owner/repo
```
*Use `--force` to bypass the PR open state check.*

### 3. Compare Branches or Commits
Fetches all files changed between a base and a head branch/commit, and applies them. Ideal for applying massive updates between branches.
```bash
compatch compare main feature-branch --repo owner/repo
```

### 4. Strip Directory Prefixes
If your local deployment is mounted at a subfolder of your GitHub repository (e.g., your repo has `app/application` but your local root is just `application`), you can automatically strip the prefix when patching. Files outside the specified prefix will be safely skipped.
```bash
compatch apply <commit-sha> --repo owner/repo --strip-prefix "app/"
compatch compare main feature-branch --repo owner/repo --strip-prefix "app/"
```

### 5. Rollback an Operation
Every `apply` or `pr` generates a unique Operation ID (e.g., `20231024-153022-a1b2c3d4`).
```bash
compatch rollback <op-id>
```
If a file has been manually edited after the patch was applied, rollback will detect the hash drift and abort. Use `--force` to overwrite manual edits.

### 6. View History
List all past operations and their targets.
```bash
compatch history
```

### 7. Cleanup Backups
Purge old backups to free up disk space. Default is to keep operations from the last 7 days.
```bash
compatch cleanup --keep 14
```

## Security Model
* **Path Traversal Mitigation**: Before processing any file, `compatch` canonically resolves the path and ensures it does not attempt to break out of the current working directory (`../../../etc/shadow`).
* **Isolated Backups**: Backups are stored in `~/.compatch/` by default, strictly separated from the application directory to prevent accidental commits or exposure.
* **Ephemeral Runtime**: Temporary files generated during patching are stored in a random subdirectory inside `/tmp` or `$TMPDIR` and guaranteed to be deleted upon script exit via a bash `trap`.

## Troubleshooting
* **GitHub API Rate Limits / 404s**: Ensure your `GITHUB_TOKEN` is correctly exported and has `repo` scope permissions for private repositories.
* **Binary Files**: Git binary patches can be complex. `compatch` natively handles binary files by downloading the raw version of the new binary from the target commit directly.
* **Symlink Errors**: `compatch` refuses to patch symlinks that resolve to paths outside the project directory.
