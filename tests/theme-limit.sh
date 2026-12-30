#!/bin/bash
# Checks what gets deleted when the store has reached Shopify's theme limit, against a fake
# `shopify` CLI and a fake GitHub API: only previews of closed pull requests, recognized by the
# theme ID marker in the pull request's comments.
set -e

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Fake CLI: push fails with the limit error until a theme is deleted (always, with $STORE_STAYS_FULL).
mkdir -p "$WORK/bin"
cat > "$WORK/bin/shopify" <<'EOS'
#!/bin/bash
case "$2" in
  push)
    if [ -s "$FAKE_DELETED" ] && [ -z "$STORE_STAYS_FULL" ]; then
      echo '{"status":"success","changed":true,"theme":{"id":"999","name":"New","role":"unpublished"},"issues":[]}'
    else
      # Real CLI 5.x output on a full store
      echo "${LIMIT_ERROR:-$REAL_ERROR}"; exit 1
    fi ;;
  list) cat "$WORK/list.json" ;;
  delete)
    while [ $# -gt 0 ]; do case "$1" in -t|--theme) id=$2;; esac; shift; done
    [ "$id" = "$UNDELETABLE" ] && exit 1
    echo "$id" >> "$FAKE_DELETED" ;;
esac
EOS
# Fake curl: answers the GraphQL query with open.json or closed.json (closed-2.json for the second
# page), depending on the pull request states it asks for.
cat > "$WORK/bin/curl" <<'EOS'
#!/bin/bash
echo "$*" >> "$WORK/curl.log"
case "$*" in
  *'"OPEN"'*) cat "$WORK/open.json" ;;
  *'"cursor":"page2"'*) cat "$WORK/closed-2.json" ;;
  *'"CLOSED"'*) cat "$WORK/closed.json" ;;
  *) echo '[]' ;;
esac
printf '\n200'
EOS
# Fake sleep, so retries don't slow the test down
printf '#!/bin/bash\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/"*
export WORK PATH="$WORK/bin:$PATH" FAKE_DELETED="$WORK/deleted"
export THEME_ROOT="$WORK" SHOPIFY_FLAG_STORE="test.myshopify.com" GITHUB_TOKEN=x SHOPIFY_CLI_THEME_TOKEN=x
export GITHUB_REPOSITORY="org/repo" PR_NUMBER=1
export REAL_ERROR='{"error":{"type":"abort","message":"A shop may only have 100 themes"}}'

fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (expected: $3, got: $2)"; fail=1; fi; }

# pr <number> <theme id> [author type] [author association] [has more comments]
pr() {
  echo "{\"number\":$1,\"title\":\"Title of $1\",\"updatedAt\":\"2026-12-0${1}T10:00:00Z\",\"comments\":{\"pageInfo\":{\"hasNextPage\":${5:-false}},\"nodes\":[{\"body\":\"Preview\\n<!-- SHOPIFY_THEME_ID: $2 -->\",\"authorAssociation\":\"${4:-NONE}\",\"author\":{\"__typename\":\"${3:-Bot}\"}}]}}"
}
# prs <file> <next cursor or ""> [pull request...]
prs() {
  local file=$1 cursor=$2 nodes; shift 2
  nodes=$(IFS=,; echo "$*")
  echo "{\"data\":{\"repository\":{\"pullRequests\":{\"pageInfo\":{\"hasNextPage\":$([ -n "$cursor" ] && echo true || echo false),\"endCursor\":\"$cursor\"},\"nodes\":[$nodes]}}}}" > "$WORK/$file"
}
# create: tries to create a preview on the full store; sets rc and deleted
create() {
  rm -f "$FAKE_DELETED" "$WORK/curl.log"
  rc=0; create_theme_with_retry "New" > "$WORK/out" 2>&1 || rc=$?
  deleted=$(cat "$FAKE_DELETED" 2>/dev/null | tr '\n' ' ')
}

source "$ROOT/scripts/lib/theme.sh"

cat > "$WORK/list.json" <<'EOS'
{"themes":[
  {"id":"100","name":"Main","role":"live","processing":false},
  {"id":"101","name":"Dev","role":"development","processing":false},
  {"id":"102","name":"PR-ready homepage by the client","role":"unpublished","processing":false},
  {"id":"103","name":"PR-7","role":"unpublished","processing":false},
  {"id":"104","name":"[LUX-1] Add the size guide","role":"unpublished","processing":false}
]}
EOS

