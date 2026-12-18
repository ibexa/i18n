# Synchronizing source strings

This repository holds the English source files of every Ibexa package, one directory per package. Crowdin reads them from here. Three scripts bring them up to date, one per step:

| Step | Script | What it does | Changes |
|---|---|---|---|
| 1 | `bin/install-release-packages.sh` | Installs every package of the release file in a project, at its target version. | `composer.json`, `composer.lock` and `vendor` of the project |
| 2 | `bin/check-translation-extraction.sh` | Checks that the source files of the packages are up to date with the code. | nothing |
| 3 | `bin/synchronize-translations.sh` | Copies the source files of the packages into this repository and verifies the copy. | this repository |

The list of packages comes from a release file (`release.*.json`) and from `bin/packages-outside-release.json`, not from the scripts. A new package needs an entry in the release file, or in `bin/packages-outside-release.json` for a package with its own release process.

## Requirements

- `bash` 4.3 or newer
- `jq`
- a project with `ibexa/i18n` installed from Git, or a separate clone of this repository and `PROJECT_DIR`
- step 1: `composer`
- step 2: a project whose Symfony console starts (`php bin/console`), and `node` with the Node packages of `ibexa/translations` (see step 2)

## Release file

By default the scripts take the newest `bin/release.*.json`. The format is the one of `release.json` in `ibexa/release-maker`: a list of entries with `packageName` and `targetVersion`.

- For a released version, use `releases/<version>/release.json` from `ibexa/release-maker` and pass it with `RELEASE_FILE`.
- `bin/release.6.0.x-dev.json` covers 6.0 before its first release: the packages of `cohesivo-packages/lines/6.0.yaml` in `ibexa/release-maker`, all with the target version `6.0.x-dev`. Check it against that list before use and replace it with the real release file once 6.0 is released.

## Packages outside the release file

Some packages have their own release process, so no release file lists them, for example `ibexa/connector-ai-assistant`. The ones with source files are listed in `bin/packages-outside-release.json`, in the format of the release file. The scripts add them to the packages of the release file, at the version of this file. A package that the release file also lists keeps the version of the release file. `ibexa/admin-ui-assets` is on `dev-6.0-next`, the version `ibexa/cohesivo` requires, because its source file is only on the `6.0-next` branch.

## Common environment variables

Pass them in front of the command, on the same line.

| Variable | Default | Meaning |
|---|---|---|
| `PROJECT_DIR` | the project this repository is installed in | Project with the packages in `vendor/ibexa`. Set it to run a script from a separate clone of this repository. |
| `RELEASE_FILE` | newest `bin/release.*.json` | Release file with the list of packages. |
| `OUTSIDE_RELEASE_FILE` | `bin/packages-outside-release.json` | Packages with their own release process. |
| `VERBOSE` | `0` | `1`: print the progress. |

All three scripts skip `ibexa/i18n` and the packages replaced by another package (Composer `replace`, for example `ibexa/elasticsearch` replaced by `ibexa/elasticsearch8`).

## Step 1: install the packages

No edition requires every package of a release, so a fresh project misses some of them, for example the connectors. Start from a project of the right version line (for example `ibexa/cohesivo`), install `ibexa/i18n` from Git, and run:

```bash
bash vendor/ibexa/i18n/bin/install-release-packages.sh
```

The script:

1. Moves the root `ibexa/*` requirements and the installed `ibexa/*` packages to the versions of the release file, in one `composer require -W`. It is skipped when every installed package is already on its version.
2. Runs `composer require` for every package that is missing or still on another version, one by one. This includes the metapackages.
3. Compares the project with the release file and prints what is missing or on another version.

It ends with exit code `0` only when every package of the release file is installed at its target version. A package that Composer cannot install is listed under `Failed packages`, with the path of the Composer log.

Only compare, change nothing:

```bash
CHECK_ONLY=1 bash vendor/ibexa/i18n/bin/install-release-packages.sh
```

| Variable | Default | Meaning |
|---|---|---|
| `CHECK_ONLY` | `0` | `1`: only compare the project with the release file. Composer is not called. |
| `INSTALL_MISSING_PACKAGES` | `1` | `0`: do not install the missing packages. |
| `UPDATE_EXISTING_PACKAGES` | `1` | `0`: do not move the installed packages to another version. |
| `INSTALL_DEV_VERSION` | `0` | `1`: use `DEFAULT_DEV_VERSION` instead of the version of the release file. The packages outside the release file keep their version. |
| `DEFAULT_DEV_VERSION` | `6.0.x-dev` | Version used with `INSTALL_DEV_VERSION=1`. |

Composer runs with `--no-scripts`. Clear the cache afterwards (`php bin/console cache:clear`), step 2 needs a console that starts.

## Step 2: check the source files against the code

The synchronization copies what a package has committed in its translation directory. It does not know whether these files match the strings in the code. This step checks it:

