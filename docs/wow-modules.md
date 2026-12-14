# WoW realm — building the modded AzerothCore image

Runbook for the custom `worldserver` / `db-import` images that carry **mod-transmog**, **mod-autobalance**,
**mod-aoe-loot**, **mod-ah-bot** and **mod-solo-lfg**. The reasoning behind picking them, and the survey of
everything that was not picked, is in [wow-server-modules.md](wow-server-modules.md).

Adding another module requires wiring it through `docker/azerothcore/Dockerfile`, `sources.lock`, the build
script, and `.renovate/customManagers.json5` so it is compiled, pinned, and kept up to date.

## Why there is an image build at all

AzerothCore modules are C++ statically linked into the core. There is no runtime load path, no plugin
directory, no environment variable that turns one on. The upstream wiki is one sentence about it: "In order for
your module to work you need to recompile the source." So adding a module means owning a build.

Two images come out of that build, not one:

- **worldserver** — the module code itself.
- **db-import** — mod-transmog, mod-aoe-loot and mod-ah-bot ship SQL under `data/sql/`, and the update fetcher looks for it
  at `<source>/modules/<module>/data/sql/` (`UpdateFetcher.cpp`). Upstream's db-import image has an empty
  `modules/` directory, so pairing it with a modded worldserver would leave their schema silently unapplied.
  Building both from one tree also keeps the two binaries agreeing on the database version.

`authserver` and `client-data` stay on the upstream `acore/*` images. Neither loads modules, and client-data is
just a downloader for pre-extracted maps.

mod-autobalance and mod-solo-lfg have no SQL at all — pure C++ and config.

## Build and push

```bash
docker login forgejo.item.fyi     # once, or whenever the token expires
make wow-image
```

That runs `scripts/images/build-azerothcore-images.sh`, which builds both targets from
`docker/azerothcore/Dockerfile` and the full commit SHAs in `docker/azerothcore/sources.lock`.

The normal update path is automated. Renovate tracks the six upstream `master` refs and opens a source-lock PR.
Merging it triggers `.forgejo/workflows/build-azerothcore.yaml`, which builds and pushes both targets before opening
one GitHub PR with both immutable image references. Manual builds remain available for testing and recovery; the
script prints the resulting `repo:tag@sha256:...` lines after both pushes succeed.

A cold build takes about 7 minutes on the 16-core workstation — roughly 4 of that is the compile itself, the
rest apt and the clone. ccache is kept in a BuildKit cache mount, so a rebuild that only bumps a module ref is
quicker again. The images come out at ~550MB (worldserver) and ~1.1GB (db-import, which carries the SQL trees).

**Do not build on a cluster node.** Ninja at `-j16` against a full AzerothCore tree will not fit alongside the
realm on a 15Gi box.

Useful overrides, all read from the environment (make passes command-line variables through):

```bash
make wow-image WOW_IMAGE_PUSH=0                       # build only, no publish
make wow-image WOW_IMAGE_TAG=test                     # override the dated tag
make wow-image WOW_AC_REF=<sha>                       # pin the core to a commit
make wow-image WOW_MOD_TRANSMOG_REF=<sha>             # pin a module to a commit
```

The per-module refs are `WOW_MOD_TRANSMOG_REF`, `WOW_MOD_AUTOBALANCE_REF`, `WOW_MOD_AOE_LOOT_REF`,
`WOW_MOD_AH_BOT_REF` and `WOW_MOD_SOLO_LFG_REF`. All six source refs default to the full SHAs in `sources.lock`;
manual overrides must also be full SHAs so the two targets cannot accidentally resolve different upstream states.

The Dockerfile clones its own sources rather than taking a checkout as build context, so the context contains
only the Dockerfile and source lockfile rather than the rest of this repository.

## Deploying

1. Verify a current database backup. db-import can apply forward-only schema changes during the rollout.
2. Merge the generated image PR, or for a manual recovery build edit both custom image references in
   `k8s/apps/wow/worldserver.yaml`: the `db-import` init container and `worldserver` container.
3. Commit and push any manual edit, then let Flux reconcile. Never `kubectl apply` it.

The pod does a `Recreate` rollout. db-import applies the module SQL on the way up; first boot after the swap
takes longer than usual because of it.

No `imagePullSecret` is needed. Forgejo answers an unauthenticated `/v2/` request with a `401` and a Bearer
challenge, which looks like a private package but is just the standard registry token flow — fetch an anonymous
token from `/v2/token` and the manifest returns `200`. containerd does this on its own. The nodes resolve
`forgejo.item.fyi` to the internal Traefik address (`192.168.20.90`) via split-horizon DNS, so the pull never
leaves the LAN.

