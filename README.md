# MMM-HomeAssistant
A MagicMirror² module that creates an MQTT device with Home Assistant autodiscovery.

> **Note:** This module was greatly inspired by [MMM-Remote-Control](https://github.com/Jopyth/MMM-Remote-Control).

![Example of MMM-HomeAssistant](./example_MMM-HomeAsisstant.png)
*Example: MagicMirror entities in Home Assistant*

## How it works

When the MagicMirror starts, the first browser client to load the module will establish the MQTT connection and handle all communication with Home Assistant. This ensures only one active MQTT connection per MagicMirror instance, even if multiple browsers are open.

The module uses MQTT autodiscovery to automatically create entities in Home Assistant, allowing you to control your MagicMirror from the Home Assistant dashboard or automations without manual configuration.

## Features

- MQTT device integration with Home Assistant via autodiscovery
- Control MagicMirror monitor (on/off)
- Adjust MagicMirror brightness
- Control visibility of individual MagicMirror modules as switches
- Restart MagicMirror process via Home Assistant
- Execute custom bash commands/scripts via Home Assistant
- Check for and install MagicMirror and module updates with a native Home Assistant Update entity

## Installation

### Install

In your terminal, go to your [MagicMirror²][mm] Module folder and clone MMM-HomeAssistant:

```bash
cd ~/MagicMirror/modules
git clone https://github.com/ambarusa/MMM-HomeAssistant/
cd MMM-HomeAssistant
npm install
```

### Update

```bash
cd ~/MagicMirror/modules/MMM-HomeAssistant
git pull
npm install
```

## Using the module

To use this module, add it to the modules array in the `config/config.js` file:

```js
{
    module: 'MMM-HomeAssistant',
    config: {
        mqttServer: 'mqtt://localhost',
        mqttPort: 1883,
        username: 'mqtt_username',
        password: 'mqtt_password',
        deviceName: 'My MagicMirror',
        autodiscoveryTopic: 'homeassistant',
        monitorControl: true,
        brightnessControl: true,
        moduleControl: true,
        monitorStatusCommand: 'xrandr --query | awk \'/Screen/ {print ($8 > 320) ? "true" : "false"}\'',
        monitorOnCommand: 'xrandr -d :0 --output HDMI-1 --auto --rotate right',
        monitorOffCommand: 'xrandr -d :0 --output HDMI-1 --off',
        pm2ProcessName: 'mm',
        refreshBrowser: true,
        updateMonitoring: true,
        customCommands: [
            {
                name: 'Say Hello',
                command: 'echo "Hello from MagicMirror!"'
            },
        ]
    }
},
```
### Wayland
Using Wayland, the xrandr commands to pull monitor status and control on/off do not work. Replace the following in the 'config/config.js' file to use with wayland.
```js
        monitorStatusCommand: 'wlr-randr | awk \'/HDMI-A-2/ {found=1} found && /Enabled:/ {print ($2 == "yes") ? "true" : "false"; exit} END {if(!found) print "false"}\'',
        monitorOnCommand: 'wlr-randr --output HDMI-A-2 --on',
        monitorOffCommand: 'wlr-randr --output HDMI-A-2 --off',
```
*Example config for a Raspberry Pi 4B running MagicMirror server and client with PM2*

## Configuration options

| Option                | Type     | Default             | Description                                                                                                         |
|-----------------------|----------|---------------------|---------------------------------------------------------------------------------------------------------------------|
| `mqttServer`          | string   | `mqtt://localhost`  | MQTT server address (e.g., `mqtt://localhost`).                                                                     |
| `mqttPort`            | int      | `1883`              | MQTT port.                                                                                                          |
| `username`            | string   | *(none)*            | *(Optional)* MQTT username. If omitted, connects anonymously.                                                       |
| `password`            | string   | *(none)*            | *(Optional)* MQTT password.                                                                                         |
| `deviceName`          | string   | `My MagicMirror`    | MQTT device name.                                                                                                   |
| `autodiscoveryTopic`  | string   | `homeassistant`     | Autodiscovery topic for Home Assistant.                                                                             |
| `monitorControl`      | boolean  | `false`             | Treat the display as an ON/OFF light entity.                                                                        |
| `brightnessControl`   | boolean  | `false`             | Treat the display as a light entity with brightness. Enables monitorControl!                                        |
| `monitorStatusCommand`| string   | `echo true`         | Shell command to check the monitor status; must return `true`/`false` or `0`/`1` for correct operation.             |
| `monitorOnCommand`    | string   | *(none)*            | Shell command to turn on the monitor.                                                                               |
| `monitorOffCommand`   | string   | *(none)*            | Shell command to turn off the monitor.                                                                              |
| `moduleControl`       | boolean  | `true`              | Make modules controllable as switch entities.                                                                       |
| `pm2ProcessName`      | string   | *(none)*            | If set, allows MagicMirror to be restarted via Home Assistant.                                                      |
| `refreshBrowser`      | boolean  | `true`              | If enabled, will programmatically open and close a browser to refresh MagicMirror clients on other instances.       |
| `updateMonitoring`    | boolean  | `true`              | Enables the built-in update checker and native MQTT Update entity. Set to `false` to disable it.                    |
| `customCommands`      | array    | *(none)*            | Array of custom commands to execute. See [Custom Commands](#custom-commands) section below.                         |

## Home Assistant Integration

Entities will appear automatically in Home Assistant if MQTT autodiscovery is enabled. You can control your MagicMirror from the Home Assistant dashboard or automations.

## Custom Commands

You can define custom bash commands or scripts that Home Assistant can trigger. Each command will appear as a button entity in Home Assistant.

### Update script (update_MM.sh)

Update monitoring is enabled by default. The module locates its built-in `custom_commands/update_MM.sh` and the MagicMirror root relative to its own directory, so no script or directory path is needed in the config. It discovers a native [Home Assistant MQTT Update entity](https://www.home-assistant.io/integrations/update.mqtt/) and a diagnostic Update Status sensor. The helper checks upstream Git refs at startup and once per day. The Update entity represents the combined state of the MagicMirror core repository and Git-backed `MMM-*` modules. Its installed/latest versions are synthetic SemVer values (`1.0.0` when current, `1.0.1` when updates exist) with aggregate commit fingerprints in build metadata, so Home Assistant can reliably compare them. Home Assistant can surface “update available” on the entity; mobile push notifications require a separate Home Assistant automation. Set `updateMonitoring: false` to disable the checker and its entities.

Pressing Install runs the script as a detached process so it can continue after `pm2 restart` replaces the module's Node helper. The native Update entity reports availability and coarse progress (`in_progress` and `update_percentage`). A separate diagnostic **Update Process** sensor describes the operation (`Idle`, `Updating`, `Restarting`, `Completed`, or `Failed`), rather than duplicating the Update entity's up-to-date state. The script uses fast-forward-only Git pulls; local divergence or other update errors are reported as failures rather than silently treated as success. The existing generic custom command buttons continue to work independently.

The sample script performs the update cycle with logging and safety checks. In short, it:

- Rotates its log every 5 runs and writes to `modules/MMM-HomeAssistant/custom_commands/update_MM.log` (the `custom_commands` directory beside the built-in script).
- Uses a lock file to prevent concurrent checks or updates.
- Checks upstream refs for MagicMirror and Git-backed `MMM-*` modules; a check does not install changes.
- Updates the MagicMirror base repo with a fast-forward-only pull, then runs `npm run install-mm` if changes were pulled.
- Updates Git-backed `MMM-*` modules under `modules/` with fast-forward-only pulls and runs `npm install` when needed.
- Restarts MagicMirror with `pm2 restart` if updates were applied (configurable via `PM2_PROCESS_NAME`, default `mm`).

Notes:

- The script does not reset local changes. If a repository has diverged from its upstream, the fast-forward-only update fails and is reported in Home Assistant.
- The module passes the MagicMirror root automatically; when run manually, the script defaults to `~/MagicMirror` or accepts a root directory as an argument.
- If `pm2` is unavailable or the restart fails after changes were applied, the update is reported as failed.
- If fetching one repository fails, updates found in other successfully fetched repositories are still reported as available, while the Update Process sensor reports a failed check. Installation waits until all upstream refs can be checked.

### Configuration

Add a `customCommands` array to your config:

```js
customCommands: [
  {
    name: 'Say Hello',
    command: 'echo "Hello from MagicMirror!"'
  }
]
```

### Custom Command Properties

| Property      | Type   | Required | Description                                                          |
|---------------|--------|----------|----------------------------------------------------------------------|
| `name`        | string | Yes      | Display name for the command in Home Assistant. Internal name will be automatically converted to lowercase with underscores. |
| `command`     | string | Yes      | Bash command or script path to execute.     |

## Troubleshooting

- Open your browser's developer console to check for JavaScript errors or warnings.
- Check the MagicMirror logs for errors or warnings (run `npm start` `npm run server` or `pm2 restart xx; pm2 logs xx` from your MagicMirror directory and watch the terminal output).
- Use [MQTT Explorer](https://mqtt-explorer.com/) or a similar tool to easily investigate MQTT messages and topics.
- Optionally, you can temporarily change the `autodiscoveryTopic` in your config to something like `debug` to see what messages are intended to be sent for Home Assistant autodiscovery.


## Developer commands

- `npm install` - Install devDependencies like ESLint.
- `npm run lint` - Run linting and formatter checks.
- `npm run lint:fix` - Fix linting and formatter issues.

[mm]: https://github.com/MagicMirrorOrg/MagicMirror
