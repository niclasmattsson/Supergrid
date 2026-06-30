module Supergrid

export runmodel, buildmodel, readresults, saveresults, analyzeresults, listresults, loadresults, makesets, makeparameters,
        fix_timezone_error, chart_energymix_scenarios

using JuMP, COPT, Gurobi, GLPK, Clp, AxisArrays, Plots, JLD2, Statistics

include("helperfunctions.jl")
include("inputdata.jl")
include("jumpmodel.jl")
include("output.jl")

defaultoptions() = (
    regionset = :Europe8,             # :Eurasia21, :Europe8
    inputdatasuffix = "",             # e.g. "_landx2" to read solar input data "GISdata_solar2018_Europe8_landx2.mat"
    runname = "",                     # change the run name without changing run parameters (e.g. if you modify the code)
    islandindexes = [],               # superregion groupings, defaults to [1:8, 9:15, 16:21] for eurasia21, [] for europe8
    carbontax = 0.0,                  # €/ton CO2
    carboncap = 1.0,                  # global cap in kg CO2/kWh elec  (BAU scenario: ~0.5 kgCO2/kWh elec)
    discountrate = 0.05,
    maxbioenergy = 0.05,              # max share of biofuel of annual regional electricity demand (assuming CCGT, less if GT) 
    nuclearallowed = true,
    globalnuclearlimit = Inf,         # maximum total nuclear capacity in all regions (GW)
    hydroinvestmentsallowed = false,
    transmissionallowed = :all,       # :none, :islands, :all
    hours = 1,                        # 1,2,3 or 6 hours per period
    solarwindarea = 1,                # area multiplier for GIS solar & wind potentials
    datayear = 2018,                  # year of the ERA5 input data (produced by GlobalEnergyGIS.jl)
    selectdays = 1,
    skipdays = 0,
    solver = :cplex,
    threads = -1,
    showsolverlog = true,
    rampingconstraints = false,
    rampingcosts = false,
    disabletechs = [],
    disableregions = [],
    datafolder = "",                  # Full path to GIS input data. Set to "" to use the folder in HOMEDIR/.GlobalEnergyGIS_config.
    resultsfile = "results.jld2",      # use "" to skip saving the results in the database
    fixedcapacityrun = ""             # if nonempty, fix Capacity and TransmissionCapacity from this named run (pure dispatch mode)
)

function autorunname(options)
    name = ""
    for (key,value) in setdiff(pairs(options), pairs(defaultoptions()))
        name *= "$key=$value, "
    end
    if isempty(name)
        name = "default"
    else
        name = name[1:end-2]
    end
    name
end

function buildmodel(; optionlist...)
    options, hourinfo, sets, params = buildsetsparams(; optionlist...)
    return buildvarsmodel(options, hourinfo, sets, params)
end

function buildsetsparams(; optionlist...)
    println("\nReading input data...")
    options = merge(defaultoptions(), optionlist)
    hourinfo = makehourinfo(options)
    @time sets = makesets(hourinfo, options)
    @time params = makeparameters(sets, options, hourinfo)
    return options, hourinfo, sets, params
end

function buildvarsmodel(options, hourinfo, sets, params)
    (; resultsfile, fixedcapacityrun) = options
    println("\nBuilding model...")
    modelname = initjumpmodel(options)
    print("  - variables:   ")
    @time vars = makevariables(modelname, sets)
    print("  - extra bounds:")
    @time setbounds(sets, params, vars, options)
    if !isempty(options[:fixedcapacityrun])
        print("  - fixed capacities from run '$fixedcapacityrun' in '$resultsfile'.")
        @time fixcapacities!(vars, sets, options)
    end
    print("  - constraints: ")
    @time constraints = makeconstraints(modelname, sets, params, vars, hourinfo, options)
    print("  - objective:   ")
    @time makeobjective(modelname, sets, vars)

    return (; modelname, sets, params, vars, constraints, hourinfo, options) 
end

function fixcapacities!(vars, sets, options)
    (; Capacity, TransmissionCapacity) = vars
    (; REGION, TECH, CLASS) = sets
    (; resultsfile, fixedcapacityrun) = options

    prevresults = loadresults(fixedcapacityrun; resultsfile=resultsfile)
    if prevresults === nothing
        error("fixedcapacityrun: run '$fixedcapacityrun' not found in '$resultsfile'.")
    end

    prevcapac = prevresults.Capacity
    prevtcapac = prevresults.TransmissionCapacity

    for r in REGION, k in TECH, c in CLASS[k]
        val = get(prevcapac, (r, k, c), 0.0)
        fix(Capacity[r,k,c], val; force=true)
    end
    for r1 in REGION, r2 in REGION
        val = prevtcapac[r1, r2]
        fix(TransmissionCapacity[r1,r2], val; force=true)
    end
end

# BASIC USAGE: (carbon tax 50 €/ton CO2, 3-hour time periods)
# m, annualelec, capac, tcapac, chart = runmodel(carboncap=50, hours=3, [more options]...);
function runmodel(; name="", group="", optionlist...)       # carbon tax in €/ton CO2
    model = buildmodel(; optionlist...)

    #writeMPS(model, "model3.mps")
    if model.options[:solver] == :cplex
        println("\nSolving model using CPLEX...")
    else
        println("\nSolving model...")
    end

    optimize!(model.modelname)
    status = Symbol(termination_status(model.modelname))
    println("\nSolve status: $status")

    println("\nReading results...")
    results = readresults(model, status)

    filename = model.options[:resultsfile]

    if !isempty(filename)
        if isempty(name)
            name = autorunname(model.options)
        end
        println("\nSaving results to disk...")
        saveresults(results, name, resultsfile=filename, group=group)
    end

    annualelec, capac, tcapac, chart = analyzeresults(results)

    if status != :OPTIMAL
        @warn "The solver did not report an optimal solution. It could still be fine, but examine the log."
    end

    return results, annualelec, capac, tcapac, chart
end

end #module
