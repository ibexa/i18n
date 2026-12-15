#!/usr/bin/env bash
# Shared part of the translation scripts: the release file, the installed packages and the output.
# Sourced by install-release-packages.sh, check-translation-extraction.sh and synchronize-translations.sh.
#
# Usage and details: bin/README.md

I18N_DIR="$(realpath "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/..")"
BASE_DIR="$(realpath "${PROJECT_DIR:-$I18N_DIR/../../..}")"
RELEASE_FILE="${RELEASE_FILE:-}"
OUTSIDE_RELEASE_FILE="${OUTSIDE_RELEASE_FILE:-$I18N_DIR/bin/packages-outside-release.json}"
VERBOSE="${VERBOSE:-0}"

# Directories of this repository that are not a mirror of a package.
REPOSITORY_DIRECTORIES=(bin translations)

# Release file: package (without the ibexa/ prefix) => target version.
declare -A RELEASE_VERSIONS=()
RELEASE_BASE_VERSION=""
# Packages with their own release process, added from OUTSIDE_RELEASE_FILE: package => 1.
declare -A OUTSIDE_RELEASE_PACKAGES=()
# Composer's installed.json: package name => version and type.
declare -A INSTALLED_VERSIONS=()
declare -A INSTALLED_TYPES=()
# Package replaced by another one (composer "replace") => the replacing package.
declare -A REPLACED_PACKAGES=()

# --- Output -----------------------------------------------------------------

fail() {
  local message="$1"

  echo "Error: $message" >&2
  exit 1
}

log_verbose() {
  local message="$1"

  if [[ "$VERBOSE" == "1" ]]; then
    printf '%s\n' "$message"
  fi
}

# Path relative to i18n or to the project, for messages.
short_path() {
  local path="$1"

  path="${path#"$I18N_DIR"/}"
  printf '%s\n' "${path#"$BASE_DIR"/}"
}

# Adds an item to one of the summary lists, once.
report() {
  local list_name="$1"
  local item="$2"
  local -n list="$list_name"
  local existing_item=""

  for existing_item in "${list[@]}"; do
    if [[ "$existing_item" == "$item" ]]; then
      return 0
    fi
  done

  list+=("$item")
}

# Prints a summary list on one line.
print_list() {
  local label="$1"
  local list_name="$2"
  local -n list="$list_name"

  echo "# ${label}: ${#list[@]}"
  if [[ "${#list[@]}" -gt 0 ]]; then
    echo "#   ${list[*]}"
  fi
}

# Prints a summary list with one item per line, for items with details.
print_detailed_list() {
  local label="$1"
  local list_name="$2"
  local -n list="$list_name"
  local item=""

  echo "# ${label}: ${#list[@]}"
  for item in "${list[@]}"; do
    echo "#   $item"
  done
}

# --- Release file and installed packages -------------------------------------

newest_release_file() {
  local release_files=("$I18N_DIR"/bin/release.*.json)

  if [[ "${#release_files[@]}" -gt 0 ]]; then
    printf '%s\n' "${release_files[@]}" | sort -V | tail -n1
  fi
}

load_release_file() {
  local package=""
  local target_version=""
  local target_versions=()

  if ! command -v jq >/dev/null; then
    fail 'jq is required to read the release file'
  fi

  if [[ -z "$RELEASE_FILE" ]]; then
    RELEASE_FILE="$(newest_release_file)"
  fi
  if [[ ! -f "$RELEASE_FILE" ]]; then
    fail "release file not found: ${RELEASE_FILE:-bin/release.*.json}"
  fi

  while IFS='|' read -r package target_version; do
    RELEASE_VERSIONS["$package"]="$target_version"
  done < <(release_entries "$RELEASE_FILE")

  if [[ "${#RELEASE_VERSIONS[@]}" -eq 0 ]]; then
    fail "no packages in the release file: $RELEASE_FILE"
  fi

  mapfile -t target_versions < <(printf '%s\n' "${RELEASE_VERSIONS[@]}" | sed '/^$/d' | sort -u)
  if [[ "${#target_versions[@]}" -eq 1 ]]; then
    RELEASE_BASE_VERSION="${target_versions[0]}"
  fi
}

