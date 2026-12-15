#!/usr/bin/env bash
# Step 1: install every package of the release file in the project, at its target version
#
# Usage and details: bin/README.md
#
# Environment:
#   PROJECT_DIR               project to set up (default: the project this repository is installed in)
#   RELEASE_FILE              release JSON (default: newest bin/release.*.json)
#   OUTSIDE_RELEASE_FILE      packages with their own release process (default: bin/packages-outside-release.json)
#   CHECK_ONLY                1/0, only compare the project with the release file, change nothing (default 0)
#   INSTALL_MISSING_PACKAGES  1/0, run composer require for packages missing in the project (default 1)
#   UPDATE_EXISTING_PACKAGES  1/0, run composer require for packages not at the target version (default 1)
#   INSTALL_DEV_VERSION       1/0, use DEFAULT_DEV_VERSION instead of the version of the release file,
#                             except for the packages of OUTSIDE_RELEASE_FILE (default 0)
#   DEFAULT_DEV_VERSION       version used when INSTALL_DEV_VERSION=1 (default 6.0.x-dev)
#   VERBOSE                   1/0, print the output of composer (default 0)
set -euo pipefail
shopt -s nullglob

# shellcheck source=bin/translations-common.sh
source "$(dirname "$(realpath "$0")")/translations-common.sh"

CHECK_ONLY="${CHECK_ONLY:-0}"
INSTALL_MISSING_PACKAGES="${INSTALL_MISSING_PACKAGES:-1}"
UPDATE_EXISTING_PACKAGES="${UPDATE_EXISTING_PACKAGES:-1}"
INSTALL_DEV_VERSION="${INSTALL_DEV_VERSION:-0}"
DEFAULT_DEV_VERSION="${DEFAULT_DEV_VERSION:-6.0.x-dev}"

if [[ "$CHECK_ONLY" == "1" ]]; then
  INSTALL_MISSING_PACKAGES=0
  UPDATE_EXISTING_PACKAGES=0
fi

COMPOSER_REQUIRE_OPTIONS=(--no-interaction --no-progress --no-scripts -W)

# Lists for the summary.
INSTALLED_PACKAGES=()
UPDATED_PACKAGES=()
FAILED_PACKAGES=()
SKIPPED_REPLACED_PACKAGES=()
MISSING_PACKAGES=()
DIFFERENT_VERSION_PACKAGES=()

# Version a package should be installed at.
wanted_version() {
  local package="$1"

  if [[ "$INSTALL_DEV_VERSION" == "1" && -z "${OUTSIDE_RELEASE_PACKAGES[$package]:-}" ]]; then
    printf '%s\n' "$DEFAULT_DEV_VERSION"
  else
    printf '%s\n' "${RELEASE_VERSIONS[$package]:-}"
  fi
}

composer_is_needed() {
  [[ "$INSTALL_MISSING_PACKAGES" == "1" || "$UPDATE_EXISTING_PACKAGES" == "1" ]]
}

