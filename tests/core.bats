load test_helper

setup() {
  setup_lab
  export TRACKS_DIR="$REPO_ROOT/tests/fixtures/tracks"
  # The repo may live under /mnt/ (WSL); don't treat the fakes as Windows builds.
  export WINDOWS_MOUNT_PREFIX="$TEST_TMP/no-windows/"
  LAB="$REPO_ROOT/lab.sh"
}
teardown() { teardown_lab; }

fake_azure() {
  fake_response az "account show --query {id:id,tenantId:tenantId} -o json" 0 \
    '{"id":"sub-123","tenantId":"ten-456"}'
  fake_response az "ad signed-in-user show --query id -o tsv" 0 "me-789"
  fake_response az "role assignment list --assignee me-789 --scope /subscriptions/sub-123 --query [?roleDefinitionName=='Owner'] -o json" 0 \
    '[{"roleDefinitionName":"Owner"}]'
  fake_response curl "-fsS https://api.ipify.org" 0 "198.51.100.7"
}

@test "rejects MSYS" {
  MSYSTEM=MINGW64 run "$LAB" status
  [ "$status" -eq 3 ]
  [[ "$output" == *"run the lab inside WSL/Linux"* ]]
}

@test "rejects windows az under /mnt" {
  mkdir -p "$TEST_TMP/no-windows"
  printf '#!/bin/sh\nexit 0\n' >"$TEST_TMP/no-windows/az"
  chmod +x "$TEST_TMP/no-windows/az"
  PATH="$TEST_TMP/no-windows:$PATH" run "$LAB" init --prefix acme --gh-owner o --owner-tag t
  [ "$status" -eq 3 ]
  [[ "$output" == *"az is the Windows build; install the Linux one:"* ]]
}

@test "init writes config from fake az" {
  rm "$LAB_HOME/config.env"
  fake_azure
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag sam --live-dir "$TEST_TMP/live"
  [ "$status" -eq 0 ]
  grep -qx 'PREFIX="demo"' "$LAB_HOME/config.env"
  grep -qx 'SUBSCRIPTION_ID="sub-123"' "$LAB_HOME/config.env"
  grep -qx 'TENANT_ID="ten-456"' "$LAB_HOME/config.env"
  grep -qx 'GH_OWNER="octo"' "$LAB_HOME/config.env"
  grep -qx 'OWNER_TAG="sam"' "$LAB_HOME/config.env"
  grep -qx 'LEARNER_IP="198.51.100.7"' "$LAB_HOME/config.env"
  grep -qx 'LIVE_REPO="demo-platform"' "$LAB_HOME/config.env"
  grep -qx "LIVE_DIR=\"$TEST_TMP/live\"" "$LAB_HOME/config.env"
  grep -qE '^SUFFIX="[a-z0-9]{6}"$' "$LAB_HOME/config.env"
  # re-init keeps the suffix
  s1=$(grep ^SUFFIX "$LAB_HOME/config.env")
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag sam --live-dir "$TEST_TMP/live"
  [ "$status" -eq 0 ]
  [ "$s1" = "$(grep ^SUFFIX "$LAB_HOME/config.env")" ]
}

@test "init exits 3 without Owner role" {
  rm "$LAB_HOME/config.env"
  fake_azure
  fake_response az "role assignment list --assignee me-789 --scope /subscriptions/sub-123 --query [?roleDefinitionName=='Owner'] -o json" 0 '[]'
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag sam
  [ "$status" -eq 3 ]
  [[ "$output" == *"Owner"* ]]
}

@test "init names the missing flag without a TTY" {
  rm "$LAB_HOME/config.env"
  fake_azure
  fake_response gh "api user --jq .login" 1
  run "$LAB" init --prefix demo --owner-tag sam </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"--gh-owner"* ]]
}

@test "refresh-ip only changes LEARNER_IP" {
  fake_response curl "-fsS https://api.ipify.org" 0 "198.51.100.99"
  before=$(grep -v '^LEARNER_IP' "$LAB_HOME/config.env" | tr -d '"')
  run "$LAB" init --refresh-ip
  [ "$status" -eq 0 ]
  [[ "$output" == *"re-apply: shared (tf-25 NSG)"* ]]
  [[ "$output" == *"gh secret set LEARNER_IP -R learner/acme-platform --body 198.51.100.99"* ]]
  [[ "$output" == *"-f stacks=shared"* ]]
  after=$(grep -v '^LEARNER_IP' "$LAB_HOME/config.env" | tr -d '"')
  [ "$before" = "$after" ]
  grep -qx 'LEARNER_IP="198.51.100.99"' "$LAB_HOME/config.env"
}

