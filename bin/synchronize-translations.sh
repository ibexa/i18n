#!/usr/bin/env bash
# Synchronize translation sources from all packages to i18n
#
# Usage and details: bin/synchronize-translations.md
#
# Environment:
#   PROJECT_DIR               project with the packages in vendor/ibexa (default: the project this repository is installed in)
#   RELEASE_FILE              release JSON (default: newest bin/release.*.json)
#   UPDATE_EXISTING_PACKAGES  1/0, run composer require for packages not at the release version (default 0)
#   INSTALL_MISSING_PACKAGES  1/0, run composer require for packages missing in vendor (default 0)
#   INSTALL_DEV_VERSION       1/0, use DEFAULT_DEV_VERSION instead of the release version (default 0)
#   DEFAULT_DEV_VERSION       version used when INSTALL_DEV_VERSION=1 (default 6.0.x-dev)
#   VERBOSE                   1/0, print per-package progress (default 0)
#   VERIFY_ONLY               1/0, do not touch composer or i18n, only compare sources with i18n (default 0)
set -euo pipefail
shopt -s nullglob

echo '# Translation synchronization';
echo '# Mirror the translation files';

I18N_DIR="$(realpath "$(dirname "$(realpath "$0")")/..")"
BASE_DIR="$(realpath "${PROJECT_DIR:-$I18N_DIR/../../..}")"
DEFAULT_RELEASE_FILE="$I18N_DIR/bin/release.6.0.x-dev.json"
if compgen -G "$I18N_DIR/bin/release.*.json" >/dev/null; then
  DEFAULT_RELEASE_FILE="$(ls -1 "$I18N_DIR"/bin/release.*.json | sort -V | tail -n1)"
fi
RELEASE_FILE="${RELEASE_FILE:-$DEFAULT_RELEASE_FILE}"
INSTALL_MISSING_PACKAGES="${INSTALL_MISSING_PACKAGES:-0}"
UPDATE_EXISTING_PACKAGES="${UPDATE_EXISTING_PACKAGES:-0}"
INSTALL_DEV_VERSION="${INSTALL_DEV_VERSION:-0}"
DEFAULT_DEV_VERSION="${DEFAULT_DEV_VERSION:-6.0.x-dev}"
VERBOSE="${VERBOSE:-0}"
VERIFY_ONLY="${VERIFY_ONLY:-0}"

if [ "$VERIFY_ONLY" = "1" ]; then
  INSTALL_MISSING_PACKAGES=0
  UPDATE_EXISTING_PACKAGES=0
fi

MISSING_PACKAGES=()
INSTALLED_PACKAGES=()
UPDATED_PACKAGES=()
COPIED_PACKAGES=()
SKIPPED_METAPACKAGES=()
SKIPPED_REPLACED_PACKAGES=()
MISSING_TRANSLATION_DIRECTORIES=()
EMPTY_TRANSLATION_DIRECTORIES=()
NOT_MATERIALIZED_PACKAGES=()
FAILED_PACKAGES=()
UNLISTED_DIRECTORIES=()
SOURCELESS_DIRECTORIES=()
RESERVED_DIRECTORIES=()
VERIFY_FAILED=0

if ! command -v jq >/dev/null; then
  echo "Error: jq is required to read $RELEASE_FILE" >&2
  exit 1
fi

if [ ! -f "$RELEASE_FILE" ]; then
  echo "Error: Release file $RELEASE_FILE not found." >&2
  exit 1
fi

if [ "$UPDATE_EXISTING_PACKAGES" = "1" ] || [ "$INSTALL_MISSING_PACKAGES" = "1" ]; then
  if ! command -v composer >/dev/null; then
    echo "Error: composer not found; cannot install/update packages." >&2
    exit 1
  fi
fi

log_path() {
  local path="$1"
  path="${path#"$I18N_DIR"/}"
  printf '%s\n' "${path#"$BASE_DIR"/}"
}

log_verbose() {
  if [ "$VERBOSE" = "1" ]; then
    printf '%s\n' "$1"
  fi
}

record_unique() {
  local item="$1"
  shift
  local -n targetRef="$1"
  local existingItem=""

  for existingItem in "${targetRef[@]}"; do
    if [ "$existingItem" = "$item" ]; then
      return 0
    fi
  done

  targetRef+=("$item")
}

mark_installed() {
  record_unique "$1" INSTALLED_PACKAGES
}

mark_updated() {
  record_unique "$1" UPDATED_PACKAGES
}

