# Synchronizing source strings

`bin/synchronize-translations.sh` copies the English source files of every Ibexa package into this repository, one directory per package. Crowdin reads them from here.

The list of packages comes from a release file (`release.*.json`), not from the script. A new package needs an entry in the release file only.

## Requirements

- `bash` 4.3 or newer
- `jq`
- `composer`, only when the script installs or updates packages
- a project with the packages installed in `vendor/ibexa`, with `ibexa/i18n` installed from Git

## What the script does

1. Reads the `ibexa/*` packages and their target versions from the release file.
2. Skips, without touching anything:
   - `ibexa/i18n`, the repository the script writes into,
   - metapackages (Composer type `metapackage`, for example `ibexa/engage`),
   - packages replaced by another package (Composer `replace`, for example `ibexa/elasticsearch` replaced by `ibexa/elasticsearch8`),
   - a package named like a directory of this repository (`ibexa/translations`, because `translations/` holds the translated files).
3. Optionally runs `composer require` for missing packages and for packages on another version than the release file (see `INSTALL_MISSING_PACKAGES` and `UPDATE_EXISTING_PACKAGES`). Both are off by default.
4. Finds the translation directory of a package:
   - `vendor/ibexa/<package>/src/bundle/Resources/translations`,
   - `vendor/ibexa/core/src/bundle/Core/Resources/translations` for `core`.
5. Replaces the files of `<package>/` in this repository with the `.xlf` and `.xliff` files of the package. A package with no source files leaves its directory untouched.
6. Normalizes the file names: `.xliff` becomes `.xlf` and the `.en` locale suffix is dropped (`forms.en.xliff` becomes `forms.xlf`).
7. Compares every source file with its copy byte by byte and looks for files that have no source file. Any difference ends the script with exit code `1`.
8. Prints a summary.

## Release file

By default the script takes the newest `bin/release.*.json`. The format is the one of `release.json` in `ibexa/release-maker`: a list of entries with `packageName` and `targetVersion`.

- For a released version, use `releases/<version>/release.json` from `ibexa/release-maker` and pass it with `RELEASE_FILE`.
- `bin/release.6.0.x-dev.json` is an example of the format. It covers 6.0 before its first release: the packages that have a `6.0` branch, all with the target version `6.0.x-dev`. It is put together by hand, so check it against the current list of packages before use and replace it with the real release file once 6.0 is released.

## Environment variables

Pass them in front of the command, on the same line.

| Variable | Default | Meaning |
|---|---|---|
| `PROJECT_DIR` | the project this repository is installed in | Project with the packages in `vendor/ibexa`. Set it to run the script from a separate clone of this repository. |
| `RELEASE_FILE` | newest `bin/release.*.json` | Release file with the list of packages. |
| `VERIFY_ONLY` | `0` | `1`: only compare the sources with this repository. Nothing is copied, installed or updated. |
| `INSTALL_MISSING_PACKAGES` | `0` | `1`: run `composer require` for packages missing in `vendor`. |
| `UPDATE_EXISTING_PACKAGES` | `0` | `1`: run `composer require` for installed packages on another version than the release file, and align the root `ibexa/*` requirements with it. |
| `INSTALL_DEV_VERSION` | `0` | `1`: use `DEFAULT_DEV_VERSION` instead of the version from the release file. |
| `DEFAULT_DEV_VERSION` | `6.0.x-dev` | Version used with `INSTALL_DEV_VERSION=1`. |
| `VERBOSE` | `0` | `1`: print the progress of every package. |

With `INSTALL_MISSING_PACKAGES=1` or `UPDATE_EXISTING_PACKAGES=1` the script changes `composer.json` and `composer.lock` of the project.

## Usage

Copy the source files from the project this repository is installed in:

```bash
bash vendor/ibexa/i18n/bin/synchronize-translations.sh
```

Use the release file of a released version:

```bash
RELEASE_FILE=release.json bash vendor/ibexa/i18n/bin/synchronize-translations.sh
```

Only compare, for example before a commit:

```bash
VERIFY_ONLY=1 bash vendor/ibexa/i18n/bin/synchronize-translations.sh
```

Run it from a separate clone of this repository:

```bash
PROJECT_DIR=/path/to/project bash bin/synchronize-translations.sh
```

## Setting up a project with all packages

No edition requires every package of a release, so a fresh project misses some of them, for example the connectors. The script can install them. Start from a project of the right version line (for example `ibexa/commerce`), install `ibexa/i18n` from Git, and let the script require every package of the release file at its target version:

```bash
INSTALL_MISSING_PACKAGES=1 UPDATE_EXISTING_PACKAGES=1 \
bash vendor/ibexa/i18n/bin/synchronize-translations.sh
```

`UPDATE_EXISTING_PACKAGES=1` first moves the root `ibexa/*` requirements of the project to the versions of the release file in one `composer require -W`, then requires the packages that are still on another version one by one. `INSTALL_MISSING_PACKAGES=1` requires the packages that are missing in `vendor`. Metapackages and replaced packages are skipped. A package that Composer cannot install is listed under `Failed packages`, with the path of the Composer log, and the script ends with exit code `1`.

When the project is already on the right versions and only some packages are missing, `INSTALL_MISSING_PACKAGES=1` alone is enough.

## Before the synchronization: check the versions of the packages

The script copies what is in `vendor/ibexa` at that moment. With the default settings it does not check the versions of the packages, and `Verification: ... 0 mismatched` only says that this repository matches `vendor`. Neither proves that the packages are on the versions of the release file.

For a released version, update the project first (`composer require ibexa/<edition>:<version> --no-update --no-scripts`, then `composer update -W --no-scripts`) and check that nothing is left on another version:

```bash
join <(jq -r '.[] | "\(.packageName) \(.targetVersion)"' "$RELEASE_FILE" | sort) \
     <(composer show 'ibexa/*' --format=json | jq -r '.installed[] | "\(.name) \(.version)"' | sort) \
  | awk '{v=$3; sub(/^v/, "", v); if (v != $2) print "DIFFERENT:", $0}'
```

No output means that every package of the release file is on its target version.

For 6.0 before its release, install the packages from Git and check that every checkout is on an up-to-date `6.0` branch.

## Summary

| Line | Meaning |
|---|---|
| `Copied translations` | Number of packages whose files were copied. |
| `Installed packages`, `Updated packages` | Packages changed by `composer require`. |
| `Skipped metapackages`, `Skipped replaced packages` | Packages with no directory of their own in `vendor`. |
| `Skipped packages named like a directory of this repository` | `ibexa/translations`: its directory here would be `translations/`, which holds the translated files. |
| `Skipped, not installed` | Packages of the release file missing in `vendor`. Their directories are left untouched. |
| `Missing translations directory`, `Empty translations directory` | Packages with no source files. |
| `Directories whose package has no source files` | Directories of this repository that still have files, although the package has no source files. Check whether the package dropped its translations. |
| `Directories without a package in the release file` | Directories of this repository of a package that the release file does not have, for example a removed package. |
| `Failed packages` | Packages for which `composer require` failed. The script ends with exit code `1`. |

The script never removes a directory of this repository. Remove the directory of a dropped package by hand, together with its files in `translations/`.

## Tests

`bin/synchronize-translations.test.sh` runs the script against throwaway projects with a fake `composer`. It needs `bash` and `jq` only:

```bash
bash bin/synchronize-translations.test.sh
```