@test "task_ids orders by directory" {
  source "$REPO_ROOT/lib/common.sh"
  source "$REPO_ROOT/lib/tasks.sh"
  run task_ids demo
  [ "$output" = $'demo-01\ndemo-02' ]
  [ "$(task_meta demo-02 requires)" = "[demo-01]" ]
  [ "$(task_meta demo-01 target_minutes)" = "15" ]
  [[ "$(task_dir demo-02)" == */02-second ]]
}

@test "next starts first task and prints no target" {
  run "$LAB" next demo
  [ "$status" -eq 0 ]
  [[ "$output" == *"Do the first thing."* ]]
  [[ "$output" != *"target"* ]] || false
  cut -f1 "$LAB_HOME/progress" | grep -qx demo-01
  run "$LAB" task
  [[ "$output" == *"Do the first thing."* ]]
  run "$LAB" hint
  [[ "$output" == *"hint First"* ]]
  run "$LAB" solution demo-02
  [[ "$output" == *"solution Second"* ]]
}

@test "next writes the task as TASK.md in the clone, kept out of git" {
  live="$TEST_TMP/acme/acme-platform"
  git -C "$live" init -q
  run "$LAB" next demo
  [ "$status" -eq 0 ]
  grep -q "Do the first thing." "$live/TASK.md"
  ! grep -q '^id:' "$live/TASK.md"
  [ -z "$(git -C "$live" status --porcelain)" ]
  source "$REPO_ROOT/lib/progress.sh"
  progress_finish demo-01
  run "$LAB" next
  grep -q "Do the second thing." "$live/TASK.md"
  ! grep -q "Do the first thing." "$live/TASK.md"
  [ "$(grep -cxF /TASK.md "$live/.git/info/exclude")" -eq 1 ]
}

@test "next writes no TASK.md until LIVE_DIR is a clone" {
  run "$LAB" next demo
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMP/acme/acme-platform/TASK.md" ]
}

@test "next leaves a TASK.md the learner committed alone" {
  live="$TEST_TMP/acme/acme-platform"
  git -C "$live" init -q
  echo mine >"$live/TASK.md"
  git -C "$live" add TASK.md
  git -C "$live" -c user.name=t -c user.email=t@localhost commit -q -m mine
  run "$LAB" next demo
  [ "$status" -eq 0 ]
  [ "$(cat "$live/TASK.md")" = mine ]
  [ -z "$(git -C "$live" status --porcelain)" ]
}

@test "task rewrites TASK.md for the current task only" {
  live="$TEST_TMP/acme/acme-platform"
  git -C "$live" init -q
  "$LAB" next demo >/dev/null
  rm "$live/TASK.md"
  run "$LAB" task demo-02
  [ "$status" -eq 0 ]
  [ ! -e "$live/TASK.md" ]
  run "$LAB" task
  grep -q "Do the first thing." "$live/TASK.md"
}

@test "next refuses blocked task" {
  cp -r "$TRACKS_DIR" "$TEST_TMP/tracks"
  sed -i 's/^requires: \[\]/requires: [demo-99]/' "$TEST_TMP/tracks/demo/01-first/task.md"
  TRACKS_DIR="$TEST_TMP/tracks" run "$LAB" next demo
  [ "$status" -ne 0 ]
  [[ "$output" == *"finish demo-99 first or ./lab.sh catchup demo-01"* ]]
}

@test "next moves on after finish and ends with all done" {
  run "$LAB" next demo
  source "$REPO_ROOT/lib/progress.sh"
  progress_finish demo-01
  run "$LAB" next
  [[ "$output" == *"Do the second thing."* ]]
  progress_finish demo-02
  run "$LAB" next demo
  [ "$status" -eq 0 ]
  [ "$output" = "all tasks in demo done" ]
}

@test "next runs setup.sh" {
  cp -r "$TRACKS_DIR" "$TEST_TMP/tracks"
  printf '#!/usr/bin/env bash\ntouch "%s/setup-ran"\n' "$TEST_TMP" >"$TEST_TMP/tracks/demo/01-first/setup.sh"
  TRACKS_DIR="$TEST_TMP/tracks" run "$LAB" next demo
  [ -f "$TEST_TMP/setup-ran" ]
}

