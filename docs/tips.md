# Tips and tricks

Small things that make working with Claude Code sessions easier. Each one was tried before it was written down.

## Turn off connectors a project doesn't need

Every MCP server and claude.ai connector takes up context in every session, even if the session never uses it. You can turn some off for one project: list them in `.claude/settings.local.json` in the folder the session starts in, next to any settings already there.

```json
{
  "deniedMcpServers": [
    { "serverName": "claude.ai Gmail" },
    { "serverName": "claude.ai Google Calendar" },
    { "serverName": "my-other-server" }
  ]
}
```

With nine servers turned off, one session used about 7,000 tokens less at its first step, and about 11,000 less once its tools were loaded (Claude Code 2.1.358).

- **For one or two servers, `/mcp` is enough:** turn a server off there, and Claude Code remembers it for that project, with no file to edit. The file is handy for a longer list, or to copy to another project.
- **Names:** use the ones `/mcp` shows. Connectors from claude.ai start with `claude.ai `.
- **It works however the session starts,** also when another session starts it with `claude --bg`. Settings passed with `claude agents --settings` didn't reach those.
- **A session that's already running can lose the connectors too,** as soon as you save the file.
- **Claude may say a server is blocked by your organization's policy.** If the server is on your list, it means this file. To get the server back, remove its line.
- **Keep the file out of git.** It's for your computer only, so check that your ignore rules cover it.
