#!/usr/bin/env bash
set -euo pipefail

# Fetches the review threads of one pull request through a fixed read-only GraphQL query, with
# pagination for the comments of a thread. It is a workstation helper for the
# receiving-code-review agent: the query lives here so `gh api graphql` never has to be allowed
# directly in the agent permissions.
#
# Usage:
#   scripts/fetch-pr-review-threads.sh <owner> <repo> <pull-number>
#   scripts/fetch-pr-review-threads.sh <owner> <repo> <pull-number> comments <thread-id> [end-cursor]
#
# Arguments are passed as GraphQL variables, never interpolated into the query.

# The query must keep its literal variables for GitHub.
# shellcheck disable=SC2016
readonly REVIEW_THREADS_QUERY='query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo {
          hasNextPage
          endCursor
        }
        nodes {
          id
          isResolved
          isOutdated
          path
          line
          startLine
          comments(first: 100) {
            pageInfo {
              hasNextPage
              endCursor
            }
            nodes {
              databaseId
              author {
                login
              }
              body
              createdAt
            }
          }
        }
      }
    }
  }
}'

# The query must keep its literal variables for GitHub.
# shellcheck disable=SC2016
readonly THREAD_COMMENTS_QUERY='query($threadId: ID!, $endCursor: String) {
  node(id: $threadId) {
    ... on PullRequestReviewThread {
      comments(first: 100, after: $endCursor) {
        pageInfo {
          hasNextPage
          endCursor
        }
        nodes {
          databaseId
          author {
            login
          }
          body
          createdAt
        }
      }
    }
  }
}'

usage() {
  echo "Usage: scripts/fetch-pr-review-threads.sh <owner> <repo> <pull-number> [comments <thread-id> [end-cursor]]" >&2
  exit 1
}

command -v gh > /dev/null || {
  echo "gh is required" >&2
  exit 1
}

if [[ "$#" -lt 3 ]]; then
  usage
fi

owner="$1"
repo="$2"
pull_number="$3"
shift 3

case "${owner}" in
  "" | *[!A-Za-z0-9._-]*)
    echo "Invalid owner: ${owner}" >&2
    exit 1
    ;;
esac

case "${repo}" in
  "" | *[!A-Za-z0-9._-]*)
    echo "Invalid repository: ${repo}" >&2
    exit 1
    ;;
esac

case "${pull_number}" in
  "" | *[!0-9]*)
    echo "Invalid pull request number: ${pull_number}" >&2
    exit 1
    ;;
esac

if [[ "$#" -eq 0 ]]; then
  gh api graphql --paginate \
    -f query="${REVIEW_THREADS_QUERY}" \
    -f owner="${owner}" \
    -f repo="${repo}" \
    -F number="${pull_number}"
  exit 0
fi

if [[ "$1" != "comments" || "$#" -lt 2 || "$#" -gt 3 ]]; then
  usage
fi

thread_id="$2"
end_cursor="${3:-}"

if [[ -z "${thread_id}" ]]; then
  usage
fi

if [[ -n "${end_cursor}" ]]; then
  gh api graphql \
    -f query="${THREAD_COMMENTS_QUERY}" \
    -f threadId="${thread_id}" \
    -f endCursor="${end_cursor}"
else
  gh api graphql \
    -f query="${THREAD_COMMENTS_QUERY}" \
    -f threadId="${thread_id}"
fi