@test "status shows done tasks" {
  run "$LAB" next demo
  source "$REPO_ROOT/lib/progress.sh"
  progress_finish demo-01
  run "$LAB" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"demo-01"*"First"*"done"* ]]
  [[ "$output" == *"demo-02"*"Second"*"-"* ]]
  [[ "$output" != *"demo-02"*"Second"*"done"* ]]
}

@test "init rejects unsafe config values" {
  rm "$LAB_HOME/config.env"
  fake_azure
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag 'Sam "S"'
  [ "$status" -ne 0 ]
  [[ "$output" == *"OWNER_TAG"* ]]
  [ ! -e "$LAB_HOME/config.env" ]
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag sam --live-dir '$(touch /tmp/pwned)'
  [ "$status" -ne 0 ]
  [ ! -e "$LAB_HOME/config.env" ]
}

@test "re-init with new prefix re-derives repos and dirs" {
  fake_azure
  "$LAB" init --prefix demo --gh-owner octo --owner-tag sam --live-dir "$TEST_TMP/a/demo-platform"
  s1=$(grep ^SUFFIX "$LAB_HOME/config.env")
  run "$LAB" init --prefix other --live-dir "$TEST_TMP/b/other-platform"
  [ "$status" -eq 0 ]
  [ "$s1" = "$(grep ^SUFFIX "$LAB_HOME/config.env")" ]
  grep -qx 'LIVE_REPO="other-platform"' "$LAB_HOME/config.env"
  grep -qx 'MODULES_REPO="other-terraform-modules"' "$LAB_HOME/config.env"
  grep -qx "MODULES_DIR=\"$TEST_TMP/b/other-terraform-modules\"" "$LAB_HOME/config.env"
}

@test "CRLF task.md is parsed" {
  mkdir -p "$TEST_TMP/crlf/demo/01-x"
  printf -- '---\r\nid: crlf-01\r\ntitle: Crlf\r\ntarget_minutes: 5\r\nrequires: []\r\n---\r\n# Body line\r\n' >"$TEST_TMP/crlf/demo/01-x/task.md"
  source "$REPO_ROOT/lib/common.sh"
  source "$REPO_ROOT/lib/tasks.sh"
  TRACKS_DIR="$TEST_TMP/crlf"
  [ "$(task_meta crlf-01 title)" = "Crlf" ]
  TRACKS_DIR="$TEST_TMP/crlf" run "$LAB" task crlf-01
  [[ "$output" == *"# Body line"* ]]
  [[ "$output" != *"title:"* ]]
}

@test "task output renders PREFIX token" {
  mkdir -p "$TEST_TMP/tpl/demo/01-x"
  printf -- '---\nid: tpl-01\ntitle: Tpl\ntarget_minutes: 5\nrequires: []\n---\nCreate `rg-{{PREFIX}}-hub` in {{LOCATION}}; keep {{NOT_A_TOKEN}}.\n' \
    >"$TEST_TMP/tpl/demo/01-x/task.md"
  printf 'See st{{PREFIX}}tfstate{{SUFFIX}}.\n' >"$TEST_TMP/tpl/demo/01-x/hint.md"
  export TRACKS_DIR="$TEST_TMP/tpl"
  run "$LAB" task tpl-01
  [ "$status" -eq 0 ]
  [[ "$output" == *'`rg-acme-hub` in swedencentral'* ]]
  [[ "$output" == *'{{NOT_A_TOKEN}}'* ]]
  run "$LAB" hint tpl-01
  [[ "$output" == *"stacmetfstateabc123"* ]]
  run "$LAB" next demo
  [ "$status" -eq 0 ]
  [[ "$output" == *'`rg-acme-hub`'* ]]
}

@test "task output is unrendered without config" {
  mkdir -p "$TEST_TMP/tpl/demo/01-x"
  printf -- '---\nid: tpl-01\ntitle: Tpl\ntarget_minutes: 5\nrequires: []\n---\nCreate `rg-{{PREFIX}}-hub`.\n' \
    >"$TEST_TMP/tpl/demo/01-x/task.md"
  rm "$LAB_HOME/config.env"
  TRACKS_DIR="$TEST_TMP/tpl" run "$LAB" task tpl-01
  [ "$status" -eq 0 ]
  [[ "$output" == *'`rg-{{PREFIX}}-hub`'* ]]
}