# 1. The preview of a closed pull request, named after its title, makes room for the new one.
#    The open pull request's preview and the unrelated theme with "PR-" in its name stay.
prs open.json "" "$(pr 7 103)"
prs closed.json "" "$(pr 5 104)"
create
check "closed PR's preview is deleted, nothing else" "$deleted" "104 "
check "creation is retried after making room" "$rc" 0
check "new theme ID" "$CREATED_THEME_ID" 999

# 2. Only open previews and unrelated themes are left: delete nothing, say what to do.
prs closed.json "" "$(pr 5 555)"
create
check "nothing deleted when only open previews are left" "$deleted" ""
check "creation fails when nothing can be deleted" "$rc" 1
check "error says what to do" "$(echo "$THEME_ERRORS" | grep -c 'Shopify admin')" 1

# 2b. The error suggests the open pull requests whose preview is on the store, oldest first.
prs open.json "" "$(pr 7 103)" "$(pr 6 555)" "$(pr 2 104)"
create
check "error suggests the oldest open previews" "$(echo "$THEME_ERRORS" | grep '^- ')" "- PR #2, last updated 2026-12-02: Title of 2
- PR #7, last updated 2026-12-07: Title of 7"
prs open.json "" "$(pr 7 103)"

# 3. A preview claimed by a closed and an open pull request (same title) belongs to the open one.
prs closed.json "" "$(pr 5 103)"
create
check "preview shared with an open PR is kept" "$deleted" ""

# 4. Live and development themes are never deleted, whatever the comments say.
prs closed.json "" "$(pr 5 100)" "$(pr 6 101)"
create
check "live and development themes are kept" "$deleted" ""

# 5. A marker written by an outsider doesn't get a theme deleted; a collaborator's token does.
prs closed.json "" "$(pr 5 102 User NONE)"
create
check "outsider's marker is ignored" "$deleted" ""
prs closed.json "" "$(pr 5 104 User MEMBER)"
create
check "marker posted with a member's token counts" "$deleted" "104 "

# 6. Older closed pull requests are found on the next page.
prs closed.json page2 "$(pr 6 555)"
prs closed-2.json "" "$(pr 5 104)"
create
check "second page of closed PRs is read" "$deleted" "104 "

# 7. When the open pull requests can't be fully read, nothing is deleted.
prs closed.json "" "$(pr 5 104)"
echo '{"data":{"repository":null},"errors":[{"type":"FORBIDDEN","message":"Resource not accessible by integration"}]}' > "$WORK/open.json"
create
check "nothing deleted without permission to read PRs" "$deleted" ""
check "error names the missing permission" "$(echo "$THEME_ERRORS" | grep -c 'pull-requests')" 1
prs open.json "" "$(pr 7 555 Bot NONE true)"
create
check "nothing deleted when an open PR has unread comments" "$deleted" ""
prs open.json ""
echo '{"errors":[{"message":"Something went wrong"}]}' > "$WORK/closed.json"
create
check "error says when closed PRs can't be read" "$deleted$(echo "$THEME_ERRORS" | grep -c 'could not all be read')" 1

# 8. A theme that can't be deleted doesn't stop the next one, and at most 2 are deleted.
prs open.json ""
prs closed.json "" "$(pr 3 102)" "$(pr 4 103)" "$(pr 5 104)"
UNDELETABLE=102 create
check "skips a theme that can't be deleted" "$deleted" "103 104 "
mv "$WORK/list.json" "$WORK/list.bak"; echo 'Service unavailable' > "$WORK/list.json"
create
check "error says when themes can't be listed" "$deleted$(echo "$THEME_ERRORS" | grep -c 'could not be listed')" 1
mv "$WORK/list.bak" "$WORK/list.json"
create
check "deletes at most 2 themes" "$deleted" "102 103 "

# 9. The store is still full after the cleanup: one retry, then a clear error.
STORE_STAYS_FULL=1 create
check "fails when the store is still full" "$rc" 1
check "cleans up only once" "$deleted" "102 103 "
check "still-full error is reported" "$(echo "$THEME_ERRORS" | grep -c 'theme limit')" 1

# 10. The wordings recognized so far still count.
LIMIT_ERROR="Theme limit exceeded" create
check "'limit exceeded' is a limit error" "$rc" 0

# 11. The error has several lines: the Slack payload must still be valid JSON.
curl() { while [ $# -gt 0 ]; do [ "$1" = "--data" ] && printf '%s' "$2" > "$WORK/slack.json"; shift; done; }
SLACK_WEBHOOK_URL=x PR_TITLE=t send_slack_notification error "First line
Second line"
check "Slack payload with line breaks is valid" "$(node -p 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).attachments[0].fields.pop().value.split("\n").length' "$WORK/slack.json" 2>&1 | tail -1)" 2

exit $fail
