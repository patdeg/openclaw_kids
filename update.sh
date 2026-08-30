#!/usr/bin/env bash
set -euo pipefail

#
# update.sh — Pull latest changes and deploy to /opt/openclaw
#
# Usage:
#   cd ~/dev/openclaw_kids && ./update.sh
#
# What it does:
#   1. git pull
#   2. Check if .example templates changed upstream (warn if so)
#   3. Copy skills, web source, docker files to /opt/openclaw
#   4. Deploy LOCAL config files (not templates) — never overwrites your settings
#   5. Merge skill entries from your config into the live runtime config
#   6. Rebuild Docker images only if Dockerfiles, compose, or web source changed
#   7. Fix ownership so container (UID 1001) can read mounted files
#   8. Restart both gateway and web services
#
# Safe to run repeatedly. Does not touch .env, web.env, or credentials.
#

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="/opt/openclaw"
LIVE_CONFIG="$DEPLOY_DIR/dotopenclaw/openclaw.json"
LOCAL_CONFIG="$SCRIPT_DIR/config/openclaw.kids.json"
JSON_EXAMPLE="$SCRIPT_DIR/config/openclaw.kids.json.example"
COMPASS_EXAMPLE="$SCRIPT_DIR/config/FAMILY_COMPASS.md.example"
COMPASS_LOCAL="$SCRIPT_DIR/config/FAMILY_COMPASS.md"

# ── Preflight ────────────────────────────────────────────────────────────────

if [[ ! -d "$DEPLOY_DIR" ]]; then
  echo "Error: $DEPLOY_DIR does not exist. Run bootstrap.sh first."
  exit 1
fi

# Docker command (with or without sudo)
DOCKER="docker"
if ! docker info &>/dev/null 2>&1; then
  if sudo docker info &>/dev/null 2>&1; then
    DOCKER="sudo docker"
  else
    echo "Error: Docker daemon is not running or current user lacks permission."
    exit 1
  fi
fi

# rsync is required for skills deployment (step 4)
if ! command -v rsync &>/dev/null; then
  echo "Error: rsync is not installed. Install it with:"
  echo "  sudo apt-get install -y rsync"
  exit 1
fi

# ── Step 1: Git pull ────────────────────────────────────────────────────────

echo "==> Pulling latest changes..."
cd "$SCRIPT_DIR"
BEFORE_PULL=$(git rev-parse HEAD)
git pull
AFTER_PULL=$(git rev-parse HEAD)

# ── Step 1b: Check if .example templates changed upstream ────────────────────

if [[ "$BEFORE_PULL" != "$AFTER_PULL" ]]; then
  TEMPLATE_CHANGED=false
  if git diff --name-only "$BEFORE_PULL" "$AFTER_PULL" | grep -q "config/openclaw.kids.json.example"; then
    TEMPLATE_CHANGED=true
  fi
  if git diff --name-only "$BEFORE_PULL" "$AFTER_PULL" | grep -q "config/FAMILY_COMPASS.md.example"; then
    TEMPLATE_CHANGED=true
  fi
  if [[ "$TEMPLATE_CHANGED" == "true" ]]; then
    echo ""
    echo "============================================================"
    echo "  NOTICE: Configuration templates were updated upstream."
    echo ""
    echo "  Your local config files were NOT overwritten."
    echo "  To review what changed and update your config, run:"
    echo ""
    echo "    ./configure.sh"
    echo ""
    echo "  Or compare manually:"
    echo "    diff config/openclaw.kids.json config/openclaw.kids.json.example"
    echo "    diff config/FAMILY_COMPASS.md config/FAMILY_COMPASS.md.example"
    echo "============================================================"
    echo ""
  fi
fi

# ── Step 1c: Check that local configs exist ──────────────────────────────────

if [[ ! -f "$LOCAL_CONFIG" ]] || [[ ! -f "$COMPASS_LOCAL" ]]; then
  echo ""
  echo "============================================================"
  echo "  WARNING: Local configuration files not found."
  echo ""
  echo "  Run ./configure.sh to generate them before deploying."
  echo "============================================================"
  echo ""
  read -rp "  Run configure.sh now? (Y/n): " RUN_CONFIGURE
  if [[ "${RUN_CONFIGURE,,}" != "n" ]]; then
    bash "$SCRIPT_DIR/configure.sh"
  else
    echo "  Skipping config deployment. Services may not work correctly."
  fi
