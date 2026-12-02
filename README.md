# wifi-tools

One small Bash script for managing Wi-Fi from a terminal, written for a
headless/SSH box where changing networks kills your session.

* **`wifi.sh`** — scan, list, pick a network, connect. Interactive menu or
  flags, so the same script covers "show me what's out there" and
  "connect to my usual AP without thinking".

The actual switch is handed to a detached root worker (`setsid` + `nohup`), so
it survives the SSH connection dropping, and it rolls back to the network you
were on if the target doesn't come up.

Network names and passphrases are **not** in the repo. They live in
`.env.local`, which is gitignored.

## Install

```bash
git clone <this-repo> ~/opt/wifi-tools && cd ~/opt/wifi-tools
chmod +x wifi.sh
./wifi.sh --init          # creates .env.local (mode 600) from .env.example
$EDITOR .env.local        # add your APs
```

## Usage

```bash
./wifi.sh --list                  # read-only scan + table, works unprivileged
./wifi.sh                         # interactive menu
./wifi.sh --connect               # connect to PREFERRED_SSID from .env.local
./wifi.sh --connect "Some AP"     # connect to a specific SSID
./wifi.sh --connect="Some AP"     # same thing, one argument
sudo ./wifi.sh ...                # same, without the password prompt
```

Short forms exist for the flags: `-l`, `-c`, `-h`.

```
  #       SSID                           BAND  CH   SIGNAL  SECURITY     SAVED
  ------------------------------------------------------------------------------------
  1       (hidden)                       5 GHz 100  97%     WPA2 WPA3    -
  2       Home Network 5G                5 GHz 100  97%     WPA2 WPA3    yes
  3       Home Network 2.4G              2.4 GHz 8   90%     WPA2         yes
  4   *   Home Network 5G                5 GHz 36    66%     WPA2         yes

  (* = currently in use, wlp0s20f3)
  Choose a number to connect, [r]escan, [q]uit:
```

Keys: number = connect, `r` = rescan, `q` = quit. Hidden networks show as
`(hidden)` and ask for the SSID when picked.

`--connect` picks the strongest visible BSSID for the SSID you name, and exits
early with `Already connected to ...` if you are on it already.

## Behaviour

* **Privileges** — listing needs none; connecting needs root. Run under
  `sudo`, or run plain and enter the sudo password once (it is piped to
  `sudo -S`, never written to disk).
* **SSH safety** — if the target SSID differs from the current one you get a
  warning, then the switch runs detached in its own session with no
  controlling TTY. Progress goes to `logs/wifi.log`.
* **Verification** — success is judged by reading the live link
  (`iw dev <iface> link`), not by `nmcli`'s exit code. A matching BSSID counts
  as success; landing on a different AP of the same SSID also counts, and is
  logged as such.
* **Rollback** — on failure it reactivates the previous NetworkManager
  profile pinned to the exact BSSID you left, so you land back where you were.
* **Credentials** — a saved NetworkManager profile needs no passphrase; for
  anything else the passphrase comes from `.env.local`, then `PREFERRED_PSK`,
  then a prompt. With no TTY it refuses rather than hanging.

## Configuration

| Key | Meaning |
| --- | --- |
| `WIFI_IFACE` | Interface name; auto-detected when unset |
| `AP_SSID_<n>` / `AP_PSK_<n>` | Known network and passphrase, numbered from 1 with no gaps |
| `PREFERRED_SSID` / `PREFERRED_PSK` | Default target for `--connect` |

Lookup order is `$ENV_FILE`, then `.env.local`, then `.env`.

## Limitations

* **802.1X/EAP networks** (eduroam, most corporate Wi-Fi) cannot be joined
  from a bare passphrase. If such an SSID has no saved profile the script
  stops with an explanation instead of failing obscurely — join it once with
  `nmtui` or `nmcli` so the credentials get stored.
* **Hidden networks** only work through the interactive menu (they have no
  SSID to match against in `--connect`).
* **WEP** is passed to `nmcli` as a plain passphrase; some WEP setups need
  `wep-key-type`. Saved profiles avoid the issue.
* `--connect` on a network you are already on exits early rather than
  re-associating; use the interactive menu to force a band re-select.

## Security notes

* `.env.local` is gitignored and created with mode `600`.
* Passphrases are passed to `nmcli` as command-line arguments, so they are
  briefly visible in `ps` to other users on the same machine. Prefer saved
  profiles on a shared host — leave `AP_PSK_<n>` empty and the scripts never
  handle a passphrase.
* Wi-Fi passphrases are shared secrets, not per-user ones: rotating one means
  editing `.env.local` on each machine.

## Layout

```
wifi.sh              scan / list / connect
lib/common.sh        env loading, link inspection, sudo/log helpers
.env.example         template (committed)
.env.local           your secrets (gitignored)
logs/*.log           run logs (gitignored)
```
