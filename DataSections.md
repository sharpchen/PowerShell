# PowerShell `data` Sections — Source Analysis and Empirical Verification

Analyzed against PowerShell/PowerShell checkout `c51a456ae`
(branch `llm-operator-precedence-analysis`). Runtime checks executed on the
installed PowerShell 7.6.2.

Source files used:

- `src/System.Management.Automation/engine/parser/Parser.cs` — `DataStatementRule` (grammar)
- `src/System.Management.Automation/engine/parser/SemanticChecks.cs` — `RestrictedLanguageChecker` (parse-time body validation, runtime gates)
- `src/System.Management.Automation/engine/parser/Compiler.cs` — `VisitDataStatement` (code generation)
- `src/System.Management.Automation/engine/parser/token.cs` — `TokenFlags.DisallowedInRestrictedMode` (operator set)
- `src/System.Management.Automation/engine/parser/ConstantValues.cs` — constant folding suppression inside data sections
- `src/System.Management.Automation/engine/parser/VariableAnalysis.cs` — how the data name participates in variable analysis
- `src/System.Management.Automation/engine/runtime/Operations/StringOps.cs`, `ArrayOps.cs` — runtime repetition caps
- `src/System.Management.Automation/engine/LanguagePrimitives.cs` — hashtable→object conversion guard
- `src/System.Management.Automation/resources/ParserStrings.resx` — error message resources

## Purpose

A `data` section isolates read-only data (typically translatable strings) from
script logic. The body is parsed by the normal parser but validated by a
restricted-language walker at parse time, and executes in
`PSLanguageMode.RestrictedLanguage`. The intended companion for localization is
`ConvertFrom-StringData` (body) and `Import-LocalizedData` (per-culture data
files).

## Grammar

`DataStatementRule` (`Parser.cs:5672-5767`):

```
data-statement:
    'data'  new-lines:opt  data-name  data-commands-allowed:opt  statement-block

data-name:
    simple-name                     # optional in practice; null -> no binding

data-commands-allowed:
    new-lines:opt  '-supportedcommand'  data-commands-list

data-commands-list:
    new-lines:opt  data-command
    data-commands-list  ','  new-lines:opt  data-command

data-command:
    command-name-expr               # GetSingleCommandArgument(CommandName)
```

- The keyword token is `TokenKind.Data` (`token.cs:1108`), matched
  case-insensitively.
- `-SupportedCommand` is the only recognized parameter; a misspelled parameter
  produces `InvalidParameterForDataSectionStatement` and error recovery
  continues reading command names.
- Newlines are skipped before the name, before the parameter, around each
  comma, and before each command name.
- The body is a normal statement block — the standard parser produces full
  PowerShell ASTs for it, and restrictions are applied afterwards by the
  checker, not by the grammar.

### The `data <name>` pattern

The name is a `simple-name`: exactly one identifier token scanned with
`WantSimpleName` (`Parser.cs:2167-2190`):

- **First character**: ASCII letter, `_`, or any Unicode letter
  (`char.IsLetter`, `CharTraits.cs:298-306`). **Follow characters** add digits
  (`CharTraits.cs:310-318`). A digit cannot start the name.
- **No** hyphen, dot, colon, `$`, or quotes are part of the name — those stop
  the identifier scan. If the name slot does not hold an identifier, the name
  is treated as absent (unnamed form) and the parser reports
  `MissingStatementBlockForDataSection` once the expected `{` is not found —
  except a leading dash, which reads as a parameter token: `data my-data { }`
  consumes `my` as the name and then fails with
  `InvalidParameterForDataSectionStatement` because `-data` is not
  `-SupportedCommand`.
- **Keywords are accepted as names** — `WantSimpleName` bypasses the keyword
  table (`tokenizer.cs:4438-4447`), so `data if { … }`, `data data { … }`,
  `data function { … }` all parse and bind.
