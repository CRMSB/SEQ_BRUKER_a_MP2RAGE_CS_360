"""
    SEQ_BRUKER_a_MP2RAGE_CS_360.CLI

Command-line / GUI entry point, installed as the `reco_mp2rage` app (Julia ≥ 1.12):
Bruker MP2RAGE scan folder  ->  `reconstruction_MP2RAGE`  ->  `write_bids_MP2RAGE`.

    pkg> app add https://github.com/CRMSB/SEQ_BRUKER_a_MP2RAGE_CS_360
    \$ reco_mp2rage INPUT OUTPUT --sub NAME [--cs --lambda 100] [--config reco.toml]
    \$ reco_mp2rage --gui

From Julia: `SEQ_BRUKER_a_MP2RAGE_CS_360.CLI.main(["in", "out", "--sub", "sub-01"])`.
"""
module CLI

using ..SEQ_BRUKER_a_MP2RAGE_CS_360: reconstruction_MP2RAGE, write_bids_MP2RAGE, MRIReco
using JSON
using TOML

const RLS = MRIReco.RegularizedLeastSquares

const USAGE = """
Usage:
  reco_mp2rage INPUT OUTPUT --sub NAME [options]
  reco_mp2rage --gui
  reco_mp2rage            (no argument: same as --gui)

Arguments:
  INPUT               Bruker scan folder (contains acqp, method, rawdata.job0)
  OUTPUT              Output directory; files go to OUTPUT/NAME/anat/

Options:
  -s, --sub NAME          Subject name (BIDS convention: sub-XX)
  -c, --config FILE       Reconstruction parameters (TOML); command-line options override it
  --no-mean-nr            Keep each repetition (NR) instead of averaging them
  --slab-correction       Correct T1 for the excitation slab profile
  --gui                   Open the browser interface (options above set its initial values)
  -h, --help              Show this help

Compressed sensing (wavelet db2 + L1, for undersampled acquisitions):
  --cs                    Enable the compressed-sensing reconstruction
  --lambda X              L1 regularization weight λ (default 100)
  --iterations N          Solver iterations (default 30)
  --solver NAME           fista | admm (default fista)
  --normalize-reg MODE    none | measurement: scale λ with the data norm (default none)

Config file example (all keys optional):
  mean_NR = true
  slab_correction = false
  [cs]
  enabled = true
  lambda = 100.0
  iterations = 30
  solver = "fista"
  normalize_reg = "none"
"""

# ---------------------------------------------------------------- reconstruction parameters
"Reconstruction parameters: defaults < config file (`--config`) < command-line options."
Base.@kwdef mutable struct RecoConfig
    mean_NR::Bool = true
    slab_correction::Bool = false
    cs::Bool = false
    lambda::Float64 = 100.0        # value of the package example (docs/lit/examples/advanced_reco.jl)
    iterations::Int = 30
    solver::String = "fista"
    normalize_reg::String = "none"
end

const SOLVERS = Dict("fista" => RLS.FISTA, "admm" => RLS.ADMM)
const NORMALIZATIONS = Dict("none" => RLS.NoNormalization, "measurement" => RLS.MeasurementBasedNormalization)

struct UsageError <: Exception
    msg::String
end
Base.showerror(io::IO, e::UsageError) = print(io, e.msg)
usage_error(msg) = throw(UsageError(msg))

function check(cfg::RecoConfig)
    cfg.lambda >= 0 || usage_error("lambda must be ≥ 0 (got $(cfg.lambda))")
    cfg.iterations >= 1 || usage_error("iterations must be ≥ 1 (got $(cfg.iterations))")
    haskey(SOLVERS, cfg.solver) || usage_error("solver must be one of $(join(keys(SOLVERS), ", "))")
    haskey(NORMALIZATIONS, cfg.normalize_reg) ||
        usage_error("normalize_reg must be one of $(join(keys(NORMALIZATIONS), ", "))")
    return cfg
end

"Read a TOML parameter file into `cfg`. Unknown keys are errors (catches typos)."
function load_config!(cfg::RecoConfig, file::AbstractString)
    isfile(file) || usage_error("config file not found: $file")
    t = try
        TOML.parsefile(file)
    catch e
        usage_error("cannot parse $file: $(sprint(showerror, e))")
    end
    top = Dict("mean_NR" => :mean_NR, "slab_correction" => :slab_correction)
    cs = Dict("enabled" => :cs, "lambda" => :lambda, "iterations" => :iterations,
              "solver" => :solver, "normalize_reg" => :normalize_reg)
    set!(field, v) = try
        setfield!(cfg, field, convert(fieldtype(RecoConfig, field), v isa AbstractString ? lowercase(v) : v))
    catch
        usage_error("$file: invalid value $(repr(v)) for $field")
    end
    for (k, v) in t
        if k == "cs" && v isa AbstractDict
            for (kc, vc) in v
                haskey(cs, kc) || usage_error("$file: unknown key cs.$kc")
                set!(cs[kc], vc)
            end
        elseif haskey(top, k)
            set!(top[k], v)
        else
            usage_error("$file: unknown key $k")
        end
    end
    return cfg
end

"`paramsCS` given to `reconstruction_MP2RAGE` (empty: standard reconstruction without CS)."
function params_cs(cfg::RecoConfig)
    cfg.cs || return Dict{Symbol,Any}()
    return Dict{Symbol,Any}(
        :sparseTrafo => "Wavelet",          # MRIOperators WaveletOp, default wavelet db2
        :reg => RLS.L1Regularization(cfg.lambda),
        :solver => SOLVERS[cfg.solver],
        :iterations => cfg.iterations,
        :normalizeReg => NORMALIZATIONS[cfg.normalize_reg](),
    )
