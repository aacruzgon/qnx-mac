# Project templates

The templates that `qnx-mac new <template> <name>` writes a project from. `libexec/qnx-mac/new-project.pl`
does the writing; `tests/new.sh` generates, builds and checks every template, and with `--target`
runs each one's tests on QNX.

Each directory with a `template.json` is a template. Its files are already a project, with three
placeholders in file names and contents, replaced literally:

| Placeholder | Becomes | For the name `temp-logger` |
| --- | --- | --- |
| `@name@` | the name as given: the directory, the programs, `/dev/<name>` | `temp-logger` |
| `@name_c@` | the name as a C identifier, `-` made `_` | `temp_logger` |
| `@NAME_C@` | the same in upper case: macros and header guards | `TEMP_LOGGER` |

`common/` holds what every project gets: `CMakePresets.json`, `cmake/qnx-mac.cmake` (which finds
qnx-mac's toolchain file) and `.gitignore`. A template's own file of the same path replaces it. A
file name starting with `dot-` is written with a `.` instead, so that `dot-gitignore` doesn't act on
this repository. `qnx-mac new` also writes `.qnx-mac-template` and `cmake/qnx-mac.local.cmake`.

`template.json`:

```json
{"version": 1, "order": 1, "description": "...", "programs": ["@name@"], "tests": ["@name@_test"]}
```

- `version`: raised when what the template writes changes in a way a user would care about; a
  project's `.qnx-mac-template` records it.
- `order`: where `qnx-mac new --list` shows it.
- `description`: what `--list` prints.
- `programs`: the programs it builds, the first being the one editors' debug configurations offer.
- `tests`: its CTest tests.
- `serves`: the device path its server takes, `/dev/@name@`, if it has one. `new` then refuses names
  that QNX's own drivers serve (`null`, `tty`, `ser3`...), since a new server of a path goes in front
  of the one that has it; the server itself also refuses a path that already exists.

Templates are written from QNX's documentation in this project's words: nothing is copied from the
SDP's headers or QNX's examples. Generated code compiles with `-Wall -Wextra` and no warnings, and
each template's test runs on QNX and fails when the thing it tests is broken.

The templates and what they generate are under the 0BSD license ([LICENSE](LICENSE)), so that a
project started from one can use any license.