- Binding is `SetVariable(VariablePath("local:" + name))`
  (`Compiler.cs:4723-4725`), case-insensitively. Shadowing writable automatics
  works (`data _ { 42 }; $_` → `42`); a name colliding with a read-only
  automatic (`$true`, `$false`, `$null`, `$PSCulture`, `$PSUICulture`, …)
  parses but throws `VariableNotWritable` when the section executes.
- Scope modifiers (`local:`, `global:`) are not part of the name pattern — the
  `local:` prefix is added by the compiler, not the script author.

## Parse-time validation

`SemanticChecks.VisitDataStatement` (`SemanticChecks.cs:483-491`) walks the
body with `RestrictedLanguageChecker`, passing the allowed-command list:

- `ConvertFrom-StringData` is always appended (`SemanticChecks.cs:474-481`);
- plus every `-SupportedCommand` name **if all are string constants**.

If any `-SupportedCommand` entry is a non-constant expression (e.g. a
variable), the parse-time walk receives `allowedCommands = null`, which makes
the checker **accept any command name at parse time**; the real check is
repeated at runtime after the expressions are evaluated (see below).

The checker is an allowlist walker (`SemanticChecks.cs:1807-2454`). Anything
it does not explicitly handle falls through to the `AstVisitor` default
(`DefaultVisit` → `Continue`, `PreOrderVisitor.cs:46`), so a node is accepted
as long as its children are accepted. That is why some constructs that carry
the `DisallowedInRestrictedMode` flag (notably the ternary) still pass — see
"Doc vs implementation" below.

### Accepted inside a data section body

| Construct | Notes |
|---|---|
| String/number literals, here-strings | any constant expression |
| `@(…)`, array literals `,`, hashtable literals `@{}` | keys and values checked recursively |
| `$(…)` and `@(...)` subexpressions | contents checked recursively |
| Expandable strings | nested expressions checked; only allowed variables usable |
| `if` / `elseif` / `else` | conditions and bodies checked recursively |
| Pipelines and pipeline chains (`&&`, `\|\|`) | each command checked |
| Arithmetic, comparison, logical, bitwise, shift operators | `+ - * / %`, `-eq -ne -lt -gt …`, `-and -or -xor -not !`, `-band -bor -bxor`, `-shl -shr`, `??` |
| Casts `[type]expr` | type must be a simple `TypeCode` type or array of one (`Empty, Object→rejected, DBNull, Boolean, Char, SByte, Byte, Int16…, UInt64, Single, Double, Decimal, DateTime, String`) |
| Comments | stripped by the tokenizer |
| `ConvertFrom-StringData` | default allowed command, case-insensitive |
| `-SupportedCommand`-listed commands | exact-text match against the listed spellings, case-insensitive; `& Cmdlet` also works since `GetCommandName()` still sees the constant; see the entry-grammar section below |
| Variables | exactly `$PSCulture`, `$PSUICulture`, `$true`, `$false`, `$null` (`s_defaultAllowedVariables`, `SemanticChecks.cs:2304-2305`) |

### Rejected inside a data section body