end

"Parameters stored in MP2RAGE.json, so that a result can be reproduced."
function reco_metadata(cfg::RecoConfig)
    m = Dict{String,Any}("MeanRepetitions" => cfg.mean_NR, "SlabCorrection" => cfg.slab_correction,
                         "CompressedSensing" => cfg.cs)
    if cfg.cs
        m["CS"] = Dict("SparsifyingTransform" => "Wavelet (db2)", "Regularization" => "L1",
                       "Lambda" => cfg.lambda, "Iterations" => cfg.iterations,
                       "Solver" => uppercase(cfg.solver), "RegularizationNormalization" => cfg.normalize_reg)
    end
    return m
end

"Reconstruct one Bruker MP2RAGE scan and write it in qBIDS format."
function run_reco(input::AbstractString, output::AbstractString, sub::AbstractString,
                  cfg::RecoConfig = RecoConfig())
    check(cfg)
    # MRIFiles.BrukerFile only accepts String (not SubString)
    input, output, sub = String(input), String(output), String(strip(sub))
    isfile(joinpath(input, "acqp")) && isfile(joinpath(input, "method")) ||
        error("$input is not a Bruker scan folder (acqp/method not found)")
    isempty(sub) && error("subject name is empty")
    startswith(sub, "sub-") || @warn "Subject name '$sub' does not follow the BIDS convention 'sub-XX'"

    @info "Reconstruction" input threads = Threads.nthreads() parameters = JSON.json(reco_metadata(cfg))
    t = @elapsed d = reconstruction_MP2RAGE(input; cfg.mean_NR, cfg.slab_correction,
                                            paramsCS = params_cs(cfg))
    @info "Reconstruction done in $(round(t, digits=1)) s"

    mkpath(output)
    write_bids_MP2RAGE(d, sub, output)
    out = joinpath(output, sub)
    add_reco_metadata(joinpath(out, "MP2RAGE.json"), cfg)
    @info "Results written to $out"
    return out
end

function add_reco_metadata(json_file, cfg::RecoConfig)
    j = JSON.parsefile(json_file)
    j["ReconstructionParameters"] = reco_metadata(cfg)
    open(io -> JSON.print(io, j, 4), json_file, "w")
end

# ---------------------------------------------------------------- CLI parsing

function parse_args(args)
    pos = String[]
    opts = Dict{Symbol,Any}(:sub => "", :config => "", :gui => isempty(args), :help => false)
    overrides = Dict{Symbol,Any}()      # applied on top of the config file
    i = 1
    function value(name)
        i += 1
        i <= length(args) || usage_error("$name needs a value")
        return args[i]
    end
    number(T, name) = (v = value(name); x = tryparse(T, v);
                       x === nothing ? usage_error("$name: invalid value $v") : x)
    while i <= length(args)
        a = args[i]
        if a in ("-s", "--sub")
            opts[:sub] = value(a)
        elseif startswith(a, "--sub=")
            opts[:sub] = a[7:end]
        elseif a in ("-c", "--config")
            opts[:config] = value(a)
        elseif a == "--no-mean-nr"
            overrides[:mean_NR] = false
        elseif a == "--slab-correction"
            overrides[:slab_correction] = true
        elseif a == "--cs"
            overrides[:cs] = true
        elseif a == "--lambda"
            overrides[:lambda] = number(Float64, a)
        elseif a == "--iterations"
            overrides[:iterations] = number(Int, a)
        elseif a == "--solver"
            overrides[:solver] = lowercase(value(a))
        elseif a == "--normalize-reg"
            overrides[:normalize_reg] = lowercase(value(a))
        elseif a == "--gui"
            opts[:gui] = true
        elseif a in ("-h", "--help")
            opts[:help] = true
        elseif startswith(a, "-")
            usage_error("unknown option $a")
        else
            push!(pos, a)
        end
        i += 1
    end
    cfg = RecoConfig()
    isempty(opts[:config]) || load_config!(cfg, opts[:config])
    for (k, v) in overrides
        setfield!(cfg, k, v)
    end
    return pos, opts, check(cfg)
end

# ---------------------------------------------------------------- GUI
# The browser interface lives in the GUI submodule (src/gui.jl), included after this one.
import ..SEQ_BRUKER_a_MP2RAGE_CS_360
run_gui(cfg::RecoConfig = RecoConfig()) = SEQ_BRUKER_a_MP2RAGE_CS_360.GUI.run(; cfg)

# ---------------------------------------------------------------- entry point
"""
    main(args) -> Cint

Entry point of the `reco_mp2rage` app. Returns the exit code:
0 success, 1 reconstruction failure, 2 invalid arguments.
"""
function main(args::AbstractVector{<:AbstractString})::Cint
    try
        pos, opts, cfg = parse_args(args)
        if opts[:help]
            print(USAGE)
            return 0
        elseif opts[:gui]
            return run_gui(cfg)
        end
        length(pos) == 2 || usage_error("expected INPUT and OUTPUT")
        isempty(opts[:sub]) && usage_error("--sub is required")
        run_reco(pos[1], pos[2], opts[:sub], cfg)
        return 0
    catch e
        e isa InterruptException && return 130
        if e isa UsageError
            println(stderr, "error: ", e.msg, "\n\n", USAGE)
            return 2
        end
        @error "reco_mp2rage failed" exception = (e, catch_backtrace())
        return 1
    end
end

# `@main` (Julia ≥ 1.11) marks `main` as the entry point of `julia -m ...CLI` used by the app.
# Julia 1.10 has no `@main`: the discarded @static branch is never macro-expanded.
@static if isdefined(Base, Symbol("@main"))
    @main
end

end # module CLI
