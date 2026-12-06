#!/bin/bash
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=gha_expr.sh
. "$(dirname "${BASH_SOURCE[0]}")/gha_expr.sh"

extract_if() {
  awk '
    /^    if: \|$/ { capture = 1; next }
    capture && /^    [^ ]/ { exit }
    capture { sub(/^      /, ""); print }
  ' "$HARNESS_ROOT/.github/workflows/pstack-review.yml"
}

dedent() {
  awk '
    {
      lines[NR] = $0
      if ($0 ~ /[^[:space:]]/) {
        match($0, /^ */)
        if (n == "" || RLENGTH < n) n = RLENGTH
      }
    }
    END {
      for (i = 1; i <= NR; i++) print substr(lines[i], n + 1)
    }
  '
}

extract_permission_script() {
  awk '
    /- name: Check sender permissions$/ { found = 1 }
    found && /^        run: \|$/ { capture = 1; next }
    capture && /^      - name:/ { exit }
    capture { print }
  ' "$1" | dedent
}

pr_context() {
  jq -n \
    --arg repository "$1" \
    --arg action "$2" \
    --arg head_ref "$3" \
    --arg head_repo "$4" \
    --arg sender_type "$5" \
    --arg label "$6" \
    '{
      github: {
        repository: $repository,
        event: {
          action: $action,
          label: {name: $label},
          sender: {type: $sender_type},
          pull_request: {
            head: {ref: $head_ref, repo: {full_name: $head_repo}}
          }
        }
      }
    }'
}

expect_if() {
  local description=$1 expected=$2 repository=$3 action=$4 head_ref=$5 head_repo=$6 sender_type=$7 label=$8
  local context result
  it "$description"
  context="$WORK_ROOT/context.json"
  pr_context "$repository" "$action" "$head_ref" "$head_repo" "$sender_type" "$label" >"$context"
  if ! result=$(gha_eval "$REVIEW_IF" "$context" 2>&1); then
    fail "式を評価できない: $result"
    return
  fi
  [ "$result" = "$expected" ] || fail "結果は ${expected} を期待したが ${result} だった"
}

write_fake_curl() {
  cat >"$WORK_ROOT/bin/curl" <<'EOF'
#!/bin/bash
outfile=""
fail_on_error=0
while [ $# -gt 0 ]; do
  case "$1" in
    -o)
      outfile=$2
      shift 2
      ;;
    -H|--header|--url)
      shift 2
      ;;
    -*)
      flags=${1#-}
      while [ -n "$flags" ]; do
        c=${flags:0:1}
        flags=${flags:1}
        if [ "$c" = "f" ]; then
          fail_on_error=1
        fi
      done
      shift
      ;;
    http://*|https://*)
      printf '%s\n' "$1" >>"${FAKE_CURL_LOG:-/dev/null}"
      shift
      ;;
    *)
      shift
      ;;
  esac
done
if [ -n "$outfile" ]; then
  printf '%s\n' "$FAKE_CURL_BODY" >"$outfile"
fi
if [ "$fail_on_error" -eq 1 ] && [ "${FAKE_CURL_STATUS:-22}" -ne 0 ]; then
  echo "curl: (22) The requested URL returned error: 404" >&2
  exit "${FAKE_CURL_STATUS:-22}"
fi
exit 0
EOF
  chmod +x "$WORK_ROOT/bin/curl"
}

run_permission() {
  local workflow=$1
  local script="$WORK_ROOT/permission.sh"
  extract_permission_script "$workflow" >"$script"
  [ -s "$script" ] || {
    fail "権限チェックのスクリプトを取り出せない: $workflow"
    return
  }
  GITHUB_OUTPUT="$WORK_ROOT/github_output"
  : >"$GITHUB_OUTPUT"
  export GITHUB_OUTPUT SENDER REPO GITHUB_TOKEN FAKE_CURL_BODY FAKE_CURL_STATUS FAKE_CURL_LOG
  GITHUB_TOKEN=test-token
  PATH="$WORK_ROOT/bin:$PATH" run bash "$script"
}

REVIEW_IF=$(extract_if)
if [ -z "$REVIEW_IF" ]; then
  it "pstack-review.yml から if 式を取り出す"
  fail "if 式が空"
else
  it "取り出した if 式は空ではない"
fi

expect_if "fork の cursor/x を opened しても起動しない" \
  false owner/base opened cursor/x attacker/fork User ""
expect_if "同一リポジトリの cursor/x を opened すると起動する" \
  true owner/base opened cursor/x owner/base User ""
