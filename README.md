# bhmulti

Bash tool to run several isolated BloodHound CE instances in parallel on one Linux host.
Built for redteam work: run multiple AD/Azure extracts side by side without one engagement's
data colliding with another's.

## What it does

- Each instance is its own docker compose project (app-db/postgres, graph-db/neo4j, bloodhound app)
- Containers, network and volumes are all isolated and namespaced per instance
- Web / bolt / http ports are picked automatically from a configurable range, skipping
  anything already in use (by the system or by another instance)
- A random admin password is generated per instance and printed/stored on create

## Requirements

- bash
- docker
- docker compose plugin
- jq
- uuidgen

## Install

    git clone <repo-url> bhmulti
    cd bhmulti
    ./bhmulti.sh install

This copies the script into ~/.local/lib/bhmulti and symlinks it as ~/.local/bin/bhmulti.
Once ~/.local/bin is in your PATH (it usually already is on Ubuntu/Debian), run it from
anywhere as `bhmulti`.

## Usage

    bhmulti create client-a
    bhmulti list
    bhmulti info client-a
    bhmulti stop client-a
    bhmulti start client-a
    bhmulti reset-password client-a
    bhmulti delete client-a --force

Run `bhmulti help` for the full command list.

## Configuration

    bhmulti config                          show current port ranges
    bhmulti config BH_PORT_RANGE 9000-9100  set one value directly
    bhmulti config edit                     open the config file in $EDITOR (nano by default)

Settings persist in ~/.bloodhound-multi/config. An env var set for a single invocation
(e.g. `BH_PORT_RANGE=9000-9100 bhmulti create x`) still overrides the persisted config
for that one run.

## Data layout

    ~/.bloodhound-multi/instances.json     registry: id, name, ports, paths, status
    ~/.bloodhound-multi/instances/<id>/    generated docker-compose.yml + .env per instance
    ~/.bloodhound-multi/config             persisted port-range settings

## Uninstall

    bhmulti uninstall

Removes the installed binary only. Running instances and ~/.bloodhound-multi are left
untouched. Delete instances first with `bhmulti delete <name> --force` for a clean slate.
