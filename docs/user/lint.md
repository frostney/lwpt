# Write and run Pascal lint rules

## Executive Summary

- Run `lwpt lint` from the project root. Add `--json` for the shared analysis report.
- Choose rules in `[lint]`. With no rules the command reports zero rules and succeeds.
- Each enabled rule sees all selected files. The owner of a finding sets its severity. An `error` fails the command.

The name `lint` is reserved for the built-in command, regardless of case.
Use a name such as `[check-style]` for a run task. LWPT ignores lint
configuration in installed dependencies and never loads their rules.

## Try a rule

Create `rules/style.rules` in the project.

```pascal
ruleset Style version 1 ast 1;

rule Name warning;
begin
  for f in files do
    if endsWith(f.name, '.pas') and contains(f.name, ' ') then
      report(f, 'Use a filename without spaces');
end;

rule WithStatement error;
begin
  for f in files do
    for n in f.nodes do
      if n.kind = 'with' then
        report(n, 'Name the record explicitly');
end;

end.
```

Add the following section to `lwpt.toml`.

```toml
[lint]
rulesets = ["rules/style.rules", "builtin:recommended"]
```

Run these commands from a project with a `src` directory.

```sh
lwpt lint
lwpt lint src/
lwpt lint 'src/**/*.pas' --json
```

Edit the ruleset and run the command again. LWPT loads it on each invocation.
The command requires no installation of a scripting runtime or compiler.
It reads files and emits diagnostics. It leaves the source, configuration,
lockfile and build outputs alone.

