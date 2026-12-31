# Installing

taps runs on a small Linux machine that stays at home: next to the phone it watches, if it watches one.
`scripts/install.sh` installs it and starts its page; the rest — the passphrase, Telegram, the phone, the
rules, a controller if you have one — is set up on the page.

## Before running the script

- **Linux with systemd**, and a user with sudo to run the service as (not root). Tested on Debian 12;
  any distribution with glibc 2.28+ should do.
- **git** and **curl**.
- **[uv](https://docs.astral.sh/uv/)**: `curl -LsSf https://astral.sh/uv/install.sh | sh`. It brings its
  own Python (3.11+) and installs everything else taps needs, TDLib included.
- **For the phone:** a Bluetooth adapter (BR/EDR, Bluetooth 4.0 or newer), and BlueZ, oFono and BlueZ's
  OBEX daemon:

  ```sh
  sudo apt install bluez ofono bluez-obexd
  ```

  The phone itself needs nothing installed. An iPhone works; Android phones should, untested.
- **For Telegram:** nothing to install. On the page you will need an application's `api_id` and `api_hash`
  from <https://my.telegram.org> → API development tools.
- **To open the page from another device:** [Tailscale](https://tailscale.com) on this machine and on yours,
  with HTTPS certificates enabled for the tailnet — the script then offers to publish the page there.
  Without it the page listens on this machine only; put any HTTPS reverse proxy in front of it instead,
  never plain HTTP across a network (the passphrase is typed there).

## Running it

```sh
git clone https://github.com/bobuk-io/taos.git ~/taos
~/taos/Taps/scripts/install.sh
```

It asks before each step that needs sudo:

1. installs the program (`uv sync`);
2. writes `~/.config/taps/config.toml` with a new token for the page (kept when it exists);
3. for the phone: lets your user talk to oFono, and makes the machine's Bluetooth a car kit
   (`Class = 0x200420` in `/etc/bluetooth/main.conf`; Bluetooth restarts for a moment);
4. lets your services run without a login (`loginctl enable-linger`) and starts `taps` as a systemd user
   service that starts with the machine;
5. with Tailscale, publishes the page on your tailnet (`tailscale serve`);

and prints the page's address and its token. Open it, sign in with the token, choose the passphrase, and go
on from there. `--yes` does every step without asking. Running it again is safe: it keeps the config and
redoes only what is missing.

## Afterwards

- `systemctl --user status taps`, `journalctl --user -u taps -f`.
- After every restart of the machine or the service, open the page and type the passphrase: until then
  Telegram waits and the log stays sealed (the phone keeps working and logging).
- Updating: `git -C ~/taos pull`, then `~/taos/Taps/scripts/install.sh` again.
- The service runs from the clone. To have it somewhere else, clone there and run that `scripts/install.sh`: it points
  the service at the new place and keeps the config and the data, which are in your home folder. The passphrase has to
  be typed once more, as after every restart.

## Backing up

A linked controller keeps backups of the service through its API ([api.md](api.md#backup)). On the machine
itself (`taps` is `~/taos/Taps/.venv/bin/taps`):

```sh
taps backup ~/taps-backup.tar.gz    # readable by you only: the tokens are in it
```

It holds the config and everything in `~/.local/share/taps` but the Telegram session and the recordings. To
put one back — the tar.gz, or the JSON the API answered:

```sh
systemctl --user stop taps
taps restore ~/taps-backup.tar.gz
systemctl --user start taps
```

`taps restore` refuses, changing nothing, while the service runs: `taps serve` holds a lock on the data
directory, and nothing may answer on the config's `listen` address. It moves each file it replaces into
`~/.local/share/taps/.before-restore-<time>/` first, and leaves alone the files the backup does not have.
Then type, on the page, the passphrase the backup was made under; sign Telegram in again there if this
machine has no session.
