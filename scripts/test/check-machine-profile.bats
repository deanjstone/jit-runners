#!/usr/bin/env bats

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/check-machine-profile.sh"
  PROFILE_DIR="$BATS_TEST_TMPDIR"
}

@test "laptop profile with deploy-only events and no sudo passes" {
  cat > "$PROFILE_DIR/laptop.env" <<'EOF'
MACHINE_SUDO=no
MACHINE_EVENTS=push,workflow_dispatch
EOF
  run bash "$SCRIPT" "$PROFILE_DIR/laptop.env"
  [ "$status" -eq 0 ]
}

@test "profile granting passwordless sudo is refused" {
  cat > "$PROFILE_DIR/bad-sudo.env" <<'EOF'
MACHINE_SUDO=yes
MACHINE_EVENTS=push
EOF
  run bash "$SCRIPT" "$PROFILE_DIR/bad-sudo.env"
  [ "$status" -ne 0 ]
  [[ "$output" == *"sudo"* ]]
}

@test "profile accepting pull_request jobs is refused" {
  cat > "$PROFILE_DIR/bad-pr.env" <<'EOF'
MACHINE_SUDO=no
MACHINE_EVENTS=push,pull_request
EOF
  run bash "$SCRIPT" "$PROFILE_DIR/bad-pr.env"
  [ "$status" -ne 0 ]
  [[ "$output" == *"pull_request"* ]]
}

@test "homelab profile may keep sudo for its dispatcher" {
  cat > "$PROFILE_DIR/homelab.env" <<'EOF'
MACHINE_KIND=homelab
MACHINE_SUDO=yes
MACHINE_EVENTS=push,workflow_dispatch,schedule
EOF
  run bash "$SCRIPT" "$PROFILE_DIR/homelab.env"
  [ "$status" -eq 0 ]
}

@test "homelab profile accepting pull_request jobs is still refused" {
  cat > "$PROFILE_DIR/homelab-pr.env" <<'EOF'
MACHINE_KIND=homelab
MACHINE_SUDO=yes
MACHINE_EVENTS=push,pull_request
EOF
  run bash "$SCRIPT" "$PROFILE_DIR/homelab-pr.env"
  [ "$status" -ne 0 ]
  [[ "$output" == *"pull_request"* ]]
}

@test "unknown machine kind is refused" {
  cat > "$PROFILE_DIR/unknown.env" <<'EOF'
MACHINE_KIND=mini
MACHINE_SUDO=no
MACHINE_EVENTS=push
EOF
  run bash "$SCRIPT" "$PROFILE_DIR/unknown.env"
  [ "$status" -ne 0 ]
  [[ "$output" == *"MACHINE_KIND"* ]]
}

@test "shipped laptop profile passes the check" {
  run bash "$SCRIPT" "$REPO_ROOT/config/machines/laptop.env"
  [ "$status" -eq 0 ]
}

@test "shipped homelab profile passes the check" {
  run bash "$SCRIPT" "$REPO_ROOT/config/machines/homelab.env"
  [ "$status" -eq 0 ]
}

@test "missing profile file is refused" {
  run bash "$SCRIPT" "$PROFILE_DIR/nope.env"
  [ "$status" -ne 0 ]
}