@test "I5: init --selftest writes the SELFTEST marker (kept on re-init) and refuses the default LAB_HOME" {
  export HOME="$TEST_TMP/home"
  mkdir -p "$HOME"
  rm "$LAB_HOME/config.env"
  fake_azure
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag sam
  [ "$status" -eq 0 ]
  ! grep -q SELFTEST "$LAB_HOME/config.env" || false
  run "$LAB" init --selftest --prefix lab --gh-owner octo --owner-tag sam
  [ "$status" -eq 0 ]
  grep -qx 'SELFTEST="1"' "$LAB_HOME/config.env"
  run "$LAB" init --prefix lab --gh-owner octo --owner-tag sam
  [ "$status" -eq 0 ]
  grep -qx 'SELFTEST="1"' "$LAB_HOME/config.env"
  LAB_HOME="$HOME/.platform-lab" run "$LAB" init --selftest --prefix lab --gh-owner octo --owner-tag sam
  [ "$status" -eq 2 ]
  [[ "$output" == *"LAB_HOME"* ]]
  [ ! -e "$HOME/.platform-lab/config.env" ]
}

@test "init --live-repo names the repo and its clone dir" {
  export HOME="$TEST_TMP/home"
  rm "$LAB_HOME/config.env"
  fake_azure
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag sam --live-repo my-infra </dev/null
  [ "$status" -eq 0 ]
  grep -qx 'LIVE_REPO="my-infra"' "$LAB_HOME/config.env"
  grep -qx "LIVE_DIR=\"$HOME/acme/my-infra\"" "$LAB_HOME/config.env"
  # re-init with the same prefix keeps the repo name
  run "$LAB" init --prefix demo </dev/null
  grep -qx 'LIVE_REPO="my-infra"' "$LAB_HOME/config.env"
  run "$LAB" init --prefix demo --live-repo 'bad name' </dev/null
  [ "$status" -eq 2 ]
}

@test "init without a terminal leaves the repo alone and says how to create it" {
  rm "$LAB_HOME/config.env"
  fake_azure
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag sam --live-dir "$TEST_TMP/live" </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *"./lab.sh init --create-repo"* ]]
  if grep -q '^gh repo' "$FAKE_LOG"; then false; fi
}

@test "init --create-repo creates a missing public repo and clones it" {
  rm "$LAB_HOME/config.env"
  fake_azure
  fake_response gh "repo view octo/demo-platform --json visibility --jq .visibility" 1
  fake_response gh "repo create octo/demo-platform --public --description Acme platform (platform-practice lab)" 0
  fake_response gh "repo clone octo/demo-platform $TEST_TMP/live -- -q" 0
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag sam --live-dir "$TEST_TMP/live" --create-repo </dev/null
  [ "$status" -eq 0 ]
  grep -qx "gh repo create octo/demo-platform --public --description Acme platform (platform-practice lab)" "$FAKE_LOG"
  grep -qx "gh repo clone octo/demo-platform $TEST_TMP/live -- -q" "$FAKE_LOG"
  [[ "$output" == *"repo: created https://github.com/octo/demo-platform"* ]]
  [[ "$output" == *"repo: cloned to $TEST_TMP/live"* ]]
}

@test "init --create-repo reuses an existing repo and clone, and flags a private repo" {
  rm "$LAB_HOME/config.env"
  fake_azure
  fake_response gh "repo view octo/demo-platform --json visibility --jq .visibility" 0 PRIVATE
  mkdir -p "$TEST_TMP/live/.git"
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag sam --live-dir "$TEST_TMP/live" --create-repo </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *"repo: found"* ]]
  [[ "$output" == *"--visibility public"* ]]
  [[ "$output" == *"already a clone"* ]]
  if grep -qE '^gh repo (create|clone)' "$FAKE_LOG"; then false; fi
}

@test "init --create-repo does not clone into a non-empty directory" {
  rm "$LAB_HOME/config.env"
  fake_azure
  fake_response gh "repo view octo/demo-platform --json visibility --jq .visibility" 0 PUBLIC
  mkdir -p "$TEST_TMP/live" && touch "$TEST_TMP/live/notes.txt"
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag sam --live-dir "$TEST_TMP/live" --create-repo </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *"not empty"* ]]
  if grep -q '^gh repo clone' "$FAKE_LOG"; then false; fi
}

@test "init --no-repo skips the repo step" {
  rm "$LAB_HOME/config.env"
  fake_azure
  run "$LAB" init --prefix demo --gh-owner octo --owner-tag sam --live-dir "$TEST_TMP/live" --no-repo </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" != *"repo:"* ]] || false
  if grep -q '^gh repo' "$FAKE_LOG"; then false; fi
}