mark_copied() {
  record_unique "$1" COPIED_PACKAGES
}

mark_skipped_metapackage() {
  record_unique "$1" SKIPPED_METAPACKAGES
}

mark_skipped_replaced() {
  record_unique "$1" SKIPPED_REPLACED_PACKAGES
}

mark_missing_translation_directory() {
  record_unique "$1" MISSING_TRANSLATION_DIRECTORIES
}

mark_empty_translation_directory() {
  record_unique "$1" EMPTY_TRANSLATION_DIRECTORIES
}

mark_not_materialized() {
  record_unique "$1" NOT_MATERIALIZED_PACKAGES
}

# An i18n directory with files whose package has no source files (any more).
mark_sourceless_directory() {
  local package="$1"
  local destinationDir="$2"
  local destinationFiles=()

  destinationFiles=("$destinationDir"*)
  if [ ${#destinationFiles[@]} -gt 0 ]; then
    record_unique "$package" SOURCELESS_DIRECTORIES
  fi
}

mark_failed() {
  record_unique "$1" FAILED_PACKAGES
}

# Reads name, version and type of the installed ibexa/* packages from Composer's installed.json.
load_installed_package_index() {
  local installedFile="$BASE_DIR/vendor/composer/installed.json"
  local installedPackage=""
  local installedVersion=""
  local installedType=""

  INSTALLED_IBEXA_PACKAGES=()
  INSTALLED_PACKAGE_VERSIONS=()
  INSTALLED_PACKAGE_TYPES=()
  if [ ! -f "$installedFile" ]; then
    echo "# Warning: $(log_path "$installedFile") not found; installed versions and metapackages are unknown" >&2
    return 0
  fi

  while IFS='|' read -r installedPackage installedVersion installedType; do
    INSTALLED_IBEXA_PACKAGES+=("$installedPackage")
    INSTALLED_PACKAGE_VERSIONS["$installedPackage"]="$installedVersion"
    INSTALLED_PACKAGE_TYPES["$installedPackage"]="$installedType"
  done < <(jq -r '(if type == "array" then . else .packages end)[] | select((.name // "") | startswith("ibexa/")) | "\(.name)|\(.version // "")|\(.type // "library")"' "$installedFile")
}

# Maps a package replaced by another one (composer "replace") to the directory of the replacing package,
# e.g. ibexa/elasticsearch -> vendor/ibexa/elasticsearch8.
build_replace_package_index() {
  local candidateDir=""
  local candidateComposerJson=""
  local replacedPackage=""

  for candidateDir in "$BASE_DIR"/vendor/ibexa/*; do
    [ -d "$candidateDir" ] || continue
    candidateComposerJson="$candidateDir/composer.json"
    [ -f "$candidateComposerJson" ] || continue

    while IFS= read -r replacedPackage; do
      [ -n "$replacedPackage" ] || continue
      REPLACED_PACKAGE_DIRS["$replacedPackage"]="$candidateDir"
    done < <(jq -r '.replace | keys[]? | select(test("^ibexa/"))' "$candidateComposerJson" 2>/dev/null || true)
  done
}

bootstrap_root_dev_constraints() {
  local requireEntry=""
  local requirePackage=""
  local requireConstraint=""
  local package=""
  local rootRequireEntries=()
  local metapackageBootstrapSpecs=()

  # Runs composer require, so it must never run unless updating existing packages was requested.
  if [ "$UPDATE_EXISTING_PACKAGES" != "1" ]; then
    return 0
  fi

  if [ "$INSTALL_DEV_VERSION" = "1" ] || [ -z "$RELEASE_BASE_VERSION" ] || [ ! -f "$BASE_DIR/composer.json" ]; then
    return 0
  fi

  mapfile -t rootRequireEntries < <(jq -r '.require | to_entries[] | "\(.key)|\(.value)"' "$BASE_DIR/composer.json")
  for requireEntry in "${rootRequireEntries[@]}"; do
    IFS='|' read -r requirePackage requireConstraint <<< "$requireEntry"
    if [[ ! "$requirePackage" =~ ^ibexa/ ]]; then
      continue
    fi
    package="${requirePackage#ibexa/}"
    if [ -n "${RELEASE_VERSIONS[$package]:-}" ]; then
      continue
    fi
    if [[ "$requireConstraint" != *dev* ]]; then
      continue
    fi
    metapackageBootstrapSpecs+=("${requirePackage}:${RELEASE_BASE_VERSION}")
  done

  if [ "${#metapackageBootstrapSpecs[@]}" -gt 0 ]; then
    log_verbose "# Bootstrapping root ibexa dev constraints to release ${RELEASE_BASE_VERSION}"
    if ! (cd "$BASE_DIR" && composer require --no-interaction --no-progress --no-scripts -W "${metapackageBootstrapSpecs[@]}"); then
      echo "# Bootstrap step failed (likely partial-update lock); continuing with full alignment step"
    fi
  fi
}

align_root_requirements() {
  local rootPackage=""
  local package=""
  local versionSpec=""
  local rootIbexaPackages=()
  local rootUpdateSpecs=()

  if [ "$UPDATE_EXISTING_PACKAGES" != "1" ] || [ ! -f "$BASE_DIR/composer.json" ]; then
    return 0
  fi

  mapfile -t rootIbexaPackages < <(jq -r '.require | keys[] | select(test("^ibexa/"))' "$BASE_DIR/composer.json")
  declare -A alignPackageSet=()
  for rootPackage in "${rootIbexaPackages[@]}"; do
    alignPackageSet["$rootPackage"]=1
  done
  for rootPackage in "${INSTALLED_IBEXA_PACKAGES[@]}"; do
    alignPackageSet["$rootPackage"]=1
  done

  for rootPackage in "${!alignPackageSet[@]}"; do
    package="${rootPackage#ibexa/}"
    versionSpec="${RELEASE_VERSIONS[$package]:-}"
    if [ -z "$versionSpec" ]; then
      continue
    fi
    # ibexa/i18n is the repository this script writes into; never let composer move it.
    if [ "$package" = "i18n" ]; then
      continue
    fi
    if [ "$INSTALL_DEV_VERSION" = "1" ]; then
      versionSpec="$DEFAULT_DEV_VERSION"
    fi
    rootUpdateSpecs+=("${rootPackage}:${versionSpec}")
  done

  if [ "${#rootUpdateSpecs[@]}" -gt 0 ]; then
    log_verbose "# Aligning root ibexa requirements with release via composer require -W"
    (cd "$BASE_DIR" && composer require --no-interaction --no-progress --no-scripts -W "${rootUpdateSpecs[@]}")
  fi
}

# Name of a source file in i18n: .xliff becomes .xlf and the English locale suffix is dropped.
normalized_name() {
  local name="$1"

  name="${name%.xliff}"
  name="${name%.xlf}"
  printf '%s.xlf\n' "${name%.en}"
}

normalize_translation_filenames() {
  local file=""
  local name=""
  local normalizedName=""

  log_verbose "# Fixing .xlf extensions and stripping the English locale suffix in $(log_path "$I18N_DIR")/*/*"
  for file in "$I18N_DIR"/*/*.xlf "$I18N_DIR"/*/*.xliff; do
    case "$file" in
      "$I18N_DIR"/bin/*|"$I18N_DIR"/translations/*) continue ;;
    esac
    name="$(basename "$file")"
    normalizedName="$(normalized_name "$name")"
    if [ "$name" != "$normalizedName" ]; then
      mv -f "$file" "$(dirname "$file")/$normalizedName"
    fi
  done
}

# Compares every source file with its counterpart in i18n (after the same filename normalization)
# and looks for i18n files that have no source file.
# Returns non-zero when any file differs, is missing or has no source.
verify_translations() {
  local package=""
  local sourcePath=""
  local sourceFile=""
  local name=""
  local destinationFile=""
  local expectedNames=""
  local checked=0
  local mismatched=0

  if [ "${#VERIFY_SOURCES[@]}" -eq 0 ]; then
    echo '# Verification: nothing to verify'
    return 0
  fi

  while IFS= read -r package; do
    sourcePath="${VERIFY_SOURCES[$package]}"
    expectedNames=$'\n'
    for sourceFile in "$sourcePath"/*.xlf "$sourcePath"/*.xliff; do
      [ -f "$sourceFile" ] || continue
      name="$(normalized_name "$(basename "$sourceFile")")"
      expectedNames+="$name"$'\n'
      destinationFile="$I18N_DIR/$package/$name"
      checked=$((checked + 1))
      if ! cmp -s "$sourceFile" "$destinationFile"; then
        mismatched=$((mismatched + 1))
        echo "# MISMATCH ibexa/${package}: $name (source differs from or is missing in i18n)"
      fi
    done
    for destinationFile in "$I18N_DIR/$package"/*; do
      name="$(basename "$destinationFile")"
      if [[ "$expectedNames" != *$'\n'"$name"$'\n'* ]]; then
        mismatched=$((mismatched + 1))
        echo "# MISMATCH ibexa/${package}: $name (no source file in the package)"
      fi
    done
  done < <(printf '%s\n' "${!VERIFY_SOURCES[@]}" | sort)

  echo "# Verification: ${checked} file(s) compared, ${mismatched} mismatched"
  [ "$mismatched" -eq 0 ]
}

print_list() {
  local label="$1"
  shift
  local -n listRef="$1"

  echo "# ${label}: ${#listRef[@]}"
  if [ "${#listRef[@]}" -gt 0 ]; then
    echo "#   ${listRef[*]}"
  fi
}

print_summary() {
  echo '# Synchronization summary'
  echo "# Copied translations: ${#COPIED_PACKAGES[@]}"
  print_list 'Installed packages' INSTALLED_PACKAGES
  print_list 'Updated packages' UPDATED_PACKAGES
  print_list 'Skipped metapackages (no vendor dir expected)' SKIPPED_METAPACKAGES
  print_list 'Skipped replaced packages (translations come from the replacing package)' SKIPPED_REPLACED_PACKAGES
  print_list 'Skipped, not installed' MISSING_PACKAGES
  print_list 'Missing translations directory' MISSING_TRANSLATION_DIRECTORIES
  print_list 'Empty translations directory (i18n left untouched)' EMPTY_TRANSLATION_DIRECTORIES
  print_list 'Not materialized after require' NOT_MATERIALIZED_PACKAGES
  print_list 'Failed packages' FAILED_PACKAGES
  print_list 'Directories whose package has no source files (left untouched)' SOURCELESS_DIRECTORIES
  print_list 'Directories without a package in the release file (left untouched)' UNLISTED_DIRECTORIES
  print_list 'Skipped packages named like a directory of this repository' RESERVED_DIRECTORIES
}

# Lists the i18n directories of packages that the release file does not have, for example a removed package.
find_unlisted_directories() {
  local directory=""
  local package=""

  for directory in "$I18N_DIR"/*/; do
    package="$(basename "$directory")"
    case "$package" in
      bin|translations) continue ;;
    esac
    if [ -z "${RELEASE_VERSIONS[$package]+set}" ]; then
      UNLISTED_DIRECTORIES+=("$package")
    fi
  done
}

cleanup_destination_dir() {
  local destinationDir="$1"
  local destinationDirLog="$2"
  local destinationFiles=()

  destinationFiles=("$destinationDir"*)
  if [ ${#destinationFiles[@]} -gt 0 ]; then
    log_verbose "# Removing ${#destinationFiles[@]} existing file(s) from ${destinationDirLog}"
    rm -f "${destinationFiles[@]}"
  fi
}

copy_package_translations() {
  local packageName="$1"
  local package="$2"
  local sourcePath="$3"
  local sourcePathLog="$4"
  local destinationDir="$5"
  local destinationDirLog="$6"
  local sourceFiles=()

  sourceFiles=("$sourcePath"/*.xlf "$sourcePath"/*.xliff)

  if [ ! -d "$destinationDir" ]; then
    mkdir "$destinationDir"
  fi

  log_verbose "# Processing ibexa/${package}"
  cleanup_destination_dir "$destinationDir" "$destinationDirLog"

  log_verbose "# Copying ${#sourceFiles[@]} file(s) from ${sourcePathLog} to ${destinationDirLog}"
  cp "${sourceFiles[@]}" "$destinationDir"
  mark_copied "$packageName"
  VERIFY_SOURCES["$package"]="$sourcePath"
}

run_composer_require() {
  local requireSpec="$1"
  local logFile

  if [ "$VERBOSE" = "1" ]; then
    (cd "$BASE_DIR" && composer require --no-interaction --no-progress --no-scripts -W "$requireSpec")
    return $?
  fi

  logFile="$(mktemp)"
  if (cd "$BASE_DIR" && composer require --no-interaction --no-progress --no-scripts -W "$requireSpec") >"$logFile" 2>&1; then
    rm -f "$logFile"
    return 0
  fi

  echo "# Failed to require ${requireSpec}"
  echo "# Composer log: $logFile"
  return 1
}

process_package() {
  local package="$1"
  local targetVersion="$2"
  local packageName="ibexa/${package}"
  local defaultPackageDir="$BASE_DIR/vendor/ibexa/$package"
  local packageDir=""
  local src_relative=""
  local sourcePath=""
  local destinationDir=""
  local sourcePathLog=""
  local packageDirLog=""
  local destinationDirLog=""
  local installedVersion=""
  local installedType=""
  local shouldRequire=0
  local versionSpec=""
  local requireSpec=""
  local installationState="updated"
  local sourceFiles=()

  # ibexa/i18n is the repository this script writes into; it has no translations of its own.
  if [ "$package" = "i18n" ]; then
    log_verbose "# Skipping ${packageName}: target repository"
    return 0
  fi

  # bin and translations are directories of this repository, not mirrors of a package.
  case "$package" in
    bin|translations)
      log_verbose "# Skipping ${packageName}: ${package}/ is a directory of this repository"
      record_unique "$packageName" RESERVED_DIRECTORIES
      return 0
      ;;
  esac

  packageDir="$(resolve_package_dir "$packageName" "$defaultPackageDir")"
  src_relative="$(translation_path "$(basename "$packageDir")")"
  sourcePath="$BASE_DIR/$src_relative"
  destinationDir="$I18N_DIR/$package/"
  sourcePathLog="$(log_path "$sourcePath")"
  packageDirLog="$(log_path "$packageDir")"
  destinationDirLog="$(log_path "$destinationDir")"
  installedVersion="${INSTALLED_PACKAGE_VERSIONS[$packageName]:-}"
  installedType="$(detect_installed_package_type "$packageName")"

  if [ "$installedType" = "metapackage" ]; then
    log_verbose "# Skipping ${packageName}: installed as metapackage"
    mark_skipped_metapackage "$packageName"
    return 0
  fi

  # Replaced by another package (composer "replace"): it has no translations of its own,
  # and requiring it would conflict with the replacing package.
  if [ ! -d "$defaultPackageDir" ] && [ "$packageDir" != "$defaultPackageDir" ]; then
    log_verbose "# Skipping ${packageName}: replaced by $(basename "$packageDir")"
    mark_skipped_replaced "$packageName"
    return 0
  fi

  if [ ! -d "$packageDir" ] && [ "$INSTALL_MISSING_PACKAGES" != "1" ]; then
    log_verbose "# Skipping ibexa/${package}: ${packageDirLog} is not a directory"
    MISSING_PACKAGES+=("$package")
    return 0
  fi

  if [ ! -d "$packageDir" ]; then
    shouldRequire=1
  elif [ "$UPDATE_EXISTING_PACKAGES" = "1" ]; then
    versionSpec="$targetVersion"
    if [ "$INSTALL_DEV_VERSION" = "1" ]; then
      versionSpec="$DEFAULT_DEV_VERSION"
    fi
    if ! version_matches_target "$installedVersion" "$versionSpec"; then
      shouldRequire=1
    fi
  fi

  if [ "$shouldRequire" = "1" ]; then
    requireSpec="$packageName"
    versionSpec="$targetVersion"
    if [ "$INSTALL_DEV_VERSION" = "1" ]; then
      versionSpec="$DEFAULT_DEV_VERSION"
    fi

    if [ -n "$versionSpec" ]; then
      requireSpec="${requireSpec}:${versionSpec}"
    fi

    log_verbose "# Ensuring package version via composer require ${requireSpec}"
    if [ -z "$installedVersion" ]; then
      installationState="installed"
    fi

    if ! run_composer_require "$requireSpec"; then
      mark_failed "$packageName"
      MISSING_PACKAGES+=("$package")
      return 0
    fi

    load_installed_package_index

    packageDir="$(resolve_package_dir "$packageName" "$defaultPackageDir")"
    src_relative="$(translation_path "$(basename "$packageDir")")"
    sourcePath="$BASE_DIR/$src_relative"
    sourcePathLog="$(log_path "$sourcePath")"
    packageDirLog="$(log_path "$packageDir")"

    if [ ! -d "$packageDir" ]; then
      installedType="$(detect_installed_package_type "$packageName")"
      if [ "$installedType" = "metapackage" ]; then
        log_verbose "# Skipping ${packageName}: installed as metapackage"
        mark_skipped_metapackage "$packageName"
      else
        echo "# Package not materialized in vendor after require: ${packageName}"
        mark_not_materialized "$packageName"
        MISSING_PACKAGES+=("$package")
      fi
      return 0
    fi

    if [ "$installationState" = "installed" ]; then
      mark_installed "$packageName"
    else
      mark_updated "$packageName"
    fi
  elif [ -n "$installedVersion" ]; then
    log_verbose "# Package already installed at $(normalize_version "$installedVersion"): ${packageName}"
  fi

  if [ ! -d "$sourcePath" ]; then
    log_verbose "# No translations directory for ibexa/${package}: ${sourcePathLog} (skipping copy)"
    mark_missing_translation_directory "$packageName"
    mark_sourceless_directory "$package" "$destinationDir"
    return 0
  fi

  sourceFiles=("$sourcePath"/*.xlf "$sourcePath"/*.xliff)
  if [ ${#sourceFiles[@]} -eq 0 ]; then
    log_verbose "# Skipping ibexa/${package}: no files in ${sourcePathLog} (i18n left untouched)"
    mark_empty_translation_directory "$packageName"
    mark_sourceless_directory "$package" "$destinationDir"
    return 0
  fi

  if [ "$VERIFY_ONLY" = "1" ]; then
    VERIFY_SOURCES["$package"]="$sourcePath"
    return 0
  fi

  copy_package_translations \
    "$packageName" \
    "$package" \
    "$sourcePath" \
    "$sourcePathLog" \
    "$destinationDir" \
    "$destinationDirLog"
}

resolve_package_dir() {
  local packageName="$1"
  local defaultDir="$2"

  if [ -d "$defaultDir" ]; then
    printf '%s\n' "$defaultDir"
    return 0
  fi

  if [ -n "${REPLACED_PACKAGE_DIRS[$packageName]:-}" ]; then
    printf '%s\n' "${REPLACED_PACKAGE_DIRS[$packageName]}"
    return 0
  fi

  printf '%s\n' "$defaultDir"
}

detect_installed_package_type() {
  local packageName="$1"

  printf '%s\n' "${INSTALLED_PACKAGE_TYPES[$packageName]:-}"
}

normalize_version() {
  local version="${1:-}"
  printf '%s\n' "${version#v}"
}

version_matches_target() {
  local installedVersion
  local targetVersion
  installedVersion="$(normalize_version "${1:-}")"
  targetVersion="$(normalize_version "${2:-}")"
  [ -n "$installedVersion" ] && [ -n "$targetVersion" ] && [ "$installedVersion" = "$targetVersion" ]
}

translation_path() {
  local package="$1"
  case "$package" in
    core)
      echo "vendor/ibexa/core/src/bundle/Core/Resources/translations"
      ;;
    *)
      echo "vendor/ibexa/${package}/src/bundle/Resources/translations"
      ;;
  esac
}

mapfile -t PACKAGE_ENTRIES < <(jq -r '.[] | select(.packageName != null) | "\(.packageName|sub("^ibexa/"; ""))|\(.targetVersion // "")"' "$RELEASE_FILE" | sort -u)
declare -A RELEASE_VERSIONS
declare -A INSTALLED_PACKAGE_VERSIONS
declare -A INSTALLED_PACKAGE_TYPES
declare -A REPLACED_PACKAGE_DIRS
declare -A VERIFY_SOURCES
mapfile -t RELEASE_TARGET_VERSIONS < <(jq -r '.[] | select(.targetVersion != null and .targetVersion != "") | .targetVersion' "$RELEASE_FILE" | sort -u)
RELEASE_BASE_VERSION=""
if [ "${#RELEASE_TARGET_VERSIONS[@]}" -eq 1 ]; then
  RELEASE_BASE_VERSION="${RELEASE_TARGET_VERSIONS[0]}"
fi
for entry in "${PACKAGE_ENTRIES[@]}"; do
  IFS='|' read -r package targetVersion <<< "$entry"
  RELEASE_VERSIONS["$package"]="$targetVersion"
done

load_installed_package_index
build_replace_package_index

bootstrap_root_dev_constraints
align_root_requirements

for entry in "${PACKAGE_ENTRIES[@]}"; do
  IFS='|' read -r package targetVersion <<< "$entry"
  process_package "$package" "$targetVersion"
done

if [ "$VERIFY_ONLY" != "1" ]; then
  normalize_translation_filenames
fi

find_unlisted_directories

if ! verify_translations; then
  VERIFY_FAILED=1
fi

print_summary

if [ "$VERIFY_FAILED" = "1" ]; then
  echo 'Translation synchronization finished with verification errors !' >&2
  exit 1
fi

if [ "${#FAILED_PACKAGES[@]}" -gt 0 ]; then
  echo 'Translation synchronization finished with failed packages !' >&2
  exit 1
fi

echo 'Translation synchronization done !';
