# Sandbox (/sandbox)

<a id="sandbox" className="command-anchor" />

The optional sandbox restricts where model scripts and `!` commands can write—limiting them to the current project and private temporary directories.

<Callout type="warn">
The sandbox is **off by default**, and **networking stays on** unless you turn it off. Commands can still read any file you can read, and while networking is enabled they can send that data anywhere. Treat the sandbox as a write boundary, not a virtual machine.
</Callout>

## Enable the sandbox [#enable-the-sandbox]

When the sandbox is active, the composer footer displays both the sandbox and network states.

| Scope | Command |
| --- | --- |
| Enable for one run | `cin --sandbox` |
| Enable without network access | `cin --sandbox --sandbox-network off` |
| Ignore a saved sandbox setting | `cin --no-sandbox` |
| Enable by default | `cin settings set sandbox on` |
| Disable network by default | `cin settings set sandbox-network off` |

## Project and system requirements [#project-and-system-requirements]

Inside the sandbox, scripts and `!` commands can write only to the project (the Git repository you're in, or the current directory without one) and to private `/tmp` and `/var/tmp` directories. Private temporary storage persists between scripts within the same project under `/tmp/sairen-sandbox-UID` (with separate directories for network-on and network-off runs), without exposing files from your other programs.

- **System requirements:** [Bubblewrap](https://github.com/containers/bubblewrap) and unprivileged user namespaces. While networking is enabled, **Linux 6.12 with Landlock** is also required.
- **Fail-closed startup:** If the sandbox cannot start, or if you launch Sairen in your home directory, `/tmp`, or another shared directory, Sairen explains why and exits. It never falls back to running commands unsandboxed.
- **ACP sessions:** With [`cin acp`](./inside-paseo-and-other-clients.mdx#inside-paseo-and-other-clients), the sandbox follows each session's folder and refuses any session where it cannot start. The client must start Sairen in a project folder as well.

## Subagents and tools [#subagents-and-tools]

Subagents inherit the parent script's sandbox and cannot leave or relax it, regardless of flags:

- `m.agent --vfs`, `--source`, `--snapshot`, and `--attempts` all work. (While a program of yours holds a socket inside the project, live layers do not work and tell you to use a copy.)
- [MCP servers](./mcp-servers.mdx#mcp-servers) called by a script run inside the same sandbox and limits. They are killed when the script ends, without the shutdown grace period they get outside the sandbox.

The following features cannot be contained, so the sandbox disables them and explains why:

- `m.term` and `m.agent --async` (everything a script starts ends with it, including background processes and dev servers).
- Commits and anything else that modifies a Git repository, including `m.agent --worktree`.
- `m.browser`, and `m.inbox` to other agents.
- <a id="undo" className="command-anchor" />`/undo`, `/diff`, `/review`, and session language servers.
- Muse Code, Antigravity, and Mistral Vibe (they run their own commands).
- <a id="reload" className="command-anchor" />`/reload`, when the `sairen` binary is inside the project (otherwise it preserves the session's sandbox and network settings).
- With the network off: `m.agent`, `m.batch`, and `m.web_search`.

## Read-only files and Git repositories [#read-only-files-and-git-repositories]

Sairen's settings, credentials, plugins, and saved sessions stay read-only. Git repositories are also read-only because their configuration and hooks name programs that Git runs outside the sandbox later:

- The project's entire `.git` directory (for a linked worktree or submodule, the `.git` file and the repository it references).
- Every nested `.git` and bare repository already inside the project, plus empty directories of unchecked-out submodules.
- Hook folders, scripts that hooks link to, and included configuration files in the project named by the Git configuration of the project, a nested repository, or their worktrees.

Read-only Git commands (`git status`, `git diff`, `git log`) continue to work. A commit fails with a message saying it must be made outside the sandbox; commits started by another program (such as `bash -c`) receive Git's own `Read-only file system` error. Sairen adds nothing to your repositories.

At startup, Sairen scans the project for up to 10 seconds to discover repositories and protected paths. It refuses to start the sandbox if:

- the scan cannot finish within 10 seconds,
- there are more than 256 repositories,
- you start inside a bare repository, or
- a referenced path cannot be protected (for example, a missing hooks folder, included config file, or submodule directory, or one behind a symbolic link inside the project; the error names it).

Traces from subagents are preserved; scripts can add new trace files but cannot modify existing ones. Tools that write into your home directory fail, and `XDG_CACHE_HOME` points into the private `/tmp` unless you have already set it.

## What the sandbox doesn't protect [#what-the-sandbox-doesnt-protect]

Keep these boundaries in mind when running untrusted code or prompts:

- **Reading.** Commands can read anything you can read, including keys in your home directory and Sairen's own credentials. **While the network is on, they can send any of it anywhere.** With the network off, output still goes to the model's provider.
- **Local services.** With the network on, commands can reach servers on this machine and your local network, such as databases, debugging ports, or SSH.
- **The project.** Nothing inside the project is safe from deletion or modification apart from the read-only paths above. A build file, `.envrc`, or `.mcp.json` written there runs outside the sandbox if you use it later, and so do project binaries on your `PATH`.
- **Hard links.** A file in the project with a hard link outside it is the same underlying file, so writing to it changes both. Some package managers link `node_modules` to a shared store this way.
- **New repositories.** A command can create a Git repository in a folder that has none, including the project itself. **Git, a shell prompt, or an editor you open there will then run whatever its configuration names.** (Git in the surrounding project does not.) Sairen cannot prevent this, so it reports new repositories after the script that creates them and again on exit. If the project is so large that the scan takes more than 50 ms, subfolders are checked only on exit. Nothing is reported while a script is still running, or if Sairen is killed.
- **Programs in the project that your Git configuration starts.** A hook, filter, or alias can run a script inside the project, and only hooks that are links to one are followed.
- **Concurrent changes.** Repositories you add and hook folders you configure take effect on the next start. If you replace a single protected file (such as an included config file), an already-running script can write to it until it exits.
- **Some Unix sockets.** Sairen hides `/run`, `/tmp`, sockets the kernel lists by path (including those in the project), and sockets directly in your home, `.ssh`, `.gnupg`, `.docker/run`, and `.1password` folders. A socket elsewhere (such as in a project subfolder), one bound by a relative path, or one that appears while a script runs can still be reached.
- **[Spending limits](./settings.mdx#spending-limits).** A script can see the totals for its own run (because its subagents add to them) and no others. It cannot delete or replace the total file, but it can overwrite the numbers in it, just as it could without the sandbox. A limit stops an agent that overspends—not a script determined to defeat it.
- **Resources and the kernel.** There are no CPU, memory, or disk limits, and a kernel bug can defeat the sandbox.
- **What Sairen opens itself.** The session still renders images, CAD files, and videos from the project outside the sandbox.