check_requirements() {
  if ! composer_is_needed; then
    return 0
  fi

  if ! command -v composer >/dev/null; then
    fail 'composer not found; cannot install or update packages'
  fi
  if [[ ! -f "$BASE_DIR/composer.json" ]]; then
    fail "no composer.json in the project: $BASE_DIR"
  fi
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

# Moves the root ibexa/* requirements and the installed ibexa/* packages to their wanted versions,
# in one composer call.
align_installed_packages() {
  local package_name=""
  local package=""
  local require_specs=()
  local outdated_packages=()
  local -A package_names=()

  while IFS= read -r package_name; do
    package_names["$package_name"]=1
  done < <(jq -r '.require // {} | keys[] | select(startswith("ibexa/"))' "$BASE_DIR/composer.json")
  for package_name in "${!INSTALLED_VERSIONS[@]}"; do
    package_names["$package_name"]=1
  done

  while IFS= read -r package_name; do
    package="${package_name#ibexa/}"
    # ibexa/i18n is the repository of this script; never let composer move it.
    if [[ "$package" == "i18n" || -z "${RELEASE_VERSIONS[$package]:-}" ]]; then
      continue
    fi
    require_specs+=("${package_name}:$(wanted_version "$package")")
    if ! same_version "${INSTALLED_VERSIONS[$package_name]:-}" "$(wanted_version "$package")"; then
      outdated_packages+=("$package_name")
    fi
  done < <(printf '%s\n' "${!package_names[@]}" | sed '/^$/d' | sort)

  if [[ "${#outdated_packages[@]}" -eq 0 ]]; then
    return 0
  fi

  pin_unlisted_root_requirements
  if ! composer_require "${require_specs[@]}"; then
    fail 'aligning the installed ibexa/* packages with the release file failed'
  fi
  load_installed_packages
  for package_name in "${outdated_packages[@]}"; do
    if same_version "${INSTALLED_VERSIONS[$package_name]:-}" "$(wanted_version "${package_name#ibexa/}")"; then
      report UPDATED_PACKAGES "$package_name"
    fi
  done
}

# Installs a missing package or moves an installed one to its wanted version, when asked to.
install_package() {
  local package="$1"
  local package_name="ibexa/$package"
  local installed_version="${INSTALLED_VERSIONS[$package_name]:-}"
  local version=""
  local require_spec="$package_name"
  local state=""

  state="$(package_state "$package")"
  version="$(wanted_version "$package")"
  case "$state" in
    self | replaced)
      return 0
      ;;
    missing)
      if [[ "$INSTALL_MISSING_PACKAGES" != "1" ]]; then
        return 0
      fi
      ;;
    *)
      if [[ "$UPDATE_EXISTING_PACKAGES" != "1" ]] || same_version "$installed_version" "$version"; then
        return 0
      fi
      ;;
  esac

  if [[ -n "$version" ]]; then
    require_spec="${package_name}:${version}"
  fi
  if ! composer_require "$require_spec"; then
    report FAILED_PACKAGES "$package_name"
    return 0
  fi

  load_installed_packages
  if [[ "$state" == "missing" ]]; then
    report INSTALLED_PACKAGES "$package_name"
  else
    report UPDATED_PACKAGES "$package_name"
  fi
}

# Compares the project with the release file, after the changes.
check_package() {
  local package="$1"
  local package_name="ibexa/$package"
  local installed_version="${INSTALLED_VERSIONS[$package_name]:-}"
  local version=""

  version="$(wanted_version "$package")"
  case "$(package_state "$package")" in
    self)
      return 0
      ;;
    replaced)
      report SKIPPED_REPLACED_PACKAGES "$package_name (replaced by ${REPLACED_PACKAGES[$package_name]})"
      ;;
    missing)
      report MISSING_PACKAGES "$package_name"
      ;;
    *)
      if [[ -n "$version" ]] && ! same_version "$installed_version" "$version"; then
        report DIFFERENT_VERSION_PACKAGES "$package_name (installed: ${installed_version:-unknown}, wanted: $version)"
      fi
      ;;
  esac
}

print_summary() {
  echo '# Installation summary'
  print_list 'Installed packages' INSTALLED_PACKAGES
  print_list 'Updated packages' UPDATED_PACKAGES
  print_detailed_list 'Skipped replaced packages' SKIPPED_REPLACED_PACKAGES
  print_list 'Failed packages' FAILED_PACKAGES
  print_list 'Missing packages' MISSING_PACKAGES
  print_detailed_list 'Packages on another version' DIFFERENT_VERSION_PACKAGES
}

main() {
  local package=""

  echo '# Installation of the packages of the release file'
  check_requirements
  load_project

  if [[ "$UPDATE_EXISTING_PACKAGES" == "1" ]]; then
    align_installed_packages
  fi
  if composer_is_needed; then
    while IFS= read -r package; do
      install_package "$package"
    done < <(release_packages)
    load_replaced_packages
  fi

  while IFS= read -r package; do
    check_package "$package"
  done < <(release_packages)
  print_summary

  if [[ "${#FAILED_PACKAGES[@]}" -gt 0 ]]; then
    fail 'composer could not install some packages'
  fi
  if [[ "${#MISSING_PACKAGES[@]}" -gt 0 || "${#DIFFERENT_VERSION_PACKAGES[@]}" -gt 0 ]]; then
    fail 'the project does not match the release file'
  fi

  echo 'The project matches the release file.'
}

main "$@"
