#!/usr/bin/env bash
# Tests of bin/synchronize-translations.sh. Usage: bash bin/synchronize-translations.test.sh
#
# Every test builds a throwaway project with packages in vendor/ibexa and a copy of the script
# in vendor/ibexa/i18n/bin. Composer is replaced with a fake one that logs its arguments and
# "installs" the required packages, so nothing outside the temporary directory is touched.
set -uo pipefail

SCRIPT="$(dirname "$(realpath "$0")")/synchronize-translations.sh"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

PROJECT=""
I18N=""
OUTPUT=""
STATUS=0
FAILURES=0
CURRENT_TEST=""

# --- Fixtures ---------------------------------------------------------------

new_project() {
  PROJECT="$WORK_DIR/project-$RANDOM$RANDOM"
  I18N="$PROJECT/vendor/ibexa/i18n"
  mkdir -p "$I18N/bin" "$PROJECT/vendor/composer" "$PROJECT/fake-bin"
  cp "$SCRIPT" "$I18N/bin/"
  echo '{"packages": []}' > "$PROJECT/vendor/composer/installed.json"
  echo '{"require": {}}' > "$PROJECT/composer.json"
  echo '[]' > "$I18N/bin/release.1.0.0.json"
  write_fake_composer
}

# Logs "composer <arguments>" and, for "require", adds every package to installed.json at the required
# version; a package gets a vendor directory with one source file unless its name ends with "-meta".
# COMPOSER_FAILS=1 makes it fail.
write_fake_composer() {
  cat > "$PROJECT/fake-bin/composer" <<'FAKE'
#!/usr/bin/env bash
echo "composer $*" >> "$FAKE_PROJECT/composer.log"
if [[ "${COMPOSER_FAILS:-0}" == "1" ]]; then
  exit 1
fi
for argument in "$@"; do
  if [[ "$argument" != ibexa/* ]]; then
    continue
  fi
  name="${argument%%:*}"
  version="${argument#*:}"
  type="ibexa-bundle"
  if [[ "$name" == *-meta ]]; then
    type="metapackage"
  else
    mkdir -p "$FAKE_PROJECT/vendor/$name/src/bundle/Resources/translations"
    echo "$name $version" > "$FAKE_PROJECT/vendor/$name/src/bundle/Resources/translations/messages.en.xlf"
  fi
  jq --arg name "$name" --arg version "$version" --arg type "$type" \
    '.packages |= (map(select(.name != $name)) + [{name: $name, version: $version, type: $type}])' \
    "$FAKE_PROJECT/vendor/composer/installed.json" > "$FAKE_PROJECT/installed.tmp"
  mv "$FAKE_PROJECT/installed.tmp" "$FAKE_PROJECT/vendor/composer/installed.json"
done
FAKE
  chmod +x "$PROJECT/fake-bin/composer"
}

# release <package>[:<version>]...
release() {
  local entry=""
  local entries='[]'

  for entry in "$@"; do
    entries="$(jq --arg name "ibexa/${entry%%:*}" --arg version "$(version_of "$entry")" \
      '. + [{packageName: $name, targetVersion: $version}]' <<< "$entries")"
  done
  echo "$entries" > "$I18N/bin/release.1.0.0.json"
}

version_of() {
  local entry="$1"

  if [[ "$entry" == *:* ]]; then
    echo "${entry#*:}"
  else
    echo '1.0.0'
  fi
}

# installed <package> <version> [<type>]
installed() {
  local package="$1"
  local version="$2"
  local type="${3:-ibexa-bundle}"

  jq --arg name "ibexa/$package" --arg version "$version" --arg type "$type" \
    '.packages += [{name: $name, version: $version, type: $type}]' \
    "$PROJECT/vendor/composer/installed.json" > "$PROJECT/installed.tmp"
  mv "$PROJECT/installed.tmp" "$PROJECT/vendor/composer/installed.json"
}

# source_file <package> <file name> <content>
source_file() {
  local package="$1"
  local name="$2"
  local content="$3"
  local directory="$PROJECT/vendor/ibexa/$package/src/bundle/Resources/translations"

  if [[ "$package" == "core" ]]; then
    directory="$PROJECT/vendor/ibexa/core/src/bundle/Core/Resources/translations"
  fi
  mkdir -p "$directory"
  echo "$content" > "$directory/$name"
}

# i18n_file <path in i18n> <content>
i18n_file() {
  local path="$1"
  local content="$2"

  mkdir -p "$(dirname "$I18N/$path")"
  echo "$content" > "$I18N/$path"
}

# run_script [<VARIABLE>=<value>]...
run_script() {
  OUTPUT="$(env "$@" FAKE_PROJECT="$PROJECT" PATH="$PROJECT/fake-bin:$PATH" bash "$I18N/bin/synchronize-translations.sh" 2>&1)"
  STATUS=$?
}

# --- Assertions -------------------------------------------------------------

fail_test() {
  local message="$1"

  FAILURES=$((FAILURES + 1))
  echo "FAIL $CURRENT_TEST: $message"
}

assert_status() {
  local expected="$1"

  if [[ "$STATUS" -ne "$expected" ]]; then
    fail_test "exit code $STATUS, expected $expected. Output:"$'\n'"$OUTPUT"
  fi
}

assert_output() {
  local expected="$1"

  if [[ "$OUTPUT" != *"$expected"* ]]; then
    fail_test "output has no \"$expected\". Output:"$'\n'"$OUTPUT"
  fi
}

# Checks the summary list with the given label: its items, or no items when none are given.
assert_summary() {
  local label="$1"
  shift
  local items="$*"
  local expected="# ${label}: $#"

  if [[ "$#" -gt 0 ]]; then
    expected+=$'\n'"#   $items"
  fi
  if [[ "$OUTPUT"$'\n' != *"$expected"$'\n'* ]] || { [[ "$#" -eq 0 ]] && [[ "$OUTPUT" == *"# ${label}: 0"$'\n'"#   "* ]]; }; then
    fail_test "summary \"$label\" is not [$items]. Output:"$'\n'"$OUTPUT"
  fi
}

assert_i18n_file() {
  local path="$1"
  local expected="$2"

  if [[ ! -f "$I18N/$path" ]]; then
    fail_test "i18n has no $path"
  elif [[ "$(cat "$I18N/$path")" != "$expected" ]]; then
    fail_test "i18n $path is \"$(cat "$I18N/$path")\", expected \"$expected\""
  fi
}

assert_no_i18n_file() {
  local path="$1"

  if [[ -e "$I18N/$path" ]]; then
    fail_test "i18n has $path"
  fi
}

assert_composer_calls() {
  local expected="$1"
  local actual=""

  if [[ -f "$PROJECT/composer.log" ]]; then
    actual="$(cat "$PROJECT/composer.log")"
  fi
  if [[ "$actual" != "$expected" ]]; then
    fail_test "composer calls are:"$'\n'"$actual"$'\n'"expected:"$'\n'"$expected"
  fi
}

# --- Tests ------------------------------------------------------------------

test_copies_and_renames_source_files() {
  release foo core
  source_file foo forms.en.xliff 'forms'
  source_file foo ibexa.entity.en.xlf 'entity'
  source_file foo notes.yaml 'not a translation file'
  source_file core validators.en.xlf 'validators'

  run_script

  assert_status 0
  assert_i18n_file foo/forms.xlf 'forms'
  assert_i18n_file foo/ibexa.entity.xlf 'entity'
  assert_i18n_file core/validators.xlf 'validators'
  assert_no_i18n_file foo/notes.yaml
  assert_output '# Copied translations: 2'
  assert_output '# Verification: 3 file(s) compared, 0 mismatched'
}

test_removes_files_the_package_no_longer_has() {
  release foo
  source_file foo forms.en.xlf 'forms'
  i18n_file foo/removed_domain.xlf 'old'

  run_script

  assert_status 0
  assert_no_i18n_file foo/removed_domain.xlf
}

test_package_without_source_files_keeps_its_directory() {
  release empty gone
  mkdir -p "$PROJECT/vendor/ibexa/empty/src/bundle/Resources/translations" "$PROJECT/vendor/ibexa/gone"
  i18n_file empty/forms.xlf 'kept'
  i18n_file gone/forms.xlf 'kept'

  run_script

  assert_status 0
  assert_i18n_file empty/forms.xlf 'kept'
  assert_i18n_file gone/forms.xlf 'kept'
  assert_summary 'Empty translations directory (i18n left untouched)' ibexa/empty
  assert_summary 'Missing translations directory' ibexa/gone
  assert_summary 'Directories whose package has no source files (left untouched)' empty gone
}

test_repository_directories_are_never_touched() {
  release translations bin i18n foo
  source_file translations forms.en.xlf 'must not be copied'
  source_file foo forms.en.xlf 'forms'
  i18n_file translations/pl_PL/foo/forms.pl.xlf 'polish'

  run_script

  assert_status 0
  assert_i18n_file translations/pl_PL/foo/forms.pl.xlf 'polish'
  assert_no_i18n_file translations/forms.xlf
  assert_summary 'Skipped packages named like a directory of this repository' ibexa/bin ibexa/translations
}

test_reports_directory_of_a_package_outside_the_release_file() {
  release foo
  source_file foo forms.en.xlf 'forms'
  i18n_file removed-package/forms.xlf 'kept'

  run_script

  assert_status 0
  assert_i18n_file removed-package/forms.xlf 'kept'
  assert_summary 'Directories without a package in the release file (left untouched)' removed-package
}

test_skips_metapackages_replaced_and_missing_packages() {
  release edition-meta elasticsearch absent
  installed edition-meta v1.0.0 metapackage
  mkdir -p "$PROJECT/vendor/ibexa/elasticsearch8"
  echo '{"replace": {"ibexa/elasticsearch": "*"}}' > "$PROJECT/vendor/ibexa/elasticsearch8/composer.json"

  run_script

  assert_status 0
  assert_summary 'Skipped metapackages (no vendor dir expected)' ibexa/edition-meta
  assert_summary 'Skipped replaced packages (translations come from the replacing package)' ibexa/elasticsearch
  assert_summary 'Skipped, not installed' ibexa/absent
  assert_composer_calls ''
}

test_verify_only_reports_differences_and_changes_nothing() {
  release foo
  source_file foo forms.en.xlf 'new'
  source_file foo menu.en.xlf 'menu'
  i18n_file foo/forms.xlf 'old'
  i18n_file foo/removed_domain.xlf 'old'

  run_script VERIFY_ONLY=1 INSTALL_MISSING_PACKAGES=1 UPDATE_EXISTING_PACKAGES=1

  assert_status 1
  assert_output '# MISMATCH ibexa/foo: forms.xlf (source differs from or is missing in i18n)'
  assert_output '# MISMATCH ibexa/foo: menu.xlf (source differs from or is missing in i18n)'
  assert_output '# MISMATCH ibexa/foo: removed_domain.xlf (no source file in the package)'
  assert_output '# Verification: 2 file(s) compared, 3 mismatched'
  assert_i18n_file foo/forms.xlf 'old'
  assert_i18n_file foo/removed_domain.xlf 'old'
  assert_composer_calls ''
}

test_verify_only_passes_after_a_synchronization() {
  release foo
  source_file foo forms.en.xliff 'forms'
  run_script

  run_script VERIFY_ONLY=1

  assert_status 0
  assert_output '# Verification: 1 file(s) compared, 0 mismatched'
}

test_installs_missing_packages_when_asked() {
  release foo:1.2.0 edition-meta:1.2.0

  run_script INSTALL_MISSING_PACKAGES=1

  assert_status 0
  assert_composer_calls "composer require --no-interaction --no-progress --no-scripts -W ibexa/edition-meta:1.2.0
composer require --no-interaction --no-progress --no-scripts -W ibexa/foo:1.2.0"
  assert_summary 'Installed packages' ibexa/foo
  assert_summary 'Skipped metapackages (no vendor dir expected)' ibexa/edition-meta
  assert_i18n_file foo/messages.xlf 'ibexa/foo 1.2.0'
}

test_updates_packages_on_another_version_when_asked() {
  release foo:1.2.0 bar:1.2.0
  installed foo v1.1.0
  installed bar v1.2.0
  source_file foo messages.en.xlf 'ibexa/foo 1.1.0'
  source_file bar messages.en.xlf 'bar'
  echo '{"require": {"ibexa/edition-meta": "~1.2.x-dev", "symfony/console": "^7.0"}}' > "$PROJECT/composer.json"

  run_script UPDATE_EXISTING_PACKAGES=1

  assert_status 0
  assert_output '# Updated packages: 0'
  assert_i18n_file foo/messages.xlf 'ibexa/foo 1.2.0'
  assert_i18n_file bar/messages.xlf 'ibexa/bar 1.2.0'
  if [[ "$(head -n1 "$PROJECT/composer.log")" != 'composer require --no-interaction --no-progress --no-scripts -W ibexa/edition-meta:1.2.0' ]]; then
    fail_test "the first composer call does not pin the unlisted root requirement: $(head -n1 "$PROJECT/composer.log")"
  fi
  if [[ "$(sed -n 2p "$PROJECT/composer.log" | tr ' ' '\n' | grep '^ibexa/' | sort | tr '\n' ' ')" != 'ibexa/bar:1.2.0 ibexa/foo:1.2.0 ' ]]; then
    fail_test "the second composer call does not align the installed packages: $(sed -n 2p "$PROJECT/composer.log")"
  fi
}

test_installs_the_dev_version_when_asked() {
  release foo:1.2.0

  run_script INSTALL_MISSING_PACKAGES=1 INSTALL_DEV_VERSION=1 DEFAULT_DEV_VERSION=1.2.x-dev

  assert_status 0
  assert_composer_calls 'composer require --no-interaction --no-progress --no-scripts -W ibexa/foo:1.2.x-dev'
}

test_failed_require_fails_the_run_and_keeps_i18n() {
  release foo
  i18n_file foo/forms.xlf 'kept'

  run_script INSTALL_MISSING_PACKAGES=1 COMPOSER_FAILS=1

  assert_status 1
  assert_summary 'Failed packages' ibexa/foo
  assert_i18n_file foo/forms.xlf 'kept'
}

test_takes_the_newest_release_file_by_default() {
  release foo
  echo '[{"packageName": "ibexa/bar", "targetVersion": "1.10.0"}]' > "$I18N/bin/release.1.10.0.json"
  source_file foo forms.en.xlf 'foo'
  source_file bar forms.en.xlf 'bar'

  run_script

  assert_status 0
  assert_i18n_file bar/forms.xlf 'bar'
  assert_no_i18n_file foo/forms.xlf
}

test_runs_from_a_separate_clone_with_project_dir() {
  local clone="$WORK_DIR/clone-$RANDOM"

  release foo
  source_file foo forms.en.xlf 'forms'
  mkdir -p "$clone/bin"
  cp "$SCRIPT" "$I18N/bin/release.1.0.0.json" "$clone/bin/"

  OUTPUT="$(PROJECT_DIR="$PROJECT" bash "$clone/bin/synchronize-translations.sh" 2>&1)"
  STATUS=$?

  assert_status 0
  assert_no_i18n_file foo/forms.xlf
  if [[ "$(cat "$clone/foo/forms.xlf" 2>/dev/null)" != 'forms' ]]; then
    fail_test 'the clone has no foo/forms.xlf'
  fi
}

test_fails_without_a_release_file() {
  rm "$I18N/bin/release.1.0.0.json"

  run_script

  assert_status 1
  assert_output 'Error: release file not found'
}

# --- Runner -----------------------------------------------------------------

for CURRENT_TEST in $(declare -F | awk '{print $3}' | grep '^test_'); do
  failures_before="$FAILURES"
  new_project
  "$CURRENT_TEST"
  if [[ "$FAILURES" -eq "$failures_before" ]]; then
    echo "ok   $CURRENT_TEST"
  fi
done

if [[ "$FAILURES" -gt 0 ]]; then
  echo "$FAILURES assertion(s) failed"
  exit 1
fi

echo 'All tests passed'
