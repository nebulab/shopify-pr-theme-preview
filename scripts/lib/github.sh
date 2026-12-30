#!/bin/bash
# GitHub API functions for Shopify theme deployment scripts

# Source common utilities if not already loaded
[[ -z "${COMMON_UTILS_LOADED}" ]] && source "${BASH_SOURCE%/*}/common.sh" && COMMON_UTILS_LOADED=1

# Function to make GitHub API calls with retry logic
github_api() {
  local endpoint="$1"
  local method="${2:-GET}"
  local data="${3:-}"
  local max_retries=3
  local retry_count=0
  local wait_time=1
  
  while [ $retry_count -lt $max_retries ]; do
    local response
    local http_code
    
    if [ "$method" = "POST" ] && [ -n "$data" ]; then
      response=$(curl -s -w "\n%{http_code}" \
        --connect-timeout 10 --max-time 30 \
        -X POST \
        -H "Authorization: token ${GITHUB_TOKEN}" \
        -H "Accept: application/vnd.github.v3+json" \
        -H "Content-Type: application/json" \
        -d "$data" \
        "https://api.github.com${endpoint}" 2>&1)
    else
      response=$(curl -s -w "\n%{http_code}" \
        --connect-timeout 10 --max-time 30 \
        -H "Authorization: token ${GITHUB_TOKEN}" \
        -H "Accept: application/vnd.github.v3+json" \
        "https://api.github.com${endpoint}" 2>&1)
    fi
    
    # Extract HTTP status code (last line)
    http_code=$(echo "$response" | tail -1)
    # Remove status code from response
    response=$(echo "$response" | sed '$d')
    
    # Check for rate limit (403 or 429)
    if [ "$http_code" = "403" ] || [ "$http_code" = "429" ]; then
      echo "⚠️ GitHub API rate limit hit. Waiting 60 seconds..." >&2
      sleep 60
      retry_count=$((retry_count + 1))
      continue
    fi
    
    # Check for success (2xx)
    if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
      echo "$response"
      return 0
    fi
    
    # For other errors, retry with exponential backoff
    retry_count=$((retry_count + 1))
    if [ $retry_count -lt $max_retries ]; then
      echo "⚠️ GitHub API call failed (HTTP $http_code). Retrying in ${wait_time}s..." >&2
      sleep $wait_time
      wait_time=$((wait_time * 2))
    fi
  done
  
  echo "❌ GitHub API call failed after $max_retries attempts" >&2
  return 1
}

# Function to post comment on PR
# Function to find existing comment with theme ID
find_comment_with_theme_id() {
  local pr_number="$1"
  local theme_id="$2"
  local comments="$3"
  
  # If comments not provided, fetch them
  if [ -z "$comments" ]; then
    comments=$(fetch_pr_comments "$pr_number")
  fi
  
  # Find comment with the theme ID marker
  echo "$comments" | node -e "
    const data = require('fs').readFileSync(0, 'utf8');
    const themeId = process.argv[1];
    try {
      const comments = JSON.parse(data);
      // Look for the theme ID marker in comment body
      const marker = '<!-- SHOPIFY_THEME_ID: ' + themeId + ' -->';
      const found = comments.find(c => c.body && c.body.includes(marker));
      if (found) {
        console.log(found.id);
      } else {
        console.log('');
      }
    } catch (e) {
      console.log('');
    }
  " -- "$theme_id"
}

