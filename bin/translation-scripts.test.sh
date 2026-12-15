#!/usr/bin/env bash
# Tests of the translation scripts: install-release-packages.sh, check-translation-extraction.sh
# and synchronize-translations.sh. Usage: bash bin/translation-scripts.test.sh
#
# Every test builds a throwaway project with packages in vendor/ibexa and a copy of the scripts
# in vendor/ibexa/i18n/bin. Composer and the Symfony console are replaced with fake ones: composer logs
# its arguments and "installs" the required packages, the console answers the extraction dry run from
# the files of the test. Nothing outside the temporary directory is touched.
set -uo pipefail

SCRIPTS_DIR="$(dirname "$(realpath "$0")")"
SCRIPTS=(translations-common.sh install-release-packages.sh check-translation-extraction.sh synchronize-translations.sh)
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
  mkdir -p "$I18N/bin" "$PROJECT/vendor/composer" "$PROJECT/fake-bin" "$PROJECT/bin" "$PROJECT/extraction"
  copy_scripts "$I18N/bin"
  touch "$PROJECT/bin/console"
  echo '{"packages": []}' > "$PROJECT/vendor/composer/installed.json"
  echo '{"require": {}}' > "$PROJECT/composer.json"
  echo '[]' > "$I18N/bin/release.1.0.0.json"
  write_fake_composer
  write_fake_console
}