| Construct | ErrorId (`ParserStrings`) |
|---|---|
| Commands not in the allowed list, including module-qualified `Module\Cmdlet` spellings that were not listed under that exact spelling (the full string is compared, `ast.cs:6048-6052`) | `CmdletNotInAllowedListForDataSection` |
| `& $cmd` — dynamic invocation (`GetCommandName()` returns null + Ampersand) | `OperatorNotSupportedInDataSection` |
| Assignments (`=`, `+=`, …) — **all of them** (`SemanticChecks.cs:2132-2140`) | `AssignmentStatementNotSupportedInDataSection` |
| Any variable outside the five allowed ones, incl. `${scope:var}` | `VariableReferenceNotSupportedInDataSection` |
| Member access `.` and static `::` (both are `MemberExpressionAst`) | `PropertyReferenceNotSupportedInDataSection` |
| Method calls | `MethodCallNotSupportedInDataSection` |
| Index expressions `$x[0]` ("could turn into function calls") | `ArrayReferenceNotSupportedInDataSection` |
| Script blocks `{ … }` | `ScriptBlockNotSupportedInDataSection` |
| `foreach` / `for` / `while` / `do` / `switch` / `try` / `trap` / `function` / nested `data` | `ForeachStatement…`, `ForWhileStatement…`, `DoWhileStatement…`, `SwitchStatement…`, `TryStatement…`, `TrapStatement…`, `FunctionDeclaration…`, `DataSectionStatementNotSupportedInDataSection` |
| `break`, `continue`, `return`, `exit`, `throw` | `FlowControlStatementNotSupportedInDataSection` |
| `parallel` / `sequence` keyword blocks | `ParallelAndSequenceBlockNotSupportedInDataSection` |
| Dot-sourcing | `DotSourcingNotSupportedInDataSection` |
| Redirections `>`, `>>`, `2>&1`, … | `RedirectionNotSupportedInDataSection` |
| Casts to object-code types (`[hashtable]`, `[pscustomobject]`, `[object]`) | `TypeNotAllowedInDataSection` |
| Attributes / attributed expressions | `AttributeNotSupportedInDataSection` |
| Operators flagged `DisallowedInRestrictedMode` in `token.cs`: `++`, `--` (prefix/postfix), `..`, `::`, `.`, `-f`, `-join`, `-split` (all case variants), `-match`, `-notmatch`, `-replace` (all case variants), `-as`, `?:`-related `?` token, redirections, `?.` | `OperatorNotSupportedInDataSection` |

Note: the `?` of the ternary carries the flag, but the flag is only consulted
by `VisitUnaryExpression`/`VisitBinaryExpression`; there is no
`VisitTernaryExpression` override, so `$true ? "a" : "b"` **parses and
executes** inside a data section (verified).

## The `-SupportedCommand` entry grammar

`data-command: command-name-expr` (`Parser.cs:5684`) and
`command-name-expr: command-name | primary-expression`
(`Parser.cs:6458-6460`). Entries are read by
`GetSingleCommandArgument(CommandArgumentContext.CommandName)`
(`Parser.cs:5714`, `6266-6283`) with the tokenizer in command mode. Each entry
is therefore a bare command name **or** a primary expression — neither the
plain `command-name` pattern alone nor the ordinary `command-argument`
pattern. Two differences from the argument pattern matter:

- **Implicit concatenation is a tokenizer effect, expansion is not.** In plain
  command-name position the tokenizer merges adjacent bareword/quoted parts
  into one token, so `Get-"Date"` and `ConvertFrom-String"Data"` become a
  single *constant* `StringConstantExpressionAst`. But a bareword containing
  `$` is **not expanded** here: `Get-$x` becomes the literal constant
  `'Get-$x'` (`Parser.cs:6363-6373`, comment: "A command name w/o invocation
  operator is not expandable even if the token has expandable parts"). In
  command-argument position — and after `&` — expandable barewords do expand;
  the exact discriminator is `context != CommandArgumentContext.CommandName`
  (`Parser.cs:6365`).
- **Commas belong to the list, not to the entry.** `DataStatementRule`
  consumes the commas (`Parser.cs:5709-5741`) and `GetCommandArgument`
  returns after a single expression in name context (`Parser.cs:6406-6409`),
  so the list is strictly comma-separated: `Get-Date Get-UICulture` is *not*
  two entries and fails with `MissingStatementBlockForDataSection`; a
  trailing comma makes the parser read the body's `{ … }` as the next entry.
  `--%` verbatim handling is inert in name context.

Observed entry forms (all parse; AST observed on 7.6.2):

| Entry | AST | Behavior |
|---|---|---|
| `Get-Date` | `StringConstantExpressionAst` (BareWord) | constant → parse-time allowlist active |
| `"Get-Date"`, `'Get-Date'` | `StringConstantExpressionAst` (Quoted) | constant |
| `Get-"Date"`, `ConvertFrom-String"Data"` | `StringConstantExpressionAst` (BareWord, merged) | tokenizer-level implicit concat → constant |
| `Get-$x` | `StringConstantExpressionAst` (BareWord), value `'Get-$x'` | bareword `$` not expanded — a *different* command name |
| `"Get-$n"` | `ExpandableStringExpressionAst` | non-constant → allowlist deferred to runtime |
| `$x`, `@ht` | `VariableExpressionAst` | `@ht` loses the `@` and becomes variable `ht`; non-constant |
| `$(…)`, `(…)`, `@(…)` | `SubExpressionAst` / `ParenExpressionAst` / `ArrayExpressionAst` | non-constant |
| `@{…}`, `{ … }` | `HashtableAst` / `ScriptBlockExpressionAst` | non-constant |
| `123` | `ConstantExpressionAst` | non-constant |
| `Module\Name` | `StringConstantExpressionAst` (BareWord, full text) | constant; allowlist compares the full spelling |

Runtime consequences verified on 7.6.2:

- `Get-"Date"` entry + plain `Get-Date` in the body → executes (constant
  match, result 2000).
- `Get-$x` entry with `$x = "Date"` → **parse error**
  `CmdletNotInAllowedListForDataSection`: the entry is the constant
  `'Get-$x'`, and the body's `Get-Date` is not in that constant allowlist.
- `$x` and `"Get-$n"` entries → parse OK with any body (allowlist deferred),
  then the evaluated names gate execution.
- Number/scriptblock entries → parse OK, then runtime
  `CmdletNotInAllowedListForDataSection`.
- A `Module\Name` entry works when the body invokes the same qualified
  spelling; a plain name in the body only matches the auto-appended
  `ConvertFrom-StringData` entry.
- The parameter itself accepts unambiguous prefixes: `-S` is accepted for
  `-SupportedCommand` (`IsSpecificParameter`, `Parser.cs:550-555`) and
  executes.

## Compilation and runtime behavior

`Compiler.VisitDataStatement` (`Compiler.cs:4649-4728`) generates, conceptually:

```
try {
    oldLanguageMode = context.LanguageMode
    if (-SupportedCommand used)  CheckLanguageModeAtRuntime()   # ConstrainedLanguage gate
    if (non-constant SupportedCommand) ReRunRestrictedLanguageChecker(allowedCommands)
    context.LanguageMode = RestrictedLanguage
    EnsureUtilityModuleLoaded("Microsoft.PowerShell.Utility")   # so ConvertFrom-StringData resolves
    <execute body>
} finally {
    context.LanguageMode = oldLanguageMode
}
```

- **Named form**: `data <name> { … }` captures all body output and assigns it
  to a variable bound in the **local scope** (`VariablePath "local:" + name`,
  `Compiler.cs:4721-4725`). Single output → scalar; multiple outputs →
  `object[]`; empty body → `$null`. The statement itself emits nothing.
- **Unnamed form**: `data { … }` writes body output to the current output
  pipe.
- **ConstrainedLanguage gate**: with any `-SupportedCommand`, executing the
  section under `ConstrainedLanguage` throws
  `DataSectionAllowedCommandDisallowed` ("Cannot define data section.
  Definition of additional supported commands is not supported in this
  language mode."), even if the mode was switched to ConstrainedLanguage after
  compilation (`SemanticChecks.cs:1850-1872`). WDAC audit mode logs and
  continues instead of throwing. Sections without `-SupportedCommand` run
  normally under ConstrainedLanguage.
- **Runtime re-check for non-constant `-SupportedCommand`**: since the
  parse-time walk received `allowedCommands = null`, the evaluated names are
  re-checked at runtime by `CheckDataStatementAstAtRuntime`
  (`SemanticChecks.cs:1874-1883`) — an unlisted command is a `ParseException`
  thrown at execution, not at parse.
- **Language-mode restoration** happens in `finally`, so the mode survives
  even if the body throws.

### Runtime restrictions inherited from RestrictedLanguage

While the body executes, the runspace language mode is RestrictedLanguage, so
in addition to the parse-time checker:

- string repetition `s * n` is capped at 1024 result characters
  (`StringOps.cs:39-45`, `StringMultiplyToolongInDataSection`), and array
  repetition likewise (`ArrayOps.cs:75`, `ArrayMultiplyToolongInDataSection`);
- hashtable→object conversions (e.g. what `[pscustomobject]@{}` would need)
  are blocked outside FullLanguage (`LanguagePrimitives.cs:3981-4012`,
  `HashtableToObjectConversionNotSupportedInDataSection`) — although the
  `[pscustomobject]` cast is already a parse error;
- any attempt to compile *new* script text (e.g. from inside an allowed
  command) is restricted.

### Supporting details

- **No constant folding**: `IsConstantValueVisitor.IsConstant` treats any
  expression whose ancestor is a `DataStatementAst` as non-constant
  (`ConstantValues.cs:26-41`), so data-section expressions never participate
  in compile-time constant evaluation.
- **Variable analysis**: the data name is registered as an "unanalyzed"
  variable (`VariableAnalysis.cs:220-228`), which disables tuple-slot
  optimization for it (`Compiler.cs:4723-4725` falls back to
  `SetVariable` via the session state).
- **Completion**: command-name completion still visits data-section bodies
  (`CompletionCompleters.cs:6005-6013`).

## Documented behavior vs implementation

Source of documentation: `about_Data_Sections` (PowerShell-Docs,
`reference/7.6/Microsoft.PowerShell.Core/About/about_Data_Sections.md`).

| Documentation claim | Implementation reality |
|---|---|
| "All PowerShell operators, except `-match`" | Only a subset of operators is allowed; a whole flag-set (`DisallowedInRestrictedMode`) is rejected — `-match` family, `-replace`, `-join`, `-split`, `-as`, `-f`, `..`, `++`/`--`, member/static access, redirections. The doc's single exception understates this badly. |
| (no statement about ternary) | `?:` passes despite the `QuestionMark` flag — checker has no ternary visit |
| "variables that you define…" (implied) | No variable may be *assigned* inside the body at all; the `data <name>` form binds the output in the enclosing local scope |
| `-SupportedCommand <cmdlet-name>` | Any command-name *expression* is accepted (quoted names, comma lists, variables); non-constant entries defer the check to runtime |
| `ConvertFrom-StringData` permitted | Permitted and additionally auto-imported at runtime (`EnsureUtilityModuleLoaded`) |
| (not documented) | Repetition `*` capped at 1024 elements while the body runs |
| (not documented) | ConstrainedLanguage forbids `-SupportedCommand` entirely |
| (not documented) | `??`, `-shl/-shr`, `-band` family, simple casts, `$( )`/`@()` subexpressions, expandable strings with the five allowed variables all work |
| "The `$TextMsgs` variable isn't part of the `data` section" (for `$TextMsgs = data { … }`) | True for the unnamed form; the named form `data TextMsgs { … }` creates the variable itself — same result, different binding mechanism |

## Empirical verification

Test script: `Test-DataSections.ps1`.

```powershell
pwsh -NoProfile -File .\Test-DataSections.ps1 -ShowMatches
```

136 checks across five groups:

1. **parse-ok** (44): grammar forms, data-name forms (keywords, underscore,
   Unicode letters, newlines), literals, `if`, the five variables,
   operator allowlist, `-SupportedCommand` forms (quoted, comma list,
   variable, implicit concatenation, `-S` prefix, subexpression,
   scriptblock), ternary, pipeline chains.
2. **parse-error** (59): every restricted-language ErrorId above, malformed
   grammar (`InvalidParameterForDataSectionStatement`,
   `MissingValueForSupportedCommandInDataSectionStatement`,
   `MissingStatementBlockForDataSection`), illegal data-name forms
   (digit start, quoted, variable, scope modifier, dotted, second word,
   hyphenated), and the two
   `-SupportedCommand`/allowlist mismatches (literal `Get-$x` entry;
   qualified entry with plain body name).
3. **runtime** (24): binding semantics (scalar/array/`$null`/local scope,
   case-insensitivity, keyword/underscore names, `$_` shadowing),
   output-pipe behavior, computed values, `-SupportedCommand` execution
   including concatenation, prefix abbreviation, quoted-expandable, and
   module-qualified spellings.
4. **runtime-edge / runtime-error** (6): 1024 repetition cap boundary and
   non-constant `-SupportedCommand` runtime re-checks (variable and number
   entries), and the read-only `$true` name collision.
5. **isolated** (3): fresh-runspace `ConvertFrom-StringData` auto-import;
   ConstrainedLanguage with and without `-SupportedCommand`.

### Current results

```text
=== Data section checks: 136 passed, 0 mismatched ===
```

Run log: `datasection-run.txt`.

### Representative runtime evidence

| Test | Result | Conclusion |
|---|---|---|
| `@(data { "a"; "b" })` | `a,b` | unnamed section writes to the output pipe |
| `data d { "a" }` → `$d.GetType().Name` | `String` | single output binds as scalar |
| `data d { "a"; "b" }` → `@($d).Count` | `2` | multiple outputs bind as array |
| `function Probe { data d { "inner" }; $d }; $d = "outer"` | `inner`, `outer` | named form binds in local scope only |
| `data d { "a" * 1024 }` / `{ "a" * 1025 }` | runs / `StringMultiplyToolongInDataSection` | repetition cap is a runtime check, not a parse check |
| `$cmd = "Get-Date"; data -SupportedCommand $cmd { Get-Command }` | parse OK, runtime `CmdletNotInAllowedListForDataSection` | non-constant `-SupportedCommand` disables the parse-time command filter |
| `data if { 42 }; $if` | `42` | keywords are valid data names (`WantSimpleName` bypasses the keyword table) |
| `data _ { 42 }; $_` | `42` | writable automatics can be shadowed in local scope |
| `data true { 42 }; $true` | `VariableNotWritable` | read-only automatics parse as names but fail at runtime |
| CL mode + `data { "plain-ok" }` | runs | command-less sections are unrestricted under CL |
| CL mode + `data -SupportedCommand Get-Date { … }` | `DataSectionAllowedCommandDisallowed` | `-SupportedCommand` is dead under ConstrainedLanguage |
| fresh runspace, first statement `data { ConvertFrom-StringData "a=1" }` | hashtable | `EnsureUtilityModuleLoaded` pre-imports Microsoft.PowerShell.Utility |

## Source vs. empirical disagreements

None among the 106 checks — all parse/runtime expectations derived from the
source matched 7.6.2 behavior.

Two source-derived expectations had to be *corrected during analysis* before
they became predictions worth testing:

1. `& Get-Command` was predicted to raise `OperatorNotSupportedInDataSection`;
   actually the named-command allowlist check wins because
   `GetCommandName()` still returns the constant, so
   `CmdletNotInAllowedListForDataSection` is the real error. Only dynamic
   invocation (`& $cmd`) raises the operator error.
2. The ternary `?:` was predicted to raise `OperatorNotSupportedInDataSection`
   (its `?` token carries `DisallowedInRestrictedMode`); actually it parses
   and runs, because the checker's binary/unary visits never see it and no
   ternary visit exists. This is a checker coverage gap, not a documented
   behavior.
3. The first draft of this document claimed `-SupportedCommand` accepts "plain
   unqualified names only". Actually the allowlist compares the *full* command
   spelling, so module-qualified entries work when the body uses the same
   qualified spelling, and entries may be any `command-name-expr` (variables,
   expandable strings, subexpressions, even scriptblocks) — non-constant ones
   merely defer the check to runtime. See the entry-grammar section.

One tooling nuance found while writing the harness (matches the operator
precedence analysis in this repo): inside method-call *arguments*, `,`
separates arguments, so `"...{2}" -f $a, $b, $c` as a bare method argument
formats with only one value; parenthesize the `-f` expression or use it in
expression position.