# Function to update an existing comment
update_pr_comment() {
  local comment_id="$1"
  local comment_body="$2"
  local repo="${GITHUB_REPOSITORY}"
  
  local json_body
  json_body=$(node -e "
    const body = process.argv[1];
    console.log(JSON.stringify({ body: body }));
  " -- "$comment_body")
  
  github_api "/repos/${repo}/issues/comments/${comment_id}" "PATCH" "$json_body"
}

# Function to post or update PR comment based on theme ID
post_pr_comment() {
  local pr_number="$1"
  local comment_body="$2"
  local repo="${GITHUB_REPOSITORY}"
  
  # Extract theme ID from comment body if present
  local theme_id
  theme_id=$(echo "$comment_body" | sed -n 's/.*<!-- SHOPIFY_THEME_ID: \([0-9]*\) -->.*/\1/p' || echo "")
  
  # If theme ID exists, check for existing comment
  if [ -n "$theme_id" ]; then
    local existing_comment_id
    existing_comment_id=$(find_comment_with_theme_id "$pr_number" "$theme_id")
    
    if [ -n "$existing_comment_id" ]; then
      echo "📝 Updating existing comment (ID: ${existing_comment_id}) for theme ${theme_id}" >&2
      update_pr_comment "$existing_comment_id" "$comment_body"
      return $?
    fi
  fi
  
  # No existing comment found or no theme ID, create new comment
  echo "💬 Creating new comment" >&2
  local json_body
  json_body=$(node -e "
    const body = process.argv[1];
    console.log(JSON.stringify({ body: body }));
  " -- "$comment_body")
  
  github_api "/repos/${repo}/issues/${pr_number}/comments" "POST" "$json_body"
}

# Function to fetch PR comments
fetch_pr_comments() {
  local pr_number="$1"
  local repo="${GITHUB_REPOSITORY}"
  
  github_api "/repos/${repo}/issues/${pr_number}/comments?per_page=100"
}

# Function to list the theme IDs saved in the comments of the repository's pull requests, 50 pull
# requests per call. One GraphQL query returns them with their comments: the REST API would take
# one call per pull request.
# Usage: fetch_pr_theme_ids <JSON array of PR states> <cursor, empty for the first page>
# Prints the next page's cursor (empty on the last page), then one line per theme, most recently
# updated pull requests first: <theme ID> <PR number> <PR's last update> <PR title>
# Fails when the answer has errors, or when an open PR has more comments than were read: its theme
# could be missing from the list.
fetch_pr_theme_ids() {
  local payload
  payload=$(node -e '
    const [states, cursor] = process.argv.slice(1);
    const [owner, name] = process.env.GITHUB_REPOSITORY.split("/");
    const query = `query($owner: String!, $name: String!, $states: [PullRequestState!], $cursor: String) {
      repository(owner: $owner, name: $name) {
        pullRequests(states: $states, first: 50, after: $cursor, orderBy: {field: UPDATED_AT, direction: DESC}) {
          pageInfo { hasNextPage endCursor }
          nodes { number title updatedAt comments(first: 100) {
            pageInfo { hasNextPage }
            nodes { body authorAssociation author { __typename } }
          } }
        }
      }
    }`;
    console.log(JSON.stringify({ query, variables: { owner, name, states: JSON.parse(states), cursor: cursor || null } }));
  ' -- "$1" "$2")

  github_api "/graphql" "POST" "$payload" | node -e '
    const open = process.argv[1].includes("OPEN");
    try {
      const { data, errors } = JSON.parse(require("fs").readFileSync(0, "utf8"));
      if (errors) throw new Error(errors.map(e => e.message).join(", "));
      const { pageInfo, nodes } = data.repository.pullRequests;
      if (open && nodes.some(pr => pr.comments.pageInfo.hasNextPage)) {
        throw new Error("an open pull request has more than 100 comments");
      }
      // Anyone can write a marker on a public repository. On closed PRs, where it gets a theme
      // deleted, it only counts from a bot or from someone with access to the repository.
      const trusted = c => open || c.author?.__typename === "Bot" ||
        ["OWNER", "MEMBER", "COLLABORATOR"].includes(c.authorAssociation);
      const themes = nodes.flatMap(pr => pr.comments.nodes.filter(trusted).flatMap(c =>
        [...c.body.matchAll(/<!-- (?:SHOPIFY_THEME_ID: (\d+)|THEME_NAME:.+?:ID:(\d+):END) -->/g)].map(m =>
          // No line breaks or backticks: the title ends up in a code block of the error comment
          [m[1] || m[2], pr.number, pr.updatedAt.slice(0, 10), pr.title.replace(/[\s`]+/g, " ")].join(" "))));
      console.log([pageInfo.hasNextPage ? pageInfo.endCursor : "", ...themes].join("\n"));
    } catch (e) {
      console.error("⚠️ Could not read the pull requests: " + e.message);
      process.exit(1);
    }
  ' -- "$1"
}

# Function to check if PR has a specific label
pr_has_label() {
  local pr_number="$1"
  local label_name="$2"
  local repo="${GITHUB_REPOSITORY}"
  
  local labels
  labels=$(github_api "/repos/${repo}/issues/${pr_number}/labels")
  
  echo "$labels" | node -e "
    const data = require('fs').readFileSync(0, 'utf8');
    try {
      const labels = JSON.parse(data);
      const hasLabel = labels.some(l => l.name === process.argv[1]);
      console.log(hasLabel ? 'true' : 'false');
    } catch (e) {
      console.log('false');
    }
  " -- "$label_name"
}

# Export functions for use in other scripts
export -f github_api
export -f find_comment_with_theme_id
export -f update_pr_comment
export -f post_pr_comment
export -f fetch_pr_comments
export -f fetch_pr_theme_ids
export -f pr_has_label