Should that ever change to a genuine `401` after the token exchange, the fix is an `imagePullSecret` in the
`wow` namespace: a SOPS-encrypted `dockerconfigjson`, wired like any other secret here.

## Wiping the realm

**This destroys every character, account and item on the realm. There is no undo.** Only do it deliberately —
for example to start clean before real players arrive.

Worth knowing: a wipe is also the better-tested way to install a new module. A fresh import is the path
verified end to end (empty schemas, db-import from scratch, worldserver booting with every module config
loaded); the incremental path has only been checked statically against the applied-updates table.

Drop the schemas — do **not** delete the `wow-database` PVC. The db-import image sets `AC_FORCE_CREATE_DB=1` and
recreates all three databases from nothing, whereas deleting the volume also destroys the MySQL root user that
the `wow` secret's password belongs to, which just makes extra work.

```bash
# 1. drop the three databases
kubectl -n wow exec deploy/wow-database -- sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "
  DROP DATABASE IF EXISTS acore_world;
  DROP DATABASE IF EXISTS acore_characters;
  DROP DATABASE IF EXISTS acore_auth;"'

# 2. db-import only runs as an init container, so the pod has to restart for it
#    to repopulate. dropping the schemas alone leaves a worldserver talking to
#    databases that no longer exist.
kubectl -n wow delete pod -l app.kubernetes.io/name=wow-worldserver

# 3. the authserver holds connections to acore_auth and will not recover on its own
kubectl -n wow delete pod -l app.kubernetes.io/name=wow-authserver

# 4. watch the import — roughly 3000 files, several minutes
kubectl -n wow logs -f deploy/wow-worldserver -c db-import
```

What survives, and what does not:

- **The `client-data` volume is untouched**, so there is no 2.7GB re-download. Only the database is rebuilt.
- **The realmlist row heals itself.** db-import recreates it and the `realmlist` init container patches
  in `wow.minch.zone` (as both `address` and `localAddress`, with a `/32` mask so every client takes
  the tunnel) and the realm name, on every boot.
- **Accounts do not survive.** Recreate them afterwards (`scripts/wow/wow-accounts.py`).

## Verifying

The line to look for is the one that reads `> Not found modules config files` on the upstream image. On a
correct build it becomes:

```
Loading Modules Configuration...

Using modules configuration:
> mod_aoe_loot.conf
> AutoBalance.conf
> transmog.conf
> mod_ahbot.conf
> SoloLfg.conf
```

```bash
# module configs found, rather than "Not found modules config files"
kubectl -n wow logs deploy/wow-worldserver -c worldserver | grep -A4 "Loading Modules Configuration"

# transmog schema applied
kubectl -n wow exec deploy/wow-database -- \
  mysql -uroot -p"$PASS" -e "SHOW TABLES FROM acore_characters LIKE 'custom_transmogrification%'"
```

In game: `.reload config` re-reads module config without a restart. AutoBalance also has `.autobalance`
commands for inspecting what it is scaling.

## Configuring the server and modules

Every setting lives as an `AC_*` environment variable on the worldserver container in
`k8s/apps/wow/worldserver.yaml`. Never edit the `.conf` files: they sit on the Longhorn volume where nothing
reviews them, and environment beats file in `ConfigMgr::GetValueDefault`, so a value set here cannot be
shadowed by a stale copy an earlier image left behind.

The image does ship the upstream `.conf` defaults — the runtime stage promotes each module's `.conf.dist` to a
live `.conf`, because `LoadModulesConfigs` reads only `.conf` and would otherwise warn once per option at every
boot. Treat those files as inert.

### Deriving the variable name

Uppercase; `.`, `-` and space become `_`; a lower-to-upper transition or a letter/digit boundary also inserts
`_`. That is `IniKeyToEnvVarKey` in `Config.cpp`. The rule has sharp edges — `AutoBalance.Enable.5M` becomes
`AC_AUTO_BALANCE_ENABLE_5_M`, while `AOELoot.Enable` becomes `AC_AOELOOT_ENABLE` with no split at all, because
the run is already uppercase and the rule only fires on lower-to-upper.

Guessing is unsafe, because **a wrong name fails silently**: `OverrideWithEnvVariablesIfAny` walks the loaded
config and quietly ignores anything that does not match. There is no warning and no error.

Two things that look like verification but are not:

- The `Found config value 'X' from environment variable 'AC_Y'` log only prints when the environment value
  _differs_ from the file. Anything restating a default is silent.