```bash
bash vendor/ibexa/i18n/bin/check-translation-extraction.sh
```

The script runs `jms:translation:extract en --config=<config> --dry-run` for every extraction config of the project and reads the result. A dry run compares the strings found in the code with the source files and writes nothing. It is the same comparison as the `TranslationTest` of a package. For every config whose output directory is in a package of the release file, the script reports the number of messages to add, changed and to remove, and lists them.

It ends with exit code `1` when the source files of a package are outdated or an extraction fails. Fix an outdated package in its own repository: run the extraction there, commit the result, update the package in the project, and run this step again.

| Variable | Default | Meaning |
|---|---|---|
| `CONSOLE` | `php bin/console` | Command of the Symfony console, run in the project. For example `php8.5 bin/console`. |

Summary:

| Line | Meaning |
|---|---|
| `Up-to-date extraction configs` | Configs with nothing to add, change or remove. |
| `Outdated source files` | Package and config with messages to add, changed or to remove. The messages are printed above the summary. |
| `Failed extraction configs` | Configs for which the command failed, with the path of its log. |
| `Packages with source files but no extraction config (not checked)` | Packages that have source files, but no config writes them. This step cannot check them. |
| `Packages with an extraction config but not in the release file (not checked)` | Installed packages that have an extraction config, but the release file does not list them. Check whether the release file misses a package. |

The console has to start with every package of the release file enabled. The extraction also loads the classes in `tests/` of the packages, so the project needs `ibexa/test-core` and `ibexa/test-rest` in `require-dev`. Without them the extraction of some packages fails with `Attempted to load class`. The extraction of TypeScript files runs a Node script of `ibexa/translations`, which needs `node` and the package `@typescript-eslint/typescript-estree`. Install the Node packages of `ibexa/translations` first (`yarn install` in `vendor/ibexa/translations`). Without them the extraction of every config with TypeScript files fails with `TypeScript translation extractor runtime is not available`. Bundles that need configuration to start (for example API keys of the connectors) can get placeholder values, the project does not have to serve requests.

## Step 3: synchronize

```bash
bash vendor/ibexa/i18n/bin/synchronize-translations.sh
```

The script:

1. Skips, without touching anything:
   - metapackages (Composer type `metapackage`, for example `ibexa/engage`),
   - packages that are not installed,
   - a package named like a directory of this repository (`ibexa/translations`, because `translations/` holds the translated files).
2. Finds the translation directory of a package:
   - `vendor/ibexa/<package>/src/bundle/Resources/translations`,
   - `vendor/ibexa/core/src/bundle/Core/Resources/translations` for `core`.
3. Replaces the files of `<package>/` in this repository with the `.xlf` and `.xliff` files of the package. A package with no source files leaves its directory untouched.
4. Normalizes the file names: `.xliff` becomes `.xlf` and the `.en` locale suffix is dropped (`forms.en.xliff` becomes `forms.xlf`).
5. Compares every source file with its copy byte by byte and looks for files that have no source file. Any difference ends the script with exit code `1`.
6. Prints a summary.

The script never calls Composer and never changes the project. It copies what is in `vendor/ibexa` at that moment, so run step 1 first. Packages on another version than the release file are listed in the summary, but they do not stop the script.

Only compare, for example before a commit:

```bash
VERIFY_ONLY=1 bash vendor/ibexa/i18n/bin/synchronize-translations.sh
```

Run it from a separate clone of this repository:

```bash
PROJECT_DIR=/path/to/project bash bin/synchronize-translations.sh
```

| Variable | Default | Meaning |
|---|---|---|
| `VERIFY_ONLY` | `0` | `1`: only compare the sources with this repository. Nothing is copied. |

Summary:

| Line | Meaning |
|---|---|
| `Copied translations` | Number of packages whose files were copied. |
| `Skipped metapackages`, `Skipped replaced packages` | Packages with no directory of their own in `vendor`. |
| `Skipped packages named like a directory of this repository` | `ibexa/translations`: its directory here would be `translations/`, which holds the translated files. |
| `Skipped, not installed` | Packages of the release file missing in `vendor`. Their directories are left untouched. |
| `Packages on another version than the release file` | Installed packages whose version is not the target version. Their files are copied anyway. |
| `Missing translations directory`, `Empty translations directory` | Packages with no source files. |
| `Directories whose package has no source files` | Directories of this repository that still have files, although the package has no source files. Check whether the package dropped its translations. |
| `Directories without a package in the release file` | Directories of this repository of a package that the release file does not have, for example a removed package. |

The script never removes a directory of this repository. Remove the directory of a dropped package by hand, together with its files in `translations/`.

## Tests

`bin/translation-scripts.test.sh` runs the three scripts against throwaway projects with a fake `composer` and a fake Symfony console. It needs `bash` and `jq` only:

```bash
bash bin/translation-scripts.test.sh
```

`bin/translations-common.sh` is the part shared by the three scripts. It is not run on its own.