# Packages with their own release process are never in a release file; they are added with their own version.
load_outside_release_file() {
  local package=""
  local target_version=""

  if [[ ! -f "$OUTSIDE_RELEASE_FILE" ]]; then
    return 0
  fi

  while IFS='|' read -r package target_version; do
    if [[ -z "${RELEASE_VERSIONS[$package]+set}" ]]; then
      RELEASE_VERSIONS["$package"]="$target_version"
      OUTSIDE_RELEASE_PACKAGES["$package"]=1
    fi
  done < <(release_entries "$OUTSIDE_RELEASE_FILE")
}

# Entries of a file in the release file format, one "package|target version" per line.
release_entries() {
  local file="$1"

  jq -r '.[] | select(.packageName != null) | "\(.packageName | sub("^ibexa/"; ""))|\(.targetVersion // "")"' "$file"
}

# Packages of the release file, sorted, one per line.
release_packages() {
  printf '%s\n' "${!RELEASE_VERSIONS[@]}" | sort
}

# Reads name, version and type of the installed ibexa/* packages from Composer's installed.json.
load_installed_packages() {
  local installed_file="$BASE_DIR/vendor/composer/installed.json"
  local package_name=""
  local version=""
  local type=""

  INSTALLED_VERSIONS=()
  INSTALLED_TYPES=()
  if [[ ! -f "$installed_file" ]]; then
    echo "# Warning: $(short_path "$installed_file") not found; installed versions and metapackages are unknown" >&2
    return 0
  fi

  while IFS='|' read -r package_name version type; do
    INSTALLED_VERSIONS["$package_name"]="$version"
    INSTALLED_TYPES["$package_name"]="$type"
  done < <(jq -r '(if type == "array" then . else .packages end)[] | select((.name // "") | startswith("ibexa/")) | "\(.name)|\(.version // "")|\(.type // "library")"' "$installed_file")
}

# For example ibexa/elasticsearch, replaced by ibexa/elasticsearch8.
load_replaced_packages() {
  local composer_file=""
  local replaced_package=""

  for composer_file in "$BASE_DIR"/vendor/ibexa/*/composer.json; do
    while IFS= read -r replaced_package; do
      REPLACED_PACKAGES["$replaced_package"]="ibexa/$(basename "$(dirname "$composer_file")")"
    done < <(jq -r '.replace // {} | keys[] | select(startswith("ibexa/"))' "$composer_file" 2>/dev/null || true)
  done
}

load_project() {
  load_release_file
  load_outside_release_file
  load_installed_packages
  load_replaced_packages
}

# --- Packages ----------------------------------------------------------------

same_version() {
  local installed_version="${1#v}"
  local target_version="${2#v}"

  [[ -n "$installed_version" && "$installed_version" == "$target_version" ]]
}

is_repository_directory() {
  local package="$1"
  local directory=""

  for directory in "${REPOSITORY_DIRECTORIES[@]}"; do
    if [[ "$directory" == "$package" ]]; then
      return 0
    fi
  done

  return 1
}

# Says how a package of the release file is present in the project:
#   self         ibexa/i18n, the repository of these scripts
#   metapackage  installed, with no directory in vendor
#   replaced     not installed, another installed package replaces it
#   missing      not installed
#   installed    has a directory in vendor
package_state() {
  local package="$1"
  local package_name="ibexa/$package"

  if [[ "$package" == "i18n" ]]; then
    echo 'self'
  elif [[ "${INSTALLED_TYPES[$package_name]:-}" == "metapackage" ]]; then
    echo 'metapackage'
  elif [[ -d "$BASE_DIR/vendor/ibexa/$package" ]]; then
    echo 'installed'
  elif [[ -n "${REPLACED_PACKAGES[$package_name]:-}" ]]; then
    echo 'replaced'
  else
    echo 'missing'
  fi
}

translations_dir() {
  local package="$1"

  if [[ "$package" == "core" ]]; then
    printf '%s\n' "$BASE_DIR/vendor/ibexa/core/src/bundle/Core/Resources/translations"
  else
    printf '%s\n' "$BASE_DIR/vendor/ibexa/$package/src/bundle/Resources/translations"
  fi
}
