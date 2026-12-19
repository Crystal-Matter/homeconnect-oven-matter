# homeconnect-oven-matter

Bridge Home Connect ovens to a Matter controller. The bridge talks to each oven on the local network, over the oven's own TLS-PSK connection, with [homeconnect_local](https://github.com/stakach/homeconnect_crystal). Each oven becomes one Matter device with its controls grouped under it. It runs on its own with Docker Compose, or under [matter-manager](https://github.com/Crystal-Matter/matter-manager). [Crystal Matter](https://github.com/Crystal-Matter/matter)

![Image](https://github.com/user-attachments/assets/3a7d6920-2d43-4676-bd52-758723f34a47)

## The oven's profile

The bridge needs each oven's key and its two description files, which come from your Home Connect account:

1. Run the [Home Connect Profile Downloader](https://github.com/bruestel/homeconnect-profile-downloader) and select "openHAB" as the target.
2. Unpack the ZIP file it downloads. For each appliance it holds the key, a `..._DeviceDescription.xml` file and a `..._FeatureMapping.xml` file.
3. Copy the oven's two XML files into the bridge's `profiles/` directory. Under matter-manager that is `<MANAGER_HOME>/bridges/homeconnect-oven-matter/profiles/` on the server.

The files must be readable by the account the bridge runs as. They're never committed, and matter-manager keeps them across updates and includes them in its backups.

## Configuration

Copy `config.example.yaml` to `config.yaml`:

```yaml
oven:
  - id: "kitchen"
    name: "Oven"
    host: "192.168.1.50"
    key: "the-key-from-the-profile"
    device_description: "383070390240000940_DeviceDescription.xml"
    feature_mapping: "383070390240000940_FeatureMapping.xml"
```

| Field | Default | Purpose |
| --- | --- | --- |
| `id` | Required | Identifies the oven to home apps and is never shown. Lower case letters, digits, `_` or `-`. A new ID is a new oven |
| `name` | Required | The oven's name in home apps. At most 32 bytes |
| `host` | Required | The oven's IP address or host name. Give the oven a fixed address on your router |
| `key` | Required | The oven's key from its profile |
| `device_description` | Required | The name of the oven's `DeviceDescription.xml` file in `profiles/` |
| `feature_mapping` | Required | The name of the oven's `FeatureMapping.xml` file in `profiles/` |
| `poll_interval` | `5` | Seconds between status reads |

Restart the bridge after editing the config.

### Matter devices

Endpoint 0 is the Matter root and endpoint 1 is the bridge aggregator. Each oven is a bridged device, and its controls are endpoints under it, so a home app shows them together as one oven:

| Control | Matter device | What it does |
| --- | --- | --- |
| Microwave Timer | Dimmable light | The slider sets a run time, 1-100% for 1-100 seconds. Switching it on starts the microwave at full power, off stops it |
| Preheat Temp | Dimmable light | The slider sets a temperature, 0-100% for 100-200°C. Switching it on starts preheating, off stops it |
| Cavity Temp | Temperature sensor | The temperature inside the oven |
| Door State | Contact sensor | Open while the door is open |
| Operation State | Contact sensor | Open while a program is running or paused |
| Power | On/off switch | Switches the oven between on and standby |
| Pause / Resume | On/off switch | On while a program runs. Off pauses it, on resumes it |

Both sliders return to 0% when a program ends. A switch turned on at 0% goes straight back off, so set the slider first. Starting one program stops the other.

The first oven's own endpoint is 2 and its controls are 3 to 9. Endpoint numbers are kept in Matter state, so an oven keeps its devices when it's renamed, moved to another address, or the config is reordered.

The bridge reads each oven's status every few seconds. An oven that can't be reached, or whose profile files are missing, shows as not responding after three failed reads. Changes made in the home app while it's away are dropped, never sent late. The bridge tries again every 5 seconds.

## Docker Compose

Run these commands on a server on the same LAN as the ovens and the Matter controller.

Compose mounts `./config.yaml` and `./profiles/` read-only and stores Matter state in `./matter-data/`. Host networking provides Matter UDP and multicast DNS.

Compose runs as UID and GID 1000 by default. Set these in `.env` if yours differ:

| Setting | Default | Purpose |
| --- | --- | --- |
| `MATTER_UID`, `MATTER_GID` | `1000` | The account the bridge runs as, which needs to read `config.yaml` and `profiles/` and write to `matter-data/` |
| `MATTER_PORT` | `5540` | The Matter UDP port |
| `LOG_LEVEL` | `info` | `debug` logs every status read, `trace` every Home Connect frame |

```sh
docker compose pull
docker compose up -d
docker compose logs -f homeconnect-oven-matter
```

To build locally, uncomment `build: .` in `docker-compose.yml` and run `docker compose up -d --build`.

Use the manual pairing code or QR payload printed on first start to add the bridge to your Matter controller. The bridge uses the Crystal Matter development attestation identity.

### With matter-manager

Add the bridge in the manager from `Crystal-Matter/homeconnect-oven-matter`, copy each oven's XML files into the bridge's `profiles/` directory on the server, then fill in the settings form and start the bridge.

### Upgrading from 0.1

Version 0.1 was a single Matter device with a fixed pairing code, configured through environment variables. This version is a bridge, which home apps see as a different device:

1. Remove the old oven from your home app.
2. Move the settings from `.env` into `config.yaml`: `HC_OVEN_IP` is `host`, `HC_PSK64` is `key`, and `HC_DEVICE_XML` and `HC_FEATURE_XML` are `device_description` and `feature_mapping`.
3. Move the XML files from `certs/` to `profiles/`.
4. Start the bridge and pair it with the code it prints. The old `data/` directory isn't used, and the image is now `stakach/homeconnect-oven-matter`.

### Back up or move the bridge

Stop the bridge before backing up `matter-data/`. Copy that directory, `profiles/` and `config.yaml` to the new host, then check ownership before starting Compose. Keep the backup private because it contains Matter pairing keys and the oven's key.

### Publish the Docker image

CI publishes the image after every push to `main` that passes the checks. It needs two settings in the GitHub repository, and skips publishing until the variable is set:

- a `DOCKERHUB_USERNAME` variable, the Docker Hub account that owns `stakach/homeconnect-oven-matter`
- a `DOCKERHUB_TOKEN` secret, a Docker Hub access token for that account with read and write access

To publish by hand, sign in to Docker Hub, then run `./scripts/publish-image.sh`. It builds statically linked binaries for `linux/amd64` and `linux/arm64` and publishes both as `stakach/homeconnect-oven-matter:latest`.

## Run locally

Requires Crystal 1.22 or later, OpenSSL and libxml2.

```sh
shards install
shards build homeconnect-oven-matter
bin/homeconnect-oven-matter
```

| Environment variable | Default |
| --- | --- |
| `HOMECONNECT_CONFIG_FILE` | `config.yaml` |
| `HOMECONNECT_PROFILE_DIR` | `profiles` |
| `MATTER_STORAGE_FILE` | `data/homeconnect-oven-matter.yml` |
| `MATTER_PORT` | `5540` |
| `LOG_LEVEL` | `info` |
