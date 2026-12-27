# GDS Jeux Guide

*[Version française](GUIDE.md)*

GDS Jeux helps you install and manage your own game servers on a Windows computer (or Ubuntu:
see section 15). This guide takes you from zero to your first server that your friends can join.

GDS Jeux starts in French. Switch it to English once, right after the first start (section 3):
then everything is in English, and this guide uses the English names of the buttons.

Each GDS Jeux installation is independent: it talks to no other installation, and your settings
stay on your computer.

## 1. What you need

- A computer running **Windows 10 or 11**, turned on while your friends are playing.
- Disk space: a game server often takes 5 to 30 GB.
- An Internet connection.
- **7-Zip** (free), for backups: [7-zip.org](https://www.7-zip.org/).

You don't need to install SteamCMD yourself: GDS Jeux offers to download it for you.

Supported games: **Palworld**, **ARK: Survival Ascended**, **Rust**. **Conan Exiles**, **Farming
Simulator 25** and **Valheim** are still experimental.

## 2. Install GDS Jeux

1. Download the file `GdSJeux-Windows-x.y.z.zip` (the latest version).
2. Right-click the zip, then **Properties**. At the bottom of the **General** tab, tick
   **Unblock**, then **OK**. Without this, Windows may block the program.
3. Right-click the zip, **Extract All**, and pick a simple folder, for example `C:\GdSJeux`.

Avoid synced folders such as OneDrive or Dropbox: game servers write a lot of files.

## 3. First start

1. In `C:\GdSJeux`, double-click **Launch GdS Jeux.bat**.
2. The GDS Jeux logo shows while the program loads.
3. A welcome window opens. GDS Jeux prepares the settings for your computer.
4. It offers to download **SteamCMD**, Valve's free tool that downloads game servers. Answer
   **Oui** (Yes). It is installed in `C:\GdSJeux\steamcmd`.
5. It offers to create a **desktop shortcut**. Answer **Oui** (Yes) if you want one.
6. If 7-Zip isn't found, install it, then enter its path in the **Settings** tab.

At the top of the window, next to the GDS Jeux name, the **Guide** button opens this guide and
the **Contact us** button opens the Discord server where you can ask a question.

After that, start GDS Jeux with the desktop shortcut or with
**Launch GdS Jeux (silencieux).vbs**, which doesn't show a black window.

Tip: for automatic backups and starting with Windows, run GDS Jeux as administrator (right-click
**Launch GdS Jeux.bat**, **Run as administrator**).

**Switch GDS Jeux to English.** These first windows are still in French, because the language is
chosen afterwards. In the **Parametres** tab (Settings), **GDS Jeux** group, choose **English** in
**Langue / Language**, then close GDS Jeux and start it again. This one choice changes everything:
the window, the questions and error messages, and the messages sent to players in game and on
Discord (restart announcements, backups, alerts). The game's own configuration files and the logs
don't change.

## 4. Create your first server

GDS Jeux starts empty. On the first start, the **New server** window opens by
itself. If you haven't switched to English yet, you can close it, switch
the language (section 3), start GDS Jeux again and click the **+** at the top.

1. Choose the game.
2. Give your server a name without spaces, for example `MyPalworld`.
3. Choose an **empty folder** for this server, for example `C:\Servers\MyPalworld`.
4. Confirm. GDS Jeux downloads the server with SteamCMD.

During the download, a bar moves and shows the percentage and the time elapsed. The first
install can take 5 to 30 minutes depending on the game and your connection. If SteamCMD
downloads nothing on the first try, GDS Jeux tries again by itself (up to 3 tries).

To add another server later, click the **+** in the tab bar at the top.

### 4.1 Switching from another server manager to GDS Jeux

Already have a server installed with another manager (for example ASA Server Manager)? GDS Jeux
can take it over in its current folder, without reinstalling everything. Your world and your
settings stay in the server folder.

1. **Stop the server** in the old manager.
2. **Turn off the old manager's automation**: scheduled restarts, backups, automatic updates, and
   the Windows service or scheduled task that starts the server. Otherwise both managers fight
   over the same server. The simplest way: close the old manager and don't start it again.
3. **Make a safety copy** of the server folder somewhere else on your disk, or at least of the
   world folder (`ShooterGame\Saved` for ARK, `Pal\Saved` for Palworld).
4. In GDS Jeux, click the **+**, choose the same game and, for **Server install folder**, choose
   the server's **current folder** (not an empty folder). GDS Jeux runs SteamCMD on that folder: it
   updates the server without erasing your world.
5. **Before the first start**, open the **Configuration** tab and set: the map (ARK), the server
   name, the number of players, the ports, the passwords and the mod list. At every start, GDS
   Jeux gives the server its own values for the name, the number of players, the ports and (for
   ARK) the active mods: if you don't set them, the server gets GDS Jeux's values, not the old
   manager's. Keep the same ports as before so nothing changes on your router. Your other settings
   (`.ini` files) stay as they are.
6. Start the server with **Start**, connect and check that your world is there.
7. Set up your automation again in GDS Jeux: backups, daily restart, anti-crash (section 10) and
   automatic start (section 11).

These steps follow what GDS Jeux does; they haven't been tried with every manager. Keep your safety
copy until everything is checked.

## 5. Start and stop your server

In the **Dashboard** tab:

- **Start** launches the server. Wait one or two minutes before you connect.
- **Stop** shuts it down cleanly and saves the world.
- **Restart** does both.
- **Update** downloads the latest version of the game server. Do it when the game
  gets an update, or your friends won't be able to connect anymore.

## 6. Configure your server

In the **Configuration** tab, you change the server name, the join password, the admin password,
the number of players and the ports. Save, then restart the server so the changes take effect.

Write down the **game port** shown here: you need it to connect and to open access for your
friends.

## 7. Connect in game

In the game, look for the menu to join a server by address (often "Join server" or "Direct
connect"), then enter the address and the port, separated by `:`.

- **On the same computer** as the server: `127.0.0.1:port`, for example `127.0.0.1:8211`.
- **On another computer in your home**: the local address of the server computer, for example
  `192.168.1.50:8211`. To find it, open the Command Prompt, type `ipconfig` and read the
  **IPv4 Address** line.
- **For your friends over the Internet**: your public address (the site
  [ifconfig.me](https://ifconfig.me) shows it) with the port, after you do step 8.

## 8. Open access for your friends

You need two things: allow the port in the Windows firewall, and forward it in your router.

**Windows firewall**

1. Open the Start menu and type **Windows Defender Firewall with Advanced Security**.
2. Click **Inbound Rules**, then **New Rule**.
3. Choose **Port**, then **UDP**, and enter your game port (and your query port if the
   **Configuration** tab shows one).
4. Choose **Allow the connection**, tick all three boxes, and give it a name, for example
   `GDS Jeux MyPalworld`.

If you prefer a command, open PowerShell **as administrator** and change the port:

```powershell
New-NetFirewallRule -DisplayName "GDS Jeux MyPalworld" -Direction Inbound -Protocol UDP -LocalPort 8211 -Action Allow
```

**Router**

In your router's page (often `192.168.1.1`, or your Internet provider's app), look for
**Port forwarding** and forward the same port, in UDP, to the local address of your server
computer (the one from `ipconfig`).

**Never** open the RCON or API ports to the Internet: GDS Jeux only uses them to talk to your
server.

### 8.1 Valheim (experimental)

Valheim is still experimental: it installs, starts, stops and saves, but it hasn't been tried with
players yet. The Valheim server is free: GDS Jeux downloads it with SteamCMD, with no Steam account.

- **Password**: Valheim requires one of at least 5 characters that isn't part of the server name.
  GDS Jeux makes one when the server is created; you change it in **Configuration**.
- **World**: the **World name** field picks the world that loads. A name that doesn't exist yet
  creates a new world at the next start. Worlds are kept in the server's `saves` folder.
- **Ports**: Valheim uses the game port (2456 by default) **and the next one** (2457). Open both,
  in UDP, in the firewall and the router (step 8).
- **Connect**: in Valheim, **Join game**, then **Add server** with the address and the game port,
  for example `192.168.1.50:2456`.
- **Crossplay**: the **Crossplay (Xbox / Game Pass)** box lets Xbox and Game Pass players in, with
  no port forwarding. GDS Jeux can then no longer read the player count.
- **Stop**: **Stop** sends Valheim the same Ctrl+C as in its window: it saves the world, then
  stops.
- Valheim has no remote console: the player list, kicking and in-game messages aren't available.
  The player count stays "unknown" for a private server (it doesn't answer the Steam query).
  To ban someone, add their ID (Steam ID) to `saves\bannedlist.txt`; admins go in
  `saves\adminlist.txt`.

## 9. Switch servers

Each server has its own tab in the bar at the top. Click a tab to switch to that server: each one
keeps its own folder and its own settings. The **x** on a tab hides it without deleting anything.

## 10. Backups and automation

- **Backups** tab: **Back up now** button, and restoring a
  backup.
- **Settings** tab: automatic backups and how long to keep them, daily restart with
  update, anti-crash that restarts a stuck server, and Discord messages using your own webhook
  address.

These run as Windows scheduled tasks: they keep working even when the GDS Jeux window is closed.

## 11. Automatic start

In the **Settings** tab, **Automatic start** group:

- **Windows service** (**Create the service** button in the **Dashboard**): the server starts with the computer, even without opening GDS Jeux. Run GDS Jeux
  as administrator.
- **Without a service**: tick **Start this server when GDS Jeux opens** and **Open GDS Jeux when Windows signs in**. If Windows signs you in by itself, everything comes back after a
  restart. GDS Jeux keeps trying for about 5 minutes if the network or the cluster PC isn't ready
  yet.

## 12. ARK cluster (linking ARK servers)

A cluster links several ARK servers: players transfer their character, items and dinos from one
map to another through the obelisk. The servers can be on the same PC, on two PCs in the same
home, or on two PCs in different homes linked by a VPN.

It's off by default: nothing changes for a server until you link it. A server added to GDS Jeux
from an existing install (one that replays its own command line) is never changed.

### 12.1 Before you start

- Pick the **cluster PC**: the one that keeps the shared folder. It must stay on, otherwise the
  servers on the other PCs refuse to start.
- On the cluster PC, run GDS Jeux **as administrator** (right-click the shortcut,
  **Run as administrator**): it's needed for **Share the folder**.
- Install GDS Jeux and your ARK servers on each PC, as in sections 2 to 5.
- All cluster buttons are in the ARK server's **Settings** tab, **ARK cluster**
  group.

### 12.2 Case 1: all servers on the same PC

1. Pick a first ARK server and click **Create a cluster...**. Choose a folder,
   for example `C:\GdSJeux\cluster-ark`. GDS Jeux creates the folder, an ID and a small
   `gdsjeux-cluster.json` file: that's the bridge. This server is linked right away.
2. Pick the second ARK server, click **Join a cluster...** and give the
   same folder.
3. Restart both servers.

No share and no administrator needed in this case.

### 12.3 Case 2: two PCs on the same network (same home)

**On the cluster PC**

1. Do **Create a cluster...** as in case 1.
2. Click **Share the folder...**. GDS Jeux asks which addresses the other PC
   may reach the share from. Keep the suggested value (private networks only, never the
   Internet), or type the other PC's address (for example `192.168.1.25`).
3. GDS Jeux creates a Windows account reserved for the cluster, `gdsjeux-cluster`, with a long
   random password that nobody sees or types. That account can't sign in at all (not on screen,
   not by Remote Desktop) and only touches the cluster folder. GDS Jeux also opens the Windows
   firewall for the share, only from the addresses you chose.
4. A window opens with the network paths. Click **Copy** next to the path with the PC's
   **IP address** (for example `\\192.168.1.20\cluster-ark`). The
   **Copy the path to join** button opens this window again
   whenever you want.
5. Bring this path to the other PC, for example by pasting it into a Remote Desktop window or into
   a private message to yourself. The copied path carries the reserved account's key: never paste
   it in a public channel.

**On the other PC**

1. Pick the ARK server and click **Join a cluster...**. The path is already
   filled in if it's on the clipboard; otherwise, paste it. GDS Jeux keeps the key in the Windows
   Credential Manager, reads the bridge and sets the ID and the folder by itself.
2. Start the server with GDS Jeux (see 12.5).
3. Try it: transfer a character or an item from one PC to the other through the obelisk.

### 12.4 Case 3: two PCs on different networks (VPN)

First you need a VPN that links both PCs (for example WireGuard or Tailscale). GDS Jeux doesn't
create the VPN. Check that the other PC can see the cluster PC through the VPN (a `ping` to its
VPN address must answer).

Then the steps are those of case 2, with three differences:

- At **Share the folder...**, type the other PC's VPN address (for example `10.8.0.3`) or the
  VPN's network (for example `10.8.0.0/24`). If your VPN gives addresses that start with `100.`
  (Tailscale, for example), type the other PC's address: it isn't part of the private networks
  suggested by default.
- Copy the path with the cluster PC's **VPN address** (for example `\\10.8.0.1\cluster-ark`),
  never the one with the PC's name: the name rarely crosses from one network to the other.
- The VPN must let traffic flow between both PCs (a route between the two networks). File sharing
  (port 445) stays inside the VPN: **never** open it to the Internet on your router.

### 12.5 Start the linked servers

- Start the server with GDS Jeux's **Start** button, or tick
  **Start this server when GDS Jeux opens** and
  **Open GDS Jeux when Windows signs in** so
  it comes back after a restart.
- On the other PC, the key works for servers started by GDS Jeux under your Windows session. A
  Windows service running as "System" doesn't see it: don't use **Create the service** for this server. If your Windows account has a password,
  **Service under my Windows account...** is possible: Windows
  asks for your password once, GDS Jeux gives it to the service and doesn't keep it.
- Before each start, GDS Jeux checks that the cluster folder answers. If it doesn't, the server
  doesn't start and a message explains why: otherwise ARK would start with a local folder and
  transfers would seem to vanish.

### 12.6 Undo a cluster

- **Leave the cluster** (on any server): unlinks that server. On the other PC,
  the key is removed once no server uses it anymore.
- **Stop sharing** (on the cluster PC, as administrator): removes the share,
  the reserved account and its firewall rule. GDS Jeux only removes what it created itself. The
  cluster folder and its files stay.

### 12.7 If it doesn't work

With the language set to English, the messages show in English, as quoted here.

**« GDS Jeux must run as administrator… »**
Close GDS Jeux and start it again with **Run as administrator**.

**« Invalid addresses… »**
Type an IP address (`192.168.1.25`) or a network (`192.168.1.0/24`), separated by commas.

**« A share named cluster-ark already exists for another folder… »**
An old share already has this name. Remove it in **Computer Management**, **Shared Folders**,
**Shares**, then do **Share the folder...** again.

**« Cluster sharing, step « … »: … »**
The message names the step that failed. Click **Stop sharing**, then do
**Share the folder...** again. If the error comes back, keep the full message to ask for help.

**« Cluster folder not found or unreachable »** (at Join)
Check, in order: the cluster PC is on; the VPN is connected (case 3); the path uses the IP address,
not the PC's name; the other PC's address is among those given to **Share the folder...**.

**« This folder is not a GDS Jeux cluster… »**
The chosen folder doesn't contain the bridge. Create the cluster on the cluster PC first, then use
the copied path.

**« The server was not started, so cluster transfers are not lost… »**
The cluster PC is off or the share doesn't answer. Turn it back on or reconnect the VPN, then
restart the server.

**« This server replays its own captured command line… »**
This server was added from an existing install: GDS Jeux doesn't change its command line. Add
`-clusterid` and `-ClusterDirOverride` to that line yourself.

**Transfers don't show up on the other side**
Both servers must be linked to the same cluster and restarted afterwards. On the other PC, start
them with GDS Jeux, not as a "System" service.

### 12.8 Suggested tests

1. Two test ARK servers on the cluster PC, linked. Transfer a character and a dino through the
   obelisk, both ways.
2. A test server on the other PC, linked by the network path. Transfer from one PC to the other.
3. Unplug the other PC's network and start its server: it must refuse with a clear message.
4. Restart the other PC: its server must come back by itself and see the cluster folder.

## 13. Update GDS Jeux

When it starts, GDS Jeux tells you when a new version exists and asks you before installing it.
You can also check any time: **Settings** tab, **Update GDS Jeux** button. The installed version is shown next to the button and in the window title.

Your settings, your servers and your backups are never replaced. The old program files are kept
in `update-backups\`. Updating doesn't stop your game servers.

## 14. Troubleshooting

**The server won't install, or "Executable not found"**
GDS Jeux already retries by itself. If it still doesn't work, click **Update** in
the **Dashboard**. Also check the free space on your disk.

**Windows blocks the program when it starts**
The zip wasn't unblocked. Do step 2 again with a new download.

**My friends can't see the server**
Check that the server is started, that the firewall and the router let the right port through
(step 8), and that your friend enters your public address with the port. Some Internet providers
block incoming connections: if so, call them.

**My friends can't connect anymore after a game update**
Stop the server, click **Update**, then start it again.

**Automatic backups aren't created**
Run GDS Jeux as administrator, then turn automatic backups back on in **Settings**.

**Where to find the logs**
- `gdsjeux-crash.log` in the GDS Jeux folder: errors when the program starts.
- `gdsjeux-update.log`: history of GDS Jeux updates.
- Each server's folder has its own logs.

**Need help? Join the Discord server**
Click **Contact us** at the top of the window, or open this link:
[Join the GDS Jeux Discord server](https://discord.gg/XmEFgNcSGw)

## 15. Linux version (Ubuntu)

GDS Jeux also exists for Ubuntu (24.04 recommended). On Linux it's a web page: GDS Jeux runs on the
Ubuntu machine, and you open it in your browser from any computer in your home.

| Game | On Linux |
|---|---|
| Palworld | Native Linux server |
| Rust | Native Linux server |
| Valheim | Native Linux server (**experimental**) |
| ARK Ascended, Conan Exiles, Farming Simulator 25 | **Experimental, untested** (under Proton or Wine) |

**Install**

1. Download `GdSJeux-Linux-x.y.z.tar.gz` from the repository's **Releases** section.
2. In a terminal, with your normal account (not root):

   ```bash
   tar -xzf GdSJeux-Linux-*.tar.gz -C ~
   cd ~/gds-jeux-linux
   ./install.sh
   ```

3. The script installs what it needs (it asks for your Ubuntu password for `sudo`), then asks you
   to choose the **panel password**.
4. At the end it shows the address to open, for example `http://192.168.1.30:8001`. Open it in your
   browser and sign in with the panel password.

GDS Jeux starts by itself with the machine. Each game server runs on its own: restarting or
updating the panel never stops a game in progress.

**Language**

In the page, **Reglages** (Settings), choose **English** in **Langue / Language**, then
**Enregistrer** (Save): the page reloads in English. As on Windows, this choice also applies to the
messages sent to players and on Discord.

**Your first server**

1. Click **Create a profile**, choose **Palworld** or **Rust** and give it a name.
2. In its **Dashboard**, click **Install** (a few minutes, about 3 GB
   for Palworld), then **Start**.
3. The dot turns green when the server is ready.

**Access for your friends**

- On your router, forward only the game's **UDP** ports to the Ubuntu machine: Palworld 8211,
  Rust 28015 and 28016 (default values), as in section 8.
- The panel only answers your local network and VPNs (Tailscale included). A connection coming
  from the Internet is refused, even with the right password. **Never** open port 8001 on your
  router.

**Update**

In the page, **Settings**, **Update GDS Jeux** button, or in the
terminal: `./gds.sh maj`. Your profiles, your password and your backups (`data/` folder) are never
touched, and the previous version is kept in `data/update-backups/`.

**Useful commands** (in `~/gds-jeux-linux`)

- `./gds.sh statut`: status of the panel and running servers.
- `./gds.sh journal`: live panel log.
- `./gds.sh motdepasse`: change the panel password.
- `./gds.sh redemarrer`: restart the panel (game servers keep running).

**If it doesn't work**

- **The page doesn't open**: check that you're using the address shown at the end of the install,
  and that `./gds.sh statut` says "active".
- **« Access denied: GDS Jeux only accepts connections from the local network or a VPN »**
  (access refused, local network or VPN only): you're connecting from the Internet. Connect from
  home or through your VPN.
- **Port 8001 is already in use**: run the install again with `./install.sh --port 8002`.

## Uninstall

1. Stop your servers and turn off their automation in **Settings**.
2. Close GDS Jeux and delete its folder. Your server folders stay where you put them.