The optional `builtin:recommended` ruleset currently contains one warning,
`Recommended.QualifyDeleteFile`. It flags a direct `DeleteFile(...)` call.
Writing `SysUtils.DeleteFile(...)` makes the unit explicit when
[uses order](../contributor/code-style.md#uses-clauses) changes. This is a
syntactic check. If a project deliberately defines its own unqualified
function, disable the rule there.

## Select the inputs

`[analysis]` controls the shared [source scope](health.md#scope-and-configuration).
Package unit directories and exact build sources seed it. Include globs add
files, exclude globs remove them, and the deepest workspace owns a file.
Hidden directories and toolkit state stay outside the scope, including
redirected storage and its filesystem aliases. An unreadable directory
during discovery fails the run.

Without selectors, rules see that whole collection. A selector is a
project-root-relative file, recursive directory or LWPT glob. `*` and `?`
match within one component and `**` spans components. Quote globs to let
LWPT expand them. Every selector must match at least one eligible file,
including when zero rules are enabled. Overlapping selectors yield one
ordered, deduplicated collection. Absolute paths and traversal outside the
project fail. Linked inputs cannot supply source or rules. Selected
filenames and selectors must use UTF-8. Lint reports malformed paths as
escaped bytes and stops before emitting any findings. A literal backslash
in a Unix filename stays distinct from a directory separator.

Select the including module along with a code-bearing `.inc` fragment.
A fragment can start inside a declaration or expression. Without that
context LWPT cannot build its tree. An in-scope include can supply context
to a selected module without adding the include to `files`. Only selected
files own reportable locations. An include used more than once can
contribute syntax for each expansion. When the module names the fragment only
in an inactive branch, rules see the tokens and directives of the fragment and
no nodes.

## Set workspace policy

Paths are relative to the manifest declaring them. They must stay inside
that project. A workspace inherits the root rules and severities by default.
For example, a member can add its own ruleset, make filename issues fatal
and disable the recommendation.

```toml
[lint]
rulesets = ["rules/member.rules"]

[lint.severity]
"Style.Name" = "error"
"Recommended.QualifyDeleteFile" = "off"
```

Use `inherit = false` under `[lint]` to start the member with its own rulesets
only. An empty array on its own adds no local rules. Quote the whole
`"Ruleset.Rule"` key and preserve its declared spelling. Allowed values are
`info`, `warning`, `error` and `off`. An unknown ID or a duplicate ruleset in
the same effective policy is an error.

One inherited rule runs once. It sees the entire selected collection even
if some members opted out. A report is emitted only where the location's
owner enables that rule. Use `applies(f)` in an aggregate to count just the
files for which the rule is active.

## Work across files and directives

Put the following rules before the final `end.` in the first example.

```pascal
rule Inventory info;
var count: integer;
begin
  for f in files do
    if applies(f) then
      for n in f.nodes do
        if n.kind = 'unit' then count := count + 1;
  for f in files do
    if f.path = 'src/main.pas' then
      report(f, intToStr(count) + ' selected units');
end;

rule Resources warning;
begin
  for f in files do
    for d in f.directives do
      if (d.name = 'resource') or (d.name = 'r') then
        report(d, 'Review this resource dependency');
end;
```

The first rule reports at `src/main.pas` only when that file is selected.
The second sees original directives, including those inside inactive
conditional branches. No referenced resource is opened.

## Language version 1

A file starts with `ruleset ID version 1 ast 1;`, declares one or more
`rule ID severity;` blocks and finishes with `end.`. Each rule has optional
`var` declarations and a `begin … end;` body. Use ASCII identifiers of up
to 64 bytes. Keywords, variable names and properties ignore ASCII case.
Single-quoted strings use two consecutive quotes for a literal apostrophe.
Pascal comments are allowed. Ruleset compiler directives are rejected.

- `integer`, `string` and `boolean` variables start at zero, empty and false.
  Assign with `:=`. State belongs to this rule in this invocation.
- Use `if … then … else …`, nested blocks and `for x in collection do …`.
  Loop variables are read-only and scoped to the loop body.
- `report(location, message)` accepts a file, node or token and one
  nonempty line of up to 4,096 bytes. A missing location is a runtime error.
- Expressions support parentheses, `not`, `+`, `-`, `=`, `<>`, integer
  ordering, `and` and `or`, in that precedence order. Boolean operators
  short-circuit. `+` also joins two strings. Integer arithmetic is checked
  in the signed 32-bit range. Comparisons require matching scalar types.
- `length(x)` counts bytes or collection entries. `lowercase(s)`,
  `intToStr(i)`, `contains(text, part)`, `startsWith(text, prefix)`,
  `endsWith(text, suffix)` and `sameText(a, b)` provide conversions and
  comparisons. Text equality and substring checks are case-sensitive.
  Use `sameText` for ordinary Pascal names.

There are no user functions, unbounded loops, arbitrary calls, plugin imports,
network requests, environment access, file operations, processes or compiler
invocations. All branches are type checked before the first rule executes.

## AST version 1

`files` is the ordered collection. Lines and byte columns are one-based.
Every file, node and token has `file`, `kind`, `category`, `name`, `line`,
`column` and `exists`. A missing parent or neighbor has `exists = false`,
empty text and collections, and zero coordinates.

| Value | Properties |
| --- | --- |
| File | `name` is the basename. `path` is relative to the command root. `localPath` is relative to the owning manifest. `project` names that owner. `workspace` is true for a member. Iterate `nodes`, `tokens` and `directives`. |
| Token | `text` keeps the original spelling. `name` gives the lexical value, normalized for identifiers and directive names. `kind` is `identifier`, `keyword`, `number`, `string`, `symbol` or `directive`. `previous` and `next` link neighbors in the token stream. |
| Node | `parent` and `children` link syntax. `text` is the token at the source anchor. `name` gives a declared name, a primitive expression's value or a simple callee. `typeName` gives the parser's declared type name where available. |

The node categories are `module`, `section`, `declaration`, `type`,
`statement` and `expression`. Typical kinds include `unit`, `program`,
`interface`, `implementation`, `function`, `procedure`, `variable`,
`parameter`, `class`, `object`, `record`, `if`, `with`, `assign`, `call`,
`identifier`, `member` and `binary`. A category can also be its own
general kind. Use `category` to distinguish a unit’s `interface` section
from an interface type. Follow relationships for structure. Traversal order need
not put a parent before its condition.

Source begins in ObjFPC mode and honors mode directives. Of the compiler
options, only those that set where comments end count: with `-Mdelphi` in
`lwpt.cfg` or the flags of every compile, comments do not nest. The fixed syntax
profile defines `FPC`, `UNIX`, `LINUX`, `CPUX86_64`, `CPU64`,
`ENDIAN_LITTLE` and `FPC_FULLVERSION` at 30202. Only the active branch has
a syntax tree. Raw tokens cover all branches and omit ordinary comments
and whitespace. Modifier words such as `absolute`, `constref`, `inline` or
`on` can also be names, as in FPC. Includes resolve against the including
file, then its project's unit directories and `-Fi` directories, within the
analysis inventory. Symbol binding, type inference, assembler semantics and
all other compiler flags are outside
this model. Macro expansion and unsupported syntax fail explicitly. The syntax parser
comes with the FPC that built `lwpt`, so a build with a newer FPC accepts
more recent syntax, such as managed record operators.

## Run in CI and debug a failure

```sh
lwpt lint --json > lint.json
```

Exit 0 means no error findings. Warnings and information remain in the
report. Exit 1 covers error findings, bad configuration or selection,
unsupported versions, syntax and runtime failures, and exhausted resources.
The command uses the [shared analysis envelope](health.md#json-contract)
with command `lint`, payload version 1, `payload.rulesRun` and
`payload.findings`. A finding has `ruleset`, `rule`, `project`, `path`,
`line`, `column`, `severity` and `message`. The sort key is path, location,
ruleset, rule and message. On evaluation failure, read `diagnostics`.
There is no partial findings list. Errors during manifest loading or
source discovery go to standard error. The human display keeps each
finding on one line. Use JSON for the original path and message.

Start with a single file and run without `--json` to read the diagnostic.
Check the spelling of the rule ID, narrow the selected files, and include
the parent module for a fragment. For a missing finding, check the owning
workspace's policy and the active conditional branch. For repeated
aggregation, count once in the first loop and report in a second loop.

| Limit | Maximum |
| --- | --- |
| Inputs | 4,096 selected files, 2 MiB per source, 32 MiB total source |
| Include expansion | 16 levels, 8,192 opens, 32 MiB expanded |
| Syntax | 3,000,000 token and tree entries in use at one time, 60,000,000 built in one run (each file read and each 64 bytes of it count as one more), 192 nesting levels |
| Rulesets | 128 KiB and 16,384 parsed entries per file, 128 rules total |
| Evaluation | 128 slots per rule, depth 64, 50 million work units per rule and 800 million for all rules together |
| Text and findings | 64 KiB per generated string, 64 MiB of generated string bytes per rule and 1 GiB for all rules together, 64 MiB held in the variables of all rules, 1,000 findings |

The first syntax limit applies to one module with its includes, or to several
when a rule loops over files inside another loop. The size of the project does
not count, because `lwpt lint` releases the other files and builds them again
when a rule needs them. That takes time in a project with more than 3,000,000
entries, and the second limit ends a run that does it too often. To keep it to
one extra pass, loop over `files` once, directly in the body of the rule: all
rules share that loop. Reading the nodes of an include that many modules share opens all of
these modules.

The interpreter charges steps for each expression and statement, including
each loop body. Long comparisons consume additional steps. For `contains`
this includes the maximum number of bytes compared at all possible match
positions. Prefer direct equality for long strings when you can.

See [ADR-0067](../adr/0067-interpreted-lint-rules.md) for the reasons
behind these boundaries, [ADR-0087](../adr/0087-lint-releases-syntax.md) for the
syntax limit and [ADR-0088](../adr/0088-lint-budgets-each-rule.md) for the
budgets of rules.
