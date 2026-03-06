# Bug Patrol

Automated production error fixer. Polls [Bugsnag](https://www.bugsnag.com/) for new errors, then launches [Claude Code](https://docs.anthropic.com/en/docs/claude-code) headlessly to investigate and open a PR with a fix.

You review and merge. That's it.

## How It Works

```
scheduler (every 2 hours by default, configurable)
  → bug-patrol.sh
    → polls Bugsnag API for recent open errors
    → skips already-seen errors
    → for each new error (in parallel):
      → fetches stack trace
      → creates an isolated git worktree
      → launches Claude Code in the worktree
      → Claude investigates, fixes, opens PR
      → worktree is cleaned up automatically
    → logs everything
```

## Requirements

- [Claude Code](https://docs.anthropic.com/en/docs/claude-code) CLI (`claude`) with an active subscription
- [GitHub CLI](https://cli.github.com/) (`gh`) - authenticated
- `jq`, `curl` (standard on most systems)
- `flock` (Linux only - not required on macOS)
- A [Bugsnag](https://www.bugsnag.com/) account with a personal auth token

## Setup

```bash
git clone https://github.com/yourusername/bug_patrol.git
cd bug_patrol
./install.sh
```

The installer will:
- Detect your OS (macOS, Arch Linux, Ubuntu/other Linux)
- Check for required dependencies
- Create `.env` and `projects.conf` from example files
- Create `.state/` and `logs/` directories
- Install the appropriate scheduler:
  - **macOS** → launchd
  - **Arch Linux** → systemd user timer
  - **Ubuntu/other** → cron (falls back to systemd)

### Configure

1. **Set your tokens** in `.env`:

```
BUGSNAG_API_TOKEN=your-token-here
GH_TOKEN=your-github-token-here
```

- **Bugsnag token**: Generate at https://app.bugsnag.com/settings/my-account → Personal auth tokens. Must be a **personal auth token**, not a project notifier API key.
- **GitHub token**: Needed for `gh pr create`. Get your current token with `echo $GH_TOKEN`, or create one at https://github.com/settings/tokens with `repo` scope.

> Note: The scheduler (systemd/launchd/cron) doesn't inherit your shell environment, so tokens must be in `.env`.

2. **Add your projects** to `projects.conf`:

```
# bugsnag_project_id|/path/to/repo|base_branch
6475d5258bd70b0016ac5961|/home/user/git/my-app|develop
```

Find your Bugsnag project ID via the API or under Project Settings → General.

3. **Test it**:

```bash
./bug-patrol.sh --dry-run
```

## Usage

```bash
./bug-patrol.sh              # Normal run - fetches errors, launches Claude
./bug-patrol.sh --dry-run    # Show what would happen without launching Claude or marking errors as seen
```

## Configuration

| Setting | Location | Description |
|---------|----------|-------------|
| `BUGSNAG_API_TOKEN` | `.env` | Your Bugsnag personal auth token |
| `GH_TOKEN` | `.env` | GitHub token for creating PRs |
| `SCHEDULE_MINUTES` | `.env` | How often to run, in minutes (default: `120`) |
| `MAX_ERRORS_PER_PROJECT` | `.env` | Max errors to process per project per run |
| `projects.conf` | `projects.conf` | One line per project: `project_id\|repo_path\|base_branch` |

## Logs

```bash
# Today's log
cat logs/patrol-$(date +%Y-%m-%d).log

# Watch live
tail -f logs/patrol-$(date +%Y-%m-%d).log

# Individual session logs
ls logs/session-*.log
```

## Safety

- **Human review required** - Claude opens PRs, never merges them
- **Parallel isolation** - each error gets its own git worktree, cleaned up after
- **Lockfile** prevents concurrent patrol runs
- **Deduplication** - each error is only processed once (tracked in `.state/`)
- **Rate limited** - configurable max errors per project per cycle
- **Logs everything** for auditability

## Resetting

To reprocess errors, remove their IDs from the state files:

```bash
# See what's been processed
cat .state/{project_id}.seen

# Reset all state for a project
rm .state/{project_id}.seen

# Reset everything
rm .state/*.seen
```

## Uninstall

Remove the scheduler entry for your OS:

```bash
# macOS
launchctl unload ~/Library/LaunchAgents/com.bugpatrol.agent.plist

# Arch Linux (systemd)
systemctl --user disable --now bug-patrol.timer

# Ubuntu/other (cron)
crontab -l | grep -v 'bug-patrol' | crontab -
```

## License

MIT
