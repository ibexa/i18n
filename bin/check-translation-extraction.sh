#!/usr/bin/env bash
# Step 2: check that the source files of the packages are up to date with the code
#
# Runs the translation extraction of every package as a dry run. Nothing is written.
#
# Usage and details: bin/README.md
#
# Environment:
#   PROJECT_DIR   project with the packages in vendor/ibexa (default: the project this repository is installed in)
#   RELEASE_FILE  release JSON (default: newest bin/release.*.json)
#   OUTSIDE_RELEASE_FILE  packages with their own release process (default: bin/packages-outside-release.json)
#   CONSOLE       command of the Symfony console, run in the project (default: php bin/console)
#   VERBOSE       1/0, print the progress of every extraction config (default 0)
set -euo pipefail
shopt -s nullglob

# shellcheck source=bin/translations-common.sh
source "$(dirname "$(realpath "$0")")/translations-common.sh"

CONSOLE="${CONSOLE:-php bin/console}"
CONSOLE_COMMAND=()
read -r -a CONSOLE_COMMAND <<< "$CONSOLE"

EXTRACT_COMMAND='jms:translation:extract'
EXTRACT_LOCALE='en'
# A config with this name does not exist; the error message of the command lists the existing ones.
UNKNOWN_CONFIG='__list_configs__'

# Package => 1, for the packages whose source directory is the output of an extraction config.
declare -A CHECKED_PACKAGES=()

# Lists for the summary.
UP_TO_DATE_CONFIGS=()
OUTDATED_CONFIGS=()
FAILED_CONFIGS=()
UNCHECKED_PACKAGES=()
UNLISTED_PACKAGES=()

run_console() {
  (cd "$BASE_DIR" && COLUMNS=20000 "${CONSOLE_COMMAND[@]}" "$@" --no-ansi --no-interaction)
}

check_requirements() {
  if [[ ! -f "$BASE_DIR/bin/console" ]]; then
    fail "Symfony console not found: $BASE_DIR/bin/console"
  fi
  if ! command -v "${CONSOLE_COMMAND[0]}" >/dev/null; then
    fail "${CONSOLE_COMMAND[0]} not found; set CONSOLE to the command of the Symfony console"
  fi
}

# Names of the extraction configs of the project, one per line.
extraction_configs() {
  local output=""
  local configs=""

  output="$(run_console "$EXTRACT_COMMAND" "$EXTRACT_LOCALE" --config="$UNKNOWN_CONFIG" --dry-run 2>&1 || true)"
  configs="$(sed -n 's/.*Available configs: *//p' <<< "$output" | head -n1 | tr -d ' ' | tr ',' '\n' | sed '/^$/d')"
  if [[ -z "$configs" ]]; then
    printf '%s\n' "$output" >&2
    fail 'could not read the list of the extraction configs; the output of the console is above'
  fi

  printf '%s\n' "$configs"
}

# Number of messages of one kind (Added, Changed, Deleted) in the output of a dry run.
message_count() {
  local kind="$1"
  local log_file="$2"
  local count=""

  count="$(sed -n "s/^${kind} Messages: \([0-9][0-9]*\).*/\1/p" "$log_file" | head -n1)"
  printf '%s\n' "${count:-0}"
}

# Package (without the ibexa/ prefix) that owns a path in vendor/ibexa, or nothing.
package_of_path() {
  local path="$1"

  if [[ "$path" =~ /vendor/ibexa/([^/]+)/ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  fi
}

# Runs one extraction config as a dry run and records whether its source files are up to date.
check_config() {
  local config="$1"
  local log_file=""
  local output_path=""
  local package=""
  local added=0
  local changed=0
  local deleted=0

  log_file="$(mktemp)"
  log_verbose "# Checking the extraction config $config"
  if ! run_console "$EXTRACT_COMMAND" "$EXTRACT_LOCALE" --config="$config" --dry-run --verbose >"$log_file" 2>&1; then
    report FAILED_CONFIGS "$config (log: $log_file)"
    return 0
  fi

  output_path="$(sed -n 's/^Output-Path: //p' "$log_file" | head -n1)"
  package="$(package_of_path "$output_path")"
  if [[ -z "$package" ]]; then
    log_verbose "# Skipping $config: its output is not in vendor/ibexa (${output_path:-unknown})"
    rm -f "$log_file"
    return 0
  fi
  if [[ -z "${RELEASE_VERSIONS[$package]+set}" ]]; then
    report UNLISTED_PACKAGES "ibexa/$package"
    rm -f "$log_file"
    return 0
  fi
  if [[ "$(realpath -m "$output_path")" == "$(realpath -m "$(translations_dir "$package")")" ]]; then
    CHECKED_PACKAGES["$package"]=1
  fi

  added="$(message_count Added "$log_file")"
  changed="$(message_count Changed "$log_file")"
  deleted="$(message_count Deleted "$log_file")"
  if [[ $((added + changed + deleted)) -eq 0 ]]; then
    report UP_TO_DATE_CONFIGS "$config"
  else
    report OUTDATED_CONFIGS "ibexa/$package ($config): $added to add, $changed changed, $deleted to remove"
    echo "# OUTDATED ibexa/$package ($config), in $(short_path "$(realpath -m "$output_path")"):"
    sed -n '/^Added Messages: /,$p' "$log_file" | sed 's/^/#   /'
  fi
  rm -f "$log_file"
}

# A package with source files that no extraction config writes cannot be checked.
find_unchecked_packages() {
  local package=""
  local source_dir=""
  local source_files=()

  while IFS= read -r package; do
    if [[ "$(package_state "$package")" != "installed" || -n "${CHECKED_PACKAGES[$package]:-}" ]]; then
      continue
    fi

    source_dir="$(translations_dir "$package")"
    source_files=("$source_dir"/*.xlf "$source_dir"/*.xliff)
    if [[ "${#source_files[@]}" -gt 0 ]]; then
      report UNCHECKED_PACKAGES "ibexa/$package"
    fi
  done < <(release_packages)
}

print_summary() {
  echo '# Extraction summary'
  echo "# Up-to-date extraction configs: ${#UP_TO_DATE_CONFIGS[@]}"
  print_detailed_list 'Outdated source files' OUTDATED_CONFIGS
  print_detailed_list 'Failed extraction configs' FAILED_CONFIGS
  print_list 'Packages with source files but no extraction config (not checked)' UNCHECKED_PACKAGES
  print_list 'Packages with an extraction config but not in the release file (not checked)' UNLISTED_PACKAGES
}

main() {
  local config=""
  local configs=""

  echo '# Check of the source files against the code'
  check_requirements
  load_project

  configs="$(extraction_configs)"
  while IFS= read -r config; do
    check_config "$config"
  done <<< "$configs"

  find_unchecked_packages
  print_summary

  if [[ "${#FAILED_CONFIGS[@]}" -gt 0 ]]; then
    fail 'the extraction failed for some configs'
  fi
  if [[ "${#OUTDATED_CONFIGS[@]}" -gt 0 ]]; then
    fail 'some source files are outdated; run the extraction in their packages'
  fi

  echo 'The source files are up to date.'
}

main "$@"
