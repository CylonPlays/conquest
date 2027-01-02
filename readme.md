# conquest

Automates buying items from Conquest points NPCs in *Final Fantasy XI* (Windower 4).

Stand next to a Conquest NPC, target it, and the addon handles the whole dialog
for you — repeatedly, as many items as you ask for.

---

## What changed in 3.0

The old version faked keypresses on a fixed timer: press Enter, wait 2 seconds,
press Down, wait 0.1 seconds, and hope the menu was where it expected. That
broke under lag, broke with FastCS, and needed a whole duplicate file
(`conquest30fps.lua`) purely to retune the delays.

**3.0 drives the NPC through the game's dialog packets instead.** There is no
input blocking and no guessed delay between actions. The addon advances only
when a real packet arrives, so lag makes it *wait* rather than break.
`conquest30fps.lua` is gone — there are no timings left to tune.

The one exception: resetting the dialog between purchases is a **real Escape
keypress** (via Windower's `setkey`). A PacketViewer capture proved an injected
packet cannot do it — a byte-identical `0x05B` gets no response from the client,
while a real keypress resets the dialog and the server resends the menu within
a second. Everything else — poking, choices, success detection — is packets.

| | old (2.x) | new (3.0+) |
|---|---|---|
| Method | simulated keypress sequence | dialog packets + one Escape reset |
| Timing | hardcoded sleeps everywhere | event-driven; timeouts only detect failure |
| Lag | breaks | waits |
| FastCS | incompatible | unaffected |
| Items | 3 hardcoded | any item in the game |
| Nations | 3 hand-written copies of the same code | one engine |
| Lines | 340 (+340 duplicate) | one engine, no duplicates |

---

## The one thing you need to know

The NPC menu packets tell the addon *which* menu is open, but **not what the
menu options say** — there is no way to read "I want to spend my conquest
points" off the wire. So the addon has to learn the option numbers once per
item. That is what `//cq learn` is for, and it is the only setup step.

You never read a hex value or guess an index. You just buy the item once by
hand and the addon watches.

---

## Setup

1. Copy `conquest.lua` into your Windower `addons` folder.
2. In game: `//lua load conquest`
3. Walk up to a Conquest NPC and **target it**.

---

## Learning an item (once per item)

```
//cq learn Mercenary Captain's Scythe
```

Then buy that item at the NPC **by hand, exactly how you want it bought** —
including any confirm prompt. The addon records every choice you make. The
moment the item lands in your inventory it saves the recipe and tells you.

That's it. From now on:

```
//cq buy 10 Mercenary Captain's Scythe
```

Repeat `//cq learn` for each different item you want to automate. Recipes are
saved to your Windower config and survive relogs.

> Recipes are stored per character. If you automate this on several characters,
> run `//cq learn` once on each.

---

## Commands

| Command | What it does |
|---|---|
| `//cq buy <count> <item>` | Buy from the NPC you have targeted |
| `//cq buyall <item>` | Buy until every free primary-inventory slot is filled |
| `//cq learn <item>` | Record a recipe by buying the item once by hand |
| `//cq list` | Show every saved recipe |
| `//cq forget <item>` | Delete a saved recipe |
| `//cq find <text>` | Look a name up in the item database |
| `//cq stop` | Abort the current run |
| `//cq debug on\|off` | Log every packet to `conquest.log` |
| `//cq help` | The same list, in game |

Item names are matched loosely: case, extra spaces and curly vs. straight
apostrophes all don't matter, and a partial name works as long as it is
unambiguous. If it matches several items you'll be shown the candidates.

You can also buy by item id if you prefer: `//cq buy 5 15079`.

---

## How it works

```
//cq buy 10 <item>
      |
      v
  reset dialog ....... real Escape keypress   <- clears the previous purchase's
      |                                         window; the server resends the menu
      v
  wait for menu ...... incoming 0x032 / 0x034  <- carries NPC, zone, Menu ID
      |                  (or poke the NPC, out 0x01A, if none arrives)
      v
  send choice ......... outgoing 0x05B         <- the recorded option numbers
      |
      +----------------> repeat for each recorded step
      |
      v
  watch inventory ..... item count goes up = success
```

Everything the addon needs at runtime — NPC id, NPC index, zone and Menu ID —
is read fresh from the packets as they arrive. **Only the opaque option numbers
are stored.** That is why a recipe keeps working after you relog, zone, or the
NPC respawns with a different entity id.

Success is confirmed by the item actually arriving in your inventory, never by
assuming a keypress worked. If the NPC will not sell to you — not enough CP,
wrong rank, wrong nation — the addon says so instead of silently spinning.

A 3-second pause (`gap` in the config) sits between purchases. The state
machine does not need it — it is there so a run does not look robotic.

---

## Troubleshooting

`//cq debug on` is the default and writes every packet to `conquest.log` in the
addon folder. If something misbehaves, that file will show exactly what was
sent and received.

**"timed out waiting for the NPC menu"** — the NPC did not respond. Make sure
you are within range and actually targeted it, then try again.

**"no item received"** — the choices were sent but nothing arrived. Usually not
enough Conquest points, the wrong rank, or the NPC no longer sells that item.
Check the game's own dialog text.

**It bought the wrong thing** — the recipe was learned from a different menu
path than you are replaying. `//cq forget <item>`, then `//cq learn` it again
and buy it the way you actually want it.

**The NPC dialog seems stuck** — `//cq close` presses Escape for you, which is
the only thing that resets an open dialog (an injected packet cannot; see
*What changed*). If a run is stuck, this is also the first thing to try before
`//cq reset`.

---

## Development

There is an offline test suite that stubs the Windower API and runs the addon
under a simulated clock, so timeouts and multi-item runs finish instantly:

```
cd test
npm install
node run.js
```

35 tests cover name resolution, recipe learning, recipe replay, the packet
sequence, the Escape reset between purchases, config migration, buyall filling
the inventory, timeouts, inventory guards, the stop path, and the error handler.

> **These tests do not prove the addon works in game.** They verify the logic
> and the packet plumbing against the documented packet contract. The packet
> IDs and field names were cross-checked against two independently working
> addons (Brax's `Sparks.lua` and DiscipleOfEris' `NpcInteract.lua`), but the
> option numbers themselves can only be obtained in game — which is what
> `//cq learn` exists for. Please report anything that misbehaves.

---

## Credits

Original keystroke addon by CylonPlays. Packet approach modeled on
`Sparks.lua` by Brax and `NpcInteract.lua` by DiscipleOfEris.