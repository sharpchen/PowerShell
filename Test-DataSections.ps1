<#
.SYNOPSIS
    Empirically verifies PowerShell `data` section syntax rules against the
    parser and the runtime.

.DESCRIPTION
    Every expectation in this script was derived from source analysis of the
    PowerShell/PowerShell checkout, specifically:

        - Parser.cs         DataStatementRule (grammar)
        - SemanticChecks.cs RestrictedLanguageChecker (parse-time body validation)
        - Compiler.cs       VisitDataStatement (code generation)
        - token.cs          TokenFlags.DisallowedInRestrictedMode (operator set)
        - StringOps.cs / ArrayOps.cs       runtime multiply caps in restricted language
        - LanguagePrimitives.cs            hashtable->object conversion guard

    The checks are grouped as:

        1. Grammar and parse-accepted constructs  (Parser::ParseInput, expect no errors)
        2. Parse-rejected constructs              (expect a specific ParserStrings ErrorId)
        3. Runtime results                        (execute, compare observed output)
        4. Runtime errors                         (execute, expect a specific ErrorId)
        5. Isolated-run behaviors                 (fresh runspace / child pwsh:
                                                   ConstrainedLanguage gate, utility
                                                   module auto-import)

.EXAMPLE
    ./Test-DataSections.ps1

.EXAMPLE
    ./Test-DataSections.ps1 -ShowMatches
#>

