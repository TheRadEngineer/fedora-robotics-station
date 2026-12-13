# robotics-workstation

Everything for my robotics dev machines, in one repo, as two **independent** parts. They share nothing: no
submodules, no shared scripts, no common config. Use either one without the other.

```
robotics-workstation/
├── host/              Fedora host setup: debloat, drivers, Docker, GNOME/KDE tweaks, remote access
└── ros-containers/    ROS 1 (Noetic) and ROS 2 (Jazzy) in Docker, plus sync.sh for backup / restore
```

| Part | What it is | Start here |
|---|---|---|
| [`host/`](host/README.md) | Turns a fresh Fedora 44/45 (GNOME or KDE) into the workstation: NVIDIA, Docker + NVIDIA Container Toolkit, tools, fonts, SSH identities, Tailscale + RDP between machines. | `host/setup.sh` |
| [`ros-containers/`](ros-containers/README.md) | The ROS containers (`1` and `2` commands), commit-on-stop systemd units, and `sync.sh` to export / import images and data. | `ros-containers/README.md` |

Both were written for the same two laptops (ASUS ROG Strix SCAR 16 with RTX 4080, Lenovo IdeaPad Gaming 3 with
GTX 1650), but nothing in them is tied to one desktop or one machine.

## The one thing they have in common

The containers expect to live at **`/opt/ros-containers`** (the systemd units, `install.sh` and `sync.sh` all use that
path). So `ros-containers/setup-containers.sh` *copies* the folder there, and Docker is the only thing the host part
sets up for it.

## New machine, start to finish

```bash
git clone git@github.com:TheRadEngineer/robotics-workstation.git
cd robotics-workstation

# 1. Host (reboots once when it asks)
cd host && ./setup.sh && cd ..

# 2. Containers: copies them to /opt/ros-containers and prints what to do next
./ros-containers/setup-containers.sh
```

`setup-containers.sh` only copies files (`--dry-run` shows what it would do). It then lists the next steps for a
fresh machine (`install.sh --enable` and `build.sh` in `ros2/`, and in `ros1/` on the work laptop) and for a
restore from a backup (`sync.sh import`).

If you only want one part, skip the other step. The host part works with no containers, and the containers only need
Docker (plus the NVIDIA Container Toolkit for GPU use).

## Day to day

| I want to... | Do this |
|---|---|
| Change a host script | Edit it in `host/` and commit. Re-run `host/setup-aliases.sh` if you moved the clone, because the aliases point at `host/ssh-manager.sh`. |
| Change a container file | Edit it in `ros-containers/`, commit, then run `ros-containers/setup-containers.sh` to copy the changes to `/opt/ros-containers`. Edits made directly in `/opt` do not come back to git; copy them back into the repo by hand (`rsync -a /opt/ros-containers/ ros-containers/`). |
| Back up / restore containers | `/opt/ros-containers/sync.sh export` and `import`, as before. See `ros-containers/README.md`. |
| Update the repo on another machine | `git pull`, then `ros-containers/setup-containers.sh` if `ros-containers/` changed. |

## Things that changed by merging

- **`sync.sh` and git history.** `sync.sh` bundles the folder at `/opt/ros-containers` as "the repo". That folder is now a
  plain copy without a `.git`, so the bundle no longer carries history. The history lives in this repo; clone it on
  a new machine.
- **`ros-containers/` is unchanged apart from one new file,** `setup-containers.sh`. Everything else, including its own README, is exactly as it was. That README still
  describes the old stand-alone repo (for example its "Host setup" section and the Fedora 44 / KDE mentions); treat
  this file as the current overview.
- **Setup progress marks.** `host/setup.sh` keeps using `~/.local/state/fedora-robotics-station/`, so machines that
  already ran it do not lose their "done" marks.

## Safety notes

- The container's home folder is part of the committed image, including `~/.ssh` and `~/.gitconfig`. Never push those
  images to a public or shared registry.
- Containers run privileged with the Docker socket and passwordless sudo, which is root-equivalent on the host. Keep SSH
  key-only (`host/remote-access.sh --harden-ssh`) and use a strong RDP password.
- Your company's code and dependencies are in the ROS 1 image. Check your employer's policy before keeping any of that
  in a personal repo or personal cloud storage.
