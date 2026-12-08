#!/usr/bin/env bash
# Synchronize translation sources from all packages to i18n
#
# Usage and details: bin/synchronize-translations.md
#
# Environment:
#   PROJECT_DIR               project with the packages in vendor/ibexa (default: the project this repository is installed in)
#   RELEASE_FILE              release JSON (default: newest bin/release.*.json)
#   VERIFY_ONLY               1/0, only compare the sources with i18n, change nothing (default 0)
#   INSTALL_MISSING_PACKAGES  1/0, run composer require for packages missing in vendor (default 0)
#   UPDATE_EXISTING_PACKAGES  1/0, run composer require for packages not at the release version (default 0)
#   INSTALL_DEV_VERSION       1/0, use DEFAULT_DEV_VERSION instead of the release version (default 0)
#   DEFAULT_DEV_VERSION       version used when INSTALL_DEV_VERSION=1 (default 6.0.x-dev)
#   VERBOSE                   1/0, print per-package progress (default 0)
set -euo pipefail
shopt -s nullglob

I18N_DIR="$(realpath "$(dirname "$(realpath "$0")")/..")"
BASE_DIR="$(realpath "${PROJECT_DIR:-$I18N_DIR/../../..}")"
RELEASE_FILE="${RELEASE_FILE:-}"
VERIFY_ONLY="${VERIFY_ONLY:-0}"
INSTALL_MISSING_PACKAGES="${INSTALL_MISSING_PACKAGES:-0}"
UPDATE_EXISTING_PACKAGES="${UPDATE_EXISTING_PACKAGES:-0}"
INSTALL_DEV_VERSION="${INSTALL_DEV_VERSION:-0}"
DEFAULT_DEV_VERSION="${DEFAULT_DEV_VERSION:-6.0.x-dev}"
VERBOSE="${VERBOSE:-0}"

if [[ "$VERIFY_ONLY" == "1" ]]; then
  INSTALL_MISSING_PACKAGES=0
  UPDATE_EXISTING_PACKAGES=0
fi

# Directories of this repository that are not a mirror of a package.
REPOSITORY_DIRECTORIES=(bin translations)
COMPOSER_REQUIRE_OPTIONS=(--no-interaction --no-progress --no-scripts -W)

# Release file: package (without the ibexa/ prefix) => target version.
declare -A RELEASE_VERSIONS=()
RELEASE_BASE_VERSION=""
# Composer's installed.json: package name => version and type.
declare -A INSTALLED_VERSIONS=()
declare -A INSTALLED_TYPES=()
# Package replaced by another one (composer "replace") => the replacing package.
declare -A REPLACED_PACKAGES=()
# Package => its translation directory, for the packages to compare with i18n.
declare -A VERIFY_SOURCES=()

# Lists for the summary.
COPIED_PACKAGES=()
INSTALLED_PACKAGES=()
UPDATED_PACKAGES=()
SKIPPED_METAPACKAGES=()
SKIPPED_REPLACED_PACKAGES=()
SKIPPED_REPOSITORY_DIRECTORIES=()
NOT_INSTALLED_PACKAGES=()
NOT_MATERIALIZED_PACKAGES=()
FAILED_PACKAGES=()
MISSING_TRANSLATION_DIRECTORIES=()
EMPTY_TRANSLATION_DIRECTORIES=()
SOURCELESS_DIRECTORIES=()
UNLISTED_DIRECTORIES=()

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

print_list() {
  local label="$1"
  local list_name="$2"
  local -n list="$list_name"

  echo "# ${label}: ${#list[@]}"
  if [[ "${#list[@]}" -gt 0 ]]; then
    echo "#   ${list[*]}"
  fi
}

print_summary() {
  echo '# Synchronization summary'
  echo "# Copied translations: ${#COPIED_PACKAGES[@]}"
  print_list 'Installed packages' INSTALLED_PACKAGES
  print_list 'Updated packages' UPDATED_PACKAGES
  print_list 'Skipped metapackages (no vendor dir expected)' SKIPPED_METAPACKAGES
  print_list 'Skipped replaced packages (translations come from the replacing package)' SKIPPED_REPLACED_PACKAGES
  print_list 'Skipped packages named like a directory of this repository' SKIPPED_REPOSITORY_DIRECTORIES
  print_list 'Skipped, not installed' NOT_INSTALLED_PACKAGES
  print_list 'Not materialized after require' NOT_MATERIALIZED_PACKAGES
  print_list 'Failed packages' FAILED_PACKAGES
  print_list 'Missing translations directory' MISSING_TRANSLATION_DIRECTORIES
  print_list 'Empty translations directory (i18n left untouched)' EMPTY_TRANSLATION_DIRECTORIES
  print_list 'Directories whose package has no source files (left untouched)' SOURCELESS_DIRECTORIES
  print_list 'Directories without a package in the release file (left untouched)' UNLISTED_DIRECTORIES
}

