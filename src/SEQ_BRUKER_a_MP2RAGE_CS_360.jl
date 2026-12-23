module SEQ_BRUKER_a_MP2RAGE_CS_360

# required module
using MRIReco
using MRIFiles
using MRICoilSensitivities
using QuantitativeMRI
using Statistics
using JSON
using NIfTI
using Pkg

# Write your package code here.
include("bruker_sequence.jl")
include("reconstruction.jl")
include("slab_correction.jl")
include("BIDS.jl")
include("cli.jl") # `reco_mp2rage` app entry point (submodule CLI)
include("gui.jl") # browser interface (submodule GUI), `reco_mp2rage --gui`
end
