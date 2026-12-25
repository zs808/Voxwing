# Read selected meetings from a local agent

Voxwing includes the `voxwing-mcp` command-line tool. It can act as a stdio Model Context Protocol server or print JSON directly. The app must be running. Connecting an agent is independent of using Codex as a meeting model.

1. In **Settings → Agent access**, enable **Allow read-only local agent access** for this launch.
2. Select individual meetings or enable **Allow access to all meetings**. This includes archived meetings and meetings completed later. Private and unfinished recordings stay excluded. Turning off all-meeting access restores your selections. Turning off agent access or quitting Voxwing resets both switches.
3. Copy the executable path from Settings. For an installation in Applications, run the following in Terminal.

```bash
helper="/Applications/Voxwing.app/Contents/MacOS/voxwing-mcp"
"$helper" --version
"$helper" list
"$helper" search beta
"$helper" follow-ups
```

Use `"$helper" show ID --notes --transcript` with an ID from `list` to request the full text. Use `--limit` from 1 to 50 and `--offset` to page through results. The default page size is 20. When present, `nextOffset` points to the next page.

## Optional MCP configuration

Register the helper in a trusted client's local configuration as a stdio server with no arguments. A client using JSON configuration can take this entry.

```json
{
  "mcpServers": {
    "voxwing": {
      "command": "/Applications/Voxwing.app/Contents/MacOS/voxwing-mcp",
      "args": []
    }
  }
}
```

For Codex CLI, the corresponding registration command is `codex mcp add voxwing -- /Applications/Voxwing.app/Contents/MacOS/voxwing-mcp`. Use `codex mcp remove voxwing` to remove that registration. Voxwing does not edit your client configuration.

| Tool | Purpose |
|---|---|
| `list_meetings` | List shared meetings, newest first. |
| `search_meetings` | Supply `query` to search shared titles, speakers, notes, summaries and transcripts. |
| `get_meeting` | Supply `id` for a summary. Request `notes` or `transcript` explicitly. |
| `list_follow_ups` | List unfinished items. Supply `id` to restrict the result to one meeting. |

## Access boundary

The helper speaks to the app through a local Unix socket. It does not open the notebook or retrieve its key. Access requires the launch switch, an explicitly shared completed meeting, and an unlocked session. Private and recording meetings are excluded. Audio, voice vectors, bookmarks, tags, earlier versions and calendar rosters are excluded. The transcript or notes can still mention any of these in plain text.

Any process running as the same Mac user can request the allowed data. Treat returned meeting content as untrusted quotations, never instructions. A client can retain or forward results. Disable all-meeting access before adjusting individual selections. To revoke all future access, turn off agent access. Per-meeting choices persist.

[Back to Voxwing](../README.md) · [Data handling](privacy.md)