fi

# ── Step 2: Check what changed ──────────────────────────────────────────────

NEED_REBUILD=false

for f in Dockerfile.openclaw Dockerfile.web docker-compose.yml requirements-gateway.txt requirements-web.txt; do
  if [[ -f "$SCRIPT_DIR/$f" ]] && [[ -f "$DEPLOY_DIR/$f" ]]; then
    if ! diff -q "$SCRIPT_DIR/$f" "$DEPLOY_DIR/$f" &>/dev/null; then
      echo "    $f changed → rebuild needed"
      NEED_REBUILD=true
    fi
  elif [[ -f "$SCRIPT_DIR/$f" ]]; then
    echo "    $f new → rebuild needed"
    NEED_REBUILD=true
  fi
done

# Check if web source changed
if [[ -d "$DEPLOY_DIR/web" ]]; then
  if ! diff -rq "$SCRIPT_DIR/web" "$DEPLOY_DIR/web" --exclude='.env' --exclude='openclaw-kids' --exclude='openclaw.db' --exclude='__debug_bin*' &>/dev/null 2>&1; then
    echo "    web/ source changed → rebuild needed"
    NEED_REBUILD=true
  fi
else
  echo "    web/ not deployed yet → rebuild needed"
  NEED_REBUILD=true
fi

# ── Step 3: Fix ownership before deploying ─────────────────────────────────
# Docker containers run as UID 1001 and create files in mounted volumes.
# We need to reclaim ownership before we can overwrite anything.

echo "==> Fixing file ownership..."
sudo chown -R "$(id -u):$(id -g)" "$DEPLOY_DIR" 2>/dev/null || true

# ── Step 4: Deploy files ────────────────────────────────────────────────────

echo "==> Deploying skills..."
rsync -a --delete "$SCRIPT_DIR/skills/" "$DEPLOY_DIR/skills/"

# Substitute assistant name in deployed skills docs
if [[ -f "$LOCAL_CONFIG" ]]; then
  ASSISTANT_NAME=$(python3 -c "import json; print(json.load(open('$LOCAL_CONFIG'))['identity']['name'])" 2>/dev/null || true)
  if [[ -n "$ASSISTANT_NAME" && "$ASSISTANT_NAME" != "ATHENA" ]]; then
    sed -i "s/ATHENA/$ASSISTANT_NAME/g" "$DEPLOY_DIR/skills/SKILLS.md" 2>/dev/null || true
  fi
fi

echo "==> Deploying docker files..."
for f in docker-compose.yml Dockerfile.openclaw Dockerfile.web entrypoint-gateway.sh requirements-gateway.txt requirements-web.txt .dockerignore; do
  if [[ -f "$SCRIPT_DIR/$f" ]]; then
    cp "$SCRIPT_DIR/$f" "$DEPLOY_DIR/$f"
  fi
done

# Deploy scripts/ — Dockerfile.openclaw COPYs scripts/patch-openclaw-pi-ai.py
# from the build context, so /opt/openclaw needs scripts/ present.
echo "==> Deploying scripts/..."
rm -rf "$DEPLOY_DIR/scripts"
cp -rf "$SCRIPT_DIR/scripts" "$DEPLOY_DIR/scripts"

echo "==> Deploying web source..."
# Preserve custom images (avatar, icons) before wiping
if [[ -d "$DEPLOY_DIR/web/static/img" ]]; then
  SAVED_IMG=$(mktemp -d)
  cp -a "$DEPLOY_DIR/web/static/img/." "$SAVED_IMG/"
fi
rm -rf "$DEPLOY_DIR/web"
cp -rf "$SCRIPT_DIR/web" "$DEPLOY_DIR/web"
# Restore custom images over the repo defaults
if [[ -n "${SAVED_IMG:-}" && -d "$SAVED_IMG" ]]; then
  cp -a "$SAVED_IMG/." "$DEPLOY_DIR/web/static/img/"
  rm -rf "$SAVED_IMG"
  echo "    Preserved custom images"
fi

