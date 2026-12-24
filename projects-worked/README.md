# Projects Worked

A Zeron plugin. In the side panel home, right under the branch row, it lists the projects the open chat worked on during its session: a folder icon and the folder's name per row for this device, a globe and `<device> - <project>` (`Mac-mini-M1 - Hermes-dench`) for another device; the path as the tooltip. Hidden while the list is empty; the chat's own project on its own device is never listed.

Hover over a session in the sidebar to see up to four of its most recent projects, followed by a count of any others. This preview uses the hovered session, even when a different chat is open. The full list and actions stay in the panel.

Clicking a panel row opens a field under it. Its message (Enter; Esc closes) starts a **side chat of the open chat** in that project, on that project's device (MCP `create_chat` with `parent`, `kind = "side"`, the project's id or, for an unregistered folder, its `cwd`), and Zeron opens it (`navigate`).

## How it decides

- **Where it looks** (for the panel or hovered chat): the chat's transcript through Zeron's MCP `read_chat` (absolute and `~/` paths in each message's tool lines, never the message text), the Herdr workers the chat delegated (`~/.local/state/herdr-workers/*/worker.json` whose `parent` is the chat, by their `cwd`), and the chats it created on any device (`list_chats` with `parent`, archived included).
- **Another device's chat** (never looked at on disk): its own `project` record; else that device's registered projects: the longest that holds its `cwd` when it is a git project (or the folder itself), a worktree beside a git project named `<repo>-…` counts as that repository, and under a plain folder (`Documents`) the folder right below it. Commands run there by `ssh` or `run_command` name no project and are not counted.
- **Path to project** (this device only): the deepest of the longest registered project path that holds the path (`list_projects`, device from `whoami`), and the git repository above it (a worktree counts as its main repository; git is only asked about folders inside `$HOME`, never `$HOME` itself). Anything else is ignored. Rows are named by the folder's basename, newest first.
- **Cost**: `projects.py` keeps a cache per chat in `$XDG_STATE_HOME/projects-worked/<chat>.json` (0700/0600): only new messages plus the newest five are read each time, history is read backwards a page at a time within the call's time budget, and at most 40 git calls run per refresh. The window asks when the section shows, then every 15 s, one request per chat at a time, keeping the last good list on failure.

The sidebar uses the native `.session-card-end` in Zeron v3. The preview shares the panel cache and requests a refresh only when the card appears and the last request was at least 15 seconds ago. Templates without that element keep the panel alone.

## Files

- `zeron-plugin.json`, `init.luau` (the section and the row's field), `service.luau` (`projects_worked { chat }`, `side_chat { chat, prompt, device, project?, path }`), `locales/en.json`
- `projects.py` (backend, Python 3 standard library), `test_projects.py` (`python3 -B test_projects.py -v`)

Environment for tests and diagnostics: `PROJECTS_WORKED_STATE` (cache folder), `HERDR_WORKERS_STATE` (workers folder).

The person must allow `service`, `commands` (`python3`, `git`) and `navigate` in Zeron once.
