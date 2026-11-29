#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2025-2026 Kaptain contributors (Fred Cooke)
#
# run-tests.bash - Run all tests for kaptain-shared-lib-scripts
#
# Uses BATS (Bash Automated Testing System) on the machine it runs on,
# installing it with apt where it is missing
#
set -euo pipefail


# Sanitize environment to prevent CI workflow inputs from bleeding into tests
# Keep only essential system variables, unset everything else
while IFS='=' read -r name _; do
  case "$name" in
    PATH|HOME|TMPDIR|TERM|USER|LANG|LC_*|SHELL) ;;
    *) unset "$name" ;;
  esac
done < <(env)

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log_info() { echo -e "${GREEN}[INFO]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }

# Check if BATS is available
has_bats() {
  command -v bats &>/dev/null
}

# Check if Docker is available
has_docker() {
  command -v docker &>/dev/null
}

# Run tests with local BATS
run_local() {
  log_info "Running tests with local BATS"
  bats src/test/*.bats
}

# Install BATS where it is missing and apt can provide it, which is a CI
# runner. The tests use the tools of the machine they run on, yq for one, so
# they are not run inside a BATS image, which has none of them.
install_bats() {
  if ! command -v apt-get &>/dev/null; then
    log_error "BATS not available. Install with: brew install bats-core (macOS) or apt-get install bats (Ubuntu)."
    exit 1
  fi
  log_info "Installing BATS"
  sudo apt-get update -qq && sudo apt-get install -y -qq bats
}

# Check all scripts are executable
check_executables() {
  log_info "Checking scripts are executable"
  local scripts=()
  local globs=(
    "src/scripts/plugins/*/*"
    "src/scripts/util/*"
    "src/test/*.bash"
    ".github/bin/*.bash"
  )

  for glob in "${globs[@]}"; do
    for file in $glob; do
      # Skip markdown files - they're documentation, not scripts
      [[ "$file" == *.md ]] && continue
      # Skip the token-substitution-providers plugin dir - these are
      # sourced libs, not executable plugins. Checked by
      # check_sourced_not_executable instead.
      [[ "$file" == *"/plugins/token-substitution-providers/"* ]] && continue
      [[ -f "$file" ]] && scripts+=("$file")
    done
  done

  local failed=()
  local scanned=0

  for script in "${scripts[@]}"; do
    scanned=$((scanned + 1))
    if [[ ! -x "$script" ]]; then
      failed+=("$script")
    fi
  done

  log_info "Scanned $scanned scripts"

  if [[ ${#failed[@]} -gt 0 ]]; then
    log_error "${#failed[@]} script(s) missing executable permission:"
    for f in "${failed[@]}"; do
      log_error "  - $f"
    done
    exit 1
  fi

  log_info "All scripts executable"
}

# Check sourced files are NOT executable (they should only be sourced, not run directly)
check_sourced_not_executable() {
  log_info "Checking sourced files are not executable"
  local sourced_files=()
  local globs=(
    "src/scripts/lib/*"
    "src/scripts/plugins/token-substitution-providers/*"
  )

  for glob in "${globs[@]}"; do
    for file in $glob; do
      # Skip markdown docs
      [[ "$file" == *.md ]] && continue
      [[ -f "$file" ]] && sourced_files+=("$file")
    done
  done

  local wrongly_executable=()
  local scanned=0

  for script in "${sourced_files[@]}"; do
    scanned=$((scanned + 1))
    if [[ -x "$script" ]]; then
      wrongly_executable+=("$script")
    fi
  done

  log_info "Scanned $scanned sourced files"

  if [[ ${#wrongly_executable[@]} -gt 0 ]]; then
    log_error "${#wrongly_executable[@]} sourced file(s) should NOT be executable (they are sourced, not run directly):"
    for f in "${wrongly_executable[@]}"; do
      log_error "  - $f"
    done
    log_error "Fix with: chmod -x <file>"
    exit 1
  fi

  log_info "All sourced files correctly not executable"
}

# Run shellcheck on all scripts
run_shellcheck() {
  log_info "Running shellcheck on scripts"
  local scripts=()
  local globs=(
    "target/test/scripts/plugins/*/*"
    "target/test/scripts/lib/*"
    "target/test/scripts/util/*"
  )

  # Style checks to enable (in addition to defaults)
  local enables=(
    --external-sources
    --enable=require-variable-braces
    --enable=require-double-brackets
    --enable=avoid-nullary-conditions
    --enable=check-unassigned-uppercase
    --enable=deprecate-which
  )

  for glob in "${globs[@]}"; do
    for file in $glob; do
      # Skip markdown files - they're documentation, not scripts
      [[ "${file}" == *.md ]] && continue
      [[ -f "${file}" ]] && scripts+=("${file}")
    done
  done

  if [[ ${#scripts[@]} -eq 0 ]]; then
    log_warn "No scripts found to check"
    return 0
  fi

  log_info "Checking ${#scripts[@]} scripts"

  if command -v shellcheck &>/dev/null; then
    shellcheck "${enables[@]}" "${scripts[@]}"
  elif has_docker; then
    docker run --rm \
      -v "$(pwd):/workspace" \
      -w /workspace \
      koalaman/shellcheck:v0.10.0 \
      "${enables[@]}" "${scripts[@]}"
  else
    log_warn "shellcheck not available, skipping"
    return 0
  fi

  log_info "shellcheck passed"
}

# Check for Bash 4+ features (scripts must be Bash 3.2 compatible for macOS)
check_bash_portability() {
  log_info "Checking for Bash 4+ features (must be 3.2 compatible)"
  local scripts=()

  while IFS= read -r file; do
    # Skip markdown files - they're documentation, not scripts
    [[ "${file}" == *.md ]] && continue
    scripts+=("${file}")
  done < <(find src/scripts -type f)

  local failed=()

  # Patterns that indicate Bash 4+ features
  local bash4_pattern='declare[[:space:]]+-A|mapfile|readarray|\$\{[^}]+,,\}|\$\{[^}]+\^\^\}|\|&|^[[:space:]]*coproc[[:space:]]|shopt[[:space:]]+-s[[:space:]]+globstar|&>>'

  for script in "${scripts[@]}"; do
    if grep -qE "${bash4_pattern}" "${script}" 2>/dev/null; then
      local matches
      matches=$(grep -nE "${bash4_pattern}" "${script}" 2>/dev/null || true)
      if [[ -n "${matches}" ]]; then
        failed+=("${script}")
        log_error "Bash 4+ feature in ${script}:"
        echo "${matches}" | while IFS= read -r line; do
          log_error "  ${line}"
        done
      fi
    fi
  done

  if [[ ${#failed[@]} -gt 0 ]]; then
    log_error "${#failed[@]} script(s) use Bash 4+ features (must be 3.2 compatible for macOS)"
    exit 1
  fi

  log_info "All scripts are Bash 3.2 compatible"
}

main() {
  log_info "Starting test suite"

  # Clean only our test subdirectories, not the whole target/
  rm -rf target/test/bats target/test/scripts
  mkdir -p target/test/bats
  mkdir -p target/test/scripts
  cp -a src/scripts/. target/test/scripts/
  mkdir -p target/test/scripts/defaults
  cat > target/test/scripts/defaults/tokens.bash << 'DEFAULTS'
#!/usr/bin/env bash
# Test defaults - consuming projects provide their own
# shellcheck disable=SC2034
CONFIG_VALUE_TRAILING_NEWLINE="${CONFIG_VALUE_TRAILING_NEWLINE:-strip-for-single-line}"
TOKEN_SUBSTITUTION_PASSES="${TOKEN_SUBSTITUTION_PASSES:-1}"
DEFAULTS
  cat > target/test/scripts/defaults/platform.bash << 'PLATFORM'
#!/usr/bin/env bash
# Test stub - consuming projects provide their own platform defaults
# shellcheck disable=SC2034
BUILD_PLATFORM="${BUILD_PLATFORM:-test}"
BUILD_PLATFORM_LOG_PROVIDER="${BUILD_PLATFORM_LOG_PROVIDER:-stdout}"
PLATFORM
  mkdir -p target/test/scripts/lib
  cat > target/test/scripts/lib/log.bash << 'LOG'
#!/usr/bin/env bash
# Test stub - stdout log provider (consuming projects provide their own log.bash)
log() { echo "${*}"; }
log_error() { echo "ERROR: ${*}"; }
log_warning() { echo "WARNING: ${*}"; }
LOG
  # Rewrite all shellcheck source directives to point at staged copies
  while IFS= read -r file; do
    sed -i.bak 's|# shellcheck source=src/scripts/|# shellcheck source=target/test/scripts/|g' "${file}"
    rm -f "${file}.bak"
  done < <(find target/test/scripts -type f)
  log_info "Staged scripts to target/test/scripts/ with test defaults"

  # Check scripts are executable
  check_executables

  # Check sourced files are NOT executable
  check_sourced_not_executable

  # Check for Bash 4+ features
  check_bash_portability

  # Run shellcheck
  run_shellcheck

  # Run BATS tests
  if ! command -v yq &>/dev/null; then
    log_error "yq 4 not available. The resource checksum tests need it."
    exit 1
  fi
  if ! has_bats; then
    install_bats
  fi
  run_local

  log_info "All tests passed!"
}

main "$@"