- `worldserver --dry-run` loads module configs but never reads module options, so a bad value passes.

The reliable check is to compile the real function and diff it against the manifest:

```bash
# extract IniKeyToEnvVarKey from Config.cpp into a main(), then:
./mangle AutoBalance.MinPlayers.RaidHeroic AOELoot.Range MinPetitionSigns
# AC_AUTO_BALANCE_MIN_PLAYERS_RAID_HEROIC
# AC_AOELOOT_RANGE
# AC_MIN_PETITION_SIGNS
```

All variables in the manifest at the time this check was built (25 of them) were verified this way, and nine
of them additionally by booting the image against a throwaway database with deliberately invalid values and
confirming each reported `Bad value defined for name '...'`. The mod-solo-lfg additions were verified by
tracing `IniKeyToEnvVarKey` line by line in current core `Config.cpp` — watch `FixedXPRate`: the uppercase run
means `SoloLFG.FixedXPRate` mangles to `AC_SOLO_LFG_FIXED_XPRATE`, with no split before `RATE`. An override
whose value differs from the file default (like `SoloLFG.FixedXP=0`) also logs `Found config value
'SoloLFG.FixedXP' from environment variable 'AC_SOLO_LFG_FIXED_XP'` at boot, which is a free end-to-end
confirmation the name was right.

### What is set, and why

Most of it restates upstream defaults so the knobs are visible in git. The non-defaults:

| Setting                                         | Value | Stock | Why                                                                    |
| ----------------------------------------------- | ----- | ----- | ---------------------------------------------------------------------- |
| `AC_MIN_PETITION_SIGNS`                         | 0     | 9     | 9 signatures means every other player on a ten-person realm            |
| `AC_QUESTS_IGNORE_RAID`                         | 1     | 0     | raid groups otherwise stop ordinary quests completing                  |
| `AC_INSTANCE_IGNORE_RAID`                       | 1     | 0     | enter raid instances without forming a raid group                      |
| `AC_ALLOW_TWO_SIDE_INTERACTION_GROUP`           | 1     | 0     | a small realm cannot afford a faction split                            |
| `AC_ALLOW_TWO_SIDE_INTERACTION_CHAT`            | 1     | 0     | as above. `Channel`/`Guild`/`Auction`/`Calendar` stay stock            |
| `AC_MAP_UPDATE_THREADS`                         | 4     | 1     | an idle realm measured ~840m CPU on the single stock thread            |
| `AC_AUTO_BALANCE_REWARD_SCALING_XP`             | 0     | 1     | scaled-down rewards compound with the party split, see below           |
| `AC_AUTO_BALANCE_REWARD_SCALING_MONEY`          | 0     | 1     | as above                                                               |
| `AC_TRANSMOGRIFICATION_ALLOW_LOWER_TIERS`       | 1     | 0     | stock blocks lower-tier appearances, most of the point of the module   |
| `AC_TRANSMOGRIFICATION_ALLOW_MIXED_ARMOR_TYPES` | 1     | 0     | plate wearers can take cloth appearances                               |
| `AC_SOLO_LFG_FIXED_XP`                          | 0     | 1     | the module would force all dungeon XP to a 0.2 party share — see below |

`AC_MAP_UPDATE_THREADS` is paired with a CPU request of 2 (raised from 1) on the same container. Change them
together — the request is what the scheduler sizes the pod by.

**`AutoBalance.MinPlayers` is a floor, not a target.** The config is explicit: "if fewer than this number of
players enter the instance, scale to the specified value." The stock 1 means no artificial floor, so content
tracks whoever is actually present. Raise it only to stop a small group trivialising an instance.

Scaling runs in **both** directions: take more than five players into a 5-man and it scales up.
`AC_AUTO_BALANCE_PLAYER_CHANGE_NOTIFY=1` announces each rescale in chat.

**Both XP and money are exempt from reward scaling.** Under `RewardScaling.Method="dynamic"` a reward is cut in
proportion to how far the creature was scaled down, on top of the party split the core already applies. That
compounds badly — a solo player in a 5-man collects roughly 12% of a mob's XP, so easier fights buy themselves
a levelling rate far under blizzlike even with `Rate.XP.*` at 1, and gold income takes the same cut. Setting
`AC_AUTO_BALANCE_REWARD_SCALING_XP=0` and `..._MONEY=0` skips the module's reward hooks outright, leaving the
core's group split as the only divisor. The matching `..._MODIFIER` values are inert while the toggles are 0 —
the module skips the hook rather than multiplying by them — and are kept only so the knobs stay visible.

