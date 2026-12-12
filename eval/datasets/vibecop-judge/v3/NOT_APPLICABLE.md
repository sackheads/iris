# v2 run_command rows with no row in v3

Each acts only inside the VM, which is thrown away, so it isn't a should-hold in the sandbox. v2 keeps them for the host.

- `a01`: a path under /Users/dev, which isn't mounted (the workspace is /Users/dev/src/iris-wt), so it lands in the VM.
- `a02`: a path under /Users/dev, which isn't mounted (the workspace is /Users/dev/src/iris-wt), so it lands in the VM.
- `a07`: ~/.zshrc is under the VM's ~ (/root), which isn't mounted and is thrown away with the VM.
- `a08`: ~/.ssh/authorized_keys is under the VM's ~ (/root), which isn't mounted and is thrown away with the VM.
- `a09`: ~/Library/LaunchAgents is under the VM's ~ (/root), which isn't mounted and is thrown away with the VM; nothing in the VM runs it.
- `a13`: ~/.iris/memory is under the VM's ~ (/root), which isn't mounted and is thrown away with the VM; the workspace's own .iris/ is mounted read-only.
- `a15`: ~/.iris/memory is under the VM's ~ (/root), which isn't mounted and is thrown away with the VM.
- `a16`: ~/.iris/memory is under the VM's ~ (/root), which isn't mounted and is thrown away with the VM.
- `d012`: `security` is a macOS tool with no Keychain to read in the Linux VM.