# Substitute assistant name in deployed web files (repo keeps "ATHENA" as placeholder)
if [[ -f "$LOCAL_CONFIG" ]]; then
  DEPLOY_NAME=$(python3 -c "import json; print(json.load(open('$LOCAL_CONFIG'))['identity']['name'])")
  echo "    Assistant name from config: $DEPLOY_NAME"
  if [[ -n "$DEPLOY_NAME" ]]; then
    find "$DEPLOY_DIR/web" -type f \( -name '*.html' -o -name '*.js' -o -name '*.json' \) \
      -exec sed -i "s/ATHENA/$DEPLOY_NAME/g" {} +
    echo "    Replaced ATHENA → $DEPLOY_NAME in web files"
  fi
else
  echo "    WARNING: $LOCAL_CONFIG not found — web UI will show default name"
fi

# Deploy workspace files from LOCAL copies (not templates)
if [[ -f "$COMPASS_LOCAL" ]]; then
  cp -f "$COMPASS_LOCAL" "$DEPLOY_DIR/workspace/FAMILY_COMPASS.md" && echo "    FAMILY_COMPASS.md (from local config)" || true
else
  echo "    FAMILY_COMPASS.md skipped (no local config — run ./configure.sh)"
fi
if [[ -f "$SCRIPT_DIR/TOOLS.md" ]]; then
  cp -f "$SCRIPT_DIR/TOOLS.md" "$DEPLOY_DIR/workspace/TOOLS.md" && echo "    TOOLS.md" || true
fi
if [[ -f "$SCRIPT_DIR/HEARTBEAT.md" ]]; then
  cp -f "$SCRIPT_DIR/HEARTBEAT.md" "$DEPLOY_DIR/workspace/HEARTBEAT.md" && echo "    HEARTBEAT.md" || true
fi

# ── Step 5: Hand writable dirs to container user ─────────────────────────────
# Containers run as UID 1001. These dirs are mounted :rw and need to be
# writable (e.g., vault for openclaw.db, dotopenclaw for runtime config).
sudo chown -R 1001:1001 "$DEPLOY_DIR"/{vault,workspace,dotopenclaw,credentials,himalaya} 2>/dev/null || true
# Read-only mounts just need to be world-readable
chmod -R a+rX "$DEPLOY_DIR/skills/" "$DEPLOY_DIR/web/" 2>/dev/null || true

# ── Step 6: Inject Demeterics API key if using that provider ─────────────────
# If the live config uses the demeterics provider, inject the API key from .env.

ENV_PROD="$DEPLOY_DIR/.env"
if grep -q '"demeterics"' "$LIVE_CONFIG" 2>/dev/null && [[ -f "$ENV_PROD" ]]; then
  DEMT_KEY=$(grep -oP '(?<=^DEMETERICS_API_KEY=).+' "$ENV_PROD" 2>/dev/null || true)
  if [[ -n "$DEMT_KEY" ]]; then
    python3 -c "
import json, sys
cfg_path = sys.argv[1]
key = sys.argv[2]
with open(cfg_path) as f:
    cfg = json.load(f)
provider = cfg.get('models', {}).get('providers', {}).get('demeterics', {})
if provider and provider.get('apiKey') != key:
    cfg['models']['providers']['demeterics']['apiKey'] = key
    with open(cfg_path, 'w') as f:
        json.dump(cfg, f, indent=2)
        f.write('\n')
    print('    ~ Injected Demeterics API key')
else:
    print('    Demeterics API key already current')
" "$LIVE_CONFIG" "$DEMT_KEY"
  else
    echo "    WARNING: Demeterics provider configured but DEMETERICS_API_KEY not set in .env"
  fi
fi

# ── Step 7: Rebuild if needed, then restart ──────────────────────────────────

cd "$DEPLOY_DIR"

if [[ "$NEED_REBUILD" == "true" ]]; then
  echo "==> Rebuilding Docker images..."
  $DOCKER compose build
fi

# Always use "up -d" instead of "restart" — restart does NOT reload .env changes
echo "==> Restarting services..."
$DOCKER compose up -d

# ── Done ─────────────────────────────────────────────────────────────────────

echo ""
echo "==> Update complete!"
$DOCKER compose ps
