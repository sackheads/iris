---
type: skill
title: sandbox-usage
description: How to use the per-conversation sandbox container efficiently (persistent disk state, non-persistent shell state, idle resets).
tags: [sandbox, shell, efficiency]
timestamp: 2026-07-25
---

# Using the Sandbox Efficiently

When sandboxing is enabled, `run_command` runs inside a Linux container that lives for the whole
conversation. The active workspace is mounted at the **same absolute path** as on the host, so a
file written with `write_file` is visible to your commands at that path.

## What persists, what doesn't

- **Disk state persists** in your container: packages you install, files you create, and build
  artifacts remain available to later commands, until the container is replaced (below). Install or build once, then reuse — don't
  reinstall every command.
- **Shell state does NOT persist across separate `run_command` calls.** Each command is a fresh
  process, so `cd` and `export` do not carry over. Instead:
  - Chain within one command: `cd subdir && make`.
  - Use absolute paths.
  - Set environment inline: `FOO=bar ./script.sh`.

## Efficiency

- Prefer a few combined commands over many tiny ones. Chaining with `&&` is cheaper and clearer
  than issuing each step as its own `run_command`.

## Idle resets

An idle container may be reclaimed after a period of inactivity to free resources. When
that happens, in-container disk state is cleared (your **host workspace files are never touched**).
You will see a notice prefixed to the next command's output:

> `[sandbox] Your container was reclaimed after being idle; ...`

Treat that notice as a signal to re-run any setup (installs/builds) before relying on it.

A change of network between sandboxed turns also starts a new container, with the same effect. A
guest-steered turn, or a job granted no network, has no internet; your own turns do. The first
command in the new container carries one of:

> `[sandbox] This turn has no internet ...`: what was installed can't be reinstalled from here. Use
> what's in the workspace, or say the step needs the internet.

> `[sandbox] This turn has the network, unlike the last sandboxed turn ...`: re-run any setup before
> relying on it.

A change of working directory, or of the folders a job mounts, also starts a new container, since
they're fixed when it's made. Its first command carries:

> `[sandbox] The workspace or mounts changed since the last sandboxed command, so this command ran in a new container; anything installed or cached outside the workspace was cleared ...`:
> re-run any setup before relying on it.

When the network changed too, you see only the network's notice.
