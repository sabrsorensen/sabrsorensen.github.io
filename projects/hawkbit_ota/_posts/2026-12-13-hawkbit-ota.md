---
title: hawkBit Over-the-Air Updates for Embedded Systems with A/B slots
published: true
---

A hawkBit OTA proof-of-concept using Buildroot, SWUpdate, and U-Boot to support A/B updates on a Raspberry Pi 4.

Repository: [hawkbit-ota](https://github.com/sabrsorensen/hawkbit-ota/)

> **AI disclaimer:** I'm building experience in embedded systems, so I approached this project with the mindset of figuring it out on my own as much as I can. I was able to get hawkBit running and Buildroot building an image with SWUpdate for the Raspberry Pi 4 myself, but when I added U-Boot into the picture, the boot hangs I encountered quickly turned into a blocker, so I used Claude for issues I wasn't able to work through on my own. After determining solutions with Claude, I asked for explanations of the issue, how the issue was investigated, and why the solution is appropriate, so that I can incorporate those engineering practices into my toolbox. My intent was to lean on Claude as a sort of mentor for embedded skills. I wrote most of this post on my own, but Claude did provide some input, particularly in the hawkBit docker-compose description and the U-Boot issues worked through. I've noted where I've used Claude output verbatim.
{: .note}

### Backstory

A friend from college reached out not too long ago, sharing an article in memoriam of a community we were once a part of. After we finished reminiscing, we got to chatting about interesting embedded systems projects to learn new concepts, practice fundamentals, and hone engineering skills. Given my background in Linux server administration and my experience building platforms for remote fleet command & control, my friend suggested building a proof-of-concept for an over-the-air update solution for embedded systems using [Eclipse hawkBit](https://hawkbit.eclipse.dev/) to distribute deployment packages, [Buildroot](https://buildroot.org/) to configure and package embedded Linux images with custom application code for distribution via hawkBit, [SWUpdate](https://swupdate.org/) to query hawkBit for assigned deployment packages to be downloaded and installed, and [U-Boot](https://u-boot-project.org/) to handle booting the A/B partitions to allow for rollback of failed updates.

I hadn't worked with any of these prior to starting on this project, so this provided ample opportunity to get acquainted with some established tools in the embedded Linux space. To get a fingerhold on all this, I decided to start with the hawkBit server since that seemed to have the lowest barrier of entry. The [Dendritic Nix](https://github.com/mightyiam/dendritic) [configuration](https://github.com/sabrsorensen/nix-dendrites/) I use for my server and DNS servers makes it very easy to stand up a new service with automatic Caddy routing and DNS record creation depending on a service's preferred hosting/routing/proxy configuration.

### hawkBit

I started by following the [hawkBit Quick Start guide](https://hawkbit.eclipse.dev/#/quick-start?id=c-run-hawkbit-update-server-micro-service-with-services-as-docker-compose)'s docker-compose microservices example:

```
$ git clone https://github.com/eclipse-hawkbit/hawkbit.git
$ cd hawkbit/docker
$ docker compose -f postgres/docker-compose-micro-services-postgres.yml up -d
```

#### hawkBit User Interface

Given the [deprecation of the Vaadin 8 UI](https://github.com/eclipse-hawkbit/hawkbit/wiki/Vaadin-8-UI-discontinuation) previously bundled with the server, I needed a replacement. hawkBit had started a separate "Simple UI" project, packaged as the `hawkbit/hawkbit-ui` image, but at the time it hadn't progressed to the point where it covered what my proof-of-concept needed. So I went with the unofficial [dogukanarat/hawkbit-ui](https://github.com/dogukanarat/hawkbit-ui), which had enough of hawkBit's functionality to handle the A/B deployments I was setting up.

> **Note:** Looking back, `dogukanarat/hawkbit-ui` was a young project that saw little development after I picked it up. It only publishes a moving `latest` tag, which is why my compose file pins it to an exact image digest, and its nginx config only works under Docker (more on that below). It has covered my needs for this proof-of-concept, but if I kept this hawkBit instance long-term, I'd switch to the official `hawkbit/hawkbit-ui`, which has been considerably more active since. hawkBit ships a compose file that runs it alongside the microservices:
>
> `$ docker compose -f postgres/docker-compose-micro-services-with-ui-postgres.yml up -d`
{: .note}

I added it to the PostgreSQL/microservices docker-compose from hawkBit, as shown in [hawkbit-ota/server/docker-compose.yml](https://github.com/sabrsorensen/hawkbit-ota/blob/main/server/docker-compose.yml):

```yaml
...
hawkbit-ui:
  # Only a moving "latest" tag is published, so pin the digest.
  # Pinned 2026-12-04 to the image built 2026-06-25.
  image: ghcr.io/dogukanarat/hawkbit-ui@sha256:21e914d69569b532b14a4e5217c129ab5ca079d269c011ac9901aac495760bf3
  restart: always
  environment:
    HAWKBIT_URL: http://hawkbit-mgmt:8080
  ports:
    - "8084:80"
  depends_on:
    - hawkbit-mgmt
...
```

Beyond adding the UI, my [compose file](https://github.com/sabrsorensen/hawkbit-ota/blob/main/server/docker-compose.yml) differs from hawkBit's example in a few ways, mostly to make it reproducible and a little less wide open:

- **Pinned versions.** hawkBit's example uses `latest` for its own images and `rabbitmq:4` for the message broker. I pinned hawkBit to `1.0.4` and RabbitMQ to `4.4.1`, so a rebuild months later runs the same stack. Pinning taught me something too: I'd originally pinned RabbitMQ `3.13`, and the hawkBit services logged a steady stream of errors, because hawkBit 1.0.4 declares queues with an argument only RabbitMQ 4 understands.
- **No internal ports exposed.** The example publishes PostgreSQL (5432) and RabbitMQ (5672, plus the 15672 web console) on the host. Only the hawkBit services need them, and they reach each other over Docker's internal network, so mine publishes only the device API (8081), the management API (8082) and the UI (8084).
- **A real admin password.** The example relies on hawkBit's built-in `admin`/`admin` login. Mine reads the password from a `.env` file kept out of Git. hawkBit expects stored passwords to carry a `{noop}` prefix marking them as plain text, which the compose file adds.
- **Faster polling.** Devices poll every 20 seconds instead of the default 5 minutes, so updates land quickly during a demo. The minimum poll interval has to be lowered too, or hawkBit quietly raises the interval back to it.
- **Persistent database and startup order.** PostgreSQL keeps its data in a named volume, so recreating the containers doesn't wipe deployments. The hawkBit services also wait for RabbitMQ as well as PostgreSQL.

#### Podman Hiccup

Some time ago, I switched from Docker to podman for running my containers due to podman's support for rootless containers. Unfortunately, when trying to stand up this hawkBit stack, I discovered that podman and podman-compose would not work. The unofficial hawkbit-ui web interface loads, but it could never connect to the hawkBit management interface running in a separate container in the same stack. It turns out that the nginx config in `dogukanarat/hawkbit-ui` looks up `hawkbit-mgmt` through Docker's built-in DNS server, hardcoded at 127.0.0.11, while podman's DNS server lives at a different address, so the UI can't correctly query DNS to resolve and reach the management API.

#### Docker Success

After switching back to Docker for this stack, I was able to get hawkBit's microservices and hawkbit-ui all talking to each other appropriately, and I was able to load the hawkBit web interface, which looks something like this after running some deployments:

![hawkBit Dashboard](/assets/hawkbit-dashboard.png)

Now that I had a working hawkBit server, the other piece is a client device checking for updates. The plan was to use [SWUpdate](https://swupdate.org/), which can be bundled into Buildroot-generated embedded Linux images, so that meant I needed to get acquainted with Buildroot.

### Buildroot

While I've been generating NixOS and Arch Linux ARM images for a few years after diving down the Pi-hole rabbithole (pi-rabbithole? rabbit-pi-hole?) with my first Raspberry Pi, I hadn't worked with minimal custom embedded Linux images before. I'd heard of Buildroot and Yocto but hadn't had a need to try them out until this project.

> **Note:** I've since switched [my home network stack](https://github.com/sabrsorensen/nix-dendrites/tree/main/modules/services) to [Blocky](https://github.com/0xERR0R/blocky) for adblock and [Kea DHCP](https://www.isc.org/kea/) and [CoreDNS](https://github.com/coredns/coredns) for local split-horizon DNS with static IPs for all recognized devices, which have all been much easier than Pi-hole and AdGuard Home to configure declaratively through Nix, allowing me to quickly reprovision a Raspberry Pi SD card the next time one fails, which is what prompted me to switch from Arch Linux ARM to NixOS in the first place. I should switch these system-critical resources to something more stable like NVMe drives attached with a Pi hat, but that's an undertaking for a future date.
{: .note}

#### Getting Started

Buildroot builds nearly everything itself: it downloads and compiles its own cross-compilation toolchain, the Linux kernel, the bootloader, and every package in the root filesystem. What it expects from the host is a set of ordinary build tools (a C compiler, `make`, `perl`, `python`, `rsync` and the like) installed in a conventional Linux filesystem layout, with binaries in `/usr/bin`, which NixOS doesn't provide. To bridge the gap, I set up a Nix flake that wraps those tools in an FHS environment (`buildFHSEnv`). `nix develop` opens a shell where Buildroot finds everything where it expects, and `nix run . -- ./build.sh …` runs a whole build without an interactive shell. I've become a bigger fan of direnv since working on this project, so next time I'm in there I'll be adding direnv support to automatically load the `nix develop` shell.

After getting my build environment configured, I read through the [Buildroot documentation and training slides](https://buildroot.org/docs.html) as well as blog posts like [Casan's Buildroot and U-boot on Raspberry Pi](https://casan.se/blog/linux/buildroot-and-u-boot-on-raspberry-pi/) and learned how to configure Buildroot for the RPi4 using the `raspberrypi4_64_defconfig` and set up the built Linux environment via `make menuconfig`.

Once this setup was completed, I was able to build a basic image, flash it to the SD card with `dd`, and boot the RPi4 with it.

#### Enabling SWUpdate

Initially, I thought configuring SWUpdate would be as straightforward as enabling swupdate in Buildroot's `Target packages->System utilities`; however, Buildroot didn't provide access to the necessary SWUpdate configuration options such as enabling [Suricatta daemon](https://sbabic.github.io/swupdate/suricatta.html) support for communicating with hawkBit. It wasn't until I stumbled across the shortest little blurb about Buildroot in [SWUpdate's Getting Started](https://swupdate.org/getting-started/) that I learned how to configure SWUpdate more completely using `make swupdate-menuconfig` after enabling swupdate in `make menuconfig`.

Within swupdate's menuconfig, I enabled Suricatta with hawkBit as its server, along with image downloading so it could fetch deployments. Several of these options stay hidden until Buildroot is building the library they depend on, so I first had to go back to `make menuconfig` and enable libcurl (for downloads and talking to hawkBit), OpenSSL (for hash checks and HTTPS), and libconfig (for parsing `sw-description` and `swupdate.cfg`). Selecting OpenSSL as the SSL implementation only provides the crypto library: `CONFIG_HASH_VERIFY` has to be enabled separately, or every install fails with "Cannot initialize sha1 checksum context". For the A/B scheme, I turned on U-Boot support, pointed it at `/etc/fw_env.config` and Buildroot's `/etc/u-boot-initial-env`, and enabled the bootloader handler, which lets the `uboot:` block in `sw-description` switch `active_slot` and set `upgrade_available` during an install. The last piece was `CONFIG_UPDATE_STATE_CHOICE_BOOTLOADER`, which keeps SWUpdate's update state (`ustate`) in the U-Boot environment. After rebooting into the new slot, SWUpdate reads it back to tell hawkBit whether the update succeeded. After configuring SWUpdate and exiting the menuconfig, `make swupdate-update-config` saves everything to [board/rpi4/swupdate.config](https://github.com/sabrsorensen/hawkbit-ota/blob/main/board/rpi4/swupdate.config), which `BR2_PACKAGE_SWUPDATE_CONFIG` points to so the settings survive a clean build.

Once SWUpdate was correctly building with Suricatta enabled, I created a new device target in my hawkBit instance representing the RPi I'm testing with. For a proof-of-concept, I decided to pre-register test devices and build images with their security tokens rather than registering freshly-booted devices; this is not advisable for a production deployment or any insecure environment. From the device target, I retrieved the security token and added it to the `device.env` that feeds into the SWUpdate configuration to be baked into the built image.

After building the image with SWUpdate configured to access my hawkBit server and a valid device token, I flashed the SD card, booted it in the RPi, and watched for hawkBit to report heartbeats from the RPi:

![hawkBit Device Target](/assets/hawkbit-device-target.png)

With SWUpdate successfully communicating with the hawkBit server, the final piece in this proof-of-concept is the U-Boot A/B boot partition handling.

### U-Boot

#### Background

The Raspberry Pi firmware is able to boot kernels directly and will do so in its default configuration, but I want to override this behavior so that I can specify which kernel/partition to boot. U-Boot provides this capability, and the RPi can be configured to load `u-boot.bin` by setting `kernel=u-boot.bin` in the `config.txt` on the RPi's boot partition.

Getting U-Boot running was the most challenging part of this project. I enabled U-Boot in Buildroot's menu, confirmed it was built into the image and saw boot messages in the console briefly, but then the Pi would clear the screen and hang: no console output, no LED activity, no network presence. Booting different partitions made no difference. I was stuck and out of my element, so I turned to Claude to help walk me through U-Boot and how it tied into Buildroot and ran on the RPi. Claude suggested reading the console output from the Pi's UART while it booted. I didn't have a USB serial adapter, but I did have another Raspberry Pi, so a quick Raspbian flash to a spare SD card and a couple jumper wires later (the target's TX to the logger's RX, plus ground), I had a console logger for U-Boot. Claude pulled the U-Boot source and added console prints throughout the boot process to narrow down where the hang occurred. Eventually we found it:

> While setting up the serial port, U-Boot empties the UART's receive buffer in a loop that never gives up, and with nothing driving the Pi's RX pin, the floating pin kept the buffer from ever looking empty. A [small patch](https://github.com/sabrsorensen/hawkbit-ota/blob/main/board/rpi4/patches/uboot/0001-serial-bcm283x_pl011-bound-rx-drain-with-timeout.patch), which Buildroot applies from `BR2_GLOBAL_PATCH_DIR`, gives that loop a 10 ms limit, and U-Boot booted.

There was one more issue before a successful boot; Claude spotted it and worked it out, so I asked it for a brief write-up:

> A second fix came with the serial console itself. To get a reliable console on the GPIO pins, `config.txt` uses `dtoverlay=miniuart-bt`, which gives those pins the Pi's full PL011 UART instead of the mini-UART, whose speed drifts with the CPU clock. But the device tree still named the mini-UART as the console, and U-Boot crashed trying to use it, so a small [device tree overlay](https://github.com/sabrsorensen/hawkbit-ota/blob/main/board/rpi4/fix-stdout.dts) points the console at the PL011 instead.

Now that U-Boot was booting the base image reliably, verified via console output, my next step was to create the A/B partition scheme on the SD card and configure SWUpdate to use the partitions.

Buildroot's genimage tool builds the SD card image from [genimage.cfg.in](https://github.com/sabrsorensen/hawkbit-ota/blob/main/board/rpi4/genimage.cfg.in), which describes the partition layout. For this project, I gave each system partition an excessive, almost obscene, 10GB for a 256MB root filesystem, in addition to the 32MB boot partition, to allow room for additional functionality down the road, like a webserver hosting a video feed of an attached LED that blinks the tune of Baby Shark when a button on the page gets clicked. For a real deployed product, I would shrink the partitions to the actual required size plus a small buffer for logs, update artifacts, and other data as needed.

| Partition | Device         | Size      | Contents                                                                                                                           |
| --------- | -------------- | --------- | ---------------------------------------------------------------------------------------------------------------------------------- |
| boot      | /dev/mmcblk0p1 | 32MB, FAT | Pi firmware, `config.txt`, `u-boot.bin`,<br>the kernel, device trees, `extlinux.conf`,<br>and the U-Boot settings file `uboot.env` |
| slot A    | /dev/mmcblk0p2 | 10GB      | The initial system built by Buildroot                                                                                              |
| slot B    | /dev/mmcblk0p3 | 10GB      | Empty until the first update                                                                                                       |

Even though the partitions are 10GB, the generated image stays small, about 290MB, because the empty slot B at the end of the card isn't stored in the file at all. `dd` writes the whole file, and `bmaptool` goes a step further, writing only the blocks that hold data. Since the empty slot is just that, empty, the partition is created but no data is written to it, primed for SWUpdate to write the first updated root filesystem. Each subsequent update will switch the slot used, always opting for the slot not currently booted. In order to boot or update the correct slots, the partition numbers need to agree across three components: SWUpdate's [`sw-description`](https://github.com/sabrsorensen/hawkbit-ota/blob/main/swu/sw-description) (its `copy2` writes slot A and `copy3` writes slot B), U-Boot's boot command (which partition each slot means), and [`extlinux.conf`](https://github.com/sabrsorensen/hawkbit-ota/blob/main/board/rpi4/extlinux.conf) (the `root=` the kernel gets).

#### Switching slots

U-Boot uses `/boot/uboot.env` to store and communicate information about the boot state of the system, which Linux tools and SWUpdate use `fw_printenv` and `fw_setenv` to read and write. U-Boot reads `/boot/uboot.env` at boot to determine which slot to use (`active_slot`), how many times it has been booted (`bootcount`), and whether a new update is on trial, so boots should be counted (`upgrade_available`). SWUpdate also uses another variable `ustate` to track whether an update was successfully applied and booted.

The update process:

1. SWUpdate checks in with hawkBit and learns a new update has been assigned.
2. SWUpdate retrieves the update and writes the image to the slot not currently running. Depending on the booted slot, a small startup script picks `copy2` or `copy3` to write the updated image to the correct unused slot.
3. The `uboot:` block in `sw-description` sets `active_slot` to the new slot and `upgrade_available=1`, SWUpdate sets `ustate=1`, and the Pi reboots.
4. U-Boot boots the new slot. Its [config fragment](https://github.com/sabrsorensen/hawkbit-ota/blob/main/board/rpi4/uboot-ab-rollback.fragment) enables `CONFIG_BOOTCOUNT_ENV`, so while `upgrade_available=1` it adds one to `bootcount` on every boot.
5. If `bootcount` goes past `bootlimit` (3), U-Boot runs `altbootcmd` instead of its normal boot command: it switches `active_slot` back, sets `ustate=3`, ends the trial and boots the old slot, which the update never touched.

U-Boot only creates `uboot.env` the first time it saves its settings, which may never happen, and until the file exists every tool fails with "Cannot initialize environment". In this project, this is handled by the [post-image script](https://github.com/sabrsorensen/hawkbit-ota/blob/main/board/rpi4/post-image.sh), which builds a starting copy from U-Boot's defaults with `mkenvimage`, so a freshly flashed card always has `uboot.env`.

#### Did the Update Work?

Testing if the update was successful is handled by a [health check](https://github.com/sabrsorensen/hawkbit-ota/blob/main/board/rpi4/rootfs_overlay/etc/init.d/S95ab-health) script that runs at startup when applying an update. For this proof-of-concept, the update is deemed "healthy" if the Pi has network connectivity and the demo webpage is accessible. If both of these tests in the health check are passing, the health check script will set `ustate=2`, `upgrade_available=0`, and `bootcount=0` in `uboot.env`, causing U-Boot to stop counting boots and continue booting the updated slot. If the health check fails, the Pi is rebooted and another attempt to boot the updated slot is made. After 3 unsuccessful tries, U-Boot rolls back to the previous slot. After the health check completes, SWUpdate starts and submits `ustate` to hawkBit (`2` for success, `3` for failure). That order matters: SWUpdate reports `ustate=2` as success the moment it starts, so if it ran first, hawkBit would hear "success" before anything had been checked. A post-build script moves SWUpdate's startup script from `S80` to `S98`, after the health check at `S95`.

I encountered two more issues while testing A/B updates and rollbacks:

- **Missing `/boot`.** While getting this project ready for publishing, I failed to copy over an empty `/boot` folder from my Buildroot `rootfs_overlay` directory, which resulted in no `/boot` folder in the root filesystem of the generated image. When `fstab` attempted to mount the first partition holding U-Boot to `/boot`, the missing directory caused the mount to fail, and all utilities for interacting with U-Boot would fail. The post-build script now ensures `/boot` is present.

- **Malformed `fw_setenv` commands.** The health check uses `fw_setenv -s` to read a file and set U-Boot variables. Initially those variable name and value lines were formatted `name value`, but `fw_setenv` only accepts `name=value` and silently skips every other line, so the health check couldn't mark the update successful. That led to an eventual rollback and a failed update in hawkBit.

### Putting All of the Pieces Together

The script `build.sh` takes as arguments a name, a version, and an optional `--broken` flag to build an image and the update package in one command. For this demo, three builds (base, good update, bad update) are generated:

- **Zaphod 1.0.0** is flashed to the SD card as the base starting system.
- **Ford 1.0.1** is a good update. The Pi installs it to slot B, reboots, passes the health check and serves "Hello from Ford", and hawkBit marks the update finished.
- **Trillian 1.0.2** is built with `--broken`, which leaves out the demo page so the health check fails. The Pi installs it to slot A, fails three boots in a row, and on the fourth boot, U-Boot switches back to Ford on slot B. hawkBit marks the update failed once Ford comes back up.

![HawkBit Device History](/assets/hawkbit-device-history.png)

### Considerations for Deployment

As this is a proof-of-concept to get some experience with embedded systems tools, some shortcuts or less-than-optimal configurations were made for the sake of learning. Before shipping a system like this on real hardware, the following changes or enhancements should be made to expand to a wider fleet of devices:

- **Sign and encrypt updates, and use HTTPS.** Updates aren't signed or encrypted, and hawkBit is reached over plain HTTP. SWUpdate supports both. Signing updates helps ensure devices only apply approved updates, encryption protects the update payloads, and HTTPS would protect the in-flight data sent between the device and hawkBit.
- **Give each device its own identity and token.** Every image here carries the same device name and token. A fleet needs devices that register themselves. The Pi in this demo uses a pre-registered device; a real deployment would be able to onboard new devices as they come online.
- **Targeted health check.** The health check only looks for a network address and a web page. A real one would test the application as well as attached hardware or other critical subsystems.
- **Redundant copies of U-Boot's environment.** With a single `uboot.env`, a power cut while it's being saved could corrupt it. U-Boot can keep two copies of its environment and always write the older one, so a power cut mid-save leaves the other copy intact.
- **Use the official UI.** I'd move to `hawkbit/hawkbit-ui` now that it has caught up. The third-party UI I first started with hasn't been maintained, and while it has been functional for me, I am curious if the official UI would run better on Podman.

### Wrapping Up

Everything described here is in the [hawkbit-ota repository](https://github.com/sabrsorensen/hawkbit-ota/), including the hawkBit compose file, so you can build it and break it yourself. Have fun and learn lots, I sure did! Thanks for reading!