# --- Input: release file and installed packages -----------------------------

newest_release_file() {
  local release_files=("$I18N_DIR"/bin/release.*.json)

  if [[ "${#release_files[@]}" -gt 0 ]]; then
    printf '%s\n' "${release_files[@]}" | sort -V | tail -n1
  fi
}

check_requirements() {
  if ! command -v jq >/dev/null; then
    fail 'jq is required to read the release file'
  fi

  if [[ -z "$RELEASE_FILE" ]]; then
    RELEASE_FILE="$(newest_release_file)"
  fi
  if [[ ! -f "$RELEASE_FILE" ]]; then
    fail "release file not found: ${RELEASE_FILE:-bin/release.*.json}"
  fi

  if composer_is_needed && ! command -v composer >/dev/null; then
    fail 'composer not found; cannot install or update packages'
  fi
}

load_release_file() {
  local package=""
  local target_version=""
  local target_versions=()

  while IFS='|' read -r package target_version; do
    RELEASE_VERSIONS["$package"]="$target_version"
  done < <(jq -r '.[] | select(.packageName != null) | "\(.packageName | sub("^ibexa/"; ""))|\(.targetVersion // "")"' "$RELEASE_FILE")

  if [[ "${#RELEASE_VERSIONS[@]}" -eq 0 ]]; then
    fail "no packages in the release file: $RELEASE_FILE"
  fi

  mapfile -t target_versions < <(printf '%s\n' "${RELEASE_VERSIONS[@]}" | sed '/^$/d' | sort -u)
  if [[ "${#target_versions[@]}" -eq 1 ]]; then
    RELEASE_BASE_VERSION="${target_versions[0]}"
  fi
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

# --- Versions and paths -----------------------------------------------------

# Version a package should be installed at.
wanted_version() {
  local package="$1"

  if [[ "$INSTALL_DEV_VERSION" == "1" ]]; then
    printf '%s\n' "$DEFAULT_DEV_VERSION"
  else
    printf '%s\n' "${RELEASE_VERSIONS[$package]:-}"
  fi
}

same_version() {
  local installed_version="${1#v}"
  local target_version="${2#v}"

  [[ -n "$installed_version" && "$installed_version" == "$target_version" ]]
}

translations_dir() {
  local package="$1"

  if [[ "$package" == "core" ]]; then
    printf '%s\n' "$BASE_DIR/vendor/ibexa/core/src/bundle/Core/Resources/translations"
  else
    printf '%s\n' "$BASE_DIR/vendor/ibexa/$package/src/bundle/Resources/translations"
  fi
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

# Name of a source file in i18n: .xliff becomes .xlf and the English locale suffix is dropped.
normalized_name() {
  local name="$1"

  name="${name%.xliff}"
  name="${name%.xlf}"
  printf '%s.xlf\n' "${name%.en}"
}

# --- Composer (only with INSTALL_MISSING_PACKAGES=1 or UPDATE_EXISTING_PACKAGES=1) ---

composer_is_needed() {
  [[ "$INSTALL_MISSING_PACKAGES" == "1" || "$UPDATE_EXISTING_PACKAGES" == "1" ]]
}

composer_require() {
  local log_file=""
  local status=0

  log_verbose "# composer require $*"
  if [[ "$VERBOSE" == "1" ]]; then
    (cd "$BASE_DIR" && composer require "${COMPOSER_REQUIRE_OPTIONS[@]}" "$@") || status=$?
    return "$status"
  fi

  log_file="$(mktemp)"
  if (cd "$BASE_DIR" && composer require "${COMPOSER_REQUIRE_OPTIONS[@]}" "$@") >"$log_file" 2>&1; then
    rm -f "$log_file"
    return 0
  fi

  echo "# composer require $* failed, log: $log_file" >&2
  return 1
}

# Root ibexa/* requirements on a dev constraint that the release file does not have (for example a metapackage)
# block the resolver, so they go to the base version of the release first.
pin_unlisted_root_requirements() {
  local package_name=""
  local constraint=""
  local require_specs=()

  if [[ "$INSTALL_DEV_VERSION" == "1" || -z "$RELEASE_BASE_VERSION" ]]; then
    return 0
  fi

  while IFS='|' read -r package_name constraint; do
    if [[ -z "${RELEASE_VERSIONS[${package_name#ibexa/}]+set}" && "$constraint" == *dev* ]]; then
      require_specs+=("${package_name}:${RELEASE_BASE_VERSION}")
    fi
  done < <(jq -r '.require // {} | to_entries[] | select(.key | startswith("ibexa/")) | "\(.key)|\(.value)"' "$BASE_DIR/composer.json")

  if [[ "${#require_specs[@]}" -gt 0 ]] && ! composer_require "${require_specs[@]}"; then
    echo '# Pinning the root requirements failed (likely a partial update lock); continuing with the full alignment'
  fi
}

# Moves the root ibexa/* requirements and the installed ibexa/* packages to the versions of the release file.
align_root_requirements() {
  local package_name=""
  local package=""
  local require_specs=()
  local -A package_names=()

  while IFS= read -r package_name; do
    package_names["$package_name"]=1
  done < <(jq -r '.require // {} | keys[] | select(startswith("ibexa/"))' "$BASE_DIR/composer.json")
  for package_name in "${!INSTALLED_VERSIONS[@]}"; do
    package_names["$package_name"]=1
  done

  for package_name in "${!package_names[@]}"; do
    package="${package_name#ibexa/}"
    # ibexa/i18n is the repository this script writes into; never let composer move it.
    if [[ "$package" == "i18n" || -z "${RELEASE_VERSIONS[$package]:-}" ]]; then
      continue
    fi
    require_specs+=("${package_name}:$(wanted_version "$package")")
  done

  if [[ "${#require_specs[@]}" -gt 0 ]] && ! composer_require "${require_specs[@]}"; then
    fail 'aligning the root ibexa/* requirements with the release file failed'
  fi
}

update_project() {
  if [[ "$UPDATE_EXISTING_PACKAGES" != "1" || ! -f "$BASE_DIR/composer.json" ]]; then
    return 0
  fi

  pin_unlisted_root_requirements
  align_root_requirements
  load_installed_packages
}

# Installs a missing package or moves an installed one to the wanted version, when asked to.
# Returns non-zero when the package has no directory in vendor to copy from.
ensure_package_installed() {
  local package="$1"
  local package_name="ibexa/$package"
  local package_dir="$BASE_DIR/vendor/ibexa/$package"
  local installed_version="${INSTALLED_VERSIONS[$package_name]:-}"
  local version=""
  local require_spec="$package_name"

  version="$(wanted_version "$package")"
  if [[ -d "$package_dir" ]]; then
    if [[ "$UPDATE_EXISTING_PACKAGES" != "1" ]] || same_version "$installed_version" "$version"; then
      return 0
    fi
  elif [[ "$INSTALL_MISSING_PACKAGES" != "1" ]]; then
    report NOT_INSTALLED_PACKAGES "$package_name"
    return 1
  fi

  if [[ -n "$version" ]]; then
    require_spec="${package_name}:${version}"
  fi
  if ! composer_require "$require_spec"; then
    report FAILED_PACKAGES "$package_name"
    report NOT_INSTALLED_PACKAGES "$package_name"
    return 1
  fi

  load_installed_packages
  if [[ ! -d "$package_dir" ]]; then
    if [[ "${INSTALLED_TYPES[$package_name]:-}" == "metapackage" ]]; then
      report SKIPPED_METAPACKAGES "$package_name"
    else
      report NOT_MATERIALIZED_PACKAGES "$package_name"
      report NOT_INSTALLED_PACKAGES "$package_name"
    fi
    return 1
  fi

  if [[ -z "$installed_version" ]]; then
    report INSTALLED_PACKAGES "$package_name"
  else
    report UPDATED_PACKAGES "$package_name"
  fi
}

# --- Synchronization --------------------------------------------------------

# Replaces the files of a package in i18n with its source files.
copy_sources() {
  local package="$1"
  shift
  local source_files=("$@")
  local destination_dir="$I18N_DIR/$package"
  local destination_files=()

  mkdir -p "$destination_dir"
  destination_files=("$destination_dir"/*)
  if [[ "${#destination_files[@]}" -gt 0 ]]; then
    rm -f "${destination_files[@]}"
  fi

  log_verbose "# Copying ${#source_files[@]} file(s) of ibexa/${package}"
  cp "${source_files[@]}" "$destination_dir/"
  report COPIED_PACKAGES "ibexa/$package"
}

# A package with no source files keeps its files in i18n; the summary lists such a directory.
report_sourceless_directory() {
  local package="$1"
  local destination_files=("$I18N_DIR/$package"/*)

  if [[ "${#destination_files[@]}" -gt 0 ]]; then
    report SOURCELESS_DIRECTORIES "$package"
  fi
}

synchronize_package() {
  local package="$1"
  local package_name="ibexa/$package"
  local source_dir=""
  local source_files=()

  # ibexa/i18n is the repository this script writes into; it has no translations of its own.
  if [[ "$package" == "i18n" ]]; then
    return 0
  fi
  if is_repository_directory "$package"; then
    report SKIPPED_REPOSITORY_DIRECTORIES "$package_name"
    return 0
  fi
  if [[ "${INSTALLED_TYPES[$package_name]:-}" == "metapackage" ]]; then
    report SKIPPED_METAPACKAGES "$package_name"
    return 0
  fi
  # Requiring a replaced package would conflict with the replacing one.
  if [[ ! -d "$BASE_DIR/vendor/ibexa/$package" && -n "${REPLACED_PACKAGES[$package_name]:-}" ]]; then
    report SKIPPED_REPLACED_PACKAGES "$package_name"
    return 0
  fi
  if ! ensure_package_installed "$package"; then
    return 0
  fi

  source_dir="$(translations_dir "$package")"
  if [[ ! -d "$source_dir" ]]; then
    report MISSING_TRANSLATION_DIRECTORIES "$package_name"
    report_sourceless_directory "$package"
    return 0
  fi

  # An empty source must not wipe the existing i18n files.
  source_files=("$source_dir"/*.xlf "$source_dir"/*.xliff)
  if [[ "${#source_files[@]}" -eq 0 ]]; then
    report EMPTY_TRANSLATION_DIRECTORIES "$package_name"
    report_sourceless_directory "$package"
    return 0
  fi

  VERIFY_SOURCES["$package"]="$source_dir"
  if [[ "$VERIFY_ONLY" != "1" ]]; then
    copy_sources "$package" "${source_files[@]}"
  fi
}

normalize_file_names() {
  local file=""
  local name=""
  local normalized=""

  for file in "$I18N_DIR"/*/*.xlf "$I18N_DIR"/*/*.xliff; do
    if is_repository_directory "$(basename "$(dirname "$file")")"; then
      continue
    fi

    name="$(basename "$file")"
    normalized="$(normalized_name "$name")"
    if [[ "$name" != "$normalized" ]]; then
      mv -f "$file" "$(dirname "$file")/$normalized"
    fi
  done
}

# Lists the i18n directories of packages that the release file does not have, for example a removed package.
find_unlisted_directories() {
  local directory=""
  local package=""

  for directory in "$I18N_DIR"/*/; do
    package="$(basename "$directory")"
    if ! is_repository_directory "$package" && [[ -z "${RELEASE_VERSIONS[$package]+set}" ]]; then
      UNLISTED_DIRECTORIES+=("$package")
    fi
  done
}

# Compares every source file with its copy in i18n and looks for i18n files that have no source file.
# Returns non-zero when a file differs, is missing or has no source.
verify_translations() {
  local package=""
  local file=""
  local name=""
  local expected_names=""
  local checked=0
  local mismatched=0

  while IFS= read -r package; do
    expected_names=$'\n'
    for file in "${VERIFY_SOURCES[$package]}"/*.xlf "${VERIFY_SOURCES[$package]}"/*.xliff; do
      name="$(normalized_name "$(basename "$file")")"
      expected_names+="$name"$'\n'
      checked=$((checked + 1))
      if ! cmp -s "$file" "$I18N_DIR/$package/$name"; then
        mismatched=$((mismatched + 1))
        echo "# MISMATCH ibexa/${package}: $name (source differs from or is missing in i18n)"
      fi
    done

    for file in "$I18N_DIR/$package"/*; do
      name="$(basename "$file")"
      if [[ "$expected_names" != *$'\n'"$name"$'\n'* ]]; then
        mismatched=$((mismatched + 1))
        echo "# MISMATCH ibexa/${package}: $name (no source file in the package)"
      fi
    done
  done < <(printf '%s\n' "${!VERIFY_SOURCES[@]}" | sed '/^$/d' | sort)

  echo "# Verification: ${checked} file(s) compared, ${mismatched} mismatched"
  [[ "$mismatched" -eq 0 ]]
}

# --- Main -------------------------------------------------------------------

main() {
  local package=""
  local verified=1

  echo '# Translation synchronization'
  check_requirements
  load_release_file
  load_installed_packages
  load_replaced_packages
  update_project

  while IFS= read -r package; do
    synchronize_package "$package"
  done < <(printf '%s\n' "${!RELEASE_VERSIONS[@]}" | sort)

  if [[ "$VERIFY_ONLY" != "1" ]]; then
    normalize_file_names
  fi
  find_unlisted_directories
  verify_translations || verified=0
  print_summary

  if [[ "$verified" -eq 0 ]]; then
    fail 'translation synchronization finished with verification errors'
  fi
  if [[ "${#FAILED_PACKAGES[@]}" -gt 0 ]]; then
    fail 'translation synchronization finished with failed packages'
  fi

  echo 'Translation synchronization done !'
}

main "$@"
