<#
.SYNOPSIS
Run the RV32I regressions from any working directory on Windows.
.DESCRIPTION
Windows PowerShell 5.1 or PowerShell 7. Install Icarus Verilog 12 (iverilog/vvp), OSS CAD Suite
(Verilator, Yosys with the slang plugin) and MSYS2 (make and UCRT64 GCC).
Tested on Windows PowerShell 5.1 with Icarus 12, Verilator 5.055 and Yosys 0.70+336.
Supply -SuiteDir and -MsysRoot or set OSS_CAD_SUITE and MSYS2_ROOT.
Set -IcarusBin or IVERILOG_BIN to the Icarus 12 bin directory. No Python or assembler is needed.

  .\scripts\run_regression.ps1
  .\scripts\run_regression.ps1 -Stage Benchmark  # A, B and C, 32 mixed seeds each
  .\scripts\run_regression.ps1 -Stage Unit -Jobs 4
  .\scripts\run_regression.ps1 -Stage Lint,Synthesis

Commands, logs and models go to build/regression. alu_tb writes build/waves/alu.vcd. The benchmark
compares a new CSV with benchmarks/cached_cpu_top_metrics.csv, read-only.
The recovered Verilator flags use new relative output directories. The original
builds used temporary paths. B/C share one 4/8/8 model, A uses 1/1/1.
Build flags were recovered from __verFiles.dat records for the cached cores,
memory subsystem, scoreboard, D-cache, arbiter, prefetcher, L2 and AXI master.
Earlier standalone L2 builds predate the prefetcher. Use the integrated L2 now.
The exact Icarus commands and some older lint, make and random-run options were
unavailable. This runner uses the benchmark make recipe and bench defaults
where needed. The early Icarus commands
are reconstructed from the VVP files, benches and sim/run_pipeline_tests.py.
#>
[CmdletBinding()]
param(
    [ValidateSet('All','Unit','Integration','Benchmark','Lint','Synthesis')]
    [string[]] $Stage = @('All'),
    [string] $IcarusBin = $env:IVERILOG_BIN,
    [string] $SuiteDir = $env:OSS_CAD_SUITE,
    [string] $MsysRoot = $env:MSYS2_ROOT,
    [ValidateRange(1,64)] [int] $Jobs = 3
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$oldPath = $env:Path
$oldRoot = $env:VERILATOR_ROOT
$build = 'build/regression'

function Selected([string] $Name) {
    return $Stage -contains 'All' -or $Stage -contains $Name
}

# Check the native exit code even when output goes to a log.
function Invoke-Tool([string] $Tool, [string[]] $Arguments, [string] $Name) {
    $log = "$build/$Name.log"
    # Quote multi-word native arguments, especially the Yosys -p script.
    $displayArgs = foreach ($arg in $Arguments) {
        if ($arg -match '[\s"]') { "'" + $arg.Replace("'","''") + "'" } else { $arg }
    }
    $command = "& '$Tool' $($displayArgs -join ' ')"
    Write-Host $command
    $command | Add-Content "$build/commands-$($Stage -join '-').txt"
    # Windows PowerShell represents native stderr as error records.
    $ErrorActionPreference = 'Continue'
    & $Tool @Arguments 2>&1 | ForEach-Object { "$_" } | Set-Content -Encoding UTF8 $log
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($code -ne 0) {
        Get-Content $log -Tail 20 | Out-Host
        throw "$Tool exited $code. See $log"
    }
}

function Check-Run([string] $Name, [string] $Expected) {
    $lines = @(Get-Content "$build/$Name.log")
    if ($lines -match '^\s*(FAIL\b|ERROR:|FATAL:|%Error|Tests failed:\s*[1-9])' -or
        !($lines -match $Expected)) {
        $lines | Select-Object -Last 15 | Out-Host
        throw "Simulation check failed. See $build/$Name.log"
    }
    Write-Host "PASS $Name"
}

function Run-Icarus([string] $Name, [string] $Top, [string[]] $Sources,
                    [string] $Expected, [string[]] $Parameters = @()) {
    $image = "$build/$Name.vvp"
    Invoke-Tool "$IcarusBin/iverilog.exe" (@('-g2012','-s',$Top) + $Parameters + @('-o',$image) + $Sources) "$Name-compile"
    Invoke-Tool "$IcarusBin/vvp.exe" @($image) $Name
    Check-Run $Name $Expected
}

# The early benches report failed comparisons via $display, even on exit 0.
function Run-LegacyUnits {
    $names = @{
        alu = 'alu_test'
        control_unit = 'control_unit_test'
        immediate_generator = 'imm_gen_test'
        pc = 'program_counter_tb'
        register_file = 'register_test'
    }
    foreach ($file in $single + $registers) {
        $name = [IO.Path]::GetFileNameWithoutExtension($file)
        if ($name -eq 'cpu_top') { continue }
        $top = if ($names.ContainsKey($name)) { $names[$name] } else { "$($name)_tb" }
        Run-Icarus $name $top @("tb/unit/$($name)_tb.sv",$file) '^(PASS|True)\b'
    }
    Run-Icarus l1_icache l1_icache_tb @($pkg,'tb/unit/l1_icache_tb.sv','rtl/cache/l1_icache.sv') 'instruction cache tests passed'
}

function Run-LegacyIntegration {
    foreach ($file in Get-ChildItem tb/integration/cpu_*_tb.sv) {
        Run-Icarus $file.BaseName $file.BaseName (@("tb/integration/$($file.Name)") + $single) '^PASS:'
    }

    # Match the parameter overrides and word count in sim/run_pipeline_tests.py.
    # Restrict the source list to this pipeline and its single-cycle reference.
    # The original *test.hex glob missed cpu_branch_false.hex and program.hex.
    foreach ($file in Get-ChildItem programs/*.hex | Sort-Object Name) {
        $words = ((Get-Content $file.FullName -Raw).Trim() -split '\s+').Count
        $program = "programs/$($file.Name)"
        $quoted = if ($PSVersionTable.PSVersion.Major -lt 7 -or
            (Get-Variable PSNativeCommandArgumentPassing -ValueOnly -ErrorAction Ignore) -eq 'Legacy') {
            '\"' + $program + '\"'
        } else {
            '"' + $program + '"'
        }
        $overrides = @("-Ppipeline_cpu_tb.PROGRAM_FILE=$quoted","-Ppipeline_cpu_tb.WORDS=$words")
        Run-Icarus "pipeline-$($file.BaseName)" pipeline_cpu_tb ($pipeline + 'tb/integration/pipeline_cpu_tb.sv') 'All registers and memory match' $overrides
    }
}

function Build-Model {
    $dir = "$build/$name"
    $target = "V$tbTop"
    New-Item -ItemType Directory -Force $dir | Out-Null
    Invoke-Tool verilator_bin.exe (@('--cc','--main','--exe','--Mdir',$dir) + $tbArgs) "$name-generate"
    $suitePath = $env:Path
    try {
        $env:Path = "$MsysRoot/ucrt64/bin;$MsysRoot/usr/bin;$suitePath"
        Invoke-Tool "$MsysRoot/usr/bin/make.exe" @('-s','-C',$dir,'-f',"$target.mk",'-j',$Jobs,'OPT_FAST=-O0','OPT_GLOBAL=-O0') "$name-build"
    } finally {
        $env:Path = $suitePath
    }
    return "./$dir/$target.exe"
}

function Run-Model([string] $Exe, [string] $Label, [string[]] $Options, [string] $Expected) {
    Invoke-Tool $Exe $Options $Label
    Check-Run $Label $Expected
}

function Check-Structure([string] $Name, [string] $Module, [string[]] $Sources,
                         [string[]] $Flags = @()) {
    # Slang takes "-G NAME=value" while Verilator takes "-GNAME=value".
    $overrides = ($Flags -replace '^-G','-G ') -join ' '
    $cmd = "read_slang --top $Module $overrides $($Sources -join ' '); synth -top $Module -run begin:fine; check -assert"
    Invoke-Tool yosys.exe @('-Q','-m','slang','-p',$cmd) "$Name-synth"
    if (!(Select-String -Quiet -Path "$build/$Name-synth.log" -Pattern 'Found and reported 0 problems')) {
        throw "Missing structural check result for $Name"
    }
}

# One entry for each elaboration. B and C run the same compiled model.
function Run-Design([string] $Group, [string] $Module, [string[]] $Sources,
                    [string[]] $Flags = @(), [string] $Suffix = '',
                    [string[]] $PlusArgs = @()) {
    $name = "$Module$Suffix"
    $tbTop = "$($Module)_tb"
    $folder = if ($Group -eq 'Unit') { 'unit' } else { 'integration' }
    $warnings = @()
    if ($Module -in 'cached_pipeline_cpu','cached_cpu_top') {
        $warnings = @('-Wno-fatal') # Shared ALU comparison width warnings
    }
    $tbArgs = @('--timing','--assert','--top-module',$tbTop,'--timescale','1ns/1ps') +
        $warnings + $Flags + $Sources
    if ($Module -in 'cached_pipeline_cpu','cached_cpu_top') {
        $tbArgs += $reference
    }
    $tbArgs += "tb/$folder/$tbTop.sv"
    if (Selected Lint) {
        $rtlArgs = @('--lint-only','--top-module',$Module) + $Flags + $warnings + $Sources
        Invoke-Tool verilator_bin.exe $rtlArgs "$name-rtl-lint"
        Invoke-Tool verilator_bin.exe (@('--lint-only') + $tbArgs) "$name-tb-lint"
    }
    if (Selected Synthesis) { Check-Structure $name $Module $Sources $Flags }
    if (!(Selected $Group)) { return }
    $exe = Build-Model
    if ($Group -eq 'Benchmark') {
        if ($Suffix -eq '-A') {
            Run-Model $exe A @('+pf=0','+seeds=32') '^PASS cases=48 seeds=32 '
        } else {
            Run-Model $exe B @('+pf=0','+seeds=32') '^PASS cases=48 seeds=32 '
            Run-Model $exe C @('+pf=1','+seeds=32') '^PASS cases=48 seeds=32 '
        }
    } else {
        Run-Model $exe $name $PlusArgs '^(PASS |FINAL )'
    }
}

function Run-Matrix {
    # Current cache hierarchy, including the prefetcher in the L2 source list.
    Run-Design Unit l1_icache @($pkg,'rtl/cache/l1_icache.sv')
    foreach ($n in 1,4) {
        Run-Design Unit l1_dcache @($pkg,'rtl/cache/l1_dcache.sv') "-GMSHR_COUNT=$n" "-$n"
    }
    Run-Design Unit cache_arbiter @($pkg,'rtl/cache/cache_arbiter.sv')
    Run-Design Unit stride_prefetcher @($pkg,'rtl/cache/stride_prefetcher.sv')
    foreach ($n in 1,8) {
        Run-Design Unit l2_cache @($pkg,'rtl/cache/stride_prefetcher.sv','rtl/cache/l2_cache.sv') "-GMSHR_COUNT=$n" "-$n"
    }
    foreach ($n in 1,3,8) {
        Run-Design Unit axi4_master @($pkg,'rtl/cache/axi4_master.sv') "-GMAX_OUTSTANDING=$n" "-$n"
    }
    foreach ($n in 1,3,16) {
        Run-Design Unit scoreboard @($pkg,'rtl/pipeline/scoreboard.sv') "-GENTRY_COUNT=$n" "-$n"
    }

    foreach ($shape in '111','441','481','488') {
        $flags = @("-GL1D_MSHR_COUNT=$($shape[0])","-GL2_MSHR_COUNT=$($shape[1])","-GAXI_OUTSTANDING=$($shape[2])")
        Run-Design Integration memory_subsystem $memory $flags "-$shape" '+count=100'
    }
    Run-Design Integration cached_pipeline_cpu $core @() '' '+seed=2027'
    Run-Design Benchmark cached_cpu_top $system @('-GL1D_MSHR_COUNT=1','-GL2_MSHR_COUNT=1','-GAXI_OUTSTANDING=1') '-A'
    Run-Design Benchmark cached_cpu_top $system @() '-BC'
}

# Flatten the ordered MEASURE fields into the checked-in CSV schema.
function Compare-Benchmarks {
    $baseline = 'benchmarks/cached_cpu_top_metrics.csv'
    $actual = "$build/cached_cpu_top_metrics.csv"
    $expected = @(Get-Content $baseline)
    $rows = foreach ($config in 'A','B','C') {
        $measurements = @(Get-Content "$build/$config.log" | Where-Object { $_ -match '^MEASURE ' })
        if ($measurements.Count -ne 48) { throw "Incomplete benchmark $config" }
        foreach ($line in $measurements) {
            $fields = $line -split '\s+'
            $values = foreach ($field in $fields[2..($fields.Length-1)]) {
                ($field -split '=',2)[1] -split '/'
            }
            # The original CSV omits trailing decimal zeros.
            $values = $values -replace '(\.\d*?[1-9])0+$','$1' -replace '\.0+$',''
            (@($config,$fields[1]) + $values) -join ','
        }
    }
    @($expected[0]) + $rows | Set-Content -Encoding Ascii $actual
    if ($rows.Count -ne $expected.Count-1) { throw "Row count differs from $baseline" }
    for ($i=0; $i -lt $rows.Count; $i++) {
        if ($rows[$i] -cne $expected[$i+1]) {
            throw "Benchmark differs at CSV line $($i+2). Compare $actual and $baseline"
        }
    }
    Write-Host "PASS $($rows.Count) benchmark rows match $baseline"
}

Push-Location (Split-Path -Parent $PSScriptRoot)
try {
    if (!$SuiteDir) {
        $SuiteDir = "$env:USERPROFILE/Downloads/oss-cad-suite-windows-x64-20261105/oss-cad-suite"
    }
    if (!$MsysRoot) { $MsysRoot = "$env:SystemDrive/msys64" }
    if (Test-Path "$SuiteDir/share/verilator") {
        $env:VERILATOR_ROOT = "$SuiteDir/share/verilator"
        $env:Path = "$SuiteDir/bin;$SuiteDir/lib;$oldPath"
    }
    $tools = @()
    if ((Selected Unit) -or (Selected Integration)) {
        # Icarus 14 rejects the forward reference to redirect in pipeline_cpu.sv.
        if (!$IcarusBin) { $IcarusBin = "$env:SystemDrive/iverilog/bin" }
        $tools += "$IcarusBin/iverilog.exe","$IcarusBin/vvp.exe"
    }
    if (Selected Synthesis) { $tools += 'yosys.exe' }
    if ((Selected Unit) -or (Selected Integration) -or (Selected Benchmark)) {
        $tools += "$MsysRoot/usr/bin/make.exe","$MsysRoot/ucrt64/bin/g++.exe"
    }
    if ($Stage.Count -gt 1 -or $Stage[0] -ne 'Synthesis') { $tools += 'verilator_bin.exe' }
    foreach ($tool in $tools) {
        if (!(Get-Command $tool -ErrorAction SilentlyContinue)) {
            throw "Missing $tool. Check -SuiteDir and -MsysRoot."
        }
    }

    New-Item -ItemType Directory -Force $build | Out-Null
    Set-Content "$build/commands-$($Stage -join '-').txt" "# Stages: $Stage"
    $pkg = 'rtl/cache/cache_pkg.sv'
    $memory = @(
        $pkg, 'rtl/cache/l1_icache.sv', 'rtl/cache/l1_dcache.sv',
        'rtl/cache/cache_arbiter.sv', 'rtl/cache/stride_prefetcher.sv',
        'rtl/cache/l2_cache.sv', 'rtl/cache/axi4_master.sv', 'rtl/cache/memory_subsystem.sv'
    )
    $core = @(
        $pkg, 'rtl/pipeline/scoreboard.sv', 'rtl/single_cycle/register_file.sv',
        'rtl/single_cycle/immediate_generator.sv', 'rtl/single_cycle/control_unit.sv',
        'rtl/single_cycle/alu_control.sv', 'rtl/single_cycle/alu.sv',
        'rtl/pipeline/cached_pipeline_cpu.sv'
    )
    $system = $memory + $core[1..($core.Length-1)] + 'rtl/pipeline/cached_cpu_top.sv'
    $reference = @(
        'rtl/single_cycle/pc.sv', 'rtl/single_cycle/instruction_memory.sv',
        'rtl/single_cycle/data_memory.sv', 'rtl/single_cycle/cpu_top.sv'
    )
    $single = @(Get-ChildItem rtl/single_cycle/*.sv | ForEach-Object { "rtl/single_cycle/$($_.Name)" })
    $registers = @(Get-ChildItem rtl/pipeline/*_reg.sv | ForEach-Object { "rtl/pipeline/$($_.Name)" })
    $pipeline = $single + $registers + 'rtl/pipeline/pipeline_cpu.sv'

    if (Selected Unit) {
        New-Item -ItemType Directory -Force build/waves | Out-Null
        Run-LegacyUnits
    }
    if (Selected Integration) { Run-LegacyIntegration }
    if (Selected Synthesis) {
        Invoke-Tool yosys.exe @('-Q','-s','synth/check_single_cycle.ys') 'single-hierarchy'
    }
    foreach ($target in 'cpu_top','pipeline_cpu') {
        $sources = if ($target -eq 'cpu_top') { $single } else { $pipeline }
        if (Selected Lint) {
            Invoke-Tool verilator_bin.exe (@('--lint-only','--top-module',$target,'-Wno-fatal') + $sources) "$target-rtl-lint"
        }
        if (Selected Synthesis) {
            # Only the legacy pipeline uses signals before their declarations.
            $compat = @()
            if ($target -eq 'pipeline_cpu') { $compat += '--allow-use-before-declare' }
            Check-Structure $target $target $sources $compat
        }
    }
    Run-Matrix
    if (Selected Benchmark) { Compare-Benchmarks }
    Write-Host "PASS $Stage. Logs and commands in $build"
} finally {
    $env:Path = $oldPath
    $env:VERILATOR_ROOT = $oldRoot
    Pop-Location
}
