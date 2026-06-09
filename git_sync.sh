#!/bin/bash

# ----- CONFIG ----------------------------------
GITLAB_URL="gitlab_url"
GITLAB_TOKEN="gitlab_token"
GITHUB_TOKEN="github_token"
GITHUB_ORG="github_org"
WORK_DIR="/tmp/sync_work"
REPOS_FILE="$WORK_DIR/repos.txt"
LOG_FILE="$WORK_DIR/sync.log"
# -----------------------------------------------

# Skip SSL verification — GitLab cert is expired
export GIT_SSL_NO_VERIFY=true

mkdir -p "$WORK_DIR"

# Clear both files at start of every run — always fresh data
> "$REPOS_FILE"
> "$LOG_FILE"

log() {
    echo "$1" | tee -a "$LOG_FILE"
}

log "======================================"
log " GitLab → GitHub Sync"
log " Started: $(date)"
log "======================================"
log ""

# ----- VERIFY TOKENS ------------------
# Check both tokens before doing anything
# If either fails, stop immediately with a clear message

log "[0] Verifying tokens..."

GITLAB_CHECK=$(curl --silent -k \
    --output /dev/null \
    --write-out "%{http_code}" \
    --header "PRIVATE-TOKEN: $GITLAB_TOKEN" \
    "$GITLAB_URL/api/v4/projects?per_page=1")

if [ "$GITLAB_CHECK" != "200" ]; then
    log "  [ERROR] GitLab token invalid or unreachable (got: $GITLAB_CHECK)"
    log "  Fix: check GITLAB_TOKEN and GITLAB_URL in CONFIG"
    exit 1
fi
log "  GitLab token OK"

GITHUB_CHECK=$(curl --silent \
    --output /dev/null \
    --write-out "%{http_code}" \
    --header "Authorization: token $GITHUB_TOKEN" \
    "https://api.github.com/orgs/$GITHUB_ORG")

if [ "$GITHUB_CHECK" != "200" ]; then
    log "  [ERROR] GitHub token invalid or org not found (got: $GITHUB_CHECK)"
    log "  Fix: check GITHUB_TOKEN and GITHUB_ORG in CONFIG"
    exit 1
fi
log "  GitHub token OK"
log ""

# ----- FETCH ALL REPOS FROM GITLAB ----
# GitLab API returns max 100 repos per page
# Loop page by page until empty response
# Write every repo name + clone URL into repos.txt

log "[1] Fetching all repositories from GitLab..."

PAGE=1

