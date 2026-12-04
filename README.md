# Netron Monitor

A grandMA3 Lua plugin. It finds Obsidian **NETRON** Ethernet-DMX nodes on the
show network and lets you set each port's mode, protocol, universe and label
from the console.

An unofficial tool, not affiliated with Obsidian Control Systems or MA Lighting.
The NETRON logo used for the plugin's appearance belongs to Obsidian Control
Systems.

## Status

Written for grandMA3 **2.5** and tested with a **NETRON EN4** on firmware
**V3.0.1**.

- The window, discovery and port table have run on a real console session.
- Discovery and port writes have been checked against a real EN4 through the
  offline harness in `tests/`: a universe change was confirmed by the node in
  under half a second and then reverted.
- The wider window in 1.0.1 and the logo appearance have not been loaded on a
  console yet.
- Other NETRON models (EN2, EN6, EN12 and so on) use the same web pages, so
  they should work, but none has been tested. The DA2410V dimmer and the RDM10
  use different pages and are not supported. NETRON switches (NS8 and others)
  are skipped by Discover.

## Install

1. Copy the `netron_monitor` folder into `gma3_library/datapools/plugins`, so
   you end up with `plugins/netron_monitor/NetronMonitor.xml` and
   `NetronMonitor.lua`.
2. In the plugin pool, import `NetronMonitor.xml`. The "Netron Monitor"
   appearance with the NETRON logo comes in with it.

## Use

Run the plugin. The node list on the left is kept between runs. If the list is
empty, Discover starts on its own.

- **Discover** finds nodes on the network. Tap it again to stop.
- **+** adds a node by IP address. **−** removes the selected node from the
  list; the node itself is not changed.
- The table shows one row per port: label, mode, protocol, universe and live
  status. It refreshes about every 1.5 seconds.
- Tap **Universe** to type a new universe, or **Protocol**, **Mode** or
  **Label** to change those.
- **Fill Universes...** numbers every output port in a row from a start
  universe.
- **Rename** and **Change IP...** change only the plugin's list, not the node.
- **Refresh** reads everything from the node again.

### The node has the final say

After you change something, the cell turns orange. It shows the new value
only once the node reports it back. If the node does not confirm within about
six seconds, you get a warning, and the table keeps showing what the node
actually reports.

### Status colours

| Colour | Means |
|---|---|
| Green | DMX out, DMX in, RDM or Send Value |
| Amber | Port enabled, no data arriving |
| Red | Signal loss |
| Dark | Disabled, or the node is offline |

## How it works

Discover runs two searches at once:

1. An **Art-Net poll**. Every node that answers is checked. This needs UDP port
   6454; when MA's own Art-Net is running it holds that port, so this step is
   skipped.
2. A **sweep of port 80** across the /24 range of each console interface and
   of each node already in the list.

A device counts as a NETRON node only if `/Setting.json` reports a
`DeviceType` starting with "NETRON" and `/DMXPorts.json` returns a port table.

The plugin uses the node's own web pages:

| Request | Gives |
|---|---|
| `GET /Setting.json` | Name, model, port count, universe numbering mode |
| `GET /index.json` | Firmware, MAC address |
| `GET /DMXPorts.json` | Port settings |
| `GET /DMXPortsGet.json` | Live port status |
| `POST /save_dmx_port` | Saves one port, the same way the node's web page does |

A save sends every field of the port as the node reported it, with only your
change different. Every network call is non-blocking, so the console never
waits on a node that has gone away.

Art-Net universes are numbered the way the node's web page shows them: one
higher than the stored value when the node's universe numbering mode is 0.

## Known limits

- Only the port settings above can be changed. Merge, resend, RDM, frame rate,
  priority and the node's own IP are left as they are; use the node's web page
  for those.
- On a console where MA's Art-Net holds UDP 6454, nodes outside the swept /24
  ranges are not found. Add them with **+**.
- The node list is saved in MA's resource folder as `netron_devices.lua`.

## Tests

`tests/run_offline.py` runs the plugin outside MA3, with a mocked console UI
and real network sockets. It needs Python 3 and `lupa`
(`pip install lupa`), which bundles Lua 5.4.

```bash
python tests/run_offline.py netron_monitor/NetronMonitor.lua edit
```

`edit` starts `tests/fake_netron.py`, a stand-in EN4 built from a real node's
JSON, and goes through a universe edit, a protocol change, a rejected label and
Fill. It prints PASS or FAIL.

```bash
python tests/run_offline.py netron_monitor/NetronMonitor.lua scan
```

`scan` runs Discover on your real network. It is read-only: the harness
refuses to send a save to a real node.