copy_scripts() {
  local directory="$1"
  local script=""

  for script in "${SCRIPTS[@]}"; do
    cp "$SCRIPTS_DIR/$script" "$directory/"
  done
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

# Stands in for "php bin/console jms:translation:extract": lists the configs that have a file in extraction/
# when asked for an unknown one, and prints the content of that file for a dry run of a known one.
# A config whose file starts with "FAIL" fails.
write_fake_console() {
  cat > "$PROJECT/fake-bin/php" <<'FAKE'
#!/usr/bin/env bash
echo "php $*" >> "$FAKE_PROJECT/console.log"
config=""
for argument in "$@"; do
  if [[ "$argument" == --config=* ]]; then
    config="${argument#--config=}"
  fi
done
if [[ ! -f "$FAKE_PROJECT/extraction/$config" ]]; then
  configs="$(ls "$FAKE_PROJECT/extraction" | paste -sd, | sed 's/,/, /g')"
  echo "  There has no extraction config with name \"$config\" been configured. Available configs: $configs  "
  exit 1
fi
if [[ "$(head -n1 "$FAKE_PROJECT/extraction/$config")" == FAIL* ]]; then
  echo 'Attempted to load class "Missing"'
  exit 255
fi
cat "$FAKE_PROJECT/extraction/$config"
FAKE
  chmod +x "$PROJECT/fake-bin/php"
}

# extraction_config <config> <package> <added> <changed> <deleted> [<output directory in the package>]
extraction_config() {
  local config="$1"
  local package="$2"
  local added="$3"
  local changed="$4"
  local deleted="$5"
  local directory="${6:-src/bundle/Resources/translations}"

  cat > "$PROJECT/extraction/$config" <<DRY_RUN
Extracting Translations for locale en
Output-Path: $PROJECT/vendor/ibexa/$package/src/bundle/DependencyInjection/../../../$directory
============================================================
Parsing file "$PROJECT/vendor/ibexa/$package/src/lib/Foo.php"
Added Messages: $added
$(if [[ "$added" -gt 0 ]]; then echo 'new.message-> New message'; fi)
Changed Messages: $changed
Deleted Messages: $deleted
DRY_RUN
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

# outside_release <package>:<version>...
outside_release() {
  local entry=""
  local entries='[]'

  for entry in "$@"; do
    entries="$(jq --arg name "ibexa/${entry%%:*}" --arg version "${entry#*:}" \
      '. + [{packageName: $name, targetVersion: $version}]' <<< "$entries")"
  done
  echo "$entries" > "$I18N/bin/packages-outside-release.json"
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

# run_script <script> [<VARIABLE>=<value>]...
run_script() {
  local script="$1"
  shift

  OUTPUT="$(env "$@" FAKE_PROJECT="$PROJECT" PATH="$PROJECT/fake-bin:$PATH" bash "$I18N/bin/$script" 2>&1)"
  STATUS=$?
}

run_install() {
  run_script install-release-packages.sh "$@"
}

run_extraction_check() {
  run_script check-translation-extraction.sh "$@"
}

run_synchronization() {
  run_script synchronize-translations.sh "$@"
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

assert_no_output() {
  local unexpected="$1"

  if [[ "$OUTPUT" == *"$unexpected"* ]]; then
    fail_test "output has \"$unexpected\". Output:"$'\n'"$OUTPUT"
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

# --- Tests: synchronize-translations.sh -------------------------------------

test_copies_and_renames_source_files() {
  release foo core
  source_file foo forms.en.xliff 'forms'
  source_file foo ibexa.entity.en.xlf 'entity'
  source_file foo notes.yaml 'not a translation file'
  source_file core validators.en.xlf 'validators'

  run_synchronization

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

  run_synchronization

  assert_status 0
  assert_no_i18n_file foo/removed_domain.xlf
}

test_package_without_source_files_keeps_its_directory() {
  release empty gone
  mkdir -p "$PROJECT/vendor/ibexa/empty/src/bundle/Resources/translations" "$PROJECT/vendor/ibexa/gone"
  i18n_file empty/forms.xlf 'kept'
  i18n_file gone/forms.xlf 'kept'

  run_synchronization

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

  run_synchronization

  assert_status 0
  assert_i18n_file translations/pl_PL/foo/forms.pl.xlf 'polish'
  assert_no_i18n_file translations/forms.xlf
  assert_summary 'Skipped packages named like a directory of this repository' ibexa/bin ibexa/translations
}

test_reports_directory_of_a_package_outside_the_release_file() {
  release foo
  source_file foo forms.en.xlf 'forms'
  i18n_file removed-package/forms.xlf 'kept'

  run_synchronization

  assert_status 0
  assert_i18n_file removed-package/forms.xlf 'kept'
  assert_summary 'Directories without a package in the release file (left untouched)' removed-package
}

test_skips_metapackages_replaced_and_missing_packages() {
  release edition-meta elasticsearch absent
  installed edition-meta v1.0.0 metapackage
  mkdir -p "$PROJECT/vendor/ibexa/elasticsearch8"
  echo '{"replace": {"ibexa/elasticsearch": "*"}}' > "$PROJECT/vendor/ibexa/elasticsearch8/composer.json"

  run_synchronization

  assert_status 0
  assert_summary 'Skipped metapackages (no vendor dir expected)' ibexa/edition-meta
  assert_summary 'Skipped replaced packages (translations come from the replacing package)' ibexa/elasticsearch
  assert_summary 'Skipped, not installed' ibexa/absent
  assert_composer_calls ''
}

test_lists_packages_on_another_version_than_the_release_file() {
  release foo:1.2.0 bar:1.2.0
  installed foo v1.1.0
  installed bar v1.2.0
  source_file foo forms.en.xlf 'forms'
  source_file bar forms.en.xlf 'forms'

  run_synchronization

  assert_status 0
  assert_summary 'Packages on another version than the release file' 'ibexa/foo (installed: v1.1.0, release file: 1.2.0)'
  assert_i18n_file foo/forms.xlf 'forms'
}

test_synchronizes_packages_outside_the_release_file() {
  release foo
  outside_release assistant:2.0.x-dev
  installed foo 1.0.0
  installed assistant 2.0.x-dev
  source_file foo forms.en.xlf 'foo forms'
  source_file assistant forms.en.xlf 'assistant forms'

  run_synchronization

  assert_status 0
  assert_i18n_file assistant/forms.xlf 'assistant forms'
  assert_output '# Copied translations: 2'
  assert_summary 'Packages on another version than the release file'
  assert_summary 'Directories without a package in the release file (left untouched)'
}

test_verify_only_reports_differences_and_changes_nothing() {
  release foo
  source_file foo forms.en.xlf 'new'
  source_file foo menu.en.xlf 'menu'
  i18n_file foo/forms.xlf 'old'
  i18n_file foo/removed_domain.xlf 'old'

  run_synchronization VERIFY_ONLY=1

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
  run_synchronization

  run_synchronization VERIFY_ONLY=1

  assert_status 0
  assert_output '# Verification: 1 file(s) compared, 0 mismatched'
}

test_takes_the_newest_release_file_by_default() {
  release foo
  echo '[{"packageName": "ibexa/bar", "targetVersion": "1.10.0"}]' > "$I18N/bin/release.1.10.0.json"
  echo '[{"packageName": "ibexa/baz", "targetVersion": "1.9.0"}]' > "$I18N/bin/release.1.9.0.json"
  source_file foo forms.en.xlf 'foo'
  source_file bar forms.en.xlf 'bar'
  source_file baz forms.en.xlf 'baz'

  run_synchronization

  assert_status 0
  assert_i18n_file bar/forms.xlf 'bar'
  assert_no_i18n_file foo/forms.xlf
  assert_no_i18n_file baz/forms.xlf
}

test_runs_from_a_separate_clone_with_project_dir() {
  local clone="$WORK_DIR/clone-$RANDOM"

  release foo
  source_file foo forms.en.xlf 'forms'
  mkdir -p "$clone/bin"
  copy_scripts "$clone/bin"
  cp "$I18N/bin/release.1.0.0.json" "$clone/bin/"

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

  run_synchronization

  assert_status 1
  assert_output 'Error: release file not found'
}

# --- Tests: install-release-packages.sh --------------------------------------

test_installs_missing_packages() {
  release foo:1.2.0 edition-meta:1.2.0

  run_install

  assert_status 0
  assert_composer_calls "composer require --no-interaction --no-progress --no-scripts -W ibexa/edition-meta:1.2.0
composer require --no-interaction --no-progress --no-scripts -W ibexa/foo:1.2.0"
  assert_summary 'Installed packages' ibexa/edition-meta ibexa/foo
  assert_summary 'Missing packages'
  assert_output 'The project matches the release file.'
}

test_updates_packages_on_another_version() {
  release foo:1.2.0 bar:1.2.0
  installed foo v1.1.0
  installed bar v1.2.0
  source_file foo messages.en.xlf 'ibexa/foo 1.1.0'
  source_file bar messages.en.xlf 'bar'
  echo '{"require": {"ibexa/edition-meta": "~1.2.x-dev", "symfony/console": "^7.0"}}' > "$PROJECT/composer.json"

  run_install

  assert_status 0
  assert_summary 'Updated packages' ibexa/foo
  assert_summary 'Packages on another version'
  if [[ "$(head -n1 "$PROJECT/composer.log")" != 'composer require --no-interaction --no-progress --no-scripts -W ibexa/edition-meta:1.2.0' ]]; then
    fail_test "the first composer call does not pin the unlisted root requirement: $(head -n1 "$PROJECT/composer.log")"
  fi
  if [[ "$(sed -n 2p "$PROJECT/composer.log")" != 'composer require --no-interaction --no-progress --no-scripts -W ibexa/bar:1.2.0 ibexa/foo:1.2.0' ]]; then
    fail_test "the second composer call does not align the installed packages: $(sed -n 2p "$PROJECT/composer.log")"
  fi
  if [[ "$(wc -l < "$PROJECT/composer.log")" -ne 2 ]]; then
    fail_test "composer was called more than twice:"$'\n'"$(cat "$PROJECT/composer.log")"
  fi
}

test_does_not_call_composer_when_the_project_matches() {
  release foo:1.2.0 edition-meta:1.2.0 elasticsearch:1.2.0 i18n:1.2.0
  installed foo v1.2.0
  installed edition-meta v1.2.0 metapackage
  source_file foo messages.en.xlf 'foo'
  mkdir -p "$PROJECT/vendor/ibexa/elasticsearch8"
  echo '{"replace": {"ibexa/elasticsearch": "*"}}' > "$PROJECT/vendor/ibexa/elasticsearch8/composer.json"

  run_install

  assert_status 0
  assert_composer_calls ''
  assert_summary 'Skipped replaced packages' 'ibexa/elasticsearch (replaced by ibexa/elasticsearch8)'
}

test_check_only_reports_differences_and_changes_nothing() {
  release foo:1.2.0 bar:1.2.0 absent:1.2.0
  installed foo v1.1.0
  installed bar v1.2.0
  source_file foo messages.en.xlf 'foo'
  source_file bar messages.en.xlf 'bar'

  run_install CHECK_ONLY=1

  assert_status 1
  assert_composer_calls ''
  assert_summary 'Missing packages' ibexa/absent
  assert_summary 'Packages on another version' 'ibexa/foo (installed: v1.1.0, wanted: 1.2.0)'
  assert_output 'Error: the project does not match the release file'
}

test_installs_only_missing_packages_when_updates_are_off() {
  release foo:1.2.0 bar:1.2.0
  installed foo v1.1.0
  source_file foo messages.en.xlf 'foo'

  run_install UPDATE_EXISTING_PACKAGES=0

  assert_status 1
  assert_composer_calls 'composer require --no-interaction --no-progress --no-scripts -W ibexa/bar:1.2.0'
  assert_summary 'Installed packages' ibexa/bar
  assert_summary 'Packages on another version' 'ibexa/foo (installed: v1.1.0, wanted: 1.2.0)'
}

test_reports_missing_packages_when_installing_is_off() {
  release foo:1.2.0

  run_install INSTALL_MISSING_PACKAGES=0

  assert_status 1
  assert_composer_calls ''
  assert_summary 'Missing packages' ibexa/foo
  assert_output 'Error: the project does not match the release file'
}

test_installs_the_dev_version_when_asked() {
  release foo:1.2.0

  run_install INSTALL_DEV_VERSION=1 DEFAULT_DEV_VERSION=1.2.x-dev

  assert_status 0
  assert_composer_calls 'composer require --no-interaction --no-progress --no-scripts -W ibexa/foo:1.2.x-dev'
}

test_installs_packages_outside_the_release_file_at_their_own_version() {
  release foo:1.2.0
  outside_release assistant:dev-next

  run_install INSTALL_DEV_VERSION=1 DEFAULT_DEV_VERSION=1.2.x-dev

  assert_status 0
  assert_composer_calls 'composer require --no-interaction --no-progress --no-scripts -W ibexa/assistant:dev-next
composer require --no-interaction --no-progress --no-scripts -W ibexa/foo:1.2.x-dev'
}

test_failed_require_fails_the_run() {
  release foo

  run_install COMPOSER_FAILS=1

  assert_status 1
  assert_summary 'Failed packages' ibexa/foo
  assert_summary 'Missing packages' ibexa/foo
  assert_output 'Error: composer could not install some packages'
}

test_install_never_writes_to_i18n() {
  release foo
  i18n_file foo/forms.xlf 'kept'

  run_install

  assert_status 0
  assert_i18n_file foo/forms.xlf 'kept'
  assert_no_i18n_file foo/messages.xlf
}

# --- Tests: check-translation-extraction.sh ----------------------------------

test_passes_when_every_config_is_up_to_date() {
  release foo core
  source_file foo forms.en.xlf 'forms'
  source_file core forms.en.xlf 'forms'
  extraction_config ibexa_foo foo 0 0 0
  extraction_config ibexa_core core 0 0 0 src/bundle/Core/Resources/translations

  run_extraction_check

  assert_status 0
  assert_output '# Up-to-date extraction configs: 2'
  assert_summary 'Outdated source files'
  assert_summary 'Packages with source files but no extraction config (not checked)'
  assert_output 'The source files are up to date.'
}

test_reports_outdated_source_files() {
  release foo bar
  source_file foo forms.en.xlf 'forms'
  source_file bar forms.en.xlf 'forms'
  extraction_config ibexa_foo foo 1 0 2
  extraction_config ibexa_bar bar 0 0 0

  run_extraction_check

  assert_status 1
  assert_output '# OUTDATED ibexa/foo (ibexa_foo), in vendor/ibexa/foo/src/bundle/Resources/translations:'
  assert_output '#   new.message-> New message'
  assert_summary 'Outdated source files' 'ibexa/foo (ibexa_foo): 1 to add, 0 changed, 2 to remove'
  assert_output '# Up-to-date extraction configs: 1'
  assert_no_output 'Parsing file'
  assert_output 'Error: some source files are outdated'
}

test_reports_a_failed_extraction() {
  release foo bar
  source_file foo forms.en.xlf 'forms'
  extraction_config ibexa_foo foo 0 0 0
  echo 'FAIL' > "$PROJECT/extraction/ibexa_bar"

  run_extraction_check

  assert_status 1
  assert_output '#   ibexa_bar (log: '
  assert_output '# Up-to-date extraction configs: 1'
  assert_output 'Error: the extraction failed for some configs'
}

test_lists_packages_with_source_files_but_no_extraction_config() {
  release foo bar second-directory no-sources edition-meta
  installed edition-meta v1.0.0 metapackage
  source_file foo forms.en.xlf 'forms'
  source_file bar forms.en.xlf 'forms'
  source_file second-directory forms.en.xlf 'forms'
  mkdir -p "$PROJECT/vendor/ibexa/no-sources"
  extraction_config ibexa_foo foo 0 0 0
  extraction_config ibexa_second second-directory 0 0 0 src/lib/Resources/translations

  run_extraction_check

  assert_status 0
  assert_summary 'Packages with source files but no extraction config (not checked)' ibexa/bar ibexa/second-directory
}

test_ignores_configs_outside_the_release_file() {
  release foo
  source_file foo forms.en.xlf 'forms'
  extraction_config ibexa_foo foo 0 0 0
  extraction_config ibexa_unlisted unlisted 3 0 0

  run_extraction_check

  assert_status 0
  assert_output '# Up-to-date extraction configs: 1'
  assert_summary 'Outdated source files'
  assert_summary 'Packages with an extraction config but not in the release file (not checked)' ibexa/unlisted
}

test_reports_source_files_with_only_removed_messages() {
  release foo
  source_file foo forms.en.xlf 'forms'
  extraction_config ibexa_foo foo 0 0 2

  run_extraction_check

  assert_status 1
  assert_summary 'Outdated source files' 'ibexa/foo (ibexa_foo): 0 to add, 0 changed, 2 to remove'
}

test_extraction_check_runs_dry_and_uses_the_given_console() {
  release foo
  source_file foo forms.en.xlf 'forms'
  extraction_config ibexa_foo foo 0 0 0
  mv "$PROJECT/fake-bin/php" "$PROJECT/fake-bin/php9"

  run_extraction_check CONSOLE='php9 bin/console'

  assert_status 0
  if grep -v -- '--dry-run' "$PROJECT/console.log" | grep -q .; then
    fail_test "a console call is not a dry run:"$'\n'"$(cat "$PROJECT/console.log")"
  fi
  if [[ "$(sed -n 2p "$PROJECT/console.log")" != 'php bin/console jms:translation:extract en --config=ibexa_foo --dry-run --verbose --no-ansi --no-interaction' ]]; then
    fail_test "unexpected console call: $(sed -n 2p "$PROJECT/console.log")"
  fi
}

test_fails_when_the_configs_cannot_be_listed() {
  release foo
  cat > "$PROJECT/fake-bin/php" <<'FAKE'
#!/usr/bin/env bash
echo 'The kernel could not boot'
exit 1
FAKE

  run_extraction_check

  assert_status 1
  assert_output 'The kernel could not boot'
  assert_output 'Error: could not read the list of the extraction configs'
}

test_fails_without_the_console() {
  release foo
  rm "$PROJECT/bin/console"

  run_extraction_check

  assert_status 1
  assert_output 'Error: Symfony console not found'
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