while true; do

    RESPONSE=$(curl --silent -k \
        --header "PRIVATE-TOKEN: $GITLAB_TOKEN" \
        "$GITLAB_URL/api/v4/projects?per_page=100&page=$PAGE")

    # Safely count repos — if response is not valid JSON, COUNT will be 0
    COUNT=$(echo "$RESPONSE" | python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
    print(len(data))
except:
    print(0)
")

    # Empty page = all repos fetched — stop looping
    if [ "$COUNT" -eq 0 ]; then
        break
    fi

    # Extract repo name and clone URL — write to repos.txt separated by |
    echo "$RESPONSE" | python3 -c "
import sys, json
try:
    for p in json.load(sys.stdin):
        print(p['path'] + '|' + p['http_url_to_repo'])
except:
    pass
" >> "$REPOS_FILE"

    PAGE=$((PAGE + 1))
done

# Count total repos written to file
TOTAL=$(grep -c '.' "$REPOS_FILE" 2>/dev/null || echo 0)

if [ "$TOTAL" -eq 0 ]; then
    log "  [ERROR] No repositories found — check token permissions"
    exit 1
fi

log "    Found $TOTAL repositories"
log ""

# ----- COMPARE AND SYNC ----------
# Read repos.txt line by line
# Format: reponame|https://gitlab_url/.../reponame.git

log "[2] Checking and syncing each repo..."
log ""

IN_SYNC=0
SYNCED=0
CREATED=0
FAILED=0

while IFS='|' read -r REPO_NAME GITLAB_CLONE_URL; do

    # Skip empty lines
    [ -z "$REPO_NAME" ] && continue
    [ -z "$GITLAB_CLONE_URL" ] && continue

    log "--------------------------------------"
    log "Repo: $REPO_NAME"

    # Build authenticated URLs
    # Token embedded so git never asks for password
    GITLAB_AUTH_URL=$(echo "$GITLAB_CLONE_URL" | sed "s|https://|https://oauth2:$GITLAB_TOKEN@|")
    GITHUB_AUTH_URL="https://$GITHUB_TOKEN@github.com/$GITHUB_ORG/$REPO_NAME.git"

    # ----- CHECK: Does repo exist on GitHub? --
    # 200 = exists, 404 = missing
    HTTP_STATUS=$(curl --silent \
        --output /dev/null \
        --write-out "%{http_code}" \
        --header "Authorization: token $GITHUB_TOKEN" \
        "https://api.github.com/repos/$GITHUB_ORG/$REPO_NAME")

    if [ "$HTTP_STATUS" == "404" ]; then

        log "  [NOT FOUND] Does not exist on GitHub — creating now..."

        # Create private repo in the org via GitHub API
        # Returns 201 on success
        CREATE_STATUS=$(curl --silent \
            --output /dev/null \
            --write-out "%{http_code}" \
            --request POST \
            --header "Authorization: token $GITHUB_TOKEN" \
            --header "Accept: application/vnd.github+json" \
            --data "{\"name\":\"$REPO_NAME\", \"private\":true}" \
            "https://api.github.com/orgs/$GITHUB_ORG/repos")

        if [ "$CREATE_STATUS" == "201" ]; then
            log "  [CREATED] Private repo created in $GITHUB_ORG"
            CREATED=$((CREATED + 1))
            # fall through to sync below

        else
            log "  [FAILED] Could not create repo (GitHub returned: $CREATE_STATUS)"
            FAILED=$((FAILED + 1))
            continue
        fi
    fi

    # ----- EDGE CASE: Empty GitLab repo -------
    # If GitLab repo has no branches, nothing to sync
    GITLAB_REFS=$(git ls-remote "$GITLAB_AUTH_URL" 'refs/heads/*' 2>/dev/null | sort)

    if [ -z "$GITLAB_REFS" ]; then
        log "  [SKIPPED] GitLab repo has no branches yet"
        continue
    fi

    # ----- COMPARE: Check if in sync ----------
    # git ls-remote gets branch names + commit SHA from remote
    # No code downloaded — very fast
    # Same output both sides = fully in sync
    GITHUB_REFS=$(git ls-remote "$GITHUB_AUTH_URL" 'refs/heads/*' 2>/dev/null | sort)

    if [ "$GITLAB_REFS" = "$GITHUB_REFS" ]; then
        log "  [IN SYNC] All branches match — nothing to do"
        IN_SYNC=$((IN_SYNC + 1))
        continue
    fi

    # ----- SYNC: Mirror GitLab → GitHub -------
    log "  [OUT OF SYNC] Differences detected — syncing..."

    BARE_DIR="$WORK_DIR/$REPO_NAME.git"
    rm -rf "$BARE_DIR"

    # Clone full mirror — every branch, every tag, every ref
    git clone --mirror "$GITLAB_AUTH_URL" "$BARE_DIR" 2>/dev/null

    if [ $? -ne 0 ]; then
        log "  [FAILED] Could not clone from GitLab"
        FAILED=$((FAILED + 1))
        rm -rf "$BARE_DIR"
        continue
    fi

    # Push everything to GitHub
    # --mirror pushes all branches and tags
    cd "$BARE_DIR"
    git push --mirror "$GITHUB_AUTH_URL" 2>/dev/null
    PUSH_RESULT=$?

    cd "$WORK_DIR"
    rm -rf "$BARE_DIR"

    if [ $PUSH_RESULT -eq 0 ]; then
        log "  [DONE] Synced successfully"
        SYNCED=$((SYNCED + 1))
    else
        log "  [FAILED] Push to GitHub failed"
        FAILED=$((FAILED + 1))
    fi

done < "$REPOS_FILE"

# ----- FINAL SUMMARY --------------------------

log ""
log "======================================"
log " SUMMARY"
log " Finished: $(date)"
log "======================================"
log " Total repos on GitLab   : $TOTAL"
log " Already in sync         : $IN_SYNC"
log " Synced this run         : $SYNCED"
log " Auto-created on GitHub  : $CREATED"
log " Failed                  : $FAILED"
log "======================================"
log ""
log " Repo list : $REPOS_FILE"
log " Full log  : $LOG_FILE"