#!/usr/bin/env bash
# Step 3: synchronize the source files of all packages to i18n and verify the result
#
# Usage and details: bin/README.md
#
# Environment:
#   PROJECT_DIR   project with the packages in vendor/ibexa (default: the project this repository is installed in)
#   RELEASE_FILE  release JSON (default: newest bin/release.*.json)
#   OUTSIDE_RELEASE_FILE  packages with their own release process (default: bin/packages-outside-release.json)
#   VERIFY_ONLY   1/0, only compare the sources with i18n, change nothing (default 0)
#   VERBOSE       1/0, print per-package progress (default 0)
set -euo pipefail
shopt -s nullglob

# shellcheck source=bin/translations-common.sh
source "$(dirname "$(realpath "$0")")/translations-common.sh"

VERIFY_ONLY="${VERIFY_ONLY:-0}"

# Package => its translation directory, for the packages to compare with i18n.
declare -A VERIFY_SOURCES=()

# Lists for the summary.
COPIED_PACKAGES=()
SKIPPED_METAPACKAGES=()
SKIPPED_REPLACED_PACKAGES=()
SKIPPED_REPOSITORY_DIRECTORIES=()
NOT_INSTALLED_PACKAGES=()
DIFFERENT_VERSION_PACKAGES=()
MISSING_TRANSLATION_DIRECTORIES=()
EMPTY_TRANSLATION_DIRECTORIES=()
SOURCELESS_DIRECTORIES=()
UNLISTED_DIRECTORIES=()

print_summary() {
  echo '# Synchronization summary'
  echo "# Copied translations: ${#COPIED_PACKAGES[@]}"
  print_list 'Skipped metapackages (no vendor dir expected)' SKIPPED_METAPACKAGES
  print_list 'Skipped replaced packages (translations come from the replacing package)' SKIPPED_REPLACED_PACKAGES
  print_list 'Skipped packages named like a directory of this repository' SKIPPED_REPOSITORY_DIRECTORIES
  print_list 'Skipped, not installed' NOT_INSTALLED_PACKAGES
  print_detailed_list 'Packages on another version than the release file' DIFFERENT_VERSION_PACKAGES
  print_list 'Missing translations directory' MISSING_TRANSLATION_DIRECTORIES
  print_list 'Empty translations directory (i18n left untouched)' EMPTY_TRANSLATION_DIRECTORIES
  print_list 'Directories whose package has no source files (left untouched)' SOURCELESS_DIRECTORIES
  print_list 'Directories without a package in the release file (left untouched)' UNLISTED_DIRECTORIES
}

# Name of a source file in i18n: .xliff becomes .xlf and the English locale suffix is dropped.
normalized_name() {
  local name="$1"

  name="${name%.xliff}"
  name="${name%.xlf}"
  printf '%s.xlf\n' "${name%.en}"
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
  local target_version="${RELEASE_VERSIONS[$package]:-}"
  local installed_version="${INSTALLED_VERSIONS[$package_name]:-}"
  local source_dir=""
  local source_files=()

  if is_repository_directory "$package"; then
    report SKIPPED_REPOSITORY_DIRECTORIES "$package_name"
    return 0
  fi
  case "$(package_state "$package")" in
    self)
      return 0
      ;;
    metapackage)
      report SKIPPED_METAPACKAGES "$package_name"
      return 0
      ;;
    replaced)
      report SKIPPED_REPLACED_PACKAGES "$package_name"
      return 0
      ;;
    missing)
      report NOT_INSTALLED_PACKAGES "$package_name"
      return 0
      ;;
    *)
      if [[ -n "$target_version" && -n "$installed_version" ]] && ! same_version "$installed_version" "$target_version"; then
        report DIFFERENT_VERSION_PACKAGES "$package_name (installed: $installed_version, release file: $target_version)"
      fi
      ;;
  esac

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
  load_project

  while IFS= read -r package; do
    synchronize_package "$package"
  done < <(release_packages)

  if [[ "$VERIFY_ONLY" != "1" ]]; then
    normalize_file_names
  fi
  find_unlisted_directories
  verify_translations || verified=0
  print_summary

  if [[ "$verified" -eq 0 ]]; then
    fail 'translation synchronization finished with verification errors'
  fi

  echo 'Translation synchronization done !'
}

main "$@"
