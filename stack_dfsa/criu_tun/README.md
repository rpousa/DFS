# criu_tun: CRIU that restores a tun device in an external network namespace

Step 0b(2) of offload_dfsa: restoring `upf_co` failed because of its tun device, and this folder fixes CRIU so the restore works.

## The problem

- **What fails.** The OAI UPF creates `tun0` with `TUNSETIFF` and keeps the file open. Docker checkpoints the UPF without its network namespace, because the namespace belongs to the holder `upf_co_net`, and restores it into that same namespace. runc calls this an external namespace (`--external net[...]`).
- **Why.** CRIU restores a tun file by looking up the tun link it re-created from the namespace it dumped. An external namespace is not dumped, so there is no such link. Restore stops with

  ```
  Error (criu/tun.c:391): tun: No tun device for file tun0
  ```

  The device is not found even when it still exists as a persistent one. Docker only reports `criu failed: type RESTORE errno 0`.
- **Where it was confirmed.** `tun-selftest.sh` reproduces the failure without Docker, with stock CRIU 4.3, in both cases below. `tun-probe` (`../step0b_upf_criu/tun-probe.sh`) shows the same failure through Docker on the centraloffice.

## The fix

`criu-v4.3-tun-external-netns.patch` changes `criu/tun.c` and `images/tun.proto`, about 90 lines.

- **At dump,** the tunfile entry also records the device's flags, vnet header size and send buffer. The tun link is not dumped for an external namespace, so without these the restore would have nothing to go on.
- **At restore,** CRIU handles the case where no tun link is found and the file's namespace is external. It attaches the file to the device by name with `TUNSETIFF` and the saved flags, then sets the vnet header size, the send buffer and a detached queue.
  - If the device still exists (a persistent one), the file is re-attached to it.
  - Otherwise CRIU creates the device again, as the application did.
- **Unchanged behaviour.** Images from stock CRIU, and namespaces that CRIU dumps itself, take the old path, which I checked by hand.

**What CRIU cannot know.** It has no record of the addresses and routes of a device it creates again. `upf-restore-test.sh` records them before the checkpoint and puts them back right after the restore.

## Self-test (`tun-selftest.sh [CRIU]`, as root, no Docker)

A perl process opens `/dev/net/tun` and creates `tun0` inside the namespace `criutuntest`, the way the UPF does. The test then:
- dumps it with `--external net[...]`;
- restores it with `--inherit-fd` into the same namespace;
- pings into `tun0` and checks that the restored process reads the packets.

| | stock CRIU 4.3 | patched |
|---|---|---|
| A: the process created `tun0` (it vanishes at the dump) | FAIL, "No tun device for file tun0" | PASS (device created again, then the address is put back) |
| B: `tun0` persistent, with its address | FAIL, same | PASS (re-attached, address kept) |

I tested this on Ubuntu 24.04 with kernel 6.18: 16 out of 16 passes in a row with the patched CRIU.

## Install (centraloffice and edge)

```bash
bash build-criu.sh              # apt build deps, fetch v4.3, patch, build in ~/criu-tun-build, self-test both
bash build-criu.sh --install    # the same, then /usr/local/sbin/criu (before /usr/sbin in PATH, so runc uses it)
bash build-criu.sh --status     # which criu containerd/runc will use
bash build-criu.sh --uninstall  # back to the packaged criu
```

From the core: `./testbed-ctl.sh criu-tun [--install]` runs it on both. From the PC: `bash testbed.sh criu-tun [--install]`.

- The build runs on CPUs 0-1 at nice 19.
- The packaged `/usr/sbin/criu` is left untouched.
- If an earlier `/usr/local/sbin/criu` exists, it is kept as `criu.orig.<date>`.
