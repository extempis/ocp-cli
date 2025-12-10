
# oc-freeze.sh

`oc-freeze.sh` is a Bash helper script to **freeze and thaw an OpenShift environment** by:

- taking a *snapshot* of all `Deployment` and `DeploymentConfig` objects with `replicas > 0`
- gracefully stopping them (scaling replicas to 0)
- starting them again (restoring original replica counts)
- displaying the saved state
- comparing the saved state with the live cluster (*diff*)

It is especially useful for **test / staging / demo environments** or **planned maintenance windows**.

---

## Requirements

- Access to an **OpenShift** cluster (`oc login` already done)
- **oc** CLI
- **jq**
- A POSIX-compatible shell (Linux, macOS, admin pod, etc.)

The script automatically checks:

- that `oc` and `jq` are available
- that you are logged in to a cluster (`oc whoami`)

---

## Installation

Download the script directly:

```bash
curl -L \
  https://raw.githubusercontent.com/extempis/ocp-cli/refs/heads/main/scripts/oc-freeze.sh \
  -o /usr/local/bin/oc-freeze.sh

chmod +x /usr/local/bin/oc-freeze.sh
```

You can install it anywhere you like as long as the directory is in your `PATH`.

---

## High-level workflow

1. **snapshot**  
   Save all `Deployment` and `DeploymentConfig` objects with `replicas > 0` to a JSON file, excluding some system namespaces.

2. **down**  
   Using that JSON file, scale all resources to 0 replicas, **stopping applications first**, then databases.

3. **up**  
   Using the same JSON file, restore all resources to their previous replica counts, **starting databases first**, then applications.

4. **list**  
   Print the saved JSON state in a compact table, with a calculated role for each resource: `APP` or `DB`.

5. **diff**  
   Compare the saved state with the live cluster (OK, MISMATCH, MISSING, NEW) and optionally detect active resources that are not in the snapshot.

---

## Quick usage

General form:

```bash
oc-freeze.sh <command> [options]
```

Available commands:

- `snapshot` – capture the current state
- `down` – stop resources in the snapshot (scale to 0)
- `up` – start resources in the snapshot
- `list` – display the snapshot content
- `diff` – compare snapshot vs cluster

### Common options

- `--file F` – state JSON file  
  - for `snapshot`, the default is `deployments-state-YYYYmmdd-HHMMSS.json`
- `--verbose` – more logging
- `--dry-run` – show what would be done without actually changing the cluster or writing a file (for `snapshot`)

Some options are command-specific (see below).

---

## Commands

### 1. `snapshot`

Save the list of `Deployment` / `DeploymentConfig` with `replicas > 0` into a JSON file.

Specific options:

- `--exclude-regex R`  
  Regex for namespaces to exclude (default: `^(kube-.*|openshift.*|default)$`).
- `--file F`  
  Output file name (default: `deployments-state-YYYYmmdd-HHMMSS.json`).
- `--dry-run`  
  Do **not** create the file, just print a compact summary table.
- `--verbose`  
  Extra logging.

Examples:

```bash
# Inspect current state without writing a file
oc-freeze.sh snapshot --dry-run

# Save the state to state.json
oc-freeze.sh snapshot --file state.json
```

---

### 2. `down`

Scale all resources from the snapshot file to 0 replicas.

Behaviour:

- Splits resources into **APP** vs **DB** based on name pattern.
- Stops **APPs** first, then **DBs**.
- Prints a compact table `NAMESPACE  NAME  STATUS`, with colored output when the terminal supports it.

Specific options:

- `--db-name-regex R`  
  Case-insensitive regex applied to the **name** to identify “DB-like” workloads.  
  Default: matches `postgresql` and names that contain or end with `db`.
- `--concurrent`  
  For each group (APPs and DBs), scales them “in parallel” first, then waits for them to reach the desired state.
- `--no-color`  
  Disable colored output (useful for logs/CI).

Examples:

```bash
# Stop everything in state.json (sequential)
oc-freeze.sh down --file state.json

# Stop using batch/concurrent mode
oc-freeze.sh down --file state.json --concurrent
```

---

### 3. `up`

Restore all resources from the snapshot file to their original replica counts.

Behaviour:

- Starts **DBs** first, then **APPs**.
- Waits for resources to reach the minimal readiness as defined in their spec.
- Prints `NAMESPACE  NAME  STATUS` (READY / STARTING / MISSING).

Specific options:

- `--db-name-regex R`  
  Same logic as for `down`.
- `--concurrent`  
  Scale all resources in a group (DB or APP) first, then wait for them.
- `--no-color`  
  Disable colored output.

Examples:

```bash
# Start everything according to state.json, DBs first
oc-freeze.sh up --file state.json

# Start in concurrent mode for faster recovery
oc-freeze.sh up --file state.json --concurrent
```

---

### 4. `list`

Print the snapshot file content as a TSV table with the columns:

- `KIND`
- `NAMESPACE`
- `NAME`
- `ROLE` (APP/DB, derived via `--db-name-regex`)
- `REPLICAS` (saved)
- `AVAILABLE` (at snapshot time)

Specific options:

- `--db-name-regex R`  
  Recompute the APP/DB role at display time.

Example:

```bash
oc-freeze.sh list --file state.json
```

---

### 5. `diff`

Compare each resource in the snapshot with the current cluster:

- `SAVED` – replicas in the snapshot
- `CURRENT_SPEC` – replicas in the live spec
- `CURRENT_AVAILABLE` – available replicas now
- `STATUS`:
  - `OK` – live spec matches snapshot
  - `MISMATCH` – live spec differs from snapshot
  - `MISSING` – resource no longer exists
  - `NEW` – active resource not present in the snapshot (with `--include-new`)

Specific options:

- `--include-new`  
  Also list currently active resources with `replicas > 0` that are **not** in the snapshot.
- `--exclude-regex R`  
  Namespace regex to ignore when looking for “NEW” resources.
- `--db-name-regex R`  
  APP/DB role in the output.

Examples:

```bash
# Basic diff
oc-freeze.sh diff --file state.json

# Diff including active resources not present in the snapshot
oc-freeze.sh diff --file state.json --include-new
```

---

## Waiting behaviour & environment variables

The script waits for resources to reach the desired state during `down` and `up`.

Environment variables:

- `WAIT_TIMEOUT_SECONDS`  
  Global wait timeout (default: `600` seconds).
- `WAIT_INTERVAL_SECONDS`  
  Delay between status checks (default: `5` seconds).

You can override them:

```bash
export WAIT_TIMEOUT_SECONDS=900
export WAIT_INTERVAL_SECONDS=3
```

---

## Snapshot file format

The JSON file produced by `snapshot` is a list of objects:

```json
[
  {
    "kind": "Deployment",
    "namespace": "my-namespace",
    "name": "my-app",
    "replicas": 3,
    "availableReplicas": 3
  }
]
```

This format is consumed by `down`, `up`, `list`, and `diff`.

---

## Tips & best practices

- Always **create a fresh snapshot** before running a `down` / `up` cycle on an important environment.
- Store snapshot files in a shared repo or storage if you work in a team.
- Customize `--db-name-regex` to fit your naming conventions.
- Use `--dry-run` (on `snapshot`) to validate the impact before touching a sensitive cluster.
- Disable colors (`--no-color`) in CI jobs so logs stay clean and easy to parse.

---

## License

See the license file in the `ocp-cli` repository this script belongs to.