expect_if "fork で pstack-review を付けても起動しない" \
  false owner/base labeled cursor/x attacker/fork User pstack-review
expect_if "同一リポジトリで人が pstack-review を付けると起動する" \
  true owner/base labeled feature/other owner/base User pstack-review
expect_if "同一リポジトリでも Bot がラベルを付けると起動しない" \
  false owner/base labeled cursor/x owner/base Bot pstack-review
expect_if "同一リポジトリで Bot が cursor/x を opened すると起動条件は真" \
  true owner/base opened cursor/x owner/base Bot ""
expect_if "同一リポジトリでも cursor/ で始まらない opened は起動しない" \
  false owner/base opened feature/x owner/base User ""

it "式の評価器が比較と startsWith を計算する"
printf '%s\n' '{"github":{}}' >"$WORK_ROOT/literal.json"
parser_result=$(gha_eval "startsWith('cursor/x', 'cursor/') && true && (false || 'a' == 'a')" "$WORK_ROOT/literal.json" 2>&1) || true
[ "$parser_result" = true ] || fail "結果は true を期待したが ${parser_result} だった"

mkdir -p "$WORK_ROOT/bin"
write_fake_curl

for workflow in \
  "$HARNESS_ROOT/.github/workflows/pstack-review.yml" \
  "$HARNESS_ROOT/.github/workflows/grok-implement.yml"
do
  name=$(basename "$workflow")

  it "${name} の権限チェックは curl の 404 で失敗する"
  SENDER=alice
  REPO=example/repo
  FAKE_CURL_BODY='{"message":"Not Found"}'
  FAKE_CURL_STATUS=22
  run_permission "$workflow"
  [ "$STATUS" -ne 0 ] || fail "終了コードが 0 だった。出力: $OUTPUT"
  expect_output_contains "::error::"

  it "${name} は maintain を許可しない"
  FAKE_CURL_BODY='{"permission":"maintain"}'
  FAKE_CURL_STATUS=0
  run_permission "$workflow"
  expect_status 0
  expect_output_contains "::notice::"
  case "$(cat "$GITHUB_OUTPUT")" in
    *has_permission=true*) fail "maintain で起動している" ;;
  esac

  it "${name} は write を許可する"
  FAKE_CURL_BODY='{"permission":"write"}'
  FAKE_CURL_STATUS=0
  run_permission "$workflow"
  expect_status 0
  case "$(cat "$GITHUB_OUTPUT")" in
    *has_permission=true*) ;;
    *) fail "write で起動していない。出力: $OUTPUT / $(cat "$GITHUB_OUTPUT")" ;;
  esac

  it "${name} は read を notice で拒否する"
  FAKE_CURL_BODY='{"permission":"read"}'
  FAKE_CURL_STATUS=0
  run_permission "$workflow"
  expect_status 0
  expect_output_contains "::notice::"
  case "$(cat "$GITHUB_OUTPUT")" in
    *has_permission=false*) ;;
    *) fail "read を拒否していない" ;;
  esac

  it "${name} は Bot の送信者名を URL エンコードして権限 API に渡す"
  SENDER='cursor[bot]'
  FAKE_CURL_BODY='{"permission":"write"}'
  FAKE_CURL_STATUS=0
  FAKE_CURL_LOG="$WORK_ROOT/curl-urls.txt"
  : >"$FAKE_CURL_LOG"
  run_permission "$workflow"
  expect_status 0
  case "$(cat "$FAKE_CURL_LOG")" in
    *'/collaborators/cursor%5Bbot%5D/permission'*) ;;
    *) fail "エンコード済み URL になっていない: $(cat "$FAKE_CURL_LOG")" ;;
  esac
  case "$(cat "$FAKE_CURL_LOG")" in
    *'['*|*']'*) fail "URL に角括弧が残っている: $(cat "$FAKE_CURL_LOG")" ;;
  esac
done

it "run スクリプトに式を直接埋め込んでいない"
while IFS= read -r workflow; do
  if awk '
    /^        run: \|$/ { capture = 1; next }
    capture && /^      - name:/ { capture = 0 }
    capture && index($0, "${{") { found = 1 }
    END { exit found ? 0 : 1 }
  ' "$workflow"; then
    fail "$(basename "$workflow") の run に式がある"
  fi
done <<EOF
$HARNESS_ROOT/.github/workflows/pstack-review.yml
$HARNESS_ROOT/.github/workflows/grok-implement.yml
$HARNESS_ROOT/.github/workflows/cursor-github-guard.yml
EOF

finish