[CmdletBinding()]
param(
    [switch] $ShowMatches,
    [string] $ChildPwsh = 'pwsh'
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$script:passCount = 0
$script:failCount = 0
$script:mismatches = [System.Collections.Generic.List[string]]::new()

function Report {
    param([string] $Kind, [string] $Name, [bool] $Ok, [string] $Detail)

    if ($Ok) {
        $script:passCount++
        if ($ShowMatches) { Write-Output ("PASS  [{0}] {1}" -f $Kind, $Name) }
    }
    else {
        $script:failCount++
        # NOTE: the -f expressions are parenthesized because inside method-call
        # arguments a comma separates arguments instead of building an array.
        $script:mismatches.Add(("[{0}] {1} :: {2}" -f $Kind, $Name, $Detail))
        Write-Output ("FAIL  [{0}] {1} :: {2}" -f $Kind, $Name, $Detail)
    }
}

# --- 1. parse-accepted ------------------------------------------------------

$parseOk = @(
    # name / no name / case insensitivity of the keyword
    @{ Name = 'unnamed data section';                  Text = 'data { "a" }' }
    @{ Name = 'named data section';                    Text = 'data d { "a" }' }
    @{ Name = 'keyword case-insensitive';              Text = 'DATA d { "a" }' }
    @{ Name = 'keyword as data name';                  Text = 'data if { "a" }; $if' }
    @{ Name = "'data' as data name";                   Text = 'data data { "a" }; $data' }
    @{ Name = 'underscore in data name';               Text = 'data my_data { "a" }; $my_data' }
    @{ Name = 'unicode letters in data name';          Text = 'data 日本 { "a" }; $日本' }
    @{ Name = 'newline before data name';              Text = @'
data
d { "a" }; $d
'@ }
    @{ Name = 'newline after data name';               Text = @'
data d
{ "a" }; $d
'@ }

    # grammar: newlines permitted around -SupportedCommand and command names
    @{ Name = 'newline before SupportedCommand list';  Text = @'
data -SupportedCommand
Get-Date { "a" }
'@ }

    # literals and literals-only data
    @{ Name = 'string literal';                        Text = 'data d { "Thank you" }' }
    @{ Name = 'here-string literal';                   Text = @'
data d {
    @"
line1
line2
"@
}
'@ }
    @{ Name = 'number literals';                       Text = 'data d { 1; 2.5; 0x10 }' }
    @{ Name = 'array literal';                         Text = 'data d { @( "red", "green", "blue" ) }' }
    @{ Name = 'hashtable literal';                     Text = 'data d { @{ a = 0x1; b = "great" } }' }

    # documented permitted content
    @{ Name = 'if/else/elseif';                        Text = @'
data d {
    if ($PSUICulture -eq "en-US") { "en" }
    elseif ($PSUICulture) { "other" }
    else { "unknown" }
}
'@ }
    @{ Name = 'pipelines';                             Text = 'data d { "a" ; "b" }' }
    @{ Name = 'automatic variables $true/$false/$null'; Text = 'data d { $true; $false; $null }' }
    @{ Name = '$PSCulture / $PSUICulture';             Text = 'data d { $PSCulture; $PSUICulture }' }
    @{ Name = 'expandable string with allowed variable'; Text = 'data d { "Cult=$PSCulture" }' }
    @{ Name = 'comments inside body';                  Text = @'
data d {
    # a comment
    "a"
    <# block comment #>
}
'@ }

    # ConvertFrom-StringData (default allowed command)
    # NOTE: snippet uses a double-quoted here-string because a single-quoted
    # one cannot be nested inside this script's own outer here-string.
    @{ Name = 'ConvertFrom-StringData here-string';    Text = @'
data d {
    ConvertFrom-StringData @"
a=1
b=2
"@
}
'@ }
    @{ Name = 'ConvertFrom-StringData case-insensitive call'; Text = 'data d { convertfrom-stringdata "a=1" }' }
    @{ Name = 'ampersand invocation of allowed command'; Text = 'data d { & ConvertFrom-StringData "a=1" }' }

    # -SupportedCommand forms
    @{ Name = 'SupportedCommand single';               Text = 'data -SupportedCommand Get-Date { Get-Date -Year 2000 }' }
    @{ Name = 'SupportedCommand quoted name';          Text = 'data -SupportedCommand "Get-Date" { Get-Date -Year 2000 }' }
    @{ Name = 'SupportedCommand comma list';           Text = 'data -SupportedCommand Get-Date, Get-UICulture { Get-Date -Year 2000 }' }
    @{ Name = 'SupportedCommand variable (non-constant)'; Text = '$cmd = "Get-Date"; data -SupportedCommand $cmd { Get-Date -Year 2000 }' }
    @{ Name = 'SupportedCommand implicit concatenation';  Text = 'data -SupportedCommand Get-"Date" { Get-Date -Year 2000 }' }
    @{ Name = 'SupportedCommand parameter prefix abbreviation'; Text = 'data -S Get-Date { Get-Date -Year 2000 }' }
    @{ Name = 'SupportedCommand quoted-expandable entry'; Text = '$n = "Date"; data -SupportedCommand "Get-$n" { Get-Date -Year 2000 }' }
    @{ Name = 'SupportedCommand subexpression entry';     Text = 'data -SupportedCommand $("Get-Date") { Get-Date -Year 2000 }' }
    @{ Name = 'SupportedCommand scriptblock entry';       Text = 'data -SupportedCommand { Get-Date } { Get-Date -Year 2000 }' }

    # operators the checker does NOT flag (source-derived expectation)
    @{ Name = 'arithmetic';                            Text = 'data d { 1 + 2 * 3 }' }
    @{ Name = 'comparison';                            Text = 'data d { 1 -lt 2; "a" -eq "a" }' }
    @{ Name = 'logical / unary not';                   Text = 'data d { -not $false; $true -and $true }' }
    @{ Name = 'bitwise and shift';                     Text = 'data d { 6 -band 3; 1 -shl 2 }' }
    @{ Name = 'null coalescing ??';                    Text = 'data d { $null ?? "x" }' }
    @{ Name = 'cast to simple TypeCode type';          Text = 'data d { [int]"42"; [datetime]"2020-01-01" }' }
    @{ Name = 'subexpression with allowed content';    Text = 'data d { $(1 + 2) }' }
    @{ Name = 'array subexpression with allowed content'; Text = 'data d { @(1, 2 + 3) }' }
    @{ Name = 'expandable string subexpression';       Text = 'data d { "x$(1+2)" }' }
    @{ Name = 'pipeline chain of allowed commands';    Text = 'data d { ConvertFrom-StringData "a=1" && ConvertFrom-StringData "b=2" }' }
    # ternary passes: RestrictedLanguageChecker has no VisitTernaryExpression
    # override, so the flagged QuestionMark token is never consulted here
    @{ Name = 'ternary ?: (passes parse-time check)';  Text = 'data d { $true ? "a" : "b" }' }
)

foreach ($case in $parseOk) {
    $errors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseInput(
        $case.Text.Trim(), [ref] $null, [ref] $errors)
    $actualIds = @($errors | ForEach-Object { $_.ErrorId }) -join ', '
    Report 'parse-ok' $case.Name ($errors.Count -eq 0) "unexpected errors: $actualIds"
}

# --- 2. parse-rejected ------------------------------------------------------

$parseError = @(
    @{ Name = 'unlisted command';                      Text = 'data d { Get-Command }'
       Id = 'CmdletNotInAllowedListForDataSection' }
    @{ Name = 'command in hashtable value';            Text = 'data d { @{ x = $(Get-Command) } }'
       Id = 'CmdletNotInAllowedListForDataSection' }
    @{ Name = 'command in if condition subexpression'; Text = 'data d { if ($(Get-Command)) {} }'
       Id = 'CmdletNotInAllowedListForDataSection' }
    @{ Name = 'command in array subexpression';        Text = 'data d { @(Get-Command) }'
       Id = 'CmdletNotInAllowedListForDataSection' }
    @{ Name = 'module-qualified allowed command';      Text = 'data d { Microsoft.PowerShell.Utility\ConvertFrom-StringData "a=1" }'
       Id = 'CmdletNotInAllowedListForDataSection' }
    @{ Name = 'bareword-with-variable entry is literal'; Text = '$x = "Date"; data -SupportedCommand Get-$x { Get-Date -Year 2000 }'
       Id = 'CmdletNotInAllowedListForDataSection' }
    @{ Name = 'qualified entry requires qualified body'; Text = 'data -SupportedCommand Microsoft.PowerShell.Utility\Get-Date { Get-Date }'
       Id = 'CmdletNotInAllowedListForDataSection' }
    @{ Name = 'ampersand with unlisted command';       Text = 'data d { & Get-Command }'
       Id = 'CmdletNotInAllowedListForDataSection' }
    @{ Name = 'ampersand with dynamic command name';   Text = 'data d { & $cmd }'
       Id = 'OperatorNotSupportedInDataSection' }
    @{ Name = 'assignment inside body';                Text = 'data d { $a = 1 }'
       Id = 'AssignmentStatementNotSupportedInDataSection' }
    @{ Name = 'compound assignment inside body';       Text = 'data d { $x += "a" }'
       Id = 'AssignmentStatementNotSupportedInDataSection' }
    @{ Name = 'non-automatic variable';                Text = 'data d { $myMessage }'
       Id = 'VariableReferenceNotSupportedInDataSection' }
    @{ Name = 'scope-modified variable';               Text = 'data d { ${script:msg} }'
       Id = 'VariableReferenceNotSupportedInDataSection' }
    @{ Name = 'member access';                         Text = 'data d { $PSCulture.Length }'
       Id = 'PropertyReferenceNotSupportedInDataSection' }
    @{ Name = 'static member access';                  Text = 'data d { [string]::Empty }'
       Id = 'PropertyReferenceNotSupportedInDataSection' }
    @{ Name = 'method call';                           Text = 'data d { "a".ToString() }'
       Id = 'MethodCallNotSupportedInDataSection' }
    @{ Name = 'index expression';                      Text = 'data d { @{ a = 1 }["a"] }'
       Id = 'ArrayReferenceNotSupportedInDataSection' }
    @{ Name = 'scriptblock literal';                   Text = 'data d { { 1 } }'
       Id = 'ScriptBlockNotSupportedInDataSection' }
    @{ Name = 'foreach';                               Text = 'data d { foreach ($i in (1, 2)) { } }'
       Id = 'ForeachStatementNotSupportedInDataSection' }
    @{ Name = 'for';                                   Text = 'data d { for ($i = 0; $i -lt 1; $i++) { } }'
       Id = 'ForWhileStatementNotSupportedInDataSection' }
    @{ Name = 'while';                                 Text = 'data d { while ($true) { } }'
       Id = 'ForWhileStatementNotSupportedInDataSection' }
    @{ Name = 'do-while';                              Text = 'data d { do { } while ($true) }'
       Id = 'DoWhileStatementNotSupportedInDataSection' }
    @{ Name = 'switch';                                Text = 'data d { switch (1) { 1 { } } }'
       Id = 'SwitchStatementNotSupportedInDataSection' }
    @{ Name = 'try/catch';                             Text = 'data d { try { } catch { } }'
       Id = 'TryStatementNotSupportedInDataSection' }
    @{ Name = 'trap';                                  Text = 'data d { trap { } "a" }'
       Id = 'TrapStatementNotSupportedInDataSection' }
    @{ Name = 'function definition';                   Text = 'data d { function f { } }'
       Id = 'FunctionDeclarationNotSupportedInDataSection' }
    @{ Name = 'nested data section';                   Text = 'data d { data e { "x" } }'
       Id = 'DataSectionStatementNotSupportedInDataSection' }
    @{ Name = 'return';                                Text = 'data d { return "a" }'
       Id = 'FlowControlStatementNotSupportedInDataSection' }
    @{ Name = 'break';                                 Text = 'data d { break }'
       Id = 'FlowControlStatementNotSupportedInDataSection' }
    @{ Name = 'continue';                              Text = 'data d { continue }'
       Id = 'FlowControlStatementNotSupportedInDataSection' }
    @{ Name = 'throw';                                 Text = 'data d { throw "x" }'
       Id = 'FlowControlStatementNotSupportedInDataSection' }
    @{ Name = 'exit';                                  Text = 'data d { exit 1 }'
       Id = 'FlowControlStatementNotSupportedInDataSection' }
    @{ Name = 'parallel block';                        Text = 'data d { parallel { } }'
       Id = 'ParallelAndSequenceBlockNotSupportedInDataSection' }
    @{ Name = 'sequence block';                        Text = 'data d { sequence { } }'
       Id = 'ParallelAndSequenceBlockNotSupportedInDataSection' }

    # operators flagged TokenFlags.DisallowedInRestrictedMode (token.cs)
    @{ Name = '-match';                                Text = 'data d { "a" -match "a" }'
       Id = 'OperatorNotSupportedInDataSection' }
    @{ Name = '-notmatch';                             Text = 'data d { "a" -notmatch "a" }'
       Id = 'OperatorNotSupportedInDataSection' }
    @{ Name = '-replace';                              Text = 'data d { "a" -replace "a", "b" }'
       Id = 'OperatorNotSupportedInDataSection' }
    @{ Name = '-join';                                 Text = 'data d { ("a", "b") -join "," }'
       Id = 'OperatorNotSupportedInDataSection' }
    @{ Name = '-split';                                Text = 'data d { "a b" -split " " }'
       Id = 'OperatorNotSupportedInDataSection' }
    @{ Name = '-as';                                   Text = 'data d { "1" -as [int] }'
       Id = 'OperatorNotSupportedInDataSection' }
    @{ Name = '-f';                                    Text = 'data d { "{0}" -f "a" }'
       Id = 'OperatorNotSupportedInDataSection' }
    @{ Name = 'range ..';                              Text = 'data d { 1..3 }'
       Id = 'OperatorNotSupportedInDataSection' }
    @{ Name = 'prefix increment ++';                   Text = 'data d { ++($null) }'
       Id = 'OperatorNotSupportedInDataSection' }

    # redirections and dot-sourcing
    @{ Name = 'file redirection';                      Text = 'data d { ConvertFrom-StringData "a=1" > out.txt }'
       Id = 'RedirectionNotSupportedInDataSection' }
    @{ Name = 'stream merge redirection';              Text = 'data d { ConvertFrom-StringData "a=1" 2>&1 }'
       Id = 'RedirectionNotSupportedInDataSection' }
    @{ Name = 'dot-sourcing';                          Text = 'data d { . ConvertFrom-StringData "a=1" }'
       Id = 'DotSourcingNotSupportedInDataSection' }

    # types and attributes
    @{ Name = 'cast to object-code type';              Text = 'data d { [hashtable]@{ a = 1 } }'
       Id = 'TypeNotAllowedInDataSection' }
    @{ Name = 'pscustomobject cast';                   Text = 'data d { [pscustomobject]@{ a = 1 } }'
       Id = 'TypeNotAllowedInDataSection' }

    # malformed grammar
    @{ Name = 'misspelled SupportedCommand parameter'; Text = 'data d -SupporedCommand Get-Date { "a" }'
       Id = 'InvalidParameterForDataSectionStatement' }
    @{ Name = 'missing SupportedCommand value';        Text = 'data -SupportedCommand'
       Id = 'MissingValueForSupportedCommandInDataSectionStatement' }
    @{ Name = 'missing statement block';               Text = 'data d "a"'
       Id = 'MissingStatementBlockForDataSection' }
    @{ Name = 'missing statement block (bare data)';   Text = 'data'
       Id = 'MissingStatementBlockForDataSection' }
    @{ Name = 'digit-start data name';                 Text = 'data 1 { }'
       Id = 'MissingStatementBlockForDataSection' }
    @{ Name = 'quoted data name';                      Text = 'data "d" { }'
       Id = 'MissingStatementBlockForDataSection' }
    @{ Name = 'variable as data name';                 Text = 'data $d { }'
       Id = 'MissingStatementBlockForDataSection' }
    @{ Name = 'scope modifier in data name';           Text = 'data local:d { }'
       Id = 'MissingStatementBlockForDataSection' }
    @{ Name = 'dotted data name';                      Text = 'data a.b { }'
       Id = 'MissingStatementBlockForDataSection' }
    @{ Name = 'second word after data name';           Text = 'data a b { }'
       Id = 'MissingStatementBlockForDataSection' }
    @{ Name = 'hyphenated data name is a parameter error'; Text = 'data my-data { }'
       Id = 'InvalidParameterForDataSectionStatement' }
)

foreach ($case in $parseError) {
    $errors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseInput(
        $case.Text.Trim(), [ref] $null, [ref] $errors)
    $ids = @($errors | ForEach-Object { $_.ErrorId })
    $actual = if ($ids.Count) { $ids -join ', ' } else { '<no errors>' }
    Report 'parse-error' $case.Name ($ids -contains $case.Id) "expected $($case.Id), got: $actual"
}

# --- 3. runtime results ------------------------------------------------------
# Each snippet is executed with & and its full output is compared as '|'-joined text.

$runtime = @(
    @{ Name = 'unnamed section writes to output pipe'
       Text = '@(data { "a"; "b" }) -join ","'
       Expected = 'a,b' }
    @{ Name = 'named section produces no pipeline output'
       Text = '"$(data d { "a" })" -eq ""'
       Expected = 'True' }
    @{ Name = 'named section: single output binds as scalar'
       Text = 'data d { "a" }; $d.GetType().Name'
       Expected = 'String' }
    @{ Name = 'named section: multiple outputs bind as array'
       Text = 'data d { "a"; "b" }; @($d).Count; $d[1]'
       Expected = '2|b' }
    @{ Name = 'named section: empty body binds $null'
       Text = 'data d { }; $null -eq $d'
       Expected = 'True' }
    @{ Name = 'data name assigns in local scope'
       Text = @'
function Probe { data d { "inner" }; $d }
$d = "outer"
Probe
$d
'@
       Expected = 'inner|outer' }
    @{ Name = 'data name binding is case-insensitive'
       Text = 'data D { 42 }; $d'
       Expected = '42' }
    @{ Name = 'keyword data name binds'
       Text = 'data if { 42 }; $if'
       Expected = '42' }
    @{ Name = 'underscore data name binds'
       Text = 'data my_data { 42 }; $my_data'
       Expected = '42' }
    @{ Name = 'single-underscore name shadows $_'
       Text = 'data _ { 42 }; $_'
       Expected = '42' }
    @{ Name = 'ConvertFrom-StringData here-string binds hashtable'
       Text = @'
data d {
    ConvertFrom-StringData @"
msg1=hello
msg2=world
"@
}
$d.msg1; $d.msg2; $d.Count
'@
       Expected = 'hello|world|2' }
    @{ Name = 'runtime value: arithmetic'
       Text = 'data d { 1 + 2 * 3 }; $d'
       Expected = '7' }
    @{ Name = 'runtime value: bitwise and shift'
       Text = 'data d { 6 -band 3; 1 -shl 2 }; $d'
       Expected = '2|4' }
    @{ Name = 'runtime value: null coalescing'
       Text = 'data d { $null ?? "x" }; $d'
       Expected = 'x' }
    @{ Name = 'runtime value: cast'
       Text = 'data d { [int]"42" }; $d'
       Expected = '42' }
    @{ Name = 'runtime value: expandable string with $PSCulture'
       Text = 'data d { "Cult=$PSCulture" }; $d.StartsWith("Cult=")'
       Expected = 'True' }
    @{ Name = 'runtime value: if/else picks branch'
       Text = 'data d { if ($true) { "yes" } else { "no" } }; $d'
       Expected = 'yes' }
    @{ Name = 'runtime value: ternary executes'
       Text = 'data d { $true ? "yes" : "no" }; $d'
       Expected = 'yes' }
    @{ Name = 'SupportedCommand command executes'
       Text = 'data d -SupportedCommand Get-Date { Get-Date -Year 2000 -Month 1 -Day 1 }; $d.Year'
       Expected = '2000' }
    @{ Name = 'non-constant SupportedCommand resolves and allows the command'
       Text = @'
$cmd = "Get-Date"
data d -SupportedCommand $cmd { Get-Date -Year 2000 -Month 1 -Day 1 }
$d.Year
'@
       Expected = '2000' }
    @{ Name = 'implicit-concat entry executes'
       Text = 'data d -SupportedCommand Get-"Date" { Get-Date -Year 2000 -Month 1 -Day 1 }; $d.Year'
       Expected = '2000' }
    @{ Name = 'parameter prefix abbreviation executes'
       Text = 'data d -S Get-Date { Get-Date -Year 2000 -Month 1 -Day 1 }; $d.Year'
       Expected = '2000' }
    @{ Name = 'quoted-expandable entry executes'
       Text = @'
$n = "Date"
data d -SupportedCommand "Get-$n" { Get-Date -Year 2000 -Month 1 -Day 1 }
$d.Year
'@
       Expected = '2000' }
    @{ Name = 'module-qualified entry and body execute'
       Text = @'
data d -SupportedCommand Microsoft.PowerShell.Utility\ConvertFrom-StringData { Microsoft.PowerShell.Utility\ConvertFrom-StringData "a=1" }
$d["a"]
'@
       Expected = '1' }
)

foreach ($case in $runtime) {
    $actual = try { (@(& ([scriptblock]::Create($case.Text.Trim()))) | ForEach-Object { "$_" }) -join '|' }
              catch { "EXCEPTION: $($_.FullyQualifiedErrorId)" }
    Report 'runtime' $case.Name ("$actual" -eq $case.Expected) "expected '$($case.Expected)', got '$actual'"
}

# --- 4. runtime errors --------------------------------------------------------
# Parse succeeds, execution fails. Source-derived expectations:
#   - string/array repetition > 1024 elements blocked in restricted language
#     (StringOps.cs, ArrayOps.cs)
#   - non-constant SupportedCommand re-check at runtime catches unlisted commands

$runtimeError = @(
    @{ Name = 'string repetition at cap (1024) is allowed'
       Text = 'data d { "a" * 1024 }; $d.Length'
       ExpectedError = $null; ExpectedOutput = '1024' }
    @{ Name = 'string repetition over cap fails'
       Text = 'data d { "a" * 1025 }'
       ExpectedError = 'StringMultiplyToolongInDataSection'; ExpectedOutput = $null }
    @{ Name = 'array repetition over cap fails'
       Text = 'data d { ,1 * 1025 }'
       ExpectedError = 'ArrayMultiplyToolongInDataSection'; ExpectedOutput = $null }
    @{ Name = 'non-constant SupportedCommand: unlisted command fails only at runtime'
       Text = @'
$cmd = "Get-Date"
data d -SupportedCommand $cmd { Get-Command }
'@
       ExpectedError = 'CmdletNotInAllowedListForDataSection'; ExpectedOutput = $null }
    @{ Name = 'number entry fails only at runtime'
       Text = 'data d -SupportedCommand 123 { ConvertFrom-StringData "a=1" }'
       ExpectedError = 'CmdletNotInAllowedListForDataSection'; ExpectedOutput = $null }
    @{ Name = 'data name colliding with read-only $true fails'
       Text = 'data true { 42 }; $true'
       ExpectedError = 'VariableNotWritable'; ExpectedOutput = $null }
)

foreach ($case in $runtimeError) {
    $threw = $false
    $ids = ''
    $out = ''
    try {
        $result = @(& ([scriptblock]::Create($case.Text.Trim())) 2> $null)
        $out = ($result | ForEach-Object { "$_" }) -join '|'
    }
    catch {
        $threw = $true
        $ids = $_.FullyQualifiedErrorId
        $ex = $_.Exception
        if ($ex -is [System.Management.Automation.ParseException] -and $ex.Errors.Count -gt 0) {
            $ids = (@($ex.Errors | ForEach-Object { $_.ErrorId }) -join ', ')
        }
    }

    if ($null -eq $case.ExpectedError) {
        Report 'runtime-edge' $case.Name ((-not $threw) -and ($out -eq $case.ExpectedOutput)) "expected success with '$($case.ExpectedOutput)', threw=$threw out='$out'"
    }
    else {
        $ok = $threw -and ($ids -like "*$($case.ExpectedError)*")
        Report 'runtime-error' $case.Name $ok "expected error '$($case.ExpectedError)', got '$ids' (threw=$threw)"
    }
}

# --- 5. isolated-run behaviors -------------------------------------------------

# 5a. ConstrainedLanguage: plain data section still runs (no commands allowed)
$clScript = '$ExecutionContext.SessionState.LanguageMode = "ConstrainedLanguage"; data { "plain-ok" }'
$clOut = & $ChildPwsh -NoProfile -Command $clScript
Report 'isolated' 'ConstrainedLanguage: command-less section runs' ("$clOut" -eq 'plain-ok') "got: $clOut"

# 5b. ConstrainedLanguage: -SupportedCommand triggers DataSectionAllowedCommandDisallowed.
#     The language mode is switched after compilation, so the injected runtime gate
#     (SemanticChecks.CheckDataStatementLanguageModeAtRuntime) is what fires; the
#     displayed text is the message, not the ErrorId.
$clScript2 = '$ExecutionContext.SessionState.LanguageMode = "ConstrainedLanguage"; data -SupportedCommand Get-Date { Get-Date }'
$clOut2 = & $ChildPwsh -NoProfile -Command $clScript2 2>&1
$clText = ($clOut2 | ForEach-Object { "$_" }) -join ' '
Report 'isolated' 'ConstrainedLanguage: SupportedCommand blocked' ($clText -like '*Cannot define data section*') "got: $clText"

# 5c. Fresh runspace: ConvertFrom-StringData auto-imported (EnsureUtilityModuleLoaded)
$fresh = [powershell]::Create()
$fresh.AddScript('data { ConvertFrom-StringData "a=1" }') > $null
$freshOut = $fresh.Invoke()
$freshOk = ($fresh.HadErrors -eq $false) -and (@($freshOut).Count -eq 1) -and (@($freshOut)[0].Keys -contains 'a')
Report 'isolated' 'fresh runspace: ConvertFrom-StringData auto-imported' $freshOk "got: $(@($freshOut) | ForEach-Object { "$_" })"

# --- summary -------------------------------------------------------------------

Write-Output ''
Write-Output "=== Data section checks: $script:passCount passed, $script:failCount mismatched ==="

if ($script:failCount -gt 0) {
    Write-Output ''
    Write-Output '=== Mismatches ==='
    foreach ($m in $script:mismatches) { Write-Output $m }
    exit 1
}
exit 0