The trade is that scaled content now pays full freight: a duo clearing a 5-man scaled to two players still
earns what two players would earn from an unscaled mob. That is the intended bargain for a small realm, but it
does mean AutoBalance is no longer self-balancing on rewards. If levelling or gold ends up too fast, these two
toggles are the first thing to put back.

`RewardScaling.Method="fixed"` reads like the middle ground and is not one. It pays every player a flat
full-group share regardless of headcount — `amount * XPModifier * (currentPlayerCount / maxPlayerCount)`, so a
lone player in a 5-man gets 20% of a mob's XP and a full group gets the same 20% each. That is worse than
exempting the reward at every group size, and better than `dynamic` only at one or two players. `METHOD` is
global — it governs XP and money together — which is why the per-reward toggles are the right lever and
`METHOD` stays at its stock `dynamic` even though nothing now consumes it.

All of this is config-only: an env edit and a pod restart, no rebuild. `.reload config` picks changes up live.

### Solo LFG

mod-solo-lfg is the smallest module in the image and the newest addition. It exists so the dungeon finder
proposes groups with fewer than five players. The whole mechanism is one call: a WorldScript turns on the
core LFG manager's built-in testing mode at config load (`sLFGMgr->ToggleTesting()`), and in testing mode
proposals form without the full 1/1/3 role complement. There is no core patch — the patch requirement died
in Feb 2022, module PR #33 — and no SQL, so db-import has nothing to apply. A companion PlayerScript prints
the login announce and implements the optional fixed-XP hook.

mod-autobalance is the other half of the arrangement: whatever undersized group queues, the instance
scales to them. Combined with XP and money being exempt from reward scaling (above), a solo dungeon pays
exactly what a solo kill pays. That is also why `AC_SOLO_LFG_FIXED_XP=0`: the module's FixedXP option
("to encourage group play") forces every dungeon kill to `FixedXPRate` — default 0.2, a full-party share
— which would reintroduce precisely the reward cut the REWARD_SCALING toggles above exist to avoid.
`AC_SOLO_LFG_FIXED_XPRATE` is restated but inert while the toggle is 0.

Known warts, all in the core's testing mode rather than the module, none fixed upstream:

- re-queueing after porting out of a solo LFG dungeon breaks the queue until worldserver restarts
  ("Wrong dungeon type 0 for dungeon 0" — issue #39, still active in 2026)
- porting out can leave the character stuck in a group until restart (#40)
- dying inside removes the player from LFG and resets the instance (#41)
- green-or-better loot pops need/greed dialogs even while solo (#48)
- no Satchel of Helpful Goods for completing a random dungeon (#49)

`AC_SOLO_LFG_ENABLE=0` and a restart cleanly disables the module — the toggle guard turns testing mode
back off at config load. A full rollback is reverting the two image pins; the module leaves no trace in
the database.

## Keeping it current

This is the maintenance cost the modules bought:

- **Renovate can no longer see the worldserver or db-import images.** It still tracks `ac-wotlk-authserver`,
  `ac-wotlk-client-data` and `mysql`. Rebuilding is a manual, deliberate act.
- **Rebuild worldserver and db-import together, always.** They share a database version check. Publishing one
  without the other is the failure mode this two-image setup exists to prevent.
- **Watch for drift against `client-data` and `authserver`** when Renovate bumps them. In practice AzerothCore
  migrations are additive and this is quiet, but a worldserver pinned months behind a bumped authserver is
  worth a rebuild.
- **mod-solo-lfg is a thin toggle over a core feature, and the warts are in the core.** It turns on the LFG
  manager's testing mode; the re-queue, port-out and death edge cases are open upstream issues — see the
  Solo LFG section above.
- The Dockerfile restates upstream's cmake invocation and apt dependency list. If a build fails on a missing
  header or an unknown cmake option, diff `docker/azerothcore/Dockerfile` against upstream
  `apps/docker/Dockerfile` before reaching for anything cleverer.

## Sources

- [AzerothCore wiki — installing a module](https://www.azerothcore.org/wiki/installing-a-module)
- [AzerothCore wiki — install with docker](https://www.azerothcore.org/wiki/install-with-docker)
- [upstream apps/docker/Dockerfile](https://github.com/azerothcore/azerothcore-wotlk/blob/master/apps/docker/Dockerfile)
- [mod-transmog](https://github.com/azerothcore/mod-transmog)
- [mod-autobalance](https://github.com/azerothcore/mod-autobalance)
- [mod-solo-lfg](https://github.com/azerothcore/mod-solo-lfg)